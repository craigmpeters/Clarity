import Compression
//
//  FileCoordinator.swift
//  Clarity
//
//  Created by Craig Peters on 06/12/2025.
//
import Foundation
import SwiftData
import XCGLogger
import os

#if canImport(WidgetKit)
    import WidgetKit
#endif

/// File payload is an array of tasks. Adjust if your schema differs.
public typealias ToDoTaskList = [ToDoTaskDTO]

// MARK: - File Presenter to observe external changes

final class WidgetFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    nonisolated let presentedItemURL: URL?
    nonisolated let presentedItemOperationQueue: OperationQueue

    nonisolated init(url: URL) {
        presentedItemURL = url
        presentedItemOperationQueue = OperationQueue.main
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    deinit {
        NSFileCoordinator.removeFilePresenter(self)
    }

    nonisolated func presentedSubitemDidChange(at _: URL) { /* not used */  }

    nonisolated func presentedItemDidChange() {
        // No-op: file change observation not used in this app
    }
}

// MARK: - Coordinator for safe reads/writes via App Group

public final class WidgetFileCoordinator: @unchecked Sendable {
    public nonisolated static let shared = WidgetFileCoordinator()

    private let appGroupID = "group.me.craigpeters.clarity"
    private let fileName = "ClarityWidget.json"
    private let weeklyProgressFileName = "ClarityWeeklyProgress.json"
    private let categoriesFileName = "ClarityCategories.json"
    private let habitsFileName = "ClarityHabits.json"
    private let habitArtworkDirectoryName = "HabitArtwork"
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Clarity", category: "WidgetFileCoordinator"
    )

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "WidgetFileCoordinator.serial")

    private nonisolated(unsafe) var presenter: WidgetFilePresenter?

    private nonisolated init() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        decoder = dec

        // Ensure directory and file exist, set up file presenter
        if let url = fileURL() {
            createDirectoryIfNeeded(url.deletingLastPathComponent())
            createFileIfNeeded(at: url)
            presenter = WidgetFilePresenter(url: url)
        } else {
            LogManager.shared.log.error("Failed to resolve App Group container URL.")
        }
    }

    // MARK: URL Helpers

    private nonisolated func containerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    private nonisolated func fileURL() -> URL? {
        containerURL()?.appendingPathComponent(fileName)
    }

    private nonisolated func createDirectoryIfNeeded(_ dir: URL) {
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir)
            || !isDir.boolValue
        {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                LogManager.shared.log.error(
                    "Failed to create directory: \(error.localizedDescription)"
                )
            }
        }
    }

    private nonisolated func createFileIfNeeded(at url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                let tasks: ToDoTaskList = ClarityServices.snapshotTasks(filter: .all)
                let data = try encoder.encode(tasks)
                FileManager.default.createFile(atPath: url.path, contents: data)
            } catch {
                LogManager.shared.log.error(
                    "Failed to create initial file: \(error.localizedDescription)"
                )
            }
        }
    }

    nonisolated func readTasks(With filter: ToDoTask.CompletedTaskFilter) throws -> ToDoTaskList {
        let tasks = try readTasks()
        return
            tasks
            .filter { filter.matches($0) }
    }

    nonisolated func readTasks(with filter: ToDoTask.TaskFilter) throws -> ToDoTaskList {
        let now = Date()
        let tasks = try readTasks()
        return
            tasks
            .filter { filter.matches(dto: $0, at: now) }
    }

    // MARK: Reading

    public nonisolated func readTaskById(id: PersistentIdentifier) throws -> ToDoTaskDTO? {
        do {
            let tasks = try ToDoTaskDTO.focusFilter(in: readTasks())
            return tasks.first { $0.id == id }
        } catch {
            LogManager.shared.log.error("Cannot find Task: \(error.localizedDescription)")
            return nil
        }
    }

    public nonisolated func readTaskHistory(id: UUID) throws -> [ToDoTaskDTO]? {
        do {
            return try readTasks().filter { $0.uuid == id }
        } catch {
            LogManager.shared.log.error("Cannot find task:  \(error.localizedDescription)")
            return nil
        }
    }

    public nonisolated func readTaskByUuid(_ id: UUID) throws -> ToDoTaskDTO? {
        do {
            let tasks = try ToDoTaskDTO.focusFilter(in: readTasks())
            return tasks.first { $0.uuid == id }
        } catch {
            LogManager.shared.log.error("Cannot find task: \(error.localizedDescription)")
            return nil
        }
    }

    public nonisolated func readTasks() throws -> ToDoTaskList {
        guard let url = fileURL() else {
            throw NSError(
                domain: "WidgetFileCoordinator", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing App Group URL"]
            )
        }

        var readError: NSError?
        var result: ToDoTaskList = []

        let coordinator = NSFileCoordinator(filePresenter: presenter)

        // Use separate inner error/result to avoid overlapping access with the error pointer borrowed by NSFileCoordinator
        var coordinationError: NSError?
        var innerError: NSError?
        var innerResult: ToDoTaskList = []

        coordinator.coordinate(
            readingItemAt: url, options: .withoutChanges, error: &coordinationError
        ) { readURL in
            do {
                let data = try Data(contentsOf: readURL, options: [.mappedIfSafe])
                if data.isEmpty {
                    innerResult = []
                } else {
                    innerResult = try decoder.decode(ToDoTaskList.self, from: data)
                }
            } catch {
                innerError = error as NSError
            }
        }

        // Copy inner values back after coordination completes
        if let coordinationError {
            readError = coordinationError
        }
        if let innerError {
            readError = innerError
        }
        result = innerResult
        LogManager.shared.log.verbose(
            "Found \(result.count) tasks of which \(result.filter(\.completed).count) are completed"
        )

        if let readError {
            throw readError
        }
        return result
    }

    // MARK: Writing (atomic)

    public nonisolated func writeTasks(_ tasks: ToDoTaskList) throws {
        guard let url = fileURL() else {
            throw NSError(
                domain: "WidgetFileCoordinator", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing App Group URL"]
            )
        }

        var writeError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        LogManager.shared.log.verbose(
            "Found \(tasks.count) tasks of which \(tasks.filter(\.completed).count) are completed"
        )

        // Use separate inner error to avoid overlapping access with the error pointer borrowed by NSFileCoordinator
        var coordinationError: NSError?
        var innerError: NSError?

        // Apply Focus Filter
        let tasks = ToDoTaskDTO.focusFilter(in: tasks)

        coordinator.coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { writeURL in
            do {
                let data = try encoder.encode(tasks)
                // Write atomically to a temporary file, then replace
                let tmp = writeURL.deletingLastPathComponent().appendingPathComponent(
                    ".tmp_\(UUID().uuidString)"
                )
                try data.write(to: tmp, options: .atomic)
                // Replace the destination with the temp file
                try _ = FileManager.default.replaceItemAt(writeURL, withItemAt: tmp)
            } catch {
                innerError = error as NSError
            }
        }

        // Copy inner error back after coordination completes
        if let coordinationError {
            writeError = coordinationError
        }
        if let innerError {
            writeError = innerError
        }

        if let writeError {
            throw writeError
        }
        notifyWidgetReload()
    }

    /// Async convenience wrappers
    public nonisolated func readTasksAsync() async throws -> ToDoTaskList {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do { try cont.resume(returning: self.readTasks()) } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public nonisolated func writeTasksAsync(_ tasks: ToDoTaskList) async throws {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    try self.writeTasks(tasks)
                    cont.resume()
                } catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: Compressed Data

    public nonisolated func compressedData() throws -> Data {
        // Read tasks from file and compress the JSON payload (zlib/deflate)
        let tasks = try readTasks()
        LogManager.shared.log.verbose(
            "Compress: Found \(tasks.count) of which \(tasks.filter(\.completed).count) are completed"
        )
        let json = try encoder.encode(tasks)
        // Compress using OutputFilter (.compress) with zlib settings
        var compressed = Data()
        let filter = try OutputFilter(.compress, using: .zlib) { chunk in
            if let chunk {
                compressed.append(chunk)
            }
        }
        try filter.write(json)
        try filter.finalize()
        return compressed
    }

    /// Decompress compressed task data (zlib/deflate) and decode it into a task list.
    /// - Parameter data: Compressed data created by `compressedData()`
    /// - Returns: Decoded list of tasks
    public nonisolated func decodeCompressedData(_ data: Data) throws -> ToDoTaskList {
        var output = Data()
        let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
            if let chunk {
                output.append(chunk)
            }
        }
        try filter.write(data)
        try filter.finalize()
        let tasks = try decoder.decode(ToDoTaskList.self, from: output)
        LogManager.shared.log.verbose(
            "Decompress: Found \(tasks.count) of which \(tasks.filter(\.completed).count) are completed"
        )
        return tasks
    }

    public nonisolated func writeLogFile(fileName: String, data: Data) throws {
        let unzipped = try unzipData(data)
        let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.me.craigpeters.clarity"
        )
        let fileURL = (containerURL ?? LogManager.fallbackDocumentsDirectory())
            .appendingPathComponent(fileName)
        try unzipped.write(to: fileURL, options: .atomic)
    }

    nonisolated func logFileURLs() -> [URL] {
        let dir = LogManager.sharedLogFileURL().deletingLastPathComponent()
        let fm = FileManager.default
        let contents =
            (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
        // Include primary log and rotated logs
        return contents.filter { $0.pathExtension.lowercased() == "log" }
    }

    /// Collects logs into a list of data which is then compressed
    public nonisolated func collectlogs() throws -> Data {
        let urls = logFileURLs()
        guard !urls.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default

        // Sort URLs by modification date (oldest first)
        let sortedURLs: [URL] = urls.sorted { a, b in
            let aDate =
                (try? fm.attributesOfItem(atPath: a.path)[.modificationDate] as? Date)
                ?? .distantPast
            let bDate =
                (try? fm.attributesOfItem(atPath: b.path)[.modificationDate] as? Date)
                ?? .distantPast
            return aDate < bDate
        }

        // Concatenate as text with separators to preserve readability/order
        var combinedText = ""
        for (idx, url) in sortedURLs.enumerated() {
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                let header =
                    "\n\n===== BEGIN LOG (\(idx + 1))/\(sortedURLs.count): \(url.lastPathComponent) =====\n"
                let footer = "\n===== END LOG: \(url.lastPathComponent) =====\n"
                combinedText.append(header)
                combinedText.append(text)
                combinedText.append(footer)
            } catch {
                throw error
            }
        }

        // Compress the concatenated text
        let payload = Data(combinedText.utf8)
        do {
            return try zipData(with: [payload])
        } catch {
            LogManager.shared.log.error("Compression failed: \(error.localizedDescription)")
            throw error
        }
    }

    private nonisolated func zipData(with data: [Data]) throws -> Data {
        var compressed = Data()
        let filter = try OutputFilter(.compress, using: .zlib) { chunk in
            if let chunk {
                compressed.append(chunk)
            }
        }
        // Concatenate all data parts into a single buffer. Alternatively, we could stream them one by one.
        let combined = data.reduce(into: Data()) { $0.append($1) }
        try filter.write(combined)
        try filter.finalize()
        return compressed
    }

    /// Decompresses zlib-compressed data produced by `zipData(with:)`.
    private nonisolated func unzipData(_ compressed: Data) throws -> Data {
        var output = Data()
        let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
            if let chunk {
                output.append(chunk)
            }
        }
        try filter.write(compressed)
        try filter.finalize()
        // The compressed payload is a concatenation of logs without delimiters; return as a single part for now.
        return output
    }

    /// Decompresses and writes the provided compressed data to the shared file atomically.
    public nonisolated func applyCompressedData(_ data: Data) throws {
        let tasks = try decodeCompressedData(data)
        try writeTasks(tasks)
    }

    // MARK: Snapshot (tasks + progress bundled)

    /// Compresses a `WatchUserInfo` (tasks + weekly progress) into a single Data payload.
    public nonisolated func compressedSnapshot() throws -> Data {
        let tasks = try readTasks()
        let progress =
            readWeeklyProgress()
            ?? WeeklyProgress(completed: 0, target: 0, error: nil, categories: [])
        let snapshot = WatchUserInfo(tasks: tasks, progress: progress)
        let json = try encoder.encode(snapshot)
        var compressed = Data()
        let filter = try OutputFilter(.compress, using: .zlib) { chunk in
            if let chunk {
                compressed.append(chunk)
            }
        }
        try filter.write(json)
        try filter.finalize()
        return compressed
    }

    /// Decompresses and decodes a `WatchUserInfo` payload produced by `compressedSnapshot()`.
    public nonisolated func decodeCompressedSnapshot(_ data: Data) throws -> WatchUserInfo {
        var output = Data()
        var filter = try OutputFilter(.decompress, using: .zlib) { chunk in
            if let chunk {
                output.append(chunk)
            }
        }
        try filter.write(data)
        try filter.finalize()
        return try decoder.decode(WatchUserInfo.self, from: output)
    }

    // MARK: Weekly Progress

    private nonisolated func weeklyProgressURL() -> URL? {
        containerURL()?.appendingPathComponent(weeklyProgressFileName)
    }

    public nonisolated func writeWeeklyProgress(_ progress: WeeklyProgress) throws {
        guard let url = weeklyProgressURL() else { return }
        let data = try encoder.encode(progress)
        try data.write(to: url, options: .atomic)
        notifyWidgetReload()
    }

    public nonisolated func readWeeklyProgress() -> WeeklyProgress? {
        guard let url = weeklyProgressURL(),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return try? decoder.decode(WeeklyProgress.self, from: data)
    }

    // MARK: Categories

    private nonisolated func categoriesURL() -> URL? {
        containerURL()?.appendingPathComponent(categoriesFileName)
    }

    nonisolated func writeCategories(_ categories: [CategoryDTO]) throws {
        guard let url = categoriesURL() else { return }
        let data = try encoder.encode(categories)
        try data.write(to: url, options: .atomic)
    }

    nonisolated func readCategories() -> [CategoryDTO] {
        guard let url = categoriesURL(),
            let data = try? Data(contentsOf: url)
        else { return [] }
        return (try? decoder.decode([CategoryDTO].self, from: data)) ?? []
    }

    // MARK: Habits

    private nonisolated func habitsURL() -> URL? {
        containerURL()?.appendingPathComponent(habitsFileName)
    }

    nonisolated func habitArtworkDirectoryURL() -> URL? {
        guard let container = containerURL() else { return nil }
        let dir = container.appendingPathComponent(habitArtworkDirectoryName)
        createDirectoryIfNeeded(dir)
        return dir
    }

    nonisolated func habitArtworkURL(filename: String) -> URL? {
        habitArtworkDirectoryURL()?.appendingPathComponent(filename)
    }

    nonisolated func copyArtwork(from sourceURL: URL, for habitUUID: UUID) throws -> String? {
        let filename = "\(habitUUID.uuidString).png"
        guard let destination = habitArtworkURL(filename: filename) else { return nil }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        coordinator.coordinate(
            readingItemAt: sourceURL, options: .withoutChanges, writingItemAt: destination,
            options: .forReplacing, error: &error
        ) { readURL, writeURL in
            if FileManager.default.fileExists(atPath: writeURL.path) {
                try? FileManager.default.removeItem(at: writeURL)
            }
            try? FileManager.default.copyItem(at: readURL, to: writeURL)
        }
        if let error = error {
            throw error
        }
        return FileManager.default.fileExists(atPath: destination.path) ? filename : nil
    }

    nonisolated func removeArtwork(filename: String) {
        guard let url = habitArtworkURL(filename: filename) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    nonisolated func writeHabits(_ habits: [HabitDTO]) throws {
        guard let url = habitsURL() else {
            throw NSError(
                domain: "WidgetFileCoordinator", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing App Group URL"]
            )
        }
        let data = try encoder.encode(habits)
        var writeError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var innerError: NSError?
        coordinator.coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { writeURL in
            do {
                let tmp = writeURL.deletingLastPathComponent().appendingPathComponent(
                    ".tmp_habits_\(UUID().uuidString)"
                )
                try data.write(to: tmp, options: .atomic)
                if FileManager.default.fileExists(atPath: writeURL.path) {
                    _ = try FileManager.default.replaceItemAt(writeURL, withItemAt: tmp)
                } else {
                    try FileManager.default.moveItem(at: tmp, to: writeURL)
                }
            } catch {
                innerError = error as NSError
            }
        }
        if let coordinationError {
            writeError = coordinationError
        }
        if let innerError {
            writeError = innerError
        }
        if let writeError {
            throw writeError
        }
        notifyWidgetReload()
    }

    nonisolated func readHabits() throws -> [HabitDTO] {
        guard let url = habitsURL() else {
            throw NSError(
                domain: "WidgetFileCoordinator", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing App Group URL"]
            )
        }
        var readError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var innerError: NSError?
        var innerResult: [HabitDTO] = []
        coordinator.coordinate(
            readingItemAt: url, options: .withoutChanges, error: &coordinationError
        ) { readURL in
            do {
                let data = try Data(contentsOf: readURL, options: [.mappedIfSafe])
                if data.isEmpty {
                    innerResult = []
                } else {
                    innerResult = try decoder.decode([HabitDTO].self, from: data)
                }
            } catch {
                innerError = error as NSError
            }
        }
        if let coordinationError {
            readError = coordinationError
        }
        if let innerError {
            readError = innerError
        }
        if let readError {
            throw readError
        }
        return innerResult
    }

    // MARK: Widget refresh hook

    private nonisolated func notifyWidgetReload() {
        #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
