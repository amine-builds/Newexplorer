import Foundation

// Build 75 (NX075-05): a transfer between this iPhone and a PC keeps going when the USB cable comes out,
// over Wi-Fi to the same PC, and goes back to the cable when it is plugged in again. It moves only to the
// same PC, the same run of NewExplorer Companion and the same shared folder; anything else stops it with
// nothing replaced.

/// The way to a server. Build 84: whoever opens a session says which one it is, and nothing works it out from the address
/// (`Scripts/check_link.py` looks after that). `away`: from outside, through the PC's door (AwayWay.swift).
enum CompanionLink: String, Sendable {
    case usb, wifi, away

    /// The number written to the diagnostics record (`item` and `code` of the route events).
    var recordNumber: Int {
        switch self {
        case .usb: return 1
        case .wifi: return 2
        case .away: return 3
        }
    }
}

/// What the router compares before it moves a transfer to another route.
struct CompanionRouteFacts: Sendable, Equatable {
    var link: CompanionLink
    var supportsResumableSwitch: Bool
    var peerID: String?
    var rootID: String?
    /// Changes each time NewExplorer Companion starts, so a restarted Companion is a different run.
    var rootStamp: String?
    var basePath: String
    /// Wi-Fi and Away: the certificate this iPhone pins for the PC.
    var pinnedCertSHA256: String?
    /// Wi-Fi and Away: the saved PC is trusted and has a Companion key.
    var trustedWithToken: Bool

    init(link: CompanionLink, supportsResumableSwitch: Bool, peerID: String?, rootID: String?, rootStamp: String?,
         basePath: String, pinnedCertSHA256: String?, trustedWithToken: Bool) {
        self.link = link
        self.supportsResumableSwitch = supportsResumableSwitch
        self.peerID = peerID
        self.rootID = rootID
        self.rootStamp = rootStamp
        self.basePath = basePath
        self.pinnedCertSHA256 = pinnedCertSHA256
        self.trustedWithToken = trustedWithToken
    }

    init(_ session: WebDAVSession, trustedWithToken: Bool, rootStamp: String? = nil) {
        self.init(link: session.link, supportsResumableSwitch: session.capabilities.supportsResumableSwitch,
                  peerID: session.capabilities.peerID, rootID: session.capabilities.rootID,
                  rootStamp: rootStamp ?? session.activeRootStamp, basePath: session.basePath,
                  pinnedCertSHA256: session.pinnedCertSHA256,
                  trustedWithToken: trustedWithToken && session.auth.kind == .token)
    }
}

/// Where the router finds the other route to the PC. USB Cable Mode sets it when the app starts.
protocol CompanionRouteSource: Sendable {
    /// A new, connected session to the PC with this peer id over `link`, or nil when that link is down.
    func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession?
    /// Build 87: to one folder of this PC. Nil: the first one, as an older Companion has it.
    func session(_ link: CompanionLink, peerID: String, place: String?) async -> WebDAVSession?
    /// The session over Wi-Fi, or from outside, is to a saved PC that is trusted, with a pinned certificate and a Companion key.
    func trustedOverWiFi(_ session: WebDAVSession) async -> Bool
    /// The PC has no live connection on the cable, neither waiting nor in use.
    func cableIsOut() -> Bool
    /// The cable goes to another PC than the one with this peer id.
    func cableGoesToAnotherPC(than peerID: String?) -> Bool
    /// Build 84: each PC has its own entrance (a port on this iPhone), and the PC of this one has no live connection.
    func cableIsOut(for peerID: String?, entrance: Int?) -> Bool
    /// Build 86: this PC lets the iPhone in from outside, and Away was open when it was heard last.
    func isOpenFromOutside(_ peerID: String) async -> Bool
}

extension CompanionRouteSource {
    func isOpenFromOutside(_ peerID: String) async -> Bool { false }
    func session(_ link: CompanionLink, peerID: String, place: String?) async -> WebDAVSession? { await session(link, peerID: peerID) }
    func cableIsOut() -> Bool { false }
    func cableGoesToAnotherPC(than peerID: String?) -> Bool { false }
    /// Build 83 (second review): for this PC the cable is out, also while another PC is on it. A folder's requests only
    /// go to its own PC.
    func cableIsOut(for peerID: String?) -> Bool { cableIsOut() || cableGoesToAnotherPC(than: peerID) }
    func cableIsOut(for peerID: String?, entrance: Int?) -> Bool { cableIsOut(for: peerID) }
}

