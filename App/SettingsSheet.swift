import SwiftUI

// Build 79 (NX079-09), Build 83 (section 6): the gear opens Settings as a page of its own with Logs below it.
// Testing and speed tests were removed in Build 83 part 3; Logs keeps recent transfers, Send report to PC,
// Share diagnostics report…, Clear results, and Delete diagnostic records.

/// A row of the recent transfers list, read from the timing records.
struct NXRecentRun: Identifiable {
    let id = UUID()
    let line: String
    let detail: String
    let reason: String?

    init?(_ row: [String: Any]) {
        guard let kind = row["kind"] as? String, let outcome = row["outcome"] as? String else { return nil }
        let bytes = (row["bytes"] as? NSNumber)?.int64Value ?? 0
        let ms = (row["total_ms"] as? NSNumber)?.doubleValue ?? 0
        let direction: String
        switch kind {
        case "to_pc": direction = "To PC"
        case "to_iphone": direction = "To iPhone"
        case "on_pc": direction = "On PC"
        default: direction = "On iPhone"
        }
        let rate = ms > 0 ? String(format: " · %.1f MB/s", Double(bytes) / 1_000_000 / (ms / 1000)) : ""
        line = "\(direction) · \(outcome)\(rate)"
        let route = row["route_seq"] as? String ?? (row["transport"] as? String ?? "")
        let engine = row["engine"] as? String ?? ""
        let profile = row["profile"] as? String ?? "default"
        let build = row["build"].map { "\($0)" } ?? ""
        let peer = (row["peer_build"] as? NSNumber).map { " · PC \($0)" } ?? ""
        let phases = String(format: "prep %.1fs, copy %.1fs, final %.1fs",
                            ((row["prep_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000,
                            ((row["xfer_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000,
                            ((row["final_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        let failure = outcome == "done" ? "" : " · \(outcome)"
        let bytesText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        detail = "\(bytesText) · \(engine) · \(route) · \(profile) · \(phases) · iPhone \(build)\(peer)\(failure)"
        reason = (row["error_code"] as? NSNumber).map { Self.words(forError: $0.intValue) }
    }

    /// A recorded error code in words. The code is all that is recorded, never the text of an error.
    static func words(forError code: Int) -> String {
        switch code {
        case -1001: return "It timed out."
        case -1003, -1004: return "The other device couldn’t be reached."
        case -1005: return "The connection was lost."
        case -1009: return "There was no network."
        case 28, 640: return "There wasn’t enough space."
        case 1, 13, 257, 513: return "It was stopped by a check or a missing permission."
        case 2, 4, 260: return "The file wasn’t there any more."
        case 17, 516: return "The name was already taken."
        default: return "Error \(code)."
        }
    }
}

/// Owns the Logs page state and notices for Settings and Logs.
@MainActor
final class NXLogsModel: ObservableObject {
    @Published var recent: [NXRecentRun] = []
    @Published var notice: String?

    private let defaults: UserDefaults
    private let clearedKey = "nx.resultsCleared.v1"
    private var blocker: @MainActor () -> String? = { nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func connect(blocker: @escaping @MainActor () -> String?) {
        self.blocker = blocker
    }

    func refresh(_ records: NXDiagnostics = .shared) async {
        let cleared = (defaults.object(forKey: clearedKey) as? NSNumber)?.int64Value ?? 0
        recent = await records.recentTimings(since: cleared).compactMap(NXRecentRun.init)
    }

    /// Empties the recent transfers list on the Logs page while leaving diagnostic records intact for reports.
    func clearResults(_ records: NXDiagnostics = .shared) async {
        defaults.set(NSNumber(value: Int64(Date().timeIntervalSince1970 * 1000)), forKey: clearedKey)
        recent = []
        await refresh(records)
    }

    /// Deletes diagnostic records (and saved incidents) when no transfer or operation is running.
    func deleteRecords(_ records: NXDiagnostics = .shared) async {
        if let why = deleteRefusal() { notice = why; return }
        await records.clearHistory()
        await refresh(records)
    }

    func deleteRefusal() -> String? { blocker() }
}

struct SettingsView: View {
    @ObservedObject var logs: NXLogsModel
    /// Makes the diagnostics report and gives back its file.
    let makeReport: @MainActor () async throws -> URL
    let quickSFTP: @MainActor () -> Void
    let clearTemporaryFiles: @MainActor () async throws -> Void
    /// Something runs that may use the temporary files, so they can't be cleared now.
    let busy: Bool

    @ObservedObject private var mediaSettings = MediaExportSettings.shared
    @ObservedObject private var wakeLock = ScreenWakeLock.shared
    @ObservedObject private var appBackground = AppBackground.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Motion.key) private var motion = Motion.standard
    @State private var choosingBackground = false
    @State private var clearing = false
    @State private var reportFile: SharedFile?

    /// Build 80 (NX080-05): "Share…" when no PC is in reach: the diagnostics report, as the share button makes it.
    private func shareReport() {
        Task {
            do { reportFile = SharedFile(url: try await makeReport()) }
            catch {
                NXProblem.note(error, doing: .exportLog, at: .iphone)
                logs.notice = "Could not make the diagnostics report. Check storage and try again."
            }
        }
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    /// The version with the first 7 characters of the commit the app was built from, for the row in Settings only.
    /// GitHub writes them into Info.plist. An app built anywhere else says "local".
    static func versionLine(commit: String? = Bundle.main.object(forInfoDictionaryKey: "NXCommit") as? String) -> String {
        let code = commit ?? ""
        return CompanionBundle.checkedName(version + "." + code, version: version) ?? version + " · local"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Transfers") {
                    Toggle("Convert HEIC photos to JPEG on Windows shares", isOn: $mediaSettings.convertHEICToJPEGForShares)
                        .accessibilityIdentifier("heic-to-jpeg-toggle")
                    Toggle("Keep screen awake during transfers", isOn: $wakeLock.enabled)
                        .accessibilityIdentifier("keep-screen-awake-toggle")
                }
                Section("Background") {
                    Picker("Background", selection: $appBackground.choice) {
                        ForEach(BackgroundChoice.allCases.filter { $0 != .photo || appBackground.photo != nil }) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .accessibilityIdentifier("background-menu")
                    Button("Choose photo…", systemImage: "photo.on.rectangle") { choosingBackground = true }
                        .accessibilityIdentifier("choose-background-photo")
                    if appBackground.photo != nil {
                        Button(role: .destructive) { appBackground.removePhoto() } label: {
                            Label { Text("Remove my photo").redWord() } icon: { Image(systemName: "trash") }
                        }
                    }
                }
                Section("Animations") {
                    Picker("Animations", selection: $motion) {
                        ForEach(Motion.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("motion-style")
                }
                Section("Tools") {
                    Button("Quick SFTP transfer…", systemImage: "arrow.left.arrow.right") { quickSFTP(); dismiss() }
                    Button("Clear temporary transfer files", systemImage: "trash") {
                        clearing = true
                        Task {
                            defer { clearing = false }
                            do { try await clearTemporaryFiles(); logs.notice = "Temporary transfer files cleared." }
                            catch { logs.notice = NXProblem.text(error, doing: .cleanUp, at: .iphone) }
                        }
                    }
                    .disabled(busy || clearing)
                }
                Section {
                    NavigationLink { NXLogsView(model: logs, makeReport: makeReport) } label: {
                        Label("Logs", systemImage: "list.bullet.rectangle")
                    }
                    .accessibilityIdentifier("logs-screen")
                    // Build 80 (NX080-05): above the share button.
                    SendReportButton(sender: NXReportSender.shared, place: .settings) { shareReport() }
                        .accessibilityIdentifier("send-report")
                    DiagnosticsReportButton(makeReport: makeReport, model: logs)
                        .accessibilityIdentifier("export-diagnostics")
                } footer: {
                    Text("Recent transfers and the report that helps to find a problem.")
                }
                Section {
                    LabeledContent("Version", value: Self.versionLine())
                }
            }
            .greyWhileOff()
            .modifier(SendReportNotice(sender: NXReportSender.shared) { $0 == .settings })
            .sheet(item: $reportFile) { ActivityView(items: [$0.url]) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("settings-done")
                }
            }
            .accessibilityIdentifier("settings-screen")
        }
        .modifier(BackgroundPhotoPicker(isPresented: $choosingBackground))
        .accentOnEveryPage()
        .alert("Settings", isPresented: Binding(get: { logs.notice != nil }, set: { if !$0 { logs.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(logs.notice ?? "") }
        .questionWords()
    }
}

/// Makes the report and opens the share sheet over the page it was asked from.
struct DiagnosticsReportButton: View {
    let makeReport: @MainActor () async throws -> URL
    @ObservedObject var model: NXLogsModel
    @State private var making = false
    @State private var file: SharedFile?

    var body: some View {
        Button {
            making = true
            Task {
                defer { making = false }
                do { file = SharedFile(url: try await makeReport()) }
                catch {
                    NXProblem.note(error, doing: .exportLog, at: .iphone)
                    model.notice = "Could not make the diagnostics report. Check storage and try again."
                }
            }
        } label: {
            HStack {
                Label("Share diagnostics report…", systemImage: "square.and.arrow.up")
                if making {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(making)
        .sheet(item: $file) { ActivityView(items: [$0.url]) }
    }
}

/// Settings > Logs: recent transfers, the report to share, and two kinds of clearing kept apart.
struct NXLogsView: View {
    @ObservedObject var model: NXLogsModel
    let makeReport: @MainActor () async throws -> URL

    @State private var confirmResults = false
    @State private var confirmRecords = false
    @State private var scrollCapture = ScrollSample.shared.armed
    @State private var reportFile: SharedFile?

    var body: some View {
        Form {
            Section {
                // Build 80 (NX080-05): above the share button.
                SendReportButton(sender: NXReportSender.shared, place: .logs) {
                    Task {
                        do { reportFile = SharedFile(url: try await makeReport()) }
                        catch {
                            NXProblem.note(error, doing: .exportLog, at: .iphone)
                            model.notice = "Could not make the diagnostics report. Check storage and try again."
                        }
                    }
                }
                    .accessibilityIdentifier("logs-send-report")
                DiagnosticsReportButton(makeReport: makeReport, model: model)
                    .accessibilityIdentifier("testing-share-diagnostics")
            } footer: {
                Text("One file with the records of this iPhone and, when it is connected, of the PC. It names no files, folders, addresses or passwords. You choose where it goes.")
            }
            Section("Recent transfers") {
                if model.recent.isEmpty {
                    Text("No transfers recorded yet.").foregroundStyle(.secondary)
                }
                ForEach(model.recent) { run in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(run.line)
                        if let reason = run.reason { Text(reason).font(.footnote).foregroundStyle(Seaglass.orange) }
                        Text(run.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Scrolling") {
                Toggle("Sample scrolling for 30 seconds after closing Settings", isOn: $scrollCapture)
                    .onChange(of: scrollCapture) { _, enabled in
                        ScrollSample.shared.armed = enabled
                        if !enabled { ScrollSample.shared.stop() }
                    }
                if !ScrollSample.shared.summary.isEmpty {
                    Text(ScrollSample.shared.summary).font(.caption)
                }
            }
            Section {
                Button("Clear results…", systemImage: "xmark.bin") { confirmResults = true }
                    .accessibilityIdentifier("logs-clear-results")
                    .confirmationDialog("Clear the results shown here?", isPresented: $confirmResults, titleVisibility: .visible) {
                        Button("Clear results", role: .destructive) { Task { await model.clearResults() } }
                    } message: {
                        Text("Empties the list of recent transfers on this page. The diagnostic records stay, so a report that you share later still has them.")
                    }
                Button(role: .destructive) {
                    if let why = model.deleteRefusal() { model.notice = why } else { confirmRecords = true }
                } label: {
                    Label { Text("Delete diagnostic records…").redWord() } icon: { Image(systemName: "trash") }
                }
                .accessibilityIdentifier("logs-delete-records")
                .confirmationDialog("Delete this iPhone’s diagnostic records?", isPresented: $confirmRecords, titleVisibility: .visible) {
                    Button("Delete records", role: .destructive) { Task { await model.deleteRecords() } }
                } message: {
                    Text("Deletes what NewExplorer noted about its own work on this iPhone: transfers, searches, connections, sleep and errors. A report that you share later can’t show it, and this can’t be undone. Crash reports from iOS and the records on the PC stay.")
                }
            } footer: {
                Text("Clearing results only empties the list above. Deleting the records also removes what a report could show about a problem.")
            }
        }
        .greyWhileOff()
        .modifier(SendReportNotice(sender: NXReportSender.shared) { $0 == .logs })
        .sheet(item: $reportFile) { ActivityView(items: [$0.url]) }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
        .refreshable { await model.refresh() }
        .accessibilityIdentifier("logs-screen-page")
    }
}
