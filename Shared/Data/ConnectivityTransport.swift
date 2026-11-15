//
//  ConnectivityTransport.swift
//  Clarity
//
//  Swift 6 transport for watch ↔ iPhone connectivity.
//
//  NOTE: WCSession API methods are isolated to the main actor in current SDKs,
//  so the transport itself is @MainActor. JSON encode/decode and queue state still
//  live here; the only main-thread work is the WCSession calls.
//

import Foundation
import WatchConnectivity
import XCGLogger

#if canImport(CryptoKit)
    import CryptoKit
#endif

// MARK: - WCSession abstraction

@preconcurrency protocol WCSessionProtocol: AnyObject {
    var activationState: WCSessionActivationState { get }
    #if os(iOS)
        var isComplicationEnabled: Bool {
            get
        }
    #endif

    func activate()
    func updateApplicationContext(_ context: [String: Any]) throws
    func transferUserInfo(_ userInfo: [String: Any]) -> WCSessionUserInfoTransfer
    #if os(iOS)
        func transferCurrentComplicationUserInfo(_ userInfo: [String: Any])
            -> WCSessionUserInfoTransfer
    #endif
    func sendMessageData(
        _ data: Data,
        replyHandler: ((Data) -> Void)?,
        errorHandler: ((Error) -> Void)?
    )
}

extension WCSession: WCSessionProtocol {}

// MARK: - Snapshot builder

protocol SnapshotBuilder: Sendable {
    func buildSnapshot() async -> Snapshot
}

// MARK: - Transport

@MainActor
final class ConnectivityTransport: NSObject {
    static let shared = ConnectivityTransport(session: WCSession.default)

    private let session: WCSessionProtocol
    private var started = false
    private var activationFailure: String?
    private var pendingSnapshot: Snapshot?
    private var lastSessionDescription: String?
    private let logArchive: ConnectivityLogArchive
    private(set) var logTransferStatus = "Ready"
    private var outboundQueue: [Data] = []
    private var lastComplicationDigest: Data?
    private var snapshotBuilder: SnapshotBuilder?
    private var inboundContinuation: AsyncStream<WireMessage>.Continuation?

    nonisolated let inbound: AsyncStream<WireMessage>

    init(session: WCSessionProtocol, logArchive: ConnectivityLogArchive = ConnectivityLogArchive())
    {
        self.logArchive = logArchive
        self.session = session
        let (stream, cont) = AsyncStream<WireMessage>.makeStream()
        inbound = stream
        super.init()
        inboundContinuation = cont
    }

    // MARK: Configuration

    func configure(snapshotBuilder: SnapshotBuilder) {
        self.snapshotBuilder = snapshotBuilder
    }

    func start() {
        guard !started || activationFailure != nil else { return }
        started = true
        activationFailure = nil
        guard WCSession.isSupported() else {
            LogManager.shared.log.verbose("[ConnectivityTransport] WCSession not supported")
            return
        }
        (self.session as? WCSession)?.delegate = self
        self.session.activate()
        LogManager.shared.log.verbose("[ConnectivityTransport] WCSession activating")
    }

    // MARK: Outbound API

    func send(_ command: WatchCommand) async throws {
        let msg = WireMessage.command(command)
        let data = try makeEncoder().encode(msg)
        // Time-critical commands (start/stop pomodoro) attempt an immediate
        // sendMessageData first so the phone is woken if reachable. If that
        // fails (or the session isn't activated yet) we fall back to the
        // reliable queued transferUserInfo path.
        switch command {
        case .startPomodoro, .stopPomodoro:
            do {
                try await sendImmediate(data)
                LogManager.shared.log.verbose(
                    "[ConnectivityTransport] sent command immediately: \(command)"
                )
            } catch {
                LogManager.shared.log.debug(
                    "[ConnectivityTransport] immediate send failed for \(command), queueing: \(error.localizedDescription)"
                )
                enqueueReliable(data)
            }
        default:
            enqueueReliable(data)
        }
    }

    func send(_ event: PhoneEvent) async throws {
        let msg = WireMessage.event(event)
        let data = try makeEncoder().encode(msg)
        enqueueReliable(data)
    }

    func pushState(_ snapshot: Snapshot) async throws {
        guard session.activationState == .activated else {
            pendingSnapshot = snapshot
            return
        }
        let data = try makeEncoder().encode(WireMessage.snapshot(snapshot))
        // Reliable queued path: survives the watch being unreachable and is
        // delivered in order when it comes back in range. Without this, a
        // watch that was offline misses every intermediate state.
        _ = session.transferUserInfo(["payload": data])
        // Latest-wins path: keeps applicationContext current so the watch
        // (and its complications) see fresh state immediately when reachable.
        // Application context can be updated even when the counterpart is unreachable.
        try session.updateApplicationContext(["payload": data])
    }