/// Build 85: the way that was chosen by hand. After a tap on Wi-Fi with the cable in, everything with that PC stays on Wi-Fi until
/// somebody taps the cable, pulls it out, or Wi-Fi breaks. Without a choice the cable comes first, as before. Only in memory.
final class ChosenWay: @unchecked Sendable {
    static let shared = ChosenWay()
    private let lock = NSLock()
    private var onWiFi = Set<String>()
    private var outs = 0
    /// Build 86: how often a cable has gone. A Switch that began before that leaves no choice behind.
    var timesOut: Int { lock.withLock { outs } }

    func wantsWiFi(_ peerID: String?) -> Bool {
        guard let peer = CompanionPeer.normalized(peerID) else { return false }
        return lock.withLock { onWiFi.contains(peer) }
    }
    func choose(_ link: CompanionLink, for peerID: String?) {
        guard let peer = CompanionPeer.normalized(peerID) else { return }
        lock.withLock { if link == .wifi { _ = onWiFi.insert(peer) } else { onWiFi.remove(peer) } }
    }
    /// The cable is out: the next one that comes in counts first again.
    func cableIsOut() { lock.withLock { onWiFi.removeAll(); outs += 1 } }
}

/// Build 84: the mark that the PC has refused in its last answer.
final class RefusedMark: @unchecked Sendable {
    private let lock = NSLock()
    private var mark: String?
    func set(_ new: String?) { lock.withLock { mark = new } }
    func take() -> String? { lock.withLock { defer { mark = nil }; return mark } }
}

/// The session the router works on, as plain steps, so the decisions can be tested without a PC.
struct CompanionRouteTarget: Sendable {
    /// The session's own identity: the PC, the run and the folder it was opened to.
    var facts: CompanionRouteFacts
    /// False while nothing depends on the Companion's run: a folder list, a film, a version check, or a copy before its first byte.
    /// The new route then only has to be the same PC and the same shared folder, and brings its own mark along.
    var sameRun = true
    /// Build 85: Wi-Fi was chosen by hand (`ChosenWay`).
    var wantsWiFi: @Sendable () -> Bool = { false }
    /// Build 85: Wi-Fi has broken, so the choice ends and the cable carries on.
    var wiFiBroke: @Sendable () -> Void = {}
    /// Build 86: the iPhone isn't any more where the copy began, and the PC can be reached from outside.
    var canGoOutside: @Sendable (_ began: String?) async -> Bool = { _ in false }
    /// Build 86: only the first half of it.
    var hasLeft: @Sendable (_ began: String?) -> Bool = { _ in false }
    /// Build 86: this copy or film may use Away now.
    var lets: @Sendable (_ user: ObjectIdentifier) -> Bool = { user in AwayLock.$user.withValue(user) { AwayLock.shared.lets } }
    /// Build 86: from outside, the Wi-Fi at home is tried only when the iPhone has come into this network just now. In the Wi-Fi of
    /// another place each try would hold the copy up for seconds, for nothing.
    var mayBeHome: @Sendable () -> Bool = { true }
    var activeLink: @Sendable () -> CompanionLink
    var answers: @Sendable () async -> Bool
    /// Build 84: the last answer came from the same PC with the same shared folder, but from another run of NewExplorer Companion.
    var wasRestarted: @Sendable () async -> Bool = { false }
    /// A new route over `link`: its facts, the step that sends requests over it and the step that drops it.
    var candidate: @Sendable (CompanionLink) async -> CompanionRouteCandidate?
}

struct CompanionRouteCandidate: Sendable {
    var facts: CompanionRouteFacts
    var adopt: @Sendable () -> Void
    var drop: @Sendable () -> Void
}

