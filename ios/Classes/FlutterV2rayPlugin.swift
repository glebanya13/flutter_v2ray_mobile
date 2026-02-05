import Flutter
import UIKit
import NetworkExtension
import Combine
import XRay

public class FlutterV2rayPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    
    private var packetTunnelManager: PacketTunnelManager? = nil
    
    private var timer: Timer?
    private var eventSink: FlutterEventSink?
    private var totalUpload: Int = 0
    private var totalDownload: Int = 0
    private var uploadSpeed: Int = 0
    private var downloadSpeed: Int = 0
    
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "flutter_v2ray", binaryMessenger: registrar.messenger())
        let instance = FlutterV2rayPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        let eventChannel = FlutterEventChannel(name: "flutter_v2ray/status", binaryMessenger: registrar.messenger())
        eventChannel.setStreamHandler(instance)
    }
    
    
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        return nil
    }
    
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }
    
    private func startTimer() {
        self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: { _ in
            let elapsed = Date().timeIntervalSince(self.packetTunnelManager?.connectedDate ?? Date())
            let time = Int(elapsed)
            let seconds = time % 60
            let minutes = (time / 60) % 60
            let hours = (time / 3600)
            let duration =  String(format: "%0.2d:%0.2d:%0.2d",hours,minutes,seconds)
            self.eventSink?([duration, "\(self.uploadSpeed)", "\(self.downloadSpeed)", "\(self.totalUpload)", "\(self.totalDownload)", "CONNECTED"])
            Task{
                do{
                    let response =  try await self.packetTunnelManager?.sendProviderMessage(data: "xray_traffic".data(using: .utf8)!)
                    if response != nil{
                        let traffic = String(decoding: response!, as: UTF8.self)
                        let parts = traffic.split(separator: ",")
                        if let up = Int(parts[0]), let down = Int(parts[1]) {
                            self.uploadSpeed = up - self.totalUpload
                            self.downloadSpeed = down - self.totalDownload
                            self.totalUpload = up
                            self.totalDownload = down
                        }
                    }
                }catch{
                    print("Error in traffic: \(error.localizedDescription)")
                }
            }
        })
    }
    
    private func stopTimer() {
        self.timer?.invalidate()
        self.timer = nil
        self.eventSink?(["00:00:00", "0", "0", "0", "0", "DISCONNECTED"])
        self.uploadSpeed = 0
        self.downloadSpeed = 0
        self.totalUpload = 0
        self.totalDownload = 0
    }
    
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "requestPermission":
            requestPermission(result: result)
        case "isSimulator":
            #if targetEnvironment(simulator)
            result(true)
            #else
            result(false)
            #endif
        case "initializeV2Ray":
            initializeV2Ray(call: call, result: result)
        case "startV2Ray":
            startV2Ray(call: call, result: result)
        case "stopV2Ray":
            stopV2Ray(result: result)
        case "getCoreVersion":
            getCoreVersion(result: result)
        case "getConnectedServerDelay":
            getConnectedServerDelay(call: call, result: result)
        case "getServerDelay":
            getServerDelay(call: call, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
    
    private func stopV2Ray(result: FlutterResult) {
        packetTunnelManager?.stop()
        stopTimer()
        result(nil)
    }
    
    private func getConnectedServerDelay(call: FlutterMethodCall, result: @escaping FlutterResult){
        guard let arguments = call.arguments as? [String: Any],
              let url = arguments["url"] as? String else{
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for getConnectedServerDelay.", details: nil))
            return
        }
        Task {
            do {
                let delay = try await packetTunnelManager?.sendProviderMessage(data: "xray_delay\(url)".data(using: .utf8)!) ?? "-1".data(using: .utf8)!
                result(Int(String(decoding: delay, as: UTF8.self)))
            }catch{
                result(-1)
            }
        }
    }
    
    private func getServerDelay(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let url = arguments["url"] as? String,
              let config = arguments["config"] as? String else{
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for getServerDelay.", details: nil))
            return
        }
        Task {
            var error: NSError?
            var delay: Int64 = -1
            XRayMeasureOutboundDelay(config, url, &delay, &error)
            result(delay)
        }
    }
    
    private func startV2Ray(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let remark = arguments["remark"] as? String,
              let config = arguments["config"] as? String,
              let configData = config.data(using: .utf8) else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for startV2Ray.", details: nil))
            return
        }
        
        guard let manager = packetTunnelManager else {
            result(FlutterError(code: "VPN_ERROR", message: "VPN not initialized. Please call initializeV2Ray first.", details: nil))
            return
        }
        
        manager.remark = remark
        manager.xrayConfig = configData
        Task {
            do {
                NSLog("🔵 FlutterV2rayPlugin: Saving VPN preferences...")
                try await manager.saveToPreferences()
                NSLog("✅ FlutterV2rayPlugin: VPN preferences saved")
                
                NSLog("🔵 FlutterV2rayPlugin: Starting VPN tunnel...")
                try await manager.start()
                NSLog("✅ FlutterV2rayPlugin: VPN tunnel start command sent")
                
                // Wait a bit and check status
                try await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
                let status = manager.status
                NSLog("🔵 FlutterV2rayPlugin: VPN status after start: \(status?.rawValue ?? -1)")
                
                if status == .connected {
                    NSLog("✅ FlutterV2rayPlugin: VPN connected successfully")
                    result(nil)
                } else if status == .connecting {
                    NSLog("🔵 FlutterV2rayPlugin: VPN is connecting...")
                    result(nil) // Return success, status will update via event channel
                } else {
                    let statusMsg = status != nil ? "Status: \(status!.rawValue)" : "Status: unknown"
                    NSLog("⚠️ FlutterV2rayPlugin: VPN not connected. \(statusMsg)")
                    result(FlutterError(code: "VPN_ERROR", 
                                       message: "VPN started but not connected. \(statusMsg). Check device VPN settings.", 
                                       details: ["status": status?.rawValue ?? -1]))
                }
                return
            } catch {
                let errorMsg = error.localizedDescription
                let errorCode = (error as NSError).code
                NSLog("❌ FlutterV2rayPlugin: Failed to start VPN: \(errorMsg) (code: \(errorCode))")
                result(FlutterError(code: "VPN_ERROR",
                                    message: "Failed to start VPN: \(errorMsg)",
                                    details: ["code": errorCode, "description": errorMsg]))
                stopTimer()
                return
            }
        }
        startTimer()
    }
    
    private func requestPermission(result: @escaping FlutterResult) {
        Task {
            let isGranted = await packetTunnelManager?.testSaveAndLoadProfile() ?? false
            result(isGranted)
        }
    }
    
    private func getCoreVersion(result: @escaping FlutterResult) {
        Task {
            result(XRayGetVersion())
        }
    }
    
    private func initializeV2Ray(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let providerBundleIdentifier = arguments["providerBundleIdentifier"] as? String,
              let groupIdentifier = arguments["groupIdentifier"] as? String else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for initializeV2Ray.", details: nil))
            return
        }
        self.packetTunnelManager = PacketTunnelManager(providerBundleIdentifier: "\(providerBundleIdentifier).VpnExtension", groupIdentifier: groupIdentifier)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if self.packetTunnelManager?.connectedDate != nil{
                self.startTimer()
            }
        }
        result(nil)
    }
}
final class PacketTunnelManager: ObservableObject {
    var providerBundleIdentifier: String?
    var groupIdentifier: String?
    var remark: String = "Xray"
    var xrayConfig: Data = "".data(using: .utf8)!
    
