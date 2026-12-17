import Foundation

@main
struct TunnelInterfaceChecks {
    static func main() {
        func check(_ condition: Bool, _ message: String) {
            guard condition else { fatalError(message) }
        }
        let peer = "10.7.0.1"
        check(TunnelInterfaceMatching.isDetected(target: peer, interfaces: [.init(name: "utun5", address: "10.7.1.1")]), "LocalDevVPN /32 interface should be detected")
        check(TunnelInterfaceMatching.isDetected(target: peer, interfaces: [.init(name: "utun5", address: "10.7.0.2")]), "Older LocalDevVPN subnet should be detected")
        check(!TunnelInterfaceMatching.isDetected(target: peer, interfaces: [.init(name: "en0", address: "10.7.1.1")]), "A Wi-Fi address is not a VPN interface")
        check(!TunnelInterfaceMatching.isDetected(target: peer, interfaces: []), "No interfaces cannot be detected")
        check(TunnelInterfaceMatching.isDetected(target: "10.8.2.1", interfaces: [.init(name: "utun9", address: "10.8.2.3")]), "Custom same-subnet interface should be detected")
        check(!TunnelInterfaceMatching.isDetected(target: "10.7.999.1", interfaces: [.init(name: "utun5", address: "10.7.0.2")]), "Invalid target should be rejected")
        print("Tunnel interface checks passed")
    }
}
