import Foundation
import idevice
import UniformTypeIdentifiers
import UIKit

@MainActor
final class PairingStore: ObservableObject {
    @Published private(set) var hasPairingFile = false
    @Published var lastError: String?

    static let fileName = "rp_pairing_file.plist"
    static let supportedTypes: [UTType] = {
        var types: [UTType] = [
            .item,          // anything — sideloaded plists often lack a proper UTI
            .data,
            .propertyList,
            .xml,
        ]
        for ext in ["plist", "mobiledevicepairing", "mobiledevicepair"] {
            if let t = UTType(filenameExtension: ext) {
                types.append(t)
            }
        }
        if let custom = UTType("com.chrismack.locus.rppairing") {
            types.append(custom)
        }
        return types
    }()

    private var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pairing", isDirectory: true)
    }

    var pairingURL: URL {
        directoryURL.appendingPathComponent(Self.fileName)
    }

    var pairingPath: String { pairingURL.path }

    init() {
        refresh()
    }

    func refresh() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        // A lockdown pairing plist, an incomplete file, or an arbitrary plist
        // is not usable by the remote-pairing tunnel. Check with the same
        // parser used by the engine before reporting that setup is complete.
        hasPairingFile = (try? Data(contentsOf: pairingURL)).map(isRemotePairing) ?? false
    }

    func importPairing(from sourceURL: URL) throws {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: sourceURL)
        try installPairingData(data)
    }

    /// LiveContainer / broken pickers: copy the plist text (or file) then paste here.
    func importPairingFromClipboard() throws {
        let board = UIPasteboard.general

        if let url = board.url ?? board.urls?.first {
            if url.isFileURL {
                try importPairing(from: url)
                return
            }
        }

        let candidates: [Data?] = [
            board.data(forPasteboardType: "com.apple.property-list"),
            board.data(forPasteboardType: UTType.propertyList.identifier),
            board.data(forPasteboardType: UTType.xml.identifier),
            board.data(forPasteboardType: UTType.data.identifier),
            board.string?.data(using: .utf8),
        ]

        guard let data = candidates.compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            throw PairingImportError.emptyClipboard
        }
        try installPairingData(data)
    }

    func removePairing() throws {
        if FileManager.default.fileExists(atPath: pairingURL.path) {
            try FileManager.default.removeItem(at: pairingURL)
        }
        hasPairingFile = false
    }

    private func installPairingData(_ data: Data) throws {
        guard isRemotePairing(data) else {
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
               let dictionary = plist as? [String: Any],
               dictionary["HostID"] != nil || dictionary["DeviceCertificate"] != nil {
                throw PairingImportError.lockdownPairing
            }
            throw PairingImportError.invalidContents
        }

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        // Atomic replacement keeps an existing working record if saving fails.
        // Keep the record available after first unlock for a locked-screen retry.
        try data.write(to: pairingURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pairingURL.path)
        hasPairingFile = true
        lastError = nil
    }

    private func isRemotePairing(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        var handle: OpaquePointer?
        let error = data.withUnsafeBytes { bytes in
            rp_pairing_file_from_bytes(bytes.bindMemory(to: UInt8.self).baseAddress, UInt(data.count), &handle)
        }
        if let error {
            idevice_error_free(error)
            return false
        }
        guard let handle else { return false }
        rp_pairing_file_free(handle)
        return true
    }
}

enum PairingImportError: LocalizedError {
    case emptyClipboard
    case invalidContents
    case lockdownPairing

    var errorDescription: String? {
        switch self {
        case .emptyClipboard:
            return "Clipboard is empty. Copy your RPPairing plist text (or the file), then try Paste again."
        case .invalidContents:
            return "This file is not a complete RPPairing record. Use idevice_pair on this iPhone, choose Remote pairing, then validate and import the resulting file."
        case .lockdownPairing:
            return "This is a Lockdown pairing file. Locus needs a separate RPPairing file created for this iPhone: in idevice_pair choose Remote pairing, then validate and import it."
        }
    }
}
