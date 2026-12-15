import Foundation
import idevice
import UIKit
import UserNotifications
import CoreLocation

/// Runs idevice's iOS 27+ pairable-host flow on-device.
///
/// Advertising uses Network.framework NWListener (Bonjour). Inbound TCP is
/// relayed to the Rust pairable-host on loopback. The 6-digit PIN is created
/// only after that connection + pair-setup handshake.
@MainActor
final class PairOnDeviceService: ObservableObject {
    enum Phase: Equatable {
        case idle
        case advertising
        case deviceConnected
        case awaitingPIN(String)
        case succeeded
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var pin: String?
    @Published private(set) var debugPort: UInt16?

    private var worker: Thread?
    private var callbackBox: PairCallbackBox?
    private var cancelToken: PairCancellationToken?
    private weak var pairingStore: PairingStore?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private let keepAlive = PairingKeepAlive()
    private let audioKeepAlive = SilentAudioKeepAlive()
    private let advertiser = PairableHostAdvertiser()

    var isBusy: Bool {
        switch phase {
        case .advertising, .deviceConnected, .awaitingPIN: return true
        default: return false
        }
    }

    func start(pairingStore: PairingStore) {
        guard !isBusy else { return }
        phase = .advertising
        pin = nil
        debugPort = nil
        guard let pointer = pairable_host_cancel_new() else {
            phase = .failed("Could not start pairing. Import an RPPairing file instead.")
            return
        }
        let token = PairCancellationToken(pointer)
        let box = PairCallbackBox()
        box.owner = self
        callbackBox = box
        cancelToken = token
        self.pairingStore = pairingStore

        requestNotificationPermission()
        beginKeepAlive()

        _ = pairingStore.pairingURL
        try? FileManager.default.createDirectory(
            at: pairingStore.pairingURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // Do not overwrite a working record until this attempt has succeeded
        // and has not been cancelled or replaced by an imported record.
        let outputPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("locus-pairing-\(UUID().uuidString).plist").path

        worker = Thread {
            autoreleasepool {
                Self.runBlockingAccept(outputPath: outputPath, box: box, token: token)
            }
        }
        worker?.name = "locus.pairable-host"
        worker?.qualityOfService = .userInitiated
        worker?.start()
    }

    func acknowledgeFailure() {
        if case .failed = phase {
            teardown()
            phase = .idle
            pin = nil
        }
    }

    func resetToIdle() {
        if let cancelToken { pairable_host_cancel_signal(cancelToken.pointer) }
        callbackBox?.owner = nil
        callbackBox = nil
        cancelToken = nil
        worker = nil
        pairingStore = nil
        teardown()
        phase = .idle
        pin = nil
        debugPort = nil
    }

    fileprivate func isCurrent(_ box: PairCallbackBox) -> Bool {
        callbackBox === box
    }

    private func completeAttempt(_ box: PairCallbackBox, outputPath: String, error: String?) {
        guard isCurrent(box) else { return }
        cancelToken = nil
        worker = nil
        if let error {
            handleFailure(error)
            return
        }
        do {
            guard let pairingStore else {
                handleFailure("Pairing ended before the record could be saved.")
                return
            }
            try pairingStore.importPairing(from: URL(fileURLWithPath: outputPath))
            handleSuccess()
        } catch {
            handleFailure("Paired, but could not save the record: \(error.localizedDescription)")
        }
    }

    fileprivate func handleListening(
        port: UInt16,
        serviceIdentifier: String,
        name: String,
        model: String,
        authTag: String,
        ver: String,
        minVer: String
    ) {
        debugPort = port
        advertiser.publish(
            port: port,
            serviceIdentifier: serviceIdentifier,
            name: name,
            model: model,
            authTag: authTag,
            ver: ver,
            minVer: minVer
        )
        phase = .advertising
        NSLog("[Locus] listening on %u, Bonjour id=%@", port, serviceIdentifier)
    }

    fileprivate func handleConnected() {
        phase = .deviceConnected
        Self.postPlainNotification(
            title: "Locus connected",
            body: "Generating pairing code…"
        )
    }

    fileprivate func handlePIN(_ value: String) {
        pin = value
        phase = .awaitingPIN(value)
        Self.postPINNotification(value)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    fileprivate func handleSuccess() {
        pin = nil
        phase = .succeeded
        teardown()
        Self.postPlainNotification(
            title: "Locus paired",
            body: "RPPairing is ready. Connect LocalDevVPN, then teleport."
        )
    }

    fileprivate func handleFailure(_ message: String) {
        pin = nil
        phase = .failed(message)
        teardown()
    }

    private func teardown() {
        advertiser.stop()
        endKeepAlive()
    }

    private func beginKeepAlive() {
        UIApplication.shared.isIdleTimerDisabled = true
        keepAlive.start()
        audioKeepAlive.start()
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "locus.pairable-host") { [weak self] in
            self?.endKeepAlive()
        }
    }

    private func endKeepAlive() {
        UIApplication.shared.isIdleTimerDisabled = false
        keepAlive.stop()
        audioKeepAlive.stop()
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private static func postPINNotification(_ pin: String) {
        let content = UNMutableNotificationContent()
        content.title = "Locus pairing code"
        content.body = pin
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        let request = UNNotificationRequest(identifier: "locus.pairing.pin", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private static func postPlainNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "locus.pairing.status.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated private static func runBlockingAccept(outputPath: String, box: PairCallbackBox, token: PairCancellationToken) {
        let name = "Locus"
        let model = "Mac17,7"

        var outFile: OpaquePointer?
        var altIRK = [UInt8](repeating: 0, count: 16)

        let err: UnsafeMutablePointer<IdeviceFfiError>? = name.withCString { namePtr in
            model.withCString { modelPtr in
                locus_pairable_host_accept(
                    namePtr,
                    modelPtr,
                    0,
                    pinDisplayTrampoline,
                    Unmanaged.passUnretained(box).toOpaque(),
                    listeningTrampoline,
                    Unmanaged.passUnretained(box).toOpaque(),
                    connectedTrampoline,
                    Unmanaged.passUnretained(box).toOpaque(),
                    token.pointer,
                    &altIRK,
                    &outFile
                )
            }
        }

        if let err {
            let message: String
            if let cMessage = err.pointee.message {
                message = String(cString: cMessage)
            } else {
                message = "Unknown pairing error (\(err.pointee.code))"
            }
            idevice_error_free(err)
            DispatchQueue.main.async {
                box.owner?.completeAttempt(box, outputPath: outputPath, error: message)
                pairable_host_cancel_free(token.pointer)
                try? FileManager.default.removeItem(atPath: outputPath)
            }
            return
        }

        guard let outFile else {
            DispatchQueue.main.async {
                box.owner?.completeAttempt(box, outputPath: outputPath, error: "Pairing finished but no pairing file was returned.")
                pairable_host_cancel_free(token.pointer)
                try? FileManager.default.removeItem(atPath: outputPath)
            }
            return
        }

        defer { rp_pairing_file_free(outFile) }

        let parent = (outputPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        let writeError = outputPath.withCString { path in
            rp_pairing_file_write(outFile, path)
        }
        if let writeError {
            let message: String
            if let cMessage = writeError.pointee.message {
                message = String(cString: cMessage)
            } else {
                message = "Failed to write pairing file"
            }
            idevice_error_free(writeError)
            DispatchQueue.main.async {
                box.owner?.completeAttempt(box, outputPath: outputPath, error: "Paired, but failed to save file: \(message)")
                pairable_host_cancel_free(token.pointer)
                try? FileManager.default.removeItem(atPath: outputPath)
            }
            return
        }

        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputPath)
        DispatchQueue.main.async {
            box.owner?.completeAttempt(box, outputPath: outputPath, error: nil)
            pairable_host_cancel_free(token.pointer)
            try? FileManager.default.removeItem(atPath: outputPath)
        }
    }
}

private final class PairingKeepAlive: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
    }

    func start() {
        manager.requestAlwaysAuthorization()
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
    }
}

final class PairCallbackBox: @unchecked Sendable {
    weak var owner: PairOnDeviceService?
}

/// The Rust token may be signalled from the main actor while accept runs on a
/// worker. It is freed on the main actor only after the worker has returned.
private final class PairCancellationToken: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
}

private func pinDisplayTrampoline(pin: UnsafePointer<CChar>?, context: UnsafeMutableRawPointer?) {
    guard let pin, let context else { return }
    let value = String(cString: pin)
    let box = Unmanaged<PairCallbackBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        guard let owner = box.owner, owner.isCurrent(box) else { return }
        owner.handlePIN(value)
    }
}

