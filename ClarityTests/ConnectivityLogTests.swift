import Foundation
import Testing
import WatchConnectivity
import XCGLogger
import os

@testable import Clarity

struct ConnectivityLogTests {
    @Test func chunksReassembleInOrderAndIgnoreDuplicates() async throws {
        let archive = ConnectivityLogArchive(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString))
        let id = UUID()
        let second = ConnectivityLogEnvelope(id: id, index: 1, count: 2, payload: Data([3, 4]))
        #expect(try await archive.accept(second) == nil)
        #expect(try await archive.accept(second) == nil)
        let first = ConnectivityLogEnvelope(id: id, index: 0, count: 2, payload: Data([1, 2]))
        #expect(try await archive.accept(first) == Data([1, 2, 3, 4]))
    }

    @Test func inconsistentAndOversizedChunksFail() async throws {
        let archive = ConnectivityLogArchive()
        let id = UUID()
        _ = try await archive.accept(.init(id: id, count: 2, payload: Data([1])))
        await #expect(throws: (any Error).self) {
            try await archive.accept(.init(id: id, count: 2, payload: Data([2])))
        }
        await #expect(throws: (any Error).self) {
            try await archive.accept(.init(id: UUID(), payload: Data(repeating: 1, count: 32769)))
        }
        await #expect(throws: (any Error).self) {
            try await archive.accept(.init(id: id, index: 1, count: 3))
        }
    }

    @Test func receiptsRoundTrip() throws {
        let receipt = ConnectivityLogEnvelope(id: UUID(), receipt: true, failure: "Disk full")
        let decoded = try JSONDecoder().decode(
            ConnectivityLogEnvelope.self, from: JSONEncoder().encode(receipt))
        #expect(decoded.id == receipt.id)
        #expect(decoded.receipt)
        #expect(decoded.failure == "Disk full")
    }

    @Test func severityMapping() {
        #expect(UnifiedLogDestination.systemLevel(for: .verbose) == .debug)
        #expect(UnifiedLogDestination.systemLevel(for: .debug) == .debug)
        #expect(UnifiedLogDestination.systemLevel(for: .info) == .info)
        #expect(UnifiedLogDestination.systemLevel(for: .warning) == .default)
        #expect(UnifiedLogDestination.systemLevel(for: .error) == .error)
        #expect(UnifiedLogDestination.systemLevel(for: .severe) == .fault)
    }
}

@MainActor
private final class ActivationSession: WCSessionProtocol {
    var activationState: WCSessionActivationState = .notActivated
    var isComplicationEnabled = false
    var activations = 0
    var transfers = 0
    func activate() { activations += 1 }
    func updateApplicationContext(_ context: [String: Any]) throws {}
    func transferUserInfo(_ userInfo: [String: Any]) -> WCSessionUserInfoTransfer {
        transfers += 1
        return WCSessionUserInfoTransfer()
    }
    func transferCurrentComplicationUserInfo(_ userInfo: [String: Any]) -> WCSessionUserInfoTransfer
    {
        transfers += 1
        return WCSessionUserInfoTransfer()
    }
    func sendMessageData(
        _ data: Data, replyHandler: ((Data) -> Void)?, errorHandler: ((Error) -> Void)?
    ) {}
}

extension ConnectivityLogTests {
    @MainActor @Test func repeatedStartupActivatesOnceAndWaitsForActivation() async throws {
        let session = ActivationSession()
        let transport = ConnectivityTransport(session: session)
        transport.start()
        transport.start()
        #expect(session.activations == 1)
        let wait = Task { try await transport.waitForActivation() }
        await Task.yield()
        session.activationState = .activated
        try await wait.value
        #expect(session.activations == 1)
    }

    @MainActor @Test func inactiveComplicationDoesNotConsumeDigest() async throws {
        let session = ActivationSession()
        let transport = ConnectivityTransport(session: session)
        let snapshot = Snapshot(
            revision: 1, tasks: [], habits: [], habitOccurrences: [:],
            progress: WeeklyProgress(completed: 0, target: 0, error: nil, categories: []),
            activePomodoro: nil)
        try await transport.pushComplicationIfNeeded(snapshot)
        #expect(session.transfers == 0)
        session.activationState = .activated
        try await transport.pushComplicationIfNeeded(snapshot)
        #expect(session.transfers == 1)
        try await transport.pushComplicationIfNeeded(snapshot)
        #expect(session.transfers == 1)
    }
}

extension ConnectivityLogTests {
    @Test func fileLoggingExcludesVerboseAndPreservesErrors() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("log")
        defer { try? FileManager.default.removeItem(at: url) }
        let logger = XCGLogger(identifier: "Test", includeDefaultDestinations: false)
        let destination = FileDestination(writeToFile: url, identifier: "test.file")
        destination.outputLevel = .debug
        logger.add(destination: destination)
        logger.verbose("hidden-verbose-marker")
        logger.debug("visible-debug-marker")
        logger.error("visible-error-marker")
        destination.flush()
        let contents = try String(contentsOf: url, encoding: .utf8)
        #expect(!contents.contains("hidden-verbose-marker"))
        #expect(contents.contains("visible-debug-marker"))
        #expect(contents.contains("visible-error-marker"))
    }

    @Test func defaultPrintDestinationIsAbsent() {
        #expect(
            LogManager.shared.log.destination(
                withIdentifier: XCGLogger.Constants.baseConsoleDestinationIdentifier) == nil)
    }
}
