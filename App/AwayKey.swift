import Combine
import Foundation

// Build 86: the iPhone's key for the way in from outside, one for each PC. The iPhone makes it itself and it never leaves the iPhone. Its
// public half goes to the PC at home, and only after "Allow" on the PC there is a certificate for it. Here stand the steps of that, what the
// app keeps of it, and the lock (Face ID) in front of the way in. The Keychain and the way itself are in AwayWay.swift.

/// What stands with the trusted PC. None of it is secret: the key itself can't be read, not even by this app.
struct AwayKey: Codable, Equatable, Sendable {
    /// The number of the change that made it. The key is found by it.
    var number: String
    /// What the PC made for this key.
    var certificate: Data
    var at: Date

    /// 16 random bytes as 32 hex digits.
    static func newNumber() -> String { TrustedPCs.newPairingID() }
}

/// Where the keys are: the iPhone's Keychain, or memory in tests.
protocol AwayKeyStoring: Sendable {
    /// Makes a key and gives its public half: 65 bytes as hex digits, 04 in front.
    func make(_ number: String) throws -> String
    /// Puts the PC's certificate beside its key. An error when the two don't belong together.
    func keep(_ certificate: Data, _ number: String) throws
    func remove(_ number: String)
    /// Removes what an app that was deleted has left behind.
    func keepOnly(_ numbers: Set<String>)
}

/// The three steps, and the two ways to end it. All of them only at home.
enum AwayKeyStep: Equatable, Sendable {
    case ask(String, key: String), look(String), done(String), cancel(String), turnOff

    var number: String? {
        switch self {
        case let .ask(number, _), let .look(number), let .done(number), let .cancel(number): return number
        case .turnOff: return nil
        }
    }
    var method: String {
        switch self {
        case .ask, .done: return "POST"
        case .look: return "GET"
        case .cancel, .turnOff: return "DELETE"
        }
    }
    var path: String { if case .done = self { return "away-key/done" } else { return "away-key" } }
}

struct AwayKeyAnswer: Equatable, Sendable {
    enum State: String, Sendable { case waiting, no, yes, done, unknown, cancelled, off }
    var state: State
    var certificate: Data?
    var away: PCAway?

    static let mostBytes = 16 * 1024

    init(state: State, certificate: Data? = nil, away: PCAway? = nil) {
        self.state = state
        self.certificate = certificate
        self.away = away
    }

    /// Nil for anything that isn't whole: a yes without its certificate or without the door's own one is no yes.
    init?(_ data: Data, now: Date = Date()) {
        guard data.count <= Self.mostBytes, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let state = (o["state"] as? String).flatMap(State.init(rawValue:)) else { return nil }
        self.state = state
        guard state == .yes else { return }
        certificate = (o["certificate"] as? String).flatMap { Data(base64Encoded: $0) }
        away = PCAway(o["away"], now: now)
        guard certificate?.isEmpty == false, away?.allowed == true, away?.door != nil else { return nil }
    }
}

/// The doors that this iPhone has a key for, readable from any thread. Only of PCs that are trusted and that nobody has disconnected.
final class AwayDoors: @unchecked Sendable {
    struct Door: Equatable, Sendable {
        var certificate: Data
        /// What the PC said last. Nil: it hasn't said it.
        var address: String?
        var port: Int?
        /// The door's own certificate, 64 upper-case hex digits.
        var pin: String?
        /// The one that it takes later (`PCAway.doorNext`).
        var nextPin: String?
        /// The last try from outside went wrong, and the PC hasn't answered since.
        var isSilent = false
    }
    static let shared = AwayDoors()
    private let lock = NSLock()
    private var doors: [String: Door] = [:]

    func set(_ new: [String: Door]) { lock.withLock { doors = new } }
    func door(to pc: String?) -> Door? {
        guard let pc = CompanionPeer.normalized(pc) else { return nil }
        return lock.withLock { doors[pc] }
    }
    /// An open folder, a copy or a film has got an answer of this PC. True: the PC didn't answer before, so this is news. 401 is the answer of a
    /// PC that doesn't let this iPhone in.
    func isNews(_ status: Int, over link: CompanionLink, from pc: String?) -> Bool {
        link == .away && status != 401 && door(to: pc)?.isSilent == true
    }
}

/// Face ID, or the iPhone's code, before anything of a PC is opened from outside. It holds while the app is in front and 15 minutes longer.
/// A copy or a film that began while it was open may end after that, and only this one: everything else needs Face ID again.
final class AwayLock: @unchecked Sendable {
    enum Answer: Equatable, Sendable { case yes, no, noCode }
    /// The copy or the film for which the work of this task is done. Nil: anything else, such as a folder that somebody opens.
    @TaskLocal static var user: ObjectIdentifier?
    static let shared = AwayLock(ask: AwayLock.askThePerson)
    static let holdsBehind: Duration = .seconds(15 * 60)

