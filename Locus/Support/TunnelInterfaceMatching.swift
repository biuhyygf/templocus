import Foundation

/// This is an interface-address hint, not proof that a pairing or service works.
enum TunnelInterfaceMatching {
    struct IPv4Interface {
        let name: String
        let address: String
    }

    static func isDetected(target: String, interfaces: [IPv4Interface]) -> Bool {
        let targetParts = target.split(separator: ".", omittingEmptySubsequences: false)
        guard targetParts.count == 4, targetParts.allSatisfy({ UInt8($0) != nil }) else { return false }

        return interfaces.contains { interface in
            guard interface.name.hasPrefix("utun") else { return false }

            // LocalDevVPN 1.3 uses a point-to-point /32 interface: its local
            // interface and the phone's developer-service peer differ here.
            if target == "10.7.0.1", interface.address == "10.7.1.1" { return true }
            if interface.address == target { return true }

            let addressParts = interface.address.split(separator: ".", omittingEmptySubsequences: false)
            guard addressParts.count == 4, addressParts.allSatisfy({ UInt8($0) != nil }) else { return false }
            return addressParts.prefix(3).elementsEqual(targetParts.prefix(3))
        }
    }
}