    func transferHabitArtwork(fileURL: URL, habitUUID: UUID) {
        guard session.activationState == .activated, let wcSession = session as? WCSession else {
            return
        }
        _ = wcSession.transferFile(fileURL, metadata: ["habitArtwork": habitUUID.uuidString])
    }

    func pushComplicationIfNeeded(_ snapshot: Snapshot) async throws {
        guard session.activationState == .activated else { return }
        reportSessionState()
        LogManager.shared.log.verbose("Pushing complication snapshot")
        let projection = ComplicationProjection(snapshot: snapshot)
        let digest = try complicationDigest(for: projection)
        guard digest != lastComplicationDigest else { return }
        let data = try makeEncoder().encode(WireMessage.complicationSnapshot(snapshot))
        #if os(iOS)
            if session.isComplicationEnabled,
                (session as? WCSession)?.remainingComplicationUserInfoTransfers ?? 0 > 0
            {
                LogManager.shared.log.verbose("Complication route: prioritized transfer")
                _ = session.transferCurrentComplicationUserInfo(["complication": data])
            } else {
                // Smart Stack fallback: still wake the watch, but via userInfo.
                LogManager.shared.log.verbose("Complication route: ordinary background transfer")
                _ = session.transferUserInfo(["complication": data])
            }
        #else
            _ = session.transferUserInfo(["complication": data])
        #endif
        lastComplicationDigest = digest
    }

    func fetchSnapshot() async throws -> Snapshot {
        try await waitForActivation()
        let requestData = try makeEncoder().encode(WireMessage.command(.requestSnapshot))
        let reply: Data = try await withCheckedThrowingContinuation { cont in
            session.sendMessageData(
                requestData,
                replyHandler: { cont.resume(returning: $0) },
                errorHandler: { cont.resume(throwing: $0) }
            )
        }
        let msg = try makeDecoder().decode(WireMessage.self, from: reply)
        guard case .snapshot(let snap) = msg else {
            throw NSError(
                domain: "ConnectivityTransport", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected reply"]
            )
        }
        return snap
    }

    // MARK: Private queueing

    /// Attempts to deliver `data` immediately via `sendMessageData`. Throws if the
    /// session is not yet activated or the counterpart is unreachable.
    private func sendImmediate(_ data: Data) async throws {
        guard session.activationState == .activated else {
            throw NSError(
                domain: "ConnectivityTransport", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "WCSession not activated"]
            )
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            session.sendMessageData(
                data,
                replyHandler: { _ in cont.resume() },
                errorHandler: { cont.resume(throwing: $0) }
            )
        }
    }

    private func enqueueReliable(_ data: Data) {
        outboundQueue.append(data)
        flushOutboundIfActivated()
    }

    private func flushOutboundIfActivated() {
        guard session.activationState == .activated, !outboundQueue.isEmpty else { return }
        let pending = outboundQueue
        outboundQueue.removeAll()
        for data in pending {
            _ = session.transferUserInfo(["payload": data])
        }
    }

    private func emit(_ message: WireMessage) {
        inboundContinuation?.yield(message)
    }

    // MARK: Coding utilities

    private func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    private func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    // MARK: Complication digest

    private func complicationDigest(for projection: ComplicationProjection) throws -> Data {
        let data = try makeEncoder().encode(projection)
        #if canImport(CryptoKit)
            return Data(SHA256.hash(data: data))
        #else
            return data
        #endif
    }
}

// MARK: - WCSessionDelegate