    private let ask: @Sendable () async -> Answer
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var isOpen = false
    /// When the app went behind. This clock also counts while the iPhone sleeps.
    private var left: ContinuousClock.Instant?
    /// The copies and films that began while it was open.
    private var users = Set<ObjectIdentifier>()
    /// Somebody said no. Then nothing asks again by itself until the app comes back or a person taps.
    private var saidNo = false
    private var asking: Task<Answer, Never>?

    init(ask: @escaping @Sendable () async -> Answer, clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.ask = ask
        self.clock = clock
    }

    private var isOverdue: Bool { left.map { clock() - $0 >= Self.holdsBehind } ?? false }
    /// Open for everything.
    var holds: Bool { lock.withLock { isOpen && !isOverdue } }
    /// Open for the work of this task.
    var lets: Bool {
        let user = Self.user
        return lock.withLock { (isOpen && !isOverdue) || user.map(users.contains) == true }
    }

    func wentBehind() { lock.withLock { if left == nil { left = clock() } } }
    /// Also called when only iOS's own question was in front of the app. That is no coming back.
    func cameBack() {
        lock.withLock {
            guard left != nil else { return }
            if isOverdue { isOpen = false }
            left = nil
            saidNo = false
        }
    }
    func close() { lock.withLock { isOpen = false; users = [] } }

    /// A copy or a film runs from outside. One that begins when the time is over isn't taken: it needs its own yes first.
    func uses(_ who: AnyObject, _ on: Bool) {
        let id = ObjectIdentifier(who)
        lock.withLock { if !on { users.remove(id) } else if isOpen, !isOverdue { users.insert(id) } }
    }

    /// Returns when it is open for the work of this task. `byHand`: a person has tapped something that says "away from home".
    func open(byHand: Bool = false) async throws {
        if lets { return }
        let running: Task<Answer, Never>? = lock.withLock {
            // Behind, iOS shows no question.
            guard left == nil, byHand || !saidNo else { return nil }
            if let asking { return asking }
            let ask = self.ask
            let new = Task { await ask() }
            asking = new
            return new
        }
        guard let running else { throw ExplorerError(AwayWords.locked, why: .noAccess) }
        let answer = await running.value
        lock.withLock {
            asking = nil
            isOpen = isOpen || answer == .yes
            saidNo = answer != .yes
        }
        guard answer == .yes else { throw ExplorerError(answer == .noCode ? AwayWords.noCode : AwayWords.locked, why: .noAccess) }
    }
}

/// "Set up": it asks the PC every 2 seconds until somebody has chosen there. It goes on when the page is closed.
@MainActor
final class AwaySetUp: ObservableObject {
    enum State: Equatable {
        /// `saidYes`: somebody has chosen Allow, and the key is here. Only the PC's last answer is missing.
        case waiting, saidYes, done, failed(String)

        var isRunning: Bool { self == .waiting || self == .saidYes }
        var words: String {
            switch self {
            case .waiting: return AwayWords.chooseAllow
            case .saidYes: return AwayWords.saidYes
            case .done: return AwayWords.isSetUp
            case let .failed(words): return words
            }
        }
    }
    /// Says one step to the PC, at home.
    typealias Talk = @MainActor (AwayKeyStep) async throws -> AwayKeyAnswer
    static let shared = AwaySetUp()
    /// So many times without an answer, about half a minute.
    static let mostMisses = 15

    @Published private(set) var states: [String: State] = [:]
    private var running: [String: (number: String, talk: Talk, task: Task<Void, Never>)] = [:]
    /// Each tells the PC that a key is off. The next "Set up" waits for it, so that it doesn't take the new key away.
    private var ending: [String: Task<Void, Never>] = [:]
    private let trust: TrustedPCs
    private let pause: UInt64

    init(trust: TrustedPCs? = nil, pause: UInt64 = 2_000_000_000) {
        self.trust = trust ?? .shared
        self.pause = pause
    }

    @discardableResult
    func begin(_ pc: String, talk: @escaping Talk) -> Task<Void, Never>? {
        guard running[pc] == nil else { return nil }
        let number = AwayKey.newNumber()
        trust.doorKeys.keepOnly(Set(trust.records.values.compactMap(\.awayKey?.number) + running.values.map(\.number)))
        states[pc] = .waiting
        let before = ending[pc]
        let task = Task {
            await before?.value
            let end = await run(pc, number, talk)
            guard running[pc]?.number == number else { return }
            running[pc] = nil
            states[pc] = end
        }
        running[pc] = (number, talk, task)
        return task
    }

