// CompanionService.swift
// On-device AI companion using Foundation Models

import SwiftUI

#if canImport(FoundationModels)
    import FoundationModels
#endif

private nonisolated(unsafe) let log = LogManager.shared.log

// MARK: - Companion Personality Protocol

protocol CompanionPersonality: Sendable {
    var id: String { get }
    var displayName: String { get }
    var defaultCompanionName: String { get }
    var requiresPremium: Bool { get }
    var assetPrefix: String { get }
    var fallbackEmoji: String { get }
    var supportedEmotions: [CompanionEmotion] { get }

    func systemInstructions(name: String, contextBlock: String) -> String
    func prompt(for trigger: CompanionTrigger) -> String
    func fallbackMessage(for trigger: CompanionTrigger) -> CompanionMessage
    var chatFallback: CompanionMessage { get }
    func errorFallback(overdueTask: CompanionTaskContext.TaskSummary?) -> CompanionMessage
}

// MARK: - Model availability

enum CompanionModelAvailability: Sendable, Equatable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unsupported  // FoundationModels not importable (older OS)

    var isAvailable: Bool {
        self == .available
    }

    var userFacingReason: String {
        switch self {
        case .available:
            return ""
        case .deviceNotEligible:
            return
                "This device doesn't support Apple Intelligence. Your companion will use preset responses instead."
        case .appleIntelligenceNotEnabled:
            return
                "Apple Intelligence is turned off. Enable it in Settings → Apple Intelligence & Siri to unlock personalised responses."
        case .modelNotReady:
            return
                "The Apple Intelligence model is still downloading. Your companion will use preset responses until it's ready."
        case .unsupported:
            return
                "Apple Intelligence requires iOS 26 or later. Your companion will use preset responses instead."
        }
    }
}

// MARK: - Emotion State

enum CompanionEmotion: String, Sendable {
    case idle
    case thinking
    case happy
    case encouraging
    case loving
    case caring
    case determined
    case silly
}

// MARK: - Trigger

enum CompanionTrigger: Sendable {
    case appLaunch
    case taskCompleted(taskName: String)
    case taskUncompleted(taskName: String)
    case pomodoroCompleted(taskName: String)
    case streakMilestone(days: Int)
    case lowMoodDetected(averageValence: Double)
    case habitSuggestion(categories: [String], completedCount: Int)
    case habitCompleted(habitName: String, state: HabitStreakState)
}

enum HabitStreakState: Sendable, Equatable {
    case continued(streak: Int)
    case milestone(streak: Int)
    case saved(streak: Int)
    case restarted(streak: Int)

    static func resolve(
        habit: HabitDTO,
        completedOccurrences: [HabitOccurrenceDTO],
        completedAt: Date
    ) -> HabitStreakState {
        let result = HabitStreakCalculator.streak(
            occurrences: completedOccurrences,
            frequency: habit.weeklyFrequency,
            freezes: habit.streakFreezes,
            referenceDate: completedAt
        )
        let streak = result.current
        let milestoneStreaks: Set = [7, 30, 100, 365]

        if milestoneStreaks.contains(streak) {
            return .milestone(streak: streak)
        }
        if result.atRisk {
            return .saved(streak: streak)
        }
        if streak == 0
            && hasPriorActivity(occurrences: completedOccurrences, referenceDate: completedAt)
        {
            return .restarted(streak: streak)
        }
        return .continued(streak: streak)
    }

    private static func hasPriorActivity(occurrences: [HabitOccurrenceDTO], referenceDate: Date)
        -> Bool
    {
        let calendar = HabitStreakCalculator.streakCalendar()
        let currentWeekStart =
            calendar.dateInterval(of: .weekOfYear, for: referenceDate)?.start ?? referenceDate
        return occurrences.contains { occurrence in
            occurrence.completed && occurrence.periodStart < currentWeekStart
        }
    }
}

extension CompanionTrigger {
    var allowsTaskSuggestion: Bool {
        switch self {
        case .taskCompleted, .pomodoroCompleted:
            return true
        default:
            return false
        }
    }
}

// MARK: - Message

struct CompanionMessage: Sendable {
    let text: String
    let emotion: CompanionEmotion
    var suggestedTask: CompanionTaskContext.TaskSummary? = nil
}

// MARK: - Output mapping

protocol CompanionOutputValues: Sendable {
    var text: String { get }
    var emotion: String { get }
    var isSuggestingTask: Bool { get }
    var suggestedTaskName: String { get }
}

#if canImport(FoundationModels)
    @available(iOS 26.0, *)
    extension CompanionOutput: CompanionOutputValues {}
#endif

