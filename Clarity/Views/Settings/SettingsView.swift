import HealthKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import XCGLogger

struct SettingsView: View {
    @State private var showingCategoryManagement = false
    @State private var healthKitEnabled = UserDefaults.healthKitEnabled
    @State private var autoUseFreezes =
        UserDefaults.standard.object(forKey: "autoUseFreezes") as? Bool ?? true
    #if INTERNAL
        @State private var showingShareSheet = false
        @State private var shareItems: [URL] = []
    #endif

    var body: some View {
        Form {
            Section("Categories") {
                NavigationLink(destination: CategorySettingsView()) {
                    HStack {
                        Image(systemName: "tag")
                            .foregroundColor(.blue)
                        Text("Manage Categories & Targets")
                    }
                }
                .foregroundColor(.primary)
                .accessibilityIdentifier("settings-categories")
            }

            Section("Habits") {
                Toggle(isOn: $autoUseFreezes) {
                    HStack {
                        Image(systemName: "snowflake")
                            .foregroundColor(.cyan)
                        Text("Auto-use Streak Freezes")
                    }
                }
                .onChange(of: autoUseFreezes) { _, new in
                    UserDefaults.standard.set(new, forKey: "autoUseFreezes")
                }
                if autoUseFreezes {
                    Text(
                        "When a habit misses a day within the grace window, an available streak freeze is spent automatically to keep the run alive."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Health") {
                if HKHealthStore.isHealthDataAvailable() {
                    Toggle(isOn: $healthKitEnabled) {
                        HStack {
                            Image(systemName: "heart.fill")
                                .foregroundColor(.pink)
                            Text("Log Mood After Focus")
                        }
                    }
                    .onChange(of: healthKitEnabled) { _, enabled in
                        UserDefaults.healthKitEnabled = enabled
                        if enabled {
                            Task {
                                await HealthKitService.shared.requestAuthorization()
                            }
                        }
                    }
                    if healthKitEnabled {
                        Text(
                            "After each Pomodoro, you'll be asked how the session made you feel. Responses are saved to the Health app as State of Mind entries."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    HStack {
                        Image(systemName: "heart.slash")
                            .foregroundColor(.secondary)
                        Text("Health is not available on this device")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Companion") {
                NavigationLink(destination: CompanionSettingsView()) {
                    HStack {
                        Image(systemName: "otter")
                            .foregroundColor(.brown)
                        Text("Choose a Companion")
                    }
                }
                .foregroundColor(.primary)
                .accessibilityIdentifier("settings-companion")
            }

            // TODO: Version 1.1 Stuff
            Section("General") {
                HStack {
                    NavigationLink(destination: NotificationSettingsView()) {
                        Image(systemName: "bell")
                            .foregroundColor(.orange)
                        Text("Notifications")
                        Spacer()
                    }
                    .accessibilityIdentifier("settings-notifications")
                }
                HStack {
                    NavigationLink(destination: AppIconSettingsView()) {
                        Image(systemName: "paintbrush")
                            .foregroundColor(.green)
                        Text("Change App Icon")
                        Spacer()
                    }
                    .accessibilityIdentifier("settings-appicon")
                }
                HStack {
                    NavigationLink(destination: SwipeSettingsView()) {
                        Image(systemName: "appwindow.swipe.rectangle")
                            .foregroundColor(.purple)
                        Text("Change Swipe Options")
                        Spacer()
                    }
                    .accessibilityIdentifier("settings-swipe")
                }
            }

            #if INTERNAL
                Section("Logs") {
                    Button {
                        let items = logFileURLs()
                        if !items.isEmpty {
                            shareItems = items
                            showingShareSheet = true
                        }
                    } label: {
                        HStack {
                            Image(systemName: "square.and.arrow.up")
                                .foregroundColor(.blue)
                            Text("Share Logs (ZIP)")
                            Spacer()
                        }
                    }

                    Button(role: .destructive) {
                        clearLogs()
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                            Text("Clear Logs")
                            Spacer()
                        }
                    }
                }
                .sheet(isPresented: $showingShareSheet, onDismiss: { shareItems = [] }) {
                    if !shareItems.isEmpty {
                        ActivityView(activityItems: shareItems)
                    }
                }
            #endif

            Section("About") {
                HStack {
                    Image(systemName: "info.circle")
                        .foregroundColor(.blue)
                    Text("Version")
                    Spacer()
                    buildInformation()
                        .foregroundColor(.secondary)
                }
                HStack {
                    Image(systemName: "questionmark.circle")
                        .foregroundColor(.brown)
                    Link(
                        "Support and Licencing",
                        destination: URL(string: "https://www.craigpeters.me/clarity")!
                    )
                }
            }
            // Development tools section - only shows in DEBUG builds
            #if DEBUG
                DevelopmentSection()
            #endif

            #if DEBUG
                //            Section("Connectivity Debug") {
                //                Button("Request Tasks From Phone") {
                //                    #if os(iOS)
                //                    // No-op on iOS; tasks are stored locally
                //                    print("iOS: Tasks are local; nothing to request.")
                //                    #else
                //                    ClarityWatchConnectivity.shared.requestTasksFromPhone()
                //                    #endif
                //                }
                //                Button("Print Last Received Tasks") {
                //                    let tasks = ClarityWatchConnectivity.shared.lastReceivedTasks
                //                    print("Connectivity Debug: Received \(tasks.count) tasks")
                //                    for t in tasks { print("- id: \(t.id), name: \(t.name), due: \(t.due))") }
                //                }
                //            }
            #endif
        }
        .sheet(isPresented: $showingCategoryManagement) {
            CategoryManagementView()
        }
    }

    private func buildInformation() -> Text {
        let version =
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? "Unknown Version"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown Build"

        return Text("\(version) (\(build))")
    }
}

struct CategoryManagementView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query private var allCategories: [Category]
    @State private var showingAddCategory = false
    @State private var categoryToEdit: Category?
    @State private var categoryToDelete: Category?
    @State private var showingDeleteAlert = false

    var body: some View {
        NavigationView {
            List {
                ForEach(allCategories, id: \.id) { category in
                    CategorySettingsRow(
                        category: category,
                        onDelete: { deleteCategory(category) },
                        onEdit: { editCategory(category) }
                    )
                }
            }
            .navigationTitle("Categories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { showingAddCategory = true }) {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .sheet(isPresented: $showingAddCategory) {
            AddCategoryView()
        }
        .sheet(item: $categoryToEdit) { category in
            EditCategoryView(category: category)
        }
        .alert("Delete Category", isPresented: $showingDeleteAlert) {
            Button("Cancel", role: .cancel) {
                categoryToDelete = nil
            }
            Button("Delete", role: .destructive) {
                if let category = categoryToDelete {
                    deleteCategory(category)
                }
                categoryToDelete = nil
            }
        } message: {
            if let category = categoryToDelete {
                Text(
                    "Remove '\(category.name!)' from \(category.tasks!.count) tasks and delete the category?"
                )
            }
        }
    }

    private func editCategory(_ category: Category) {
        LogManager.shared.log.verbose("Editing \(category.name ?? "")")
        categoryToEdit = category
    }

    private func deleteCategory(_ category: Category) {
        // Remove this category from all tasks that use it
        guard let tasks = category.tasks else { return }
        for task in tasks {
            task.categories!.removeAll { $0.name == category.name }
        }

        // Delete the category
        modelContext.delete(category)

        do {
            try modelContext.save()
        } catch {
            LogManager.shared.log.error("Failed to delete category: \(error)")
        }
    }
}

// struct EditCategoryView: View {
//    @Environment(\.modelContext) private var modelContext
//    @Environment(\.dismiss) private var dismiss
//    @Query private var allCategories: [Category]
//
//    let category: Category
//    @State private var name: String
//    @State private var selectedColor: Category.CategoryColor
//
//    init(category: Category) {
//        self.category = category
//        self._name = State(initialValue: category.name)
//        self._selectedColor = State(initialValue: category.color)
//    }
//
//    private var isNameValid: Bool {
//        !name.isEmpty && (name == category.name || !allCategories.contains { $0.name.lowercased() == name.lowercased() })
//    }
//
//    var body: some View {
//        NavigationView {
//            Form {
//                Section("Category Details") {
//                    TextField("Category Name", text: $name)
//                }
//
//                Section("Color") {
//                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 16) {
//                        ForEach(Category.CategoryColor.allCases, id: \.self) { color in
//                            Button(action: {
//                                selectedColor = color
//                            }) {
//                                VStack(spacing: 4) {
//                                    Circle()
//                                        .fill(color.SwiftUIColor)
//                                        .frame(width: 32, height: 32)
//                                        .overlay(
//                                            Circle()
//                                                .stroke(Color.white, lineWidth: 2)
//                                                .opacity(selectedColor == color ? 1 : 0)
//                                        )
//                                        .overlay(
//                                            Circle()
//                                                .stroke(Color.primary, lineWidth: 1)
//                                                .opacity(selectedColor == color ? 1 : 0)
//                                        )
//
//                                    Text(color.rawValue)
//                                        .font(.caption2)
//                                        .foregroundColor(selectedColor == color ? color.SwiftUIColor : .secondary)
//                                }
//                            }
//                            .buttonStyle(PlainButtonStyle())
//                        }
//                    }
//                    .padding(.vertical, 8)
//                }
//
//                if category.tasks.count > 0 {
//                    Section {
//                        Text("This category is used by \(category.tasks.count) task\(category.tasks.count == 1 ? "" : "s")")
//                            .font(.caption)
//                            .foregroundColor(.secondary)
//                    }
//                }
//            }
//            .navigationTitle("Edit Category")
//            .navigationBarTitleDisplayMode(.inline)
//            .toolbar {
//                ToolbarItem(placement: .navigationBarLeading) {
//                    Button("Cancel") {
//                        dismiss()
//                    }
//                }
//
//                ToolbarItem(placement: .navigationBarTrailing) {
//                    Button("Save") {
//                        saveChanges()
//                    }
//                    .disabled(!isNameValid)
//                }
//            }
//        }
//    }
//
//    private func saveChanges() {
//        category.name = name
//        category.color = selectedColor
//
//        do {
//            try modelContext.save()
//            dismiss()
//        } catch {
//            print("Failed to update category: \(error)")
//        }
//    }
// }

#if INTERNAL
    private func logsDirectoryURL() -> URL {
        // Match the App Group used by LogManager
        let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.me.craigpeters.clarity"
        )
        return containerURL ?? FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        )
        .first!
    }

    private func logFileURLs() -> [URL] {
        let dir = logsDirectoryURL()
        let fm = FileManager.default
        let contents =
            (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
        // Include primary log and rotated logs
        return contents.filter { $0.pathExtension.lowercased() == "log" }
    }

    /* Removed:
     private func createLogsZip() -> URL? {
         let fm = FileManager.default
         let tempDir = fm.temporaryDirectory
         let zipURL = tempDir.appendingPathComponent("Clarity-Logs-\(Int(Date().timeIntervalSince1970)).zip")

         // Remove any existing file at destination
         try? fm.removeItem(at: zipURL)

         let files = logFileURLs()
         guard !files.isEmpty else { return nil }

         // Create archive using Apple's Archive framework via FileManager (compression using zip format)
         // Use a simple approach by creating a temporary folder and zipping it via built-in APIs on iOS 16+ using .zip compression.
         let tempFolder = tempDir.appendingPathComponent("Logs-\(UUID().uuidString)", isDirectory: true)
         do {
             try fm.createDirectory(at: tempFolder, withIntermediateDirectories: true)
             for file in files {
                 let dst = tempFolder.appendingPathComponent(file.lastPathComponent)
                 try? fm.removeItem(at: dst)
                 try fm.copyItem(at: file, to: dst)
             }
             // Use built-in compression API
             try fm.zipItem(at: tempFolder, to: zipURL)
             // Clean temp folder
             try? fm.removeItem(at: tempFolder)
             return zipURL
         } catch {
             LogManager.shared.log.error("Failed to create logs zip: \(error)")
             try? fm.removeItem(at: tempFolder)
             try? fm.removeItem(at: zipURL)
             return nil
         }
     }
     */

    private func clearLogs() {
        let fm = FileManager.default
        for url in logFileURLs() {
            try? fm.removeItem(at: url)
        }
    }

    /// UIKit wrapper for share sheet
    struct ActivityView: UIViewControllerRepresentable {
        let activityItems: [Any]
        let applicationActivities: [UIActivity]? = nil

        func makeUIViewController(context _: Context) -> UIActivityViewController {
            UIActivityViewController(
                activityItems: activityItems, applicationActivities: applicationActivities
            )
        }

        func updateUIViewController(_: UIActivityViewController, context _: Context) {}
    }
#endif

#Preview {
    SettingsView()
}