actor CompanionTransportRouter {
    enum Check: Equatable { case same, other }

    /// How long a lost cable is waited for before Wi-Fi is tried.
    static let usbGrace: TimeInterval = 2
    /// How long the transfer waits, cancellable, when neither the cable nor Wi-Fi answers.
    static let bothDownWait: TimeInterval = 60
    /// The most often a transfer on Wi-Fi looks for the cable.
    static let cableLookInterval: TimeInterval = 5

    static let refusedMessage = "A different PC answered, or NewExplorer Companion restarted on the PC, so the transfer was not moved. Nothing was replaced; send it again."
    static let lostMessage = "NewExplorer Companion on the PC could not be reached over the cable or Wi-Fi for 60 seconds."

    private final class SourceBox: @unchecked Sendable {
        let lock = NSLock()
        var value: CompanionRouteSource?
    }
    private static let installed = SourceBox()
    static var source: CompanionRouteSource? {
        get { installed.lock.withLock { installed.value } }
        set { installed.lock.withLock { installed.value = newValue } }
    }

    let grace: TimeInterval
    let wait: TimeInterval
    let pause: UInt64
    let patience: TimeInterval
    private var settling: Task<Void, Never>?
    /// Build 75 review (FIX-08): every transfer waiting on the current settle, with its meter. One that
    /// leaves (Cancel) never stops the others; the settle stops only when none is left.
    private var waiters: [Int: TransferMeter?] = [:]
    /// Build 86: the copies and films among them, for `AwayLock`.
    private var users: [Int: ObjectIdentifier] = [:]
    private var nextWaiter = 0
    private var settleRound = 0
    private var outcomes: [Int: Result<Void, Error>] = [:]
    private var reconnectingShown = false
    private var lastCableLook: TimeInterval = -.infinity
    /// Build 75 review (FIX-01): a look for the cable is under way.
    private var lookingForCable = false

    init(grace: TimeInterval = CompanionTransportRouter.usbGrace, wait: TimeInterval = CompanionTransportRouter.bothDownWait,
         pause: UInt64 = 250_000_000, patience: TimeInterval = AwayChoice.patience) {
        self.patience = patience
        self.grace = grace
        self.wait = wait
        self.pause = pause
    }

    /// A transfer moves only when both routes can carry it on, the cable's peer id is the certificate
    /// pinned for Wi-Fi, the Wi-Fi entry is trusted with a pinned certificate and a key, and the shared
    /// folder, the run of NewExplorer Companion and the base path are the same.
    static func check(_ a: CompanionRouteFacts, _ b: CompanionRouteFacts, sameRun: Bool = true) -> Check {
        guard a.supportsResumableSwitch, b.supportsResumableSwitch,
              let peer = CompanionPeer.normalized(a.peerID), peer == CompanionPeer.normalized(b.peerID),
              let root = CompanionPeer.normalized(a.rootID), root == CompanionPeer.normalized(b.rootID),
              let stamp = a.rootStamp, !stamp.isEmpty, let other = b.rootStamp, !other.isEmpty, !sameRun || stamp == other,
              WebDAVSession.samePath(a.basePath, b.basePath) else { return .other }
        for side in [a, b] where side.link != .usb {
            guard side.trustedWithToken, CompanionPeer.same(peer, pinned: side.pinnedCertSHA256) else { return .other }
        }
        return .same
    }

    /// After a broken connection: returns once requests go over a route that answers, on the same link or
    /// the other. Waits up to the grace for the cable, then tries Wi-Fi, then waits up to 60 seconds for
    /// either. Throws when another PC or a restarted Companion answers, when nothing answers in time, or on
    /// Cancel. Transfers that break together share one wait; each can leave it on its own Cancel.
    func settle(_ target: CompanionRouteTarget, meter: TransferMeter?) async throws {
        let id = nextWaiter
        nextWaiter += 1
        waiters.updateValue(meter, forKey: id)
        users[id] = AwayLock.user
        if reconnectingShown { meter?.setReconnecting(true) }
        if settling == nil {
            settleRound += 1
            let round = settleRound
            settling = Task { [weak self] in
                guard let self else { return }
                let outcome: Result<Void, Error>
                do {
                    try await self.reroute(target)
                    outcome = .success(())
                } catch {
                    outcome = .failure(error)
                }
                await self.finish(round, outcome)
            }
        }
        let round = settleRound, since = ProcessInfo.processInfo.systemUptime
        defer { leave(id, round: round) }
        while true {
            if let outcome = outcomes[round] { return try outcome.get() }
            try meter?.check()
            // Build 86: a copy beside this one waits for a person. A folder or a film doesn't wait along.
            if meter?.away == nil, copies.contains(where: \.isWaiting), ProcessInfo.processInfo.systemUptime - since >= grace + wait {
                throw ExplorerError(Self.lostMessage, why: .connectionLost)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func leave(_ id: Int, round: Int) {
        letGo(id)
        if waiters.isEmpty { outcomes = outcomes.filter { $0.key > round } }
    }

    private func letGo(_ id: Int) {
        guard let meter = waiters.removeValue(forKey: id) else { return }
        users[id] = nil
        meter?.setReconnecting(false)
        // Build 86: a copy that was cancelled while it waited for a person.
        if let away = meter?.away, !copies.contains(where: { $0 === away }) { away.isOver() }
    }

    private func finish(_ round: Int, _ outcome: Result<Void, Error>) {
        outcomes[round] = outcome
        settling = nil
        reconnectingShown = false
        for meter in waiters.values { meter?.setReconnecting(false) }
    }

    /// The transfers still waiting; a cancelled one is let go here too.
    private func stillWaiting() -> Bool {
        for (id, meter) in waiters where meter?.isCancelled == true { letGo(id) }
        return !waiters.isEmpty
    }

    /// True at most once every `cableLookInterval`, counted from the end of the last look, never while
    /// another look runs, and not while a route is being settled. A true answer is closed with
    /// `cableLookDone`, so a slow look is not started again by the next piece.
    func mayLookForCable(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard settling == nil, !lookingForCable, now - lastCableLook >= Self.cableLookInterval else { return false }
        lookingForCable = true
        lastCableLook = now
        return true
    }

    /// Build 75 review (FIX-01): the look for the cable ended; the next one waits from now.
    func cableLookDone(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lookingForCable = false
        lastCableLook = max(lastCableLook, now)
    }

    /// At a piece boundary, on Wi-Fi, or when the cable plugs in for an idle folder:
    /// goes over to the cable when it is the same PC. Build 86: from Away it goes back to the cable or to Wi-Fi by itself.
    func preferCable(_ target: CompanionRouteTarget) async {
        guard settling == nil else { return }
        let from = target.activeLink()
        var links: [CompanionLink] = []
        if from == .away { links = target.mayBeHome() ? [.usb, .wifi] : [.usb] }
        else if from == .wifi, !target.wantsWiFi() { links = [.usb] }
        for link in links {
            guard let next = await target.candidate(link) else { continue }
            guard Self.check(target.facts, next.facts, sameRun: target.sameRun) == .same else {
                next.drop()
                continue
            }
            next.adopt()
            NXDiagnostics.shared.event("route_switched", item: link.recordNumber, code: from.recordNumber)
            NXRunFacts.shared.route(link.rawValue, beforeFirstByte: !target.sameRun)
            return
        }
    }

    /// Build 83 (review repair 2): moves an idle folder from the cable back to Wi-Fi once the cable is out,
    /// using the Point 1 rules (`sameRun: target.sameRun`, same PC, same trust, same shared folder).
    /// Returns true if the session adopted Wi-Fi.
    @discardableResult
    func preferWiFi(_ target: CompanionRouteTarget) async -> Bool {
        guard settling == nil, target.activeLink() == .usb else { return false }
        guard let wifi = await target.candidate(.wifi) else { return false }
        if Self.check(target.facts, wifi.facts, sameRun: target.sameRun) == .same {
            wifi.adopt()
            NXDiagnostics.shared.event("route_switched", item: CompanionLink.wifi.recordNumber, code: CompanionLink.usb.recordNumber)
            return true
        } else {
            wifi.drop()
            return false
        }
    }

    /// One open Companion folder considered during a cable plug/unplug sync.
    struct RouteSyncItem: Sendable {
        let router: CompanionTransportRouter
        let peerID: String?
        let isBusy: @Sendable () -> Bool
        let activeLink: @Sendable () -> CompanionLink
        let makeTarget: @Sendable () async -> CompanionRouteTarget
    }

    /// Build 83 (review repair 2, rule 1): with one PC, only one way is in use.
    /// When the cable is ready, every idle open folder of that PC moves to the cable (without reloading any list).
    /// Folders of another PC and folders with a running copy or film are untouched.
    /// When the cable is out, idle cable folders move back to Wi-Fi in the background by Point 1's rules.
    static func syncTargets(_ items: [RouteSyncItem], cableReady: Bool, cablePeerID: String?) async {
        await withTaskGroup(of: Void.self) { group in
            for item in items {
                guard !item.isBusy() else { continue }
                if cableReady {
                    guard item.activeLink() != .usb else { continue }
                    if let cablePeerID, !CompanionPeer.same(item.peerID, pinned: cablePeerID) { continue }
                    group.addTask {
                        guard !item.isBusy() else { return }
                        await item.router.preferCable(await item.makeTarget())
                    }
                } else if item.activeLink() == .away {
                    // Build 86: back at home.
                    group.addTask {
                        guard !item.isBusy() else { return }
                        await item.router.preferCable(await item.makeTarget())
                    }
                } else {
                    guard item.activeLink() == .usb else { continue }
                    group.addTask {
                        guard !item.isBusy() else { return }
                        _ = await item.router.preferWiFi(await item.makeTarget())
                    }
                }
            }
        }
    }

    /// Build 86: the copies that wait here. Several pieces of one copy have the same question.
    private var copies: [AwayChoice] { waiters.values.compactMap { $0?.away } }

    private func reroute(_ target: CompanionRouteTarget) async throws {
        defer { copies.forEach { $0.isOver() } }
        // Build 86: while the copy waits for a person, no time runs out.
        var started = ProcessInfo.processInfo.systemUptime, looked = started
        let from = target.activeLink()
        var told = false
        while true {
            guard stillWaiting() else { throw CancellationError() }
            try Task.checkCancellation()
            let now = ProcessInfo.processInfo.systemUptime
            if copies.contains(where: \.isWaiting) { started += now - looked }
            looked = now
            let waited = now - started
            // Build 86: after 15 minutes behind, only a copy or a film that ran already may still go over Away, so the way is looked for
            // in its name. A folder that waits beside it gets nothing by that: its own requests need Face ID again.
            let user = users.values.first(where: target.lets)
            if await AwayLock.$user.withValue(user, operation: { await target.answers() }) { return }
            if target.sameRun, await AwayLock.$user.withValue(user, operation: { await target.wasRestarted() }) { throw ExplorerError(WebDAVSession.restartStoppedCopyMessage, why: .otherFolder) }
            // The cable first, then Wi-Fi once the cable has had its grace.
            // Build 85: chosen by hand, Wi-Fi is tried first and the cable at once after it, so a copy never waits because of the choice.
            var links: [CompanionLink] = [.usb]
            if target.wantsWiFi() { links = [.wifi, .usb] }
            else if from == .wifi || (from == .usb && waited >= grace) { links.append(.wifi) }
            // Build 86: a copy from home asks before it goes on from outside. One that is there already needs no question.
            var asks = false
            if from == .away { links = target.mayBeHome() ? [.usb, .away, .wifi] : [.usb, .away] }
            else if waited >= patience, let first = copies.first, await target.canGoOutside(first.began) {
                // With two copies each one asks, and both have to say yes, because they go the same way.
                if copies.map({ $0.mayGoOn() }).allSatisfy({ $0 }) { links.append(.away) } else { asks = true }
            } else {
                // "Wait for my Wi-Fi" goes on waiting until the iPhone is at home again, also when Away's time is over.
                for copy in copies where waited < patience || !target.hasLeft(copy.began) || !copy.keepsWaiting() { copy.isOver() }
            }
            for link in links {
                guard let next = await AwayLock.$user.withValue(user, operation: { await target.candidate(link) }) else { continue }
                guard Self.check(target.facts, next.facts, sameRun: target.sameRun) == .same else {
                    next.drop()
                    NXDiagnostics.shared.event("route_refused", item: link.recordNumber, code: from.recordNumber)
                    // Build 84: the same PC with the same folder, in another run of NewExplorer Companion.
                    let isRestart = Self.check(target.facts, next.facts, sameRun: false) == .same
                    throw ExplorerError(isRestart ? WebDAVSession.restartStoppedCopyMessage : Self.refusedMessage, why: .otherFolder)
                }
                next.adopt()
                if link == .usb { target.wiFiBroke() }
                NXDiagnostics.shared.event("route_switched", item: link.recordNumber, code: from.recordNumber,
                                           elapsed: waited)
                // Build 76 (NX076-01): the route history of the transfer, for its timing record.
                NXRunFacts.shared.route(link.rawValue, beforeFirstByte: !target.sameRun)
                return
            }
            if waited >= grace && !told {
                told = true
                reconnectingShown = true
                for meter in waiters.values { meter?.setReconnecting(true) }
                NXDiagnostics.shared.event("route_reconnecting", code: from.recordNumber)
            }
            if !asks, waited >= grace + wait {
                if from == .away { throw ExplorerError(AwayWords.noAnswer, why: .noAnswer) }
                throw ExplorerError(Self.lostMessage, why: from == .usb ? .cableOut : .connectionLost)
            }
            try await Task.sleep(nanoseconds: pause)
        }
    }
}

extension WebDAVSession {
    /// The steps the router uses on this session, with the routes from `source`.
    func routeTarget(source: CompanionRouteSource, expectedStamp: String? = nil, sameRun: Bool = true) async -> CompanionRouteTarget {
        let trusted = link != .usb ? await source.trustedOverWiFi(self) : false
        let facts = CompanionRouteFacts(self, trustedWithToken: trusted, rootStamp: expectedStamp)
        let refused = RefusedMark()
        return CompanionRouteTarget(
            facts: facts,
            sameRun: sameRun,
            wantsWiFi: { ChosenWay.shared.wantsWiFi(facts.peerID) },
            wiFiBroke: { ChosenWay.shared.choose(.usb, for: facts.peerID) },
            canGoOutside: { began in
                guard let peer = facts.peerID, WiFiStatus.shared.hasLeft(began) else { return false }
                return await source.isOpenFromOutside(peer)
            },
            hasLeft: { WiFiStatus.shared.hasLeft($0) },
            mayBeHome: { WiFiStatus.shared.isOnWiFi && WiFiStatus.shared.cameJustNow },
            activeLink: { [weak self] in self?.activeLink ?? facts.link },
            answers: { [weak self] in
                guard let self else { return false }
                // Nothing comes back over a cable that is out; asking would only wait.
                if self.activeLink == .usb, source.cableIsOut(for: facts.peerID, entrance: self.cableEntrance) { return false }
                return await self.activeRouteAnswers(refused)
            },
            wasRestarted: { [weak self] in
                guard let self, let mark = refused.take() else { return false }
                return await self.wasStartedAgain(since: mark)
            },
            candidate: { [weak self] link in
                guard let self, let peer = facts.peerID, let next = await source.session(link, peerID: peer, place: self.capabilities.placeID) else { return nil }
                let nextTrusted = link != .usb ? await source.trustedOverWiFi(next) : false
                return CompanionRouteCandidate(
                    facts: CompanionRouteFacts(next, trustedWithToken: nextTrusted),
                    adopt: { [weak self] in
                        if let self { self.adoptRoute(next) } else { next.disconnect() }
                    },
                    drop: { next.disconnect() })
            })
    }

    /// Build 84: the same PC and the same shared folder, also over two different ways to it. For those the check of a change of the way
    /// counts, without the run: work inside the PC begins after this, and the PC compares the mark of the session that it runs on.
    func samePC(as other: WebDAVSession) async -> Bool {
        if sameServer(as: other) { return true }
        guard capabilities.isCompanion, other.capabilities.isCompanion, let source = CompanionTransportRouter.source else { return false }
        func facts(_ session: WebDAVSession) async -> CompanionRouteFacts {
            CompanionRouteFacts(session, trustedWithToken: session.link != .usb ? await source.trustedOverWiFi(session) : false)
        }
        return CompanionTransportRouter.check(await facts(self), await facts(other), sameRun: false) == .same
    }

    /// Build 75 (NX075-05): after a broken connection, waits for a route to the same PC (the cable, then
    /// Wi-Fi). True when the transfer can resume; false when this session can't move (a plain WebDAV
    /// server, an older Companion or no route source). Throws when the transfer must stop.
    /// `newRun`: nothing depends on the Companion's run yet, so one that was started again is fine.
    func settleRoute(meter: TransferMeter?, expectedStamp: String? = nil, newRun: Bool = false) async throws -> Bool {
        guard let router, let source = CompanionTransportRouter.source else { return false }
        try await router.settle(await routeTarget(source: source, expectedStamp: expectedStamp, sameRun: !newRun), meter: meter)
        return true
    }

    /// Build 75 (NX075-05): at a piece boundary on Wi-Fi, goes back to the cable once it is the same PC.
    /// `force`: bypass the 5-second look throttle (used when the cable just became ready).
    func preferCableRoute(newRun: Bool = false, force: Bool = false) async {
        guard let router, let source = CompanionTransportRouter.source else { return }
        // Build 85: with Wi-Fi chosen by hand, a copy on the cable goes over at the same place. It was tried when it was chosen; if it
        // doesn't answer any more, the choice ends, so that the copy isn't held up again.
        if activeLink == .usb, ChosenWay.shared.wantsWiFi(capabilities.peerID) {
            guard await router.mayLookForCable() else { return }
            if !(await router.preferWiFi(await routeTarget(source: source, sameRun: !newRun))) { ChosenWay.shared.choose(.usb, for: capabilities.peerID) }
            await router.cableLookDone()
            return
        }
        guard activeLink != .usb else { return }
        if !force, !(await router.mayLookForCable()) { return }
        await router.preferCable(await routeTarget(source: source, sameRun: !newRun))
        await router.cableLookDone()
    }

    /// Build 83 (review repair 2): moves an idle cable folder back to Wi-Fi once the cable is out,
    /// without reloading its folder list or waiting on a dead cable.
    @discardableResult
    func preferWiFiRoute(newRun: Bool = false) async -> Bool {
        guard let router, activeLink == .usb,
              let source = CompanionTransportRouter.source else { return false }
        return await router.preferWiFi(await routeTarget(source: source, sameRun: !newRun))
    }

    /// Build 83 (review repair 2, rule 1): moves every idle open Companion folder across panes and tabs
    /// onto the cable when `cableReady` is true for that PC, or back to Wi-Fi when the cable is out.
    /// Never reloads a folder list and never interrupts a running copy or film.
    static func syncOpenRoutes(_ sessions: [WebDAVSession], cableReady: Bool, cablePeerID: String?) async {
        guard let source = CompanionTransportRouter.source else { return }
        var seen = Set<ObjectIdentifier>()
        var items: [CompanionTransportRouter.RouteSyncItem] = []
        for s in sessions {
            let oid = ObjectIdentifier(s)
            guard seen.insert(oid).inserted, s.capabilities.isCompanion, let router = s.router else { continue }
            items.append(CompanionTransportRouter.RouteSyncItem(
                router: router,
                peerID: s.capabilities.peerID,
                isBusy: { !s.isIdleForRouteSwitch },
                activeLink: { s.activeLink },
                makeTarget: { await s.routeTarget(source: source, sameRun: false) }
            ))
        }
        guard !items.isEmpty else { return }
        await CompanionTransportRouter.syncTargets(items, cableReady: cableReady, cablePeerID: cablePeerID)
    }

    /// A request over a cable that is out waits 8 seconds, and iOS sends it three times. The folder goes over to
    /// Wi-Fi first instead.
    func leaveDeadCable(meter: TransferMeter? = nil) async throws {
        guard router != nil, activeLink == .usb,
              CompanionTransportRouter.source?.cableIsOut(for: capabilities.peerID, entrance: cableEntrance) == true else { return }
        _ = try await settleRoute(meter: meter, newRun: true)
    }
}