extension ConnectivityTransport: WCSessionDelegate {
    nonisolated func session(
        _: WCSession,
        activationDidCompleteWith state: WCSessionActivationState,
        error: Error?
    ) {
        LogManager.shared.log.verbose(
            "[ConnectivityTransport] activationDidCompleteWith state=\(state.rawValue), error=\(String(describing: error))"
        )
        let failure = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard state == .activated else {
                self.activationFailure = failure ?? "Session activation failed"
                LogManager.shared.log.error(
                    "[ConnectivityTransport] \(self.activationFailure ?? "Activation failed")")
                return
            }
            self.flushOutboundIfActivated()
            self.reportSessionState()
            if let snapshot = self.pendingSnapshot {
                self.pendingSnapshot = nil
                do {
                    try await self.pushState(snapshot)
                    try await self.pushComplicationIfNeeded(snapshot)
                } catch { LogManager.shared.log.error("Pending snapshot failed: \(error)") }
            }
            await self.restoreLogExport()
        }
    }

    nonisolated func session(_: WCSession, didReceive file: WCSessionFile) {
        if let idString = file.metadata?["logTransferID"] as? String,
            let id = UUID(uuidString: idString)
        {
            do {
                let data = try Data(contentsOf: file.fileURL)
                Task { @MainActor [weak self] in await self?.receiveLogFile(id: id, data: data) }
            } catch { LogManager.shared.log.error("Cannot preserve received logs: \(error)") }
            return
        }
        guard let metadata = file.metadata,
            let uuidString = metadata["habitArtwork"] as? String
        else { return }
        let filename = "\(uuidString).png"
        guard let destination = WidgetFileCoordinator.shared.habitArtworkURL(filename: filename)
        else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: file.fileURL, to: destination)
        } catch {
            LogManager.shared.log.error(
                "[ConnectivityTransport] failed to copy habit artwork: \(error)"
            )
        }
    }

    #if os(iOS)
        nonisolated func sessionDidBecomeInactive(_: WCSession) {}

        nonisolated func sessionDidDeactivate(_ s: WCSession) {
            s.activate()
        }
    #endif

    nonisolated func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if let data = userInfo["complication"] as? Data {
            do {
                let msg = try decodeMessage(data)
                LogManager.shared.log.verbose(
                    "[ConnectivityTransport] didReceiveUserInfo (complication): \(msg)"
                )
                Task { @MainActor [weak self] in self?.emit(msg) }
            } catch {
                LogManager.shared.log.error(
                    "[ConnectivityTransport] didReceiveUserInfo (complication) decode failed: \(error)"
                )
            }
            return
        }
        guard let data = userInfo["payload"] as? Data else { return }
        if let envelope = try? JSONDecoder().decode(ConnectivityLogEnvelope.self, from: data) {
            Task { @MainActor [weak self] in await self?.receiveLogEnvelope(envelope) }
            return
        }
        do {
            let msg = try decodeMessage(data)
            LogManager.shared.log.debug("[ConnectivityTransport] didReceiveUserInfo: \(msg)")
            Task { @MainActor [weak self] in self?.emit(msg) }
        } catch {
            LogManager.shared.log.error(
                "[ConnectivityTransport] didReceiveUserInfo decode failed: \(error)"
            )
        }
    }

    nonisolated func session(
        _: WCSession,
        didReceiveApplicationContext ctx: [String: Any]
    ) {
        guard let data = ctx["payload"] as? Data else { return }
        do {
            let msg = try decodeMessage(data)
            LogManager.shared.log.verbose(
                "[ConnectivityTransport] didReceiveApplicationContext: \(msg)"
            )
            Task { @MainActor [weak self] in self?.emit(msg) }
        } catch {
            LogManager.shared.log.error(
                "[ConnectivityTransport] didReceiveApplicationContext decode failed: \(error)"
            )
        }
    }

    nonisolated func session(
        _: WCSession,
        didFinish _: WCSessionUserInfoTransfer,
        error: Error?
    ) {
        if let error {
            LogManager.shared.log.error(
                "[ConnectivityTransport] userInfoTransfer finished with error: \(error)"
            )
        }
    }

    nonisolated func session(
        _: WCSession,
        didReceiveMessageData data: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        let boxed = SendableReplyHandler(replyHandler)
        if let envelope = try? JSONDecoder().decode(ConnectivityLogEnvelope.self, from: data) {
            Task { @MainActor [weak self] in
                await self?.receiveLogEnvelope(envelope)
                boxed.reply(Data())
            }
            return
        }
        let msg: WireMessage
        do {
            msg = try decodeMessage(data)
        } catch {
            LogManager.shared.log.error(
                "[ConnectivityTransport] didReceiveMessageData decode failed: \(error)"
            )
            Task { @MainActor in boxed.reply(Data()) }
            return
        }
        LogManager.shared.log.verbose("[ConnectivityTransport] didReceiveMessageData: \(msg)")
        Task { @MainActor [weak self] in
            guard let self else {
                boxed.reply(Data())
                return
            }
            // .requestSnapshot is special: the reply payload is the snapshot
            // itself and PhoneConnectivityCoordinator's handleCommand case for
            // it is a documented no-op, so we don't emit it into inbound.
            if case .command(.requestSnapshot) = msg,
                let builder = self.snapshotBuilder
            {
                let snap = await builder.buildSnapshot()
                let replyMsg = WireMessage.snapshot(snap)
                if let replyData = try? self.makeEncoder().encode(replyMsg) {
                    boxed.reply(replyData)
                    return
                }
                boxed.reply(Data())
                return
            }
            self.emit(msg)
            boxed.reply(Data())
        }
    }
}