enum CompanionOutputMapper {
    static func map(
        _ output: some CompanionOutputValues,
        trigger: CompanionTrigger?,
        supportedEmotions: [CompanionEmotion],
        dueTasks: [CompanionTaskContext.TaskSummary]
    ) -> CompanionMessage {
        let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return CompanionMessage(
                text: output.text, emotion: supportedEmotions.first ?? .happy, suggestedTask: nil
            )
        }
        let emotion =
            CompanionEmotion(rawValue: output.emotion)
            ?? supportedEmotions.first
            ?? .happy
        let suggested =
            output.isSuggestingTask && trigger?.allowsTaskSuggestion == true
            ? dueTasks.first {
                $0.name.localizedCaseInsensitiveCompare(output.suggestedTaskName) == .orderedSame
            }
            : nil
        return CompanionMessage(text: text, emotion: emotion, suggestedTask: suggested)
    }

    static func isDuplicate(
        _ message: CompanionMessage,
        lastChatHistoryMessage: ChatMessage?,
        trigger: CompanionTrigger?
    ) -> Bool {
        guard let last = lastChatHistoryMessage, last.sender == .companion else { return false }
        if trigger?.allowsTaskSuggestion == true {
            return false
        }
        return last.text == message.text
    }

    static func isModelCatalogError(_ error: Error) -> Bool {
        #if canImport(FoundationModels)
            if #available(iOS 26.0, *) {
                if let genError = error as? LanguageModelSession.GenerationError,
                    case .assetsUnavailable = genError
                {
                    return true
                }
            }
        #endif
        let ns = error as NSError
        if ns.domain == "FoundationModels.LanguageModelSession.GenerationError", ns.code == -1 {
            return true
        }
        return false
    }
}

// MARK: - Guided generation output

#if canImport(FoundationModels)
    @available(iOS 26.0, *)
    @Generable(description: "A companion message")
    struct CompanionOutput {
        @Guide(
            description:
                "One or two warm, conversational sentences. No markdown or special formatting."
        )
        var text: String

        @Guide(
            description:
                "The emotional tone as a single word. Use one of the valid emotion values listed in the system instructions."
        )
        var emotion: String

        @Guide(
            description:
                "True only if your message suggests the user work on a specific task from UPCOMING TASKS."
        )
        var isSuggestingTask: Bool

        @Guide(description: "The exact task name when isSuggestingTask is true; ignored otherwise.")
        var suggestedTaskName: String
    }
#endif

// MARK: - Task context snapshot

/// A compact, Sendable snapshot of the user's task data passed to the LLM as context.
struct CompanionTaskContext: Sendable {
    struct TaskSummary: Sendable {
        let uuid: UUID
        let name: String
        let dueDate: Date
        let pomodoroMinutes: Int
        let lastCompletedAt: Date?
        let lastMoodValence: Double?  // -1.0 to +1.0, nil if never logged
        let categories: [String]
        var consistency: ConsistencyBand = .notEnoughHistory
        var pace: PaceSummary? = nil
    }

    struct HabitSummary: Sendable {
        let uuid: UUID
        let name: String
        let weeklyFrequency: Int
        let currentStreak: Int
        let doneToday: Bool
        var consistency: ConsistencyBand = .notEnoughHistory
        /// Rolling-window habit progress derived from `HabitProgressEngine`.
        var windowCredit: Int = 0
        var windowTarget: Int = 7
        var windowDays: Int = 7
        var strength: Double = 0
    }

    let dueTasks: [TaskSummary]  // incomplete tasks, capped at 10
    let recentlyCompleted: [TaskSummary]  // last 5 completed tasks
    let habits: [HabitSummary]  // active habits with streak/today status
    let loadedAt: Date

    static let empty = CompanionTaskContext(
        dueTasks: [], recentlyCompleted: [], habits: [], loadedAt: .distantPast
    )

    /// Human-readable summary injected into the system instructions.
    var instructionsBlock: String {
        guard !dueTasks.isEmpty || !recentlyCompleted.isEmpty || !habits.isEmpty else {
            return "The user has no tasks or habits recorded yet."
        }

        var lines: [String] = []

        if !dueTasks.isEmpty {
            lines.append("UPCOMING TASKS (up to 10):")
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            for t in dueTasks {
                let due = formatter.localizedString(for: t.dueDate, relativeTo: loadedAt)
                let mins = t.pomodoroMinutes
                var line = "- \"\(t.name)\" due \(due), focus time \(mins) min"
                if !t.categories.isEmpty {
                    line += " [\(t.categories.joined(separator: ", "))]"
                }
                if let pace = t.pace {
                    line += " — \(pace.intervalPhrase), \(pace.overduePhrase)"
                }
                line += " — \(t.consistency.descriptor)"
                if let mood = t.lastMoodValence {
                    let feel = mood >= 0.5 ? "great" : mood >= 0 ? "okay" : "drained"
                    if let last = t.lastCompletedAt {
                        let when = formatter.localizedString(for: last, relativeTo: loadedAt)
                        line += " — last done \(when), user felt \(feel)"
                    }
                }
                lines.append(line)
            }
        }

        if !recentlyCompleted.isEmpty {
            lines.append("RECENTLY COMPLETED:")
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            for t in recentlyCompleted {
                var line = "- \"\(t.name)\""
                if let at = t.lastCompletedAt {
                    line += " completed \(formatter.localizedString(for: at, relativeTo: loadedAt))"
                }
                line += " — \(t.consistency.descriptor)"
                if let mood = t.lastMoodValence {
                    let feel = mood >= 0.5 ? "great" : mood >= 0 ? "okay" : "drained"
                    line += ", felt \(feel)"
                }
                lines.append(line)
            }
        }

        if !habits.isEmpty {
            lines.append("HABITS:")
            for h in habits {
                let done = h.doneToday ? "done today" : "pending today"
                let rolling = "\(h.windowCredit)/\(h.windowTarget) in last \(h.windowDays)d"
                let strength =
                    h.strength > 0
                    ? ", strength \(Int((h.strength * 100).rounded()))%"
                    : ""
                lines.append(
                    "- \"\(h.name)\" — \(h.consistency.descriptor), \(rolling)\(strength), streak \(h.currentStreak) days, \(done)"
                )
            }
        }

        return lines.joined(separator: "\n")
    }
}

