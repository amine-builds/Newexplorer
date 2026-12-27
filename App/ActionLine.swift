import Foundation

// File actions (paste, rename, delete…) run one at a time, in the order they were started.
// An action that comes while another is running waits here instead of checking every tenth of a second,
// and actions that wait start in the order they came.
@MainActor
final class ActionLine {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var queued = 0
    // A woken action hasn't looked yet. Swift doesn't promise that two woken ones go on in the order they were woken,
    // so nobody else is woken until then.
    private var looking = false

    var waiting: Int { queued }

    // A ZIP runs in the background. Keep the file action line reserved until its reader
    // has actually stopped, including when cancellation is requested during a read.
    private var zipping = false
    func startedZIP() { zipping = true }
    func finishedZIP() {
        zipping = false
        wake()
    }

    // Returns once nothing is running and every action that came earlier has started.
    func turn(busy: () -> Bool) async {
        guard queued > 0 || zipping || busy() else { return }
        queued += 1
        defer { queued -= 1 }
        var first = true
        while first || zipping || busy() {
            // Back in front of the line when woken too early, so nobody overtakes it.
            let front = !first
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if front { waiters.insert(continuation, at: 0) } else { waiters.append(continuation) }
            }
            looking = false
            first = false
        }
    }

    // Lets the first waiting action check again. Called each time the app stops being busy.
    func wake() {
        guard !looking, !waiters.isEmpty else { return }
        looking = true
        waiters.removeFirst().resume()
    }
}