// MARK: - Sendable reply handler box

/// WCSession reply handlers are Obj-C blocks, callable from any thread.
/// This is the only @unchecked Sendable in the module.
private nonisolated struct SendableReplyHandler: @unchecked Sendable {
    let handler: (Data) -> Void
    init(_ handler: @escaping (Data) -> Void) {
        self.handler = handler
    }

    func reply(_ data: Data) {
        handler(data)
    }
}

private nonisolated func decodeMessage(_ data: Data) throws -> WireMessage {
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return try dec.decode(WireMessage.self, from: data)
}

nonisolated struct ConnectivityLogEnvelope: Codable, Sendable {
    var id: UUID
    var index: Int = 0
    var count: Int = 1
    var payload: Data = Data()
    var receipt: Bool = false
    var failure: String?
}

/// Owns export staging and reassembly independently of the WCSession actor.
actor ConnectivityLogArchive {
    private var chunks: [UUID: [Int: Data]] = [:]
    private var counts: [UUID: Int] = [:]
    private let directory: URL

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("WatchLogExports"))
    {
        self.directory = directory
    }

    func prepare() throws -> (UUID, URL) {
        let data = try WidgetFileCoordinator.shared.collectlogs()
        let id = UUID()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(id.uuidString).appendingPathExtension("zlib")
        try data.write(to: url, options: .atomic)
        return (id, url)
    }

    func pending() throws -> [(UUID, URL)] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )
        .compactMap { url in
            guard url.pathExtension == "zlib",
                let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
            else { return nil }
            return (id, url)
        }
    }

    func data(at url: URL) throws -> Data { try Data(contentsOf: url) }

    func remove(_ id: UUID) throws {
        let url = directory.appendingPathComponent(id.uuidString).appendingPathExtension("zlib")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func accept(_ envelope: ConnectivityLogEnvelope) throws -> Data? {
        guard envelope.count > 0, envelope.count <= 4096,
            envelope.index >= 0, envelope.index < envelope.count,
            envelope.payload.count <= 32 * 1024,
            counts[envelope.id] == nil || counts[envelope.id] == envelope.count
        else { throw CocoaError(.fileReadCorruptFile) }
        if let previous = chunks[envelope.id]?[envelope.index], previous != envelope.payload {
            throw CocoaError(.fileReadCorruptFile)
        }
        counts[envelope.id] = envelope.count
        chunks[envelope.id, default: [:]][envelope.index] = envelope.payload
        guard chunks[envelope.id]?.count == envelope.count else { return nil }
        var result = Data()
        for index in 0..<envelope.count {
            guard let chunk = chunks[envelope.id]?[index] else { return nil }
            result.append(chunk)
        }
        chunks.removeValue(forKey: envelope.id)
        counts.removeValue(forKey: envelope.id)
        return result
    }

    func save(id: UUID, data: Data) throws {
        // A deterministic name makes replay after a lost receipt idempotent.
        let suffix = "_\(id.uuidString).log"
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let fileName =
            WidgetFileCoordinator.shared.logFileURLs().first(where: {
                $0.lastPathComponent.hasSuffix(suffix)
            })?.lastPathComponent
            ?? "watch_logs_\(formatter.string(from: Date()))\(suffix)"
        try WidgetFileCoordinator.shared.writeLogFile(fileName: fileName, data: data)
    }
}

