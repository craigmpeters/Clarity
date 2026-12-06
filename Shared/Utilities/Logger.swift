//
//  Logger.swift
//  Clarity
//
//  Created by Craig Peters on 26/10/2025.
//

import Compression
import Foundation
import XCGLogger
import os

extension Notification.Name {
    static let pomodoroCompleted = Notification.Name("pomodoroCompleted")
    static let pomodoroStarted = Notification.Name("pomodoroStarted")
    static let focusSettingsChanged = Notification.Name("focusSettingsChanged")
    static let taskCompleted = Notification.Name("taskCompleted")
    static let taskUncompleted = Notification.Name("taskUncompleted")

    /// Standard key for the affected task UUID in task-state notifications.
    static var taskUUIDKey: String {
        "taskUUID"
    }

    /// Key whose presence indicates the task completion has already been handled by an external process (e.g., the Live Activity intent).
    static var completionHandledExternallyKey: String {
        "completionHandledExternally"
    }
}

extension Logger {
    static let subsystem = Bundle.main.bundleIdentifier ?? "me.craigpeters.Clarity"

    static let WatchConnectivity = Logger(subsystem: subsystem, category: "WatchConnectivity")
    static let LogViewer = Logger(subsystem: subsystem, category: "Settings.LogView")
    // static let ModelActor = Logger(subsystem: subsystem, category: "ModelActor")
    static let ClarityServices = Logger(subsystem: subsystem, category: "Data Model")
    static let Intelligence = Logger(subsystem: subsystem, category: "Apple Intelligence")
    static let UserInterface = Logger(subsystem: subsystem, category: "User Interface")
    static let AppIntents = Logger(subsystem: subsystem, category: "App Intents")
    static let FocusFilter = Logger(subsystem: subsystem, category: "Focus Filter")
}

final class LogManager: @unchecked Sendable {
    nonisolated static let shared = LogManager()
    nonisolated(unsafe) let log: XCGLogger

    private nonisolated init() {
        // 1) Create the logger
        let logger = XCGLogger(identifier: "Clarity", includeDefaultDestinations: false)

        // 3) Console / unified logging destination (shows in Xcode/Console.app)
        let systemDestination = UnifiedLogDestination(
            identifier: "me.craigpeters.clarity.systemLog"
        )
        systemDestination.outputLevel = .verbose

        #if INTERNAL
            systemDestination.outputLevel = .verbose
        #endif

        #if DEBUG
            systemDestination.outputLevel = .verbose
        #endif
        systemDestination.showLogIdentifier = false
        systemDestination.showFunctionName = true
        systemDestination.showThreadName = false
        systemDestination.showLevel = true
        systemDestination.showFileName = true
        systemDestination.showLineNumber = true
        systemDestination.showDate = true

        #if INTERNAL
            // 4) File destination (visible in Files app under your app’s Documents)
            let containerURL = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: "group.me.craigpeters.clarity"
            )
            let fileURL = (containerURL ?? LogManager.fallbackDocumentsDirectory())
                .appendingPathComponent("clarity.log")

            let fileDestination = AutoRotatingFileDestination(
                writeToFile: fileURL.path,
                identifier: "me.craigpeters.clarity.fileLog",
                shouldAppend: true,
                maxFileSize: 10 * 1024 * 1024,  // 10 MB
                maxTimeInterval: 24 * 60 * 60,  // rotate daily
                targetMaxLogFiles: 5
            )  // keep up to 5 files
            fileDestination.outputLevel = .debug
            fileDestination.showLogIdentifier = false
            fileDestination.showFunctionName = true
            fileDestination.showThreadName = false
            fileDestination.showLevel = true
            fileDestination.showFileName = true
            fileDestination.showLineNumber = true
            fileDestination.showDate = true

            logger.add(destination: fileDestination)
        #endif

        // Optional: Add a formatter for consistent timestamps or JSON, etc.
        // let formatter = PrePostFixLogFormatter()
        // formatter.apply(prefix: "[MyApp] ", postfix: nil)
        // systemDestination.formatters = [formatter]
        // fileDestination.formatters = [formatter]

        // 5) Add destinations
        logger.add(destination: systemDestination)

        // 6) Start the logger
        logger.logAppDetails()

        log = logger
    }

    /// Preferred log file location in the shared App Group so extensions/widgets can access it.
    nonisolated static func sharedLogFileURL() -> URL {
        let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.me.craigpeters.clarity"
        )
        return (containerURL ?? fallbackDocumentsDirectory()).appendingPathComponent("clarity.log")
    }

    /// Fallback only if the App Group container is unavailable (e.g., misconfigured in development builds).
    nonisolated static func fallbackDocumentsDirectory() -> URL {
        let fm = FileManager.default
        return fm.urls(for: .documentDirectory, in: .userDomainMask).first!
    }
}

/// Preserves native severity so verbose diagnostics can be collected live without file persistence.
nonisolated final class UnifiedLogDestination: BaseDestination {
    nonisolated static func systemLevel(for level: XCGLogger.Level) -> OSLogType {
        switch level {
        case .verbose, .debug: return .debug
        case .info: return .info
        case .notice, .warning: return .default
        case .error: return .error
        case .severe, .alert, .emergency: return .fault
        case .none: return .default
        }
    }

    private let systemLog = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "Clarity", category: "Application")

    override func isEnabledFor(level: XCGLogger.Level) -> Bool {
        level != .none && systemLog.isEnabled(type: Self.systemLevel(for: level))
    }

    override func output(logDetails: LogDetails, message: String) {
        os_log("%{public}@", log: systemLog, type: Self.systemLevel(for: logDetails.level), message)
    }
}
