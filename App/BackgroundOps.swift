import SwiftUI

// Runs long local operations (Extract, Create ZIP, Storage Review scan, OpenSCAD export)
// without blocking both panes, with a Cancel button and automatic ScreenWakeLock.
@MainActor
final class BackgroundOpCenter: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var title = ""
    @Published private(set) var cancelling = false
    /// Build 79 (NX079-01): what the work says it is doing now, for work that counts it.
    @Published private(set) var status: BackgroundOpStatus?

    private var activeTask: Task<Void, Never>?
    private var cancelAction: (() -> Void)?
    private var leaveAction: (() -> Void)?

    /// `onLeave` stops work that iOS doesn't let run on once NewExplorer has left the screen.
    func start(title: String,
               doing: NXDoing,
               at place: NXPlace = .iphone,
               onCancel: @escaping () -> Void = {},
               reportsCommit: Bool = false,
               zipLine: ActionLine? = nil,
               onLeave: (() -> Void)? = nil,
               status: (() -> BackgroundOpStatus)? = nil,
               work: @escaping () async throws -> Void,
               onSuccess: @escaping @MainActor () -> Void = {},
               onFailure: @escaping @MainActor (String) -> Void = { _ in }) {
        guard !running else {
            onFailure("Wait for “\(self.title)” to finish or cancel it first.")
            return
        }
        self.title = title
        self.running = true
        self.cancelling = false
        self.cancelAction = onCancel
        self.leaveAction = onLeave
        self.status = status?()
        let wake = ScreenWakeLock.shared.acquire()
        let op = NXDiagnostics.newID()
        let began = ProcessInfo.processInfo.systemUptime
        NXDiagnostics.shared.event("background_start", id: op)
        let ticker = status.map { status in
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, let self else { return }
                    let now = status()
                    if self.status != now { self.status = now }
                }
            }
        }
        zipLine?.startedZIP()
        activeTask = Task { [weak self] in
            defer {
                zipLine?.finishedZIP()
                ticker?.cancel()
                ScreenWakeLock.shared.release(wake)
                if let self {
                    self.running = false
                    self.cancelling = false
                    self.title = ""
                    self.status = nil
                    self.cancelAction = nil
                    self.leaveAction = nil
                    self.activeTask = nil
                }
            }
            do {
                // Build 79 (NX079-03): the records that the work writes carry the same id as its start and its end.
                try await NXDiagnostics.$operation.withValue(op) { try await work() }
                let cancelled = Task.isCancelled && !reportsCommit
                NXDiagnostics.shared.event(cancelled ? "background_cancelled" : "background_done", id: op)
                guard !cancelled else { return }
                NXStep.ended(doing, at: place, began: began, id: op)
                onSuccess()
            } catch is CancellationError {
                NXDiagnostics.shared.event("background_cancelled", id: op)
            } catch let interrupted as ScanControl.Interrupted {
                NXDiagnostics.shared.event("background_interrupted", id: op)
                onFailure(NXProblem.text(interrupted, doing: doing, at: place, began: began, id: op))
            } catch {
                NXDiagnostics.shared.event("background_error", id: op, code: (error as NSError).code)
                if !Task.isCancelled {
                    onFailure(NXProblem.text(error, doing: doing, at: place, began: began, id: op))
                }
            }
        }
    }

    func cancel() {
        guard running, !cancelling else { return }
        cancelling = true
        cancelAction?()
        activeTask?.cancel()
    }

    /// NewExplorer left the screen.
    func leftApp() {
        guard running, !cancelling else { return }
        leaveAction?()
    }

    /// Build 79 (NX079-01): every duplicate search runs here, so all of them have the same Cancel, say how far they are
    /// and stop by themselves when NewExplorer leaves the screen: the first one, the one after a deletion and the one
    /// after a file was edited.
    func search(_ roots: [ScanRoot], title: String,
                onSuccess: @escaping @MainActor (ScanReport) -> Void,
                onFailure: @escaping @MainActor (String) -> Void) {
        let control = ScanControl()
        var found: ScanReport?
        start(title: title, doing: .duplicates, onCancel: { control.stop(.cancelled) }, onLeave: { control.stop(.interrupted) },
              status: { control.status() }, work: {
            found = try await NXDiagnostics.detached { try ScanReport.scan(roots, control: control) }.value
            #if DEBUG
            // For the pictures of every screen: the second search stands still once it has read everything.
            if DebugScreens.has("search-again"), title.hasSuffix("again…") { try await DebugScreens.hold() }
            #endif
        }, onSuccess: {
            if let found { onSuccess(found) }
        }, onFailure: onFailure)
    }
}

struct BackgroundOpBar: View {
    @ObservedObject var center: BackgroundOpCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(center.cancelling ? "Cancelling \(center.title)…" : center.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button(role: .destructive) { center.cancel() } label: { Text("Cancel").redWord() }
                    .disabled(center.cancelling)
                    .accessibilityIdentifier("background-op-cancel")
            }
            if let fraction = center.status?.fraction {
                ProgressView(value: fraction).animation(.linear(duration: 0.25), value: fraction)
            } else { ProgressView().progressViewStyle(.linear) }
            if let status = center.status {
                Text(status.line).foregroundStyle(.secondary).monospacedDigit().lineLimit(2)
                    .accessibilityIdentifier("background-op-status")
            }
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .seaglassSurface()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("background-op-bar")
    }
}