    func isRunning(_ pc: String) -> Bool { running[pc] != nil }

    /// What the page says. "Away is set up" only as long as this iPhone can use it.
    func state(of pc: String) -> State? { states[pc] == .done && !trust.hasDoor(to: pc) ? nil : states[pc] }

    /// "Cancel" while it waits, and everything that ends Away for this PC: "Turn off", "Disconnect" and "Revoke trust". The PC is told on the
    /// line that the questions went over, because a new one may not be possible any more.
    @discardableResult
    func cancel(_ pc: String) -> Task<Void, Never>? {
        // What came of the last one isn't so any more either.
        states[pc] = nil
        guard let (number, talk, task) = running.removeValue(forKey: pc) else { return nil }
        task.cancel()
        // The PC has said yes already, and the key is here. It goes as with "Turn off", whether the PC has heard the last question or not.
        // Before the yes there is no new key, and an older one stays as it is.
        let isHere = trust.records[pc]?.awayKey?.number == number
        if isHere { trust.turnOffAway(pc) }
        let end = Task {
            await task.value
            guard isHere else {
                _ = try? await talk(.cancel(number))
                return
            }
            // When this gets lost, the PC is told at the next contact at home.
            guard trust.records[pc]?.awayIsOff == true, (try? await talk(.turnOff)) != nil else { return }
            trust.awayOffWasTold(to: pc)
        }
        if isHere { ending[pc] = end }
        return end
    }

    /// The words of the last time have been read.
    func seen(_ pc: String) { if states[pc]?.isRunning != true { states[pc] = nil } }

    /// Nil: it was cancelled.
    private func run(_ pc: String, _ number: String, _ talk: Talk) async -> State? {
        let publicKey: String
        do { publicKey = try trust.doorKeys.make(number) } catch { return .failed(NXProblem.text(error, doing: .trust, at: .pc(nil))) }
        do {
            guard let answer = try await yes(from: talk, number, publicKey), !Task.isCancelled else {
                trust.doorKeys.remove(number)
                return nil
            }
            try trust.doorKeys.keep(answer.certificate, number)
            guard trust.took(AwayKey(number: number, certificate: answer.certificate, at: answer.away.heard), answer.away, of: pc) else {
                throw ExplorerError(AwayWords.tryAgain, why: .notTrusted)
            }
        } catch {
            trust.doorKeys.remove(number)
            _ = try? await talk(.cancel(number))
            return .failed(NXProblem.text(error, doing: .trust, at: .pc(nil)))
        }
        if running[pc]?.number == number { states[pc] = .saidYes }
        // Now the PC may forget the older key. It is set up when the PC itself says "done", and not before.
        for turn in 0..<Self.mostMisses {
            if turn > 0 { try? await Task.sleep(nanoseconds: pause) }
            // Somebody has ended it in the meantime.
            guard !Task.isCancelled, trust.records[pc]?.awayKey?.number == number else { return nil }
            guard let answer = try? await talk(.done(number)) else { continue }
            if answer.state == .done { return .done }
            // The PC doesn't know this key any more, so it opens nothing.
            trust.dropAwayKey(number, of: pc)
            _ = try? await talk(.cancel(number))
            return .failed(AwayWords.tryAgain)
        }
        // The key stays. The PC takes it at the first visit, or after 10 minutes, and at the next contact it says how it stands.
        return .failed(AwayWords.notSaidYet)
    }

    /// Asks until there is a yes. The same number gets the same answer, so a lost answer does no harm. Nil: cancelled.
    private func yes(from talk: Talk, _ number: String, _ publicKey: String) async throws -> (certificate: Data, away: PCAway)? {
        var step = AwayKeyStep.ask(number, key: publicKey), misses = 0
        while !Task.isCancelled {
            do {
                let answer = try await talk(step)
                misses = 0
                switch answer.state {
                case .waiting: step = .look(number)
                case .yes: if !Task.isCancelled, let certificate = answer.certificate, let away = answer.away { return (certificate, away) }
                case .no: throw ExplorerError(AwayWords.saidNo, status: 200, why: .refused)
                case .done, .unknown, .cancelled, .off: throw ExplorerError(AwayWords.tryAgain, status: 200, why: .noAnswer)
                }
            } catch {
                misses += 1
                // With a status the PC itself has said no. Everything else can be the network.
                if Task.isCancelled { break }
                if (error as? ExplorerError)?.status != nil || misses >= Self.mostMisses { throw error }
            }
            try? await Task.sleep(nanoseconds: pause)
        }
        return nil
    }
}