// MARK: - Service

@MainActor
@Observable
final class CompanionService {
    static let shared = CompanionService()

    /// All available companion personalities. Add new ones here.
    static let allPersonalities: [any CompanionPersonality] = [
        OttoPersonality(),
        GoosePersonality(),
    ]

    var currentMessage: CompanionMessage?
    var isVisible: Bool = false
    var isGenerating: Bool = false
    var modelAvailability: CompanionModelAvailability = .unsupported
    var startTaskRequest: UUID?
    var chatHistory: [ChatMessage] = []
    var chatDraft: String = ""
    var mostRecentSuggestedTask: ChatMessage? { chatStore.fetchMostRecentTaskMessage() }
    private(set) var personality: any CompanionPersonality

    /// Opaque storage for LanguageModelSession (iOS 26+ only)
    private var _session: Any?

    /// Live task context — updated by call sites before triggering
    private var taskContext: CompanionTaskContext = .empty

    /// Retained store reference so chat sheet can refresh context without prop-drilling
    private var modelStore: ClarityModelActor?

    // App-target-only chat history store. Lazily created so the SwiftData
    // container isn't spun up during app launch.
    private var _chatStore: CompanionChatStore?
    private var chatStore: CompanionChatStore {
        if let existing = _chatStore {
            return existing
        }
        let store = CompanionChatStore()
        _chatStore = store
        return store
    }

    /// The resolved display name — UserDefaults value, or the personality's default if unset.
    var displayName: String {
        let stored = UserDefaults.companionName
        return stored.isEmpty ? personality.defaultCompanionName : stored
    }

    private init() {
        let savedID = UserDefaults.companionPersonalityID
        personality =
            CompanionService.allPersonalities.first { $0.id == savedID } ?? OttoPersonality()
        restoreDigest()
        // NOTE: checkModelAvailability() is intentionally NOT called here.
        // It touches SystemLanguageModel.default which triggers FoundationModels
        // metadata instantiation and can stall app launch while CoreData migrates.
        // It is called lazily from trigger() and chat() on first actual use.
    }

