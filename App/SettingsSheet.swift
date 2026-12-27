import SwiftUI

// Build 79 (NX079-09): the gear opens Settings as a page of its own instead of a long menu, with Testing and Logs as
// two pages below it. It is one sheet with its own navigation, so the panes behind it, their folders and their
// selection stay as they are. The app owns a running test: it goes on while the pages change, its Stop is in sight on
// every page, and Settings closes once it has ended.

struct SettingsView: View {
    @ObservedObject var testing: NXPhoneTesting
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
            catch { testing.notice = "Could not make the diagnostics report. Check storage and try again." }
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
                        .disabled(testing.running)
                    Button("Clear temporary transfer files", systemImage: "trash") {
                        clearing = true
                        Task {
                            defer { clearing = false }
                            do { try await clearTemporaryFiles(); testing.notice = "Temporary transfer files cleared." }
                            catch { testing.notice = error.localizedDescription }
                        }
                    }
                    .disabled(busy || clearing || testing.running)
                }
                Section {
                    NavigationLink { NXTestingView(model: testing, makeReport: makeReport) } label: {
                        Label("Testing", systemImage: "gauge.with.dots.needle.33percent")
                    }
                    .accessibilityIdentifier("testing-screen")
                    NavigationLink { NXLogsView(model: testing, makeReport: makeReport) } label: {
                        Label("Logs", systemImage: "list.bullet.rectangle")
                    }
                    .accessibilityIdentifier("logs-screen")
                    // Build 80 (NX080-05): above the share button.
                    SendReportButton(sender: NXReportSender.shared, place: .settings) { shareReport() }
                        .accessibilityIdentifier("send-report")
                    DiagnosticsReportButton(makeReport: makeReport, model: testing)
                        .accessibilityIdentifier("export-diagnostics")
                } footer: {
                    Text("Speed tests with your PC, recent results, and the report that helps to find a problem.")
                }
                Section {
                    LabeledContent("Version", value: Self.versionLine())
                }
            }
            .greyWhileOff()
            .modifier(TestingBar(model: testing))
            .modifier(SendReportNotice(sender: NXReportSender.shared) { $0 == .settings })
            .sheet(item: $reportFile) { ActivityView(items: [$0.url]) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(testing.running).accessibilityIdentifier("settings-done")
                }
            }
            .accessibilityIdentifier("settings-screen")
        }
        .modifier(BackgroundPhotoPicker(isPresented: $choosingBackground))
        .accentOnEveryPage()
        .alert("Settings", isPresented: Binding(get: { testing.notice != nil }, set: { if !$0 { testing.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(testing.notice ?? "") }
        .questionWords()
        .interactiveDismissDisabled(testing.running)
    }
}

/// Makes the report and opens the share sheet over the page it was asked from.
struct DiagnosticsReportButton: View {
    let makeReport: @MainActor () async throws -> URL
    @ObservedObject var model: NXPhoneTesting
    @State private var making = false
    @State private var file: SharedFile?

    var body: some View {
        Button {
            making = true
            Task {
                defer { making = false }
                do { file = SharedFile(url: try await makeReport()) }
                catch { model.notice = "Could not make the diagnostics report. Check storage and try again." }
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

/// While a test runs: what it does and its Stop, on the pages where it wasn't started.
private struct TestingBar: ViewModifier {
    @ObservedObject var model: NXPhoneTesting

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) {
            if model.running {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.runTitle).font(.footnote.weight(.semibold)).lineLimit(1)
                        Text(model.runDetail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button("Stop", role: .destructive) { model.stop() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("testing-bar-stop")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
    }
}

/// Settings > Logs: what transfers and tests did, the report to share, and two kinds of clearing kept apart.
struct NXLogsView: View {
    @ObservedObject var model: NXPhoneTesting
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
                        catch { model.notice = "Could not make the diagnostics report. Check storage and try again." }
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
            Section("Tests") {
                if model.history.isEmpty {
                    Text("No tests yet.").foregroundStyle(.secondary)
                }
                ForEach(model.history) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.rate.map { String(format: "%.1f MB/s", $0) } ?? (r.isOptimize ? "Auto optimize" : "Not counted"))
                        Text("\(r.at.formatted(date: .abbreviated, time: .shortened)) · \(r.engine.title) · \(r.workloadTitle) · \(r.route.title) · \(r.setting) · \(r.note)")
                            .font(.caption).foregroundStyle(.secondary)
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
                    .disabled(model.running)
                    .accessibilityIdentifier("logs-clear-results")
                    .confirmationDialog("Clear the results shown here?", isPresented: $confirmResults, titleVisibility: .visible) {
                        Button("Clear results", role: .destructive) { Task { await model.clearResults() } }
                    } message: {
                        Text("Empties the lists of recent transfers and tests on this page. The diagnostic records stay, so a report that you share later still has them.")
                    }
                Button(role: .destructive) {
                    if let why = model.deleteRefusal() { model.notice = why } else { confirmRecords = true }
                } label: {
                    Label { Text("Delete diagnostic records…").redWord() } icon: { Image(systemName: "trash") }
                }
                .disabled(model.running)
                .accessibilityIdentifier("logs-delete-records")
                .confirmationDialog("Delete this iPhone’s diagnostic records?", isPresented: $confirmRecords, titleVisibility: .visible) {
                    Button("Delete records", role: .destructive) { Task { await model.deleteRecords() } }
                } message: {
                    Text("Deletes what NewExplorer noted about its own work on this iPhone: transfers, searches, connections, sleep and errors. A report that you share later can’t show it, and this can’t be undone. The test results above, crash reports from iOS and the records on the PC stay.")
                }
            } footer: {
                Text("Clearing results only empties the lists above. Deleting the records also removes what a report could show about a problem.")
            }
        }
        .greyWhileOff()
        .modifier(TestingBar(model: model))
        .modifier(SendReportNotice(sender: NXReportSender.shared) { $0 == .logs })
        .sheet(item: $reportFile) { ActivityView(items: [$0.url]) }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
        .refreshable { await model.refresh() }
        .accessibilityIdentifier("logs-screen-page")
    }
}