    private var cancellables: Set<AnyCancellable> = []
    
    @Published private var manager: NETunnelProviderManager?
    
    @Published private(set) var isProcessing: Bool = false
    
    var status: NEVPNStatus? {
        manager.flatMap { $0.connection.status }
    }
    
    var connectedDate: Date? {
        manager.flatMap { $0.connection.connectedDate }
    }
    
    init(providerBundleIdentifier: String, groupIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
        self.groupIdentifier = groupIdentifier
        isProcessing = true
        Task(priority: .userInitiated) {
            await self.reload()
            await MainActor.run {
                self.isProcessing = false
            }
        }
    }
    
    
    func reload() async {
        self.cancellables.removeAll()
        self.manager = await self.loadTunnelProviderManager()
        NotificationCenter.default
            .publisher(for: .NEVPNConfigurationChange, object: nil)
            .receive(on: DispatchQueue.main)
            .sink { [unowned self] _ in
                Task(priority: .high) {
                    self.manager = await self.loadTunnelProviderManager()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default
            .publisher(for: .NEVPNStatusDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [unowned self] _ in objectWillChange.send() }
            .store(in: &cancellables)
    }
    
    func saveToPreferences() async throws {
        guard let providerBundleIdentifier = providerBundleIdentifier else {
            throw NSError(domain: "VPN", code: 1, userInfo: [NSLocalizedDescriptionKey: "Provider bundle identifier is missing."])
        }
        
        NSLog("🔵 PacketTunnelManager: Starting saveToPreferences")
        NSLog("🔵 PacketTunnelManager: Config size: \(xrayConfig.count) bytes")
        NSLog("🔵 PacketTunnelManager: Remark: \(remark)")
        
        do {
            // First, try to load existing manager
            let existingManagers = try await NETunnelProviderManager.loadAllFromPreferences()
            var manager = existingManagers.first(where: {
                guard let config = $0.protocolConfiguration as? NETunnelProviderProtocol else {
                    return false
                }
                return config.providerBundleIdentifier == providerBundleIdentifier
            })
            
            // If no existing manager, create new one
            if manager == nil {
                NSLog("🔵 PacketTunnelManager: Creating new manager")
                manager = NETunnelProviderManager()
            } else {
                NSLog("🔵 PacketTunnelManager: Using existing manager")
            }
            
            guard let manager = manager else {
                throw NSError(domain: "VPN", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create or load manager"])
            }
            
            // Stop VPN if it's running before updating configuration
            if manager.connection.status == .connected || manager.connection.status == .connecting {
                NSLog("🔵 PacketTunnelManager: Stopping existing VPN connection before updating config")
                manager.connection.stopVPNTunnel()
                // Wait a bit for the connection to stop
                try await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
            }
            
            manager.localizedDescription = remark
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerBundleIdentifier
            configuration.serverAddress = "Xray"
            NSLog("🔵 PacketTunnelManager: Setting providerConfiguration with xrayConfig size: \(xrayConfig.count) bytes")
            configuration.providerConfiguration = [
                "xrayConfig": xrayConfig
            ]
            if #available(iOS 14.2, *) {
                configuration.excludeLocalNetworks = true
            }
            
            manager.protocolConfiguration = configuration
            manager.isEnabled = true
            
            NSLog("🔵 PacketTunnelManager: Saving to preferences...")
            try await manager.saveToPreferences()
            NSLog("✅ PacketTunnelManager: Successfully saved to preferences")
            
            // Update our manager reference
            self.manager = manager
            
            // Reload to ensure we have the latest state
            await self.reload()
            NSLog("✅ PacketTunnelManager: Manager reloaded")
        } catch {
            NSLog("❌ PacketTunnelManager: Error saving VPN preferences: \(error.localizedDescription)")
            throw error
        }
    }
    
    func removeFromPreferences() async throws {
        guard let manager = manager else {
            return
        }
        try await manager.removeFromPreferences()
    }
    
    func start() async throws {
        guard let manager = manager else {
            NSLog("❌ PacketTunnelManager: Manager not found")
            throw NSError(domain: "VPN", code: 1, userInfo: [NSLocalizedDescriptionKey: "Manager not found"])
        }
        
        NSLog("🔵 PacketTunnelManager: Starting VPN tunnel")
        NSLog("🔵 PacketTunnelManager: Manager enabled: \(manager.isEnabled)")
        if let tunnelProtocol = manager.protocolConfiguration as? NETunnelProviderProtocol {
            NSLog("🔵 PacketTunnelManager: Provider bundle ID: \(tunnelProtocol.providerBundleIdentifier)")
        } else {
            NSLog("🔵 PacketTunnelManager: Protocol configuration is not NETunnelProviderProtocol")
        }
        
        if !manager.isEnabled {
            NSLog("🔵 PacketTunnelManager: Enabling manager...")
            manager.isEnabled = true
            try await manager.saveToPreferences()
            await self.reload()
        }
        
        do {
            NSLog("🔵 PacketTunnelManager: Calling startVPNTunnel()...")
            try manager.connection.startVPNTunnel()
            NSLog("✅ PacketTunnelManager: startVPNTunnel() called successfully")
        } catch {
            NSLog("❌ PacketTunnelManager: Failed to start VPN tunnel: \(error.localizedDescription)")
            throw error
        }
    }
    
    func stop() {
        guard let manager = manager else {
            return
        }
        manager.connection.stopVPNTunnel()
    }
    
    @discardableResult
    func sendProviderMessage(data: Data) async throws -> Data? {
        guard let manager = manager else {
            return nil
        }
        
        guard let session = manager.connection as? NETunnelProviderSession else {
            throw NSError(domain: "VPN", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid connection type"])
        }
        
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(data) { response in
                    continuation.resume(with: .success(response))
                }
            } catch {
                continuation.resume(with: .failure(error))
            }
        }
    }
    
    func testSaveAndLoadProfile() async -> Bool{
        do {
            try await saveToPreferences()
            
            // Now reload the manager after saving
            let _ = await loadTunnelProviderManager()
            return true
            
        } catch {
            print("Error during save and load test: \(error.localizedDescription)")
            return false
        }
    }
    
    
    private func loadTunnelProviderManager() async -> NETunnelProviderManager? {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            
            
            guard let reval = managers.first(where: {
                guard let configuration = $0.protocolConfiguration as? NETunnelProviderProtocol else {
                    return false
                }
                return configuration.providerBundleIdentifier == providerBundleIdentifier
            }) else {
                return nil
            }
            
            try await reval.loadFromPreferences()
            return reval
        } catch {
            print("Error loading tunnel provider manager: \(error.localizedDescription)")
            return nil
        }
    }
}