private func listeningTrampoline(
    port: UInt16,
    serviceIdentifier: UnsafePointer<CChar>?,
    name: UnsafePointer<CChar>?,
    model: UnsafePointer<CChar>?,
    authTag: UnsafePointer<CChar>?,
    ver: UnsafePointer<CChar>?,
    minVer: UnsafePointer<CChar>?,
    context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let box = Unmanaged<PairCallbackBox>.fromOpaque(context).takeUnretainedValue()
    let values = (
        port,
        serviceIdentifier.map { String(cString: $0) } ?? "",
        name.map { String(cString: $0) } ?? "Locus",
        model.map { String(cString: $0) } ?? "Mac17,7",
        authTag.map { String(cString: $0) } ?? "",
        ver.map { String(cString: $0) } ?? "26",
        minVer.map { String(cString: $0) } ?? "17"
    )
    // NetService must be touched on the main thread / runloop.
    DispatchQueue.main.async {
        guard let owner = box.owner, owner.isCurrent(box) else { return }
        owner.handleListening(
            port: values.0,
            serviceIdentifier: values.1,
            name: values.2,
            model: values.3,
            authTag: values.4,
            ver: values.5,
            minVer: values.6
        )
    }
}

private func connectedTrampoline(context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<PairCallbackBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        guard let owner = box.owner, owner.isCurrent(box) else { return }
        owner.handleConnected()
    }
}