    private func checkModelAvailability() {
        #if canImport(FoundationModels)
            if #available(iOS 26.0, *) {
                switch SystemLanguageModel.default.availability {
                case .available:
                    modelAvailability = .available
                    log.info("checkModelAvailability: Apple Intelligence available")
                case .unavailable(.deviceNotEligible):
                    modelAvailability = .deviceNotEligible
                    log.warning(
                        "checkModelAvailability: device not eligible for Apple Intelligence"
                    )
                case .unavailable(.appleIntelligenceNotEnabled):
                    modelAvailability = .appleIntelligenceNotEnabled
                    log.warning("checkModelAvailability: Apple Intelligence not enabled")
                case .unavailable(.modelNotReady):
                    modelAvailability = .modelNotReady
                    log.warning("checkModelAvailability: model not ready (still downloading)")
                case .unavailable(let other):
                    modelAvailability = .modelNotReady
                    log.warning(
                        "checkModelAvailability: unavailable for unknown reason — \(String(describing: other))"
                    )
                }
            } else {
                modelAvailability = .unsupported
                log.warning("checkModelAvailability: iOS 26 not available")
            }
        #else
            modelAvailability = .unsupported
            log.warning("checkModelAvailability: FoundationModels not importable")
        #endif
    }

    // MARK: - Personality selection

    func selectPersonality(_ new: any CompanionPersonality) {
        personality = new
        UserDefaults.companionPersonalityID = new.id
        UserDefaults.companionName = new.defaultCompanionName
        _session = nil
        log.info("selectPersonality: switched to \(new.id)")
    }

    // MARK: - Store registration

    /// Register the SwiftData actor once (called from ContentView after creation).
    func setStore(_ store: ClarityModelActor) {
        modelStore = store
    }

    /// Refresh context using the previously registered store.
    func refreshContext() async {
        guard let store = modelStore else {
            log.warning("refreshContext: no store registered yet, skipping")
            return
        }
        await loadContext(from: store)
    }

    /// Load persisted chat history and prune stale messages.
    func loadChatHistory() {
        let history = chatStore.fetchRecent()
        chatHistory = history
        log.info("loadChatHistory: loaded \(history.count) messages")
    }

    // MARK: - Conversation naturalness

    /// Number of recent messages to include verbatim in the session instructions.
    /// The remainder of the 48-hour history is summarized as a rolling digest.
    /// This can become a user setting later, but is currently fixed at 2.
    static let recentVerbatimCount: Int = 2

    /// Hard cap on the rolling digest's size in characters. A very long digest
    /// inflates every prompt's instructions and enlarges the FoundationModels
    /// transcript, which we want to keep small until the rollback crash is
    /// fixed upstream.
    static let digestCharacterCap: Int = 800

    /// Hard cap on a single message's contribution to the verbatim recent block.
    /// Chat messages can be long; we truncate so a small number of long messages
    /// can't dominate the transcript.
    static let recentMessageCharacterCap: Int = 400

    private var cachedDigest: String? {
        didSet { persistDigest() }
    }

    private func persistDigest() {
        UserDefaults.standard.set(cachedDigest, forKey: "me.craigpeters.clarity.companionDigest")
    }

    private func restoreDigest() {
        cachedDigest = UserDefaults.standard.string(
            forKey: "me.craigpeters.clarity.companionDigest"
        )
    }

    private var styleGuidance: String {
        """
        STYLE:
        - Vary your sentence openers; never start two consecutive messages the same way.
        - Do not reuse phrasing from the recent conversation above.
        - Reference progress the way a supportive friend would ("you've been so consistent with Walk") — never restate raw stats or numbers.
        - Choose ONE conversational move per reply: light humor, a check-in question, a brief acknowledgment, or encouragement. Do not default to encouragement every time.
        """
    }

    #if canImport(FoundationModels)
        @available(iOS 26.0, *)
        @Generable(description: "A concise summary of a conversation")
        fileprivate struct ConversationDigestOutput {
            @Guide(
                description:
                    "1–3 sentences summarizing what the user has been talking about, third person, no advice."
            )
            var text: String
        }
    #endif

    #if canImport(FoundationModels)
        @available(iOS 26.0, *)
        private func updateConversationDigest() async {
            guard modelAvailability.isAvailable else { return }
            let conversational = chatHistory.filter { $0.sender != .event }
            let tail = CompanionService.recentVerbatimCount
            guard conversational.count > tail else {
                cachedDigest = nil
                return
            }

            let older = Array(conversational.prefix(conversational.count - tail))
            guard !older.isEmpty else {
                cachedDigest = nil
                return
            }

            let transcript = older.map { message in
                let sender = message.sender == .user ? "User" : displayName
                return "\(sender): \(message.text)"
            }.joined(separator: "\n")

            let instructions = """
                Summarize the following conversation in 1–3 sentences, third person, no advice. \
                Focus on what the user has been talking about.

                \(transcript)
                """
            do {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(
                    to: "Summarize the conversation above.",
                    generating: ConversationDigestOutput.self
                )
                let summary = response.content.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let bounded = String(summary.prefix(Self.digestCharacterCap))
                cachedDigest = bounded.isEmpty ? nil : bounded
            } catch {
                log.warning("updateConversationDigest: failed to generate digest — \(error)")
                // Keep the existing cachedDigest on failure.
            }
        }
    #endif

    // MARK: - Context loading

    /// Call this from any actor that has a ClarityModelActor before triggering or chatting.
    func loadContext(from store: ClarityModelActor) async {
        log.verbose("loadContext: fetching tasks and habits")
        do {
            let now = Date()
            let ninetyDaysAgo = now.addingTimeInterval(-90 * 86400)
            let thirteenWeeksAgo = now.addingTimeInterval(-13 * 7 * 86400)

            let incomplete = try await store.fetchTasks(filter: .all)
            let completed = try await store.fetchCompletedTasks(since: ninetyDaysAgo)
            let habits = try await store.fetchHabits()
            log.verbose(
                "loadContext: \(incomplete.count) incomplete, \(completed.count) completed tasks, \(habits.count) habits"
            )

            let scorer = ConsistencyScorer()
            let paceDetector = PaceDetector()
            let calendar = Calendar.current

            // Group completed tasks by UUID for pace & consistency computation.
            var completionsByUUID: [UUID: [Date]] = [:]
            var completionsByCategory: [String: [Date]] = [:]
            for task in completed {
                completionsByUUID[task.uuid, default: []].append(task.completedAt ?? task.due)
                for category in task.categories.map(\.name) {
                    completionsByCategory[category, default: []].append(
                        task.completedAt ?? task.due
                    )
                }
            }
            for uuid in completionsByUUID.keys {
                completionsByUUID[uuid]?.sort()
            }
            for category in completionsByCategory.keys {
                completionsByCategory[category]?.sort()
            }

            // Build a name → last completed/mood lookup from completed tasks.
            // `fetchCompletedTasks(since:)` returns tasks sorted ascending by completedAt,
            // so simply assigning over the dictionary keeps the most recent completion for each name.
            var completionByName: [String: ToDoTaskDTO] = [:]
            for task in completed {
                completionByName[task.name] = task
            }

            func taskPace(uuid: UUID, categories: [String]) -> PaceSummary? {
                if let completions = completionsByUUID[uuid], completions.count >= 4 {
                    return paceDetector.pace(completions: completions, now: now)
                }
                // Fallback: category cluster for sparse one-off tasks.
                for category in categories {
                    if let cluster = completionsByCategory[category], cluster.count >= 4 {
                        return paceDetector.pace(completions: cluster, now: now)
                    }
                }
                return nil
            }

            let dueSummaries =
                incomplete
                .filter { !$0.completed }
                .sorted { $0.due < $1.due }
                .prefix(10)
                .map { task -> CompanionTaskContext.TaskSummary in
                    let prev = completionByName[task.name]
                    let completions = completionsByUUID[task.uuid] ?? []
                    let periods = ConsistencyScorer.taskPeriods(
                        completions: completions,
                        now: now,
                        firstDueDate: task.due
                    )
                    let pace = taskPace(uuid: task.uuid, categories: task.categories.map(\.name))
                    return CompanionTaskContext.TaskSummary(
                        uuid: task.uuid,
                        name: task.name,
                        dueDate: task.due,
                        pomodoroMinutes: Int(task.pomodoroTime / 60),
                        lastCompletedAt: prev?.completedAt,
                        lastMoodValence: prev?.completionMoodValence,
                        categories: task.categories.map(\.name),
                        consistency: scorer.band(for: scorer.score(periods: periods)),
                        pace: pace
                    )
                }

            let recentSummaries =
                completed
                .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
                .prefix(5)
                .map { task -> CompanionTaskContext.TaskSummary in
                    let periods = ConsistencyScorer.taskPeriods(
                        completions: completionsByUUID[task.uuid] ?? [],
                        now: now,
                        firstDueDate: task.due
                    )
                    return CompanionTaskContext.TaskSummary(
                        uuid: task.uuid,
                        name: task.name,
                        dueDate: task.due,
                        pomodoroMinutes: Int(task.pomodoroTime / 60),
                        lastCompletedAt: task.completedAt,
                        lastMoodValence: task.completionMoodValence,
                        categories: task.categories.map(\.name),
                        consistency: scorer.band(for: scorer.score(periods: periods)),
                        pace: nil
                    )
                }

            var habitSummaries: [CompanionTaskContext.HabitSummary] = []
            for habit in habits {
                let history = try await store.fetchHabitHistory(
                    habit.uuid, from: thirteenWeeksAgo, to: now
                )
                let windowDays = habit.windowDays ?? HabitConfig.defaultWindowDays
                var pauseRanges: [ClosedRange<Date>] = []
                if let from = habit.pausedFrom, let until = habit.pausedUntil {
                    pauseRanges = [from...until]
                }
                let progress = HabitProgressEngine.evaluate(
                    occurrences: history,
                    dailyTarget: habit.dailyTarget,
                    targetDaysPerWindow: habit.weeklyFrequency,
                    windowDays: windowDays,
                    freezesSpent: habit.freezesSpent,
                    pauseRanges: pauseRanges,
                    now: now,
                    calendar: calendar
                )
                let today = calendar.startOfDay(for: now)
                let doneToday = history.contains { occurrence in
                    occurrence.completed
                        && calendar.isDate(occurrence.periodStart, inSameDayAs: today)
                }
                let completedDates = history.filter(\.completed).map(\.periodStart)
                let periods = ConsistencyScorer.habitPeriods(
                    occurrences: completedDates,
                    weeklyFrequency: habit.weeklyFrequency,
                    now: now
                )
                habitSummaries.append(
                    CompanionTaskContext.HabitSummary(
                        uuid: habit.uuid,
                        name: habit.name,
                        weeklyFrequency: habit.weeklyFrequency,
                        currentStreak: progress.currentStreak,
                        doneToday: doneToday,
                        consistency: scorer.band(for: scorer.score(periods: periods)),
                        windowCredit: Int(progress.windowCredit.rounded()),
                        windowTarget: progress.windowTarget,
                        windowDays: windowDays,
                        strength: progress.strength
                    )
                )
            }

            taskContext = CompanionTaskContext(
                dueTasks: Array(dueSummaries),
                recentlyCompleted: Array(recentSummaries),
                habits: habitSummaries,
                loadedAt: now
            )
            log.verbose(
                "loadContext: context built — \(taskContext.dueTasks.count) due, \(taskContext.recentlyCompleted.count) recent, \(taskContext.habits.count) habits"
            )

            // Invalidate the session so the next request picks up fresh instructions
            #if canImport(FoundationModels)
                if #available(iOS 26.0, *) {
                    _session = nil
                    log.verbose("loadContext: session invalidated for fresh instructions")
                }
            #endif
        } catch {
            log.error("loadContext: failed to fetch tasks — \(error)")
        }
    }

    // MARK: - Session management

    #if canImport(FoundationModels)
        @available(iOS 26.0, *)
        private var session: LanguageModelSession? {
            get { _session as? LanguageModelSession }
            set { _session = newValue }
        }

        /// Returns the current session, creating one lazily with up-to-date instructions.
        @available(iOS 26.0, *)
        private func currentSession() -> LanguageModelSession {
            if let existing = session {
                return existing
            }
            let base = personality.systemInstructions(
                name: displayName, contextBlock: taskContext.instructionsBlock
            )
            let emotionList = personality.supportedEmotions.map(\.rawValue).joined(separator: ", ")
            let historyBlock = recentConversationBlock(limit: Self.recentVerbatimCount)
            var instructions = base + "\n\nValid emotion values: \(emotionList)"
            if let cachedDigest, !cachedDigest.isEmpty {
                let boundedDigest = String(cachedDigest.prefix(Self.digestCharacterCap))
                instructions += "\n\nCONVERSATION SO FAR: \(boundedDigest)"
            }
            if !historyBlock.isEmpty {
                instructions += "\n\nRECENT MESSAGES:\n\(historyBlock)"
            }
            instructions += "\n\n" + styleGuidance
            log.verbose("currentSession: creating new session")
            log.verbose("currentSession: instructions —\n\(instructions)")
            let newSession = LanguageModelSession(instructions: instructions)
            session = newSession
            return newSession
        }

        private func recentConversationBlock(limit: Int) -> String {
            let conversational = chatHistory.filter { $0.sender != .event }
            let recent = Array(conversational.suffix(limit))
            guard !recent.isEmpty else { return "" }
            return recent.map { message in
                let sender = message.sender == .user ? "User" : displayName
                let text = String(message.text.prefix(Self.recentMessageCharacterCap))
                return "\(sender): \(text)"
            }.joined(separator: "\n")
        }
    #endif

    // MARK: - Public trigger entry point

    private var companionEnabled: Bool {
        if UserDefaults.standard.object(forKey: "me.craigpeters.clarity.companionEnabled") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "me.craigpeters.clarity.companionEnabled")
    }

    func trigger(_ event: CompanionTrigger) {
        guard companionEnabled else {
            log.verbose("trigger: companion disabled, skipping \(String(describing: event))")
            return
        }
        checkModelAvailability()
        log.info(
            "trigger: \(String(describing: event)) — model availability: \(String(describing: modelAvailability))"
        )

        #if canImport(FoundationModels)
            if #available(iOS 26.0, *), modelAvailability.isAvailable {
                Task {
                    await generate(prompt: personality.prompt(for: event), fallbackEvent: event)
                }
            } else {
                log.debug("trigger: model unavailable, using fallback")
                showFallback(for: event)
            }
        #else
            log.verbose("trigger: FoundationModels not importable, using fallback")
            showFallback(for: event)
        #endif
    }

    /// Send a free-form message directly from the user to the companion.
    func chat(_ userMessage: String) {
        guard companionEnabled,
            !isGenerating,
            !userMessage.trimmingCharacters(in: .whitespaces).isEmpty
        else { return }
        checkModelAvailability()
        log.info(
            "chat: user message — \"\(userMessage)\" — model availability: \(String(describing: modelAvailability))"
        )

        appendUserMessage(userMessage)

        #if canImport(FoundationModels)
            if #available(iOS 26.0, *), modelAvailability.isAvailable {
                let sanitized =
                    userMessage
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: "")
                let prompt = """
                    The user said: "\(sanitized)"
                    Respond to what they said first and foremost. Only bring in task or habit context if it naturally follows from their message. \n\(styleGuidance)
                    """
                Task { await generate(prompt: prompt, fallbackEvent: nil) }
            } else {
                log.debug("chat: model unavailable, using fallback")
                showChatFallback()
            }
        #else
            log.verbose("chat: FoundationModels not importable, using fallback")
            showChatFallback()
        #endif
    }

    private func appendUserMessage(_ text: String) {
        let message = ChatMessage(sender: .user, text: text)
        chatStore.append(message)
        chatHistory.append(message)
    }

    // MARK: - Event recording

    /// Append a system-generated event row to the chat history (e.g. "Completed 'Write report'").
    /// Events do **not** trigger a companion generation, do not change the visible message,
    /// and are excluded from the LLM conversation context (recent block + digest + duplicate check).
    func recordEvent(_ text: String) {
        let message = ChatMessage.event(text)
        chatStore.append(message)
        chatHistory.append(message)
        log.info("recordEvent: appended event message — \"\(text)\"")
    }

    // MARK: - Generation

    // TODO: Mitigate FoundationModels crash "Clarity: NO_CRASH_STACK".
    //   - Exception: EXC_BREAKPOINT (SIGTRAP) — Range requires lowerBound <= upperBound
    //   - Crashes inside LanguageModelSession.produceNextEntry, and also inside
    //     LanguageModelSession.rollbackTranscript(to:entryIDCausingRollback:)
    //     (docs/crashlog.crash, 2026-09-23, iOS 27.0 TestFlight 2.0.0/260).
    //   - No Clarity code in the crashing stack; this is a framework bug. Feedback
    //     Assistant report drafted in docs/feedback-report.md.
    //   - Mitigations applied here: prompt is validated non-empty, the model call is
    //     raced against a hard timeout, the session is dropped after EVERY error path,
    //     and transcript-feeding state (digest + verbatim history) is bounded.

    /// Hard ceiling on how long a single FoundationModels request may run. If the
    /// model hangs (which has been observed alongside the rollback crash), we cancel
    /// and fall back instead of letting the task outlive the actor.
    private static let generationTimeout: Duration = .seconds(30)

    #if canImport(FoundationModels)
        /// Single generation path for both trigger events and free-form chat.
        @available(iOS 26.0, *)
        private func generate(prompt: String, fallbackEvent: CompanionTrigger?) async {
            isGenerating = true
            defer { isGenerating = false }

            // Guard against empty/malformed prompts reaching the model. The
            // rollbackTranscript crash has not been reproduced with a known-bad
            // input, but there's no reason to ever send an empty prompt.
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPrompt.isEmpty else {
                log.warning("generate: empty prompt after trimming, using fallback")
                showErrorFallback()
                return
            }

            log.info("generate: prompt — \"\(trimmedPrompt)\"")

            do {
                let response = try await withGenerationTimeout {
                    try await self.currentSession().respond(
                        to: trimmedPrompt, generating: CompanionOutput.self
                    )
                }
                show(response.content, trigger: fallbackEvent)
                // Update the rolling digest off the critical path after a successful reply.
                Task { await updateConversationDigest() }
            } catch is GenerationTimeoutError {
                // A hung session is presumed corrupt — drop it so the next request starts fresh.
                log.error("generate: timed out after \(Self.generationTimeout) — dropping session")
                session = nil
                showErrorFallback()
            } catch let genError as LanguageModelSession.GenerationError {
                // Regardless of which specific case this is, never reuse the session
                // after a GenerationError — the crash signature shows FoundationModels
                // can leave its transcript in a corrupt state mid-failure.
                switch genError {
                case .assetsUnavailable:
                    log.warning("generate: assets unavailable — marking modelNotReady")
                    modelAvailability = .modelNotReady
                    session = nil
                    showErrorFallback()

                case .exceededContextWindowSize:
                    // Reset to a fresh session and retry once
                    log.warning(
                        "generate: context window exceeded — resetting session and retrying"
                    )
                    session = nil
                    do {
                        let response = try await withGenerationTimeout {
                            try await self.currentSession().respond(
                                to: trimmedPrompt, generating: CompanionOutput.self
                            )
                        }
                        show(response.content, trigger: fallbackEvent)
                    } catch {
                        log.error("generate: retry after context reset failed — \(error)")
                        session = nil
                        showErrorFallback()
                    }

                case .guardrailViolation:
                    log.warning("generate: guardrail triggered unexpectedly — saving feedback")
                    let feedbackData = session?.logFeedbackAttachment(
                        sentiment: .negative,
                        issues: [
                            LanguageModelFeedback.Issue(
                                category: .triggeredGuardrailUnexpectedly,
                                explanation:
                                    "Guardrail triggered on a benign productivity companion prompt"
                            )
                        ]
                    )
                    saveFeedback(feedbackData)
                    session = nil
                    showErrorFallback()

                case .refusal(let refusal, _):
                    let explanation = (try? await refusal.explanation)?.content
                    log.warning(
                        "generate: model refused — \(explanation ?? "no explanation provided")"
                    )
                    session = nil
                    showErrorFallback()

                default:
                    log.error("generate: generation error — \(genError)")
                    session = nil
                    showErrorFallback()
                }
            } catch {
                // Drop the session on every error, not just the model-catalog case, so
                // that any internal FM state corruption cannot leak into the next call.
                session = nil
                if isModelCatalogError(error) {
                    log.warning("generate: model catalog unavailable — marking modelNotReady")
                    modelAvailability = .modelNotReady
                } else {
                    log.error("generate: failed — \(error)")
                }
                showErrorFallback()
            }
        }

        /// Marker error thrown when a generation call exceeds `generationTimeout`.
        private struct GenerationTimeoutError: Error {}

        /// Race a single FoundationModels call against `Self.generationTimeout`.
        /// Uses `withThrowingTaskGroup` so that whichever child loses the race is
        /// cancelled automatically when the group returns.
        @available(iOS 26.0, *)
        private func withGenerationTimeout<T: Sendable>(
            _ operation: @escaping @Sendable () async throws -> T
        ) async throws -> T {
            try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask { try await operation() }
                group.addTask {
                    try await Task.sleep(for: Self.generationTimeout)
                    throw GenerationTimeoutError()
                }
                guard let result = try await group.next() else {
                    throw GenerationTimeoutError()
                }
                group.cancelAll()
                return result
            }
        }

        @available(iOS 26.0, *)
        private func saveFeedback(_ data: Data?) {
            guard let data else { return }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let file = dir.appendingPathComponent(
                "companion-feedback-\(Date().timeIntervalSince1970).jsonl"
            )
            try? data.write(to: file)
            log.info("saveFeedback: written to \(file.path)")
        }

        @available(iOS 26.0, *)
        private func show(_ output: CompanionOutput, trigger: CompanionTrigger?) {
            let message = CompanionOutputMapper.map(
                output,
                trigger: trigger,
                supportedEmotions: personality.supportedEmotions,
                dueTasks: taskContext.dueTasks
            )
            log.verbose(
                "generate: text='\(message.text)' emotion=\(message.emotion.rawValue) suggestedTask=\(String(describing: message.suggestedTask?.name))"
            )
            guard appendCompanionMessage(message, trigger: trigger) else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) {
                currentMessage = message
                isVisible = true
            }
        }

        @discardableResult
        private func appendCompanionMessage(_ message: CompanionMessage, trigger: CompanionTrigger?)
            -> Bool
        {
            // Compare against the last *conversational* message so that an interleaved
            // event row does not mask a true duplicate companion reply.
            let lastConversational = chatHistory.last { $0.sender != .event }
            if CompanionOutputMapper.isDuplicate(
                message, lastChatHistoryMessage: lastConversational, trigger: trigger
            ) {
                log.verbose("appendCompanionMessage: skipping duplicate companion message")
                return false
            }
            let historyMessage = ChatMessage(
                sender: .companion,
                text: message.text,
                emotion: message.emotion.rawValue,
                suggestedTaskUUID: message.suggestedTask?.uuid,
                suggestedTaskName: message.suggestedTask?.name
            )
            chatStore.append(historyMessage)
            chatHistory.append(historyMessage)
            return true
        }
    #endif

    // MARK: - Error classification

    /// Returns true for the "model catalog not downloaded" error Apple surfaces as a
    /// generic GenerationError Code=-1 wrapping ModelManagerError Code=1026, as well
    /// as the typed .assetsUnavailable case.
    private func isModelCatalogError(_ error: Error) -> Bool {
        CompanionOutputMapper.isModelCatalogError(error)
    }

    // MARK: - Fallback (no LLM)

    private func showErrorFallback() {
        let message = personality.errorFallback(overdueTask: taskContext.dueTasks.first)
        guard appendCompanionMessage(message, trigger: nil) else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) {
            currentMessage = message
            isVisible = true
        }
    }

    private func showChatFallback() {
        let message = personality.chatFallback
        guard appendCompanionMessage(message, trigger: nil) else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) {
            currentMessage = message
            isVisible = true
        }
    }

    private func showFallback(for event: CompanionTrigger) {
        let message = personality.fallbackMessage(for: event)
        guard appendCompanionMessage(message, trigger: event) else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) {
            currentMessage = message
            isVisible = true
        }
    }

    // MARK: - Reset

    func clearHistory() {
        _session = nil
        currentMessage = nil
        isVisible = false
        chatStore.deleteAll()
        chatHistory.removeAll()
        log.info("clearHistory: session, message, and persisted chat history cleared")
    }

    // MARK: - Habit completion trigger

    func triggerHabitCompleted(habit: HabitDTO, completedOccurrence: HabitOccurrenceDTO) {
        guard let store = modelStore else {
            log.warning("triggerHabitCompleted: no store registered")
            return
        }
        Task {
            do {
                let allHistory = try await store.fetchHabitHistory(
                    habit.uuid, from: Date.distantPast, to: Date.distantFuture
                )
                let state = HabitStreakState.resolve(
                    habit: habit,
                    completedOccurrences: allHistory,
                    completedAt: completedOccurrence.completedAt ?? Date()
                )
                trigger(.habitCompleted(habitName: habit.name, state: state))
            } catch {
                log.error("triggerHabitCompleted: failed to resolve streak — \(error)")
            }
        }
    }

    func dismiss() {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) {
            isVisible = false
        }
    }

    func requestStartTask(_ uuid: UUID) {
        startTaskRequest = uuid
    }
}

// MARK: - Test hooks

#if DEBUG
    extension CompanionService {
        /// Internal test accessor for the cached conversation digest.
        var testableDigest: String? {
            cachedDigest
        }

        /// Internal test helper to populate the digest cache directly.
        func setTestableDigest(_ digest: String?) {
            cachedDigest = digest
        }

        /// Internal test helper to restore the digest cache from UserDefaults.
        func restoreTestableDigest() {
            restoreDigest()
        }

        /// Internal test helper to clear the digest cache and persisted copy.
        func clearTestableDigest() {
            cachedDigest = nil
            UserDefaults.standard.removeObject(forKey: "me.craigpeters.clarity.companionDigest")
        }
    }
#endif