extension ConnectivityTransport {
    func waitForActivation() async throws {
        start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.activationState != .activated {
            if let activationFailure {
                throw NSError(
                    domain: "ConnectivityTransport", code: 7004,
                    userInfo: [NSLocalizedDescriptionKey: activationFailure])
            }
            guard ContinuousClock.now < deadline else {
                started = false
                throw NSError(
                    domain: "ConnectivityTransport", code: 7004,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Session activation timed out. Open both apps and retry."
                    ])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func reportSessionState() {
        var description = "activation=\(session.activationState.rawValue)"
        #if os(iOS)
            if let native = session as? WCSession, native.activationState == .activated {
                description +=
                    " paired=\(native.isPaired) installed=\(native.isWatchAppInstalled) reachable=\(native.isReachable) complicationEligible=\(native.isComplicationEnabled) budget=\(native.remainingComplicationUserInfoTransfers)"
            }
        #endif
        if description != lastSessionDescription {
            lastSessionDescription = description
            LogManager.shared.log.debug("[ConnectivityTransport] \(description)")
        } else {
            LogManager.shared.log.verbose("[ConnectivityTransport] \(description)")
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.lastComplicationDigest = nil
            self?.reportSessionState()
        }
    }

    func exportLogs() async {
        logTransferStatus = "Preparing"
        do {
            let (id, url) = try await logArchive.prepare()
            try await transmitLogs(id: id, url: url)
        } catch {
            logTransferStatus = "Failed: \(error.localizedDescription). Retry with both apps open."
            LogManager.shared.log.error("Log export failed: \(error)")
        }
    }

    func restoreLogExport() async {
        do {
            for (id, url) in try await logArchive.pending() {
                try await transmitLogs(id: id, url: url)
            }
        } catch {
            logTransferStatus = "Failed: \(error.localizedDescription). Tap Retry."
            LogManager.shared.log.error("Log export retry failed: \(error)")
        }
    }

    private func transmitLogs(id: UUID, url: URL) async throws {
        logTransferStatus = "Queued"
        try await waitForActivation()
        #if targetEnvironment(simulator)
            logTransferStatus = "Sending"
            let data = try await logArchive.data(at: url)
            let count = max(1, (data.count + 32767) / 32768)
            for index in 0..<count {
                let lower = index * 32768
                let chunk = data.subdata(in: lower..<min(lower + 32768, data.count))
                let envelope = ConnectivityLogEnvelope(
                    id: id, index: index, count: count, payload: chunk)
                try await sendImmediate(JSONEncoder().encode(envelope))
            }
            if logTransferStatus != "Saved on iPhone" && !logTransferStatus.hasPrefix("Failed") {
                logTransferStatus = "Awaiting iPhone"
            }
        #else
            guard let native = session as? WCSession else { throw CocoaError(.featureUnsupported) }
            guard
                !native.outstandingFileTransfers.contains(where: {
                    $0.file.metadata?["logTransferID"] as? String == id.uuidString
                })
            else { return }
            _ = native.transferFile(url, metadata: ["logTransferID": id.uuidString])
            logTransferStatus = "Sending"
        #endif
        LogManager.shared.log.info("Log export queued: \(id)")
    }

    private func receiveLogFile(id: UUID, data: Data) async {
        var receipt = ConnectivityLogEnvelope(id: id, receipt: true)
        do {
            try await logArchive.save(id: id, data: data)
            LogManager.shared.log.info("Saved watch logs: \(id)")
        } catch {
            receipt.failure = error.localizedDescription
            LogManager.shared.log.error("Cannot save watch logs: \(error)")
        }
        do {
            let encoded = try JSONEncoder().encode(receipt)
            #if targetEnvironment(simulator)
                try await sendImmediate(encoded)
            #else
                do { try await sendImmediate(encoded) } catch { enqueueReliable(encoded) }
            #endif
        } catch { LogManager.shared.log.error("Cannot send log save receipt: \(error)") }
    }

    private func receiveLogEnvelope(_ envelope: ConnectivityLogEnvelope) async {
        if envelope.receipt {
            if let failure = envelope.failure {
                logTransferStatus = "Failed: \(failure). Tap Retry."
            } else {
                do {
                    try await logArchive.remove(envelope.id)
                    logTransferStatus = "Saved on iPhone"
                } catch {
                    logTransferStatus =
                        "Saved on iPhone; staging cleanup failed: \(error.localizedDescription)"
                }
            }
            return
        }
        do {
            if let data = try await logArchive.accept(envelope) {
                await receiveLogFile(id: envelope.id, data: data)
            }
        } catch {
            let receipt = ConnectivityLogEnvelope(
                id: envelope.id, receipt: true, failure: error.localizedDescription)
            if let data = try? JSONEncoder().encode(receipt) { try? await sendImmediate(data) }
            LogManager.shared.log.error("Invalid log transfer: \(error)")
        }
    }

    nonisolated func session(
        _ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?
    ) {
        guard fileTransfer.file.metadata?["logTransferID"] != nil else { return }
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard self?.logTransferStatus != "Saved on iPhone" else { return }
            self?.logTransferStatus =
                message.map { "Failed: \($0). Tap Retry." } ?? "Awaiting iPhone"
        }
    }
}
