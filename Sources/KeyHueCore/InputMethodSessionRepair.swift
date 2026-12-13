import Foundation

/// An external TIS selection does not open an input method session in a client
/// that has none yet (ADR 0061). After KeyHue itself selects one of its modes, the
/// server acknowledges the activation or mode callback. Without that within the
/// window, the user's own previous-source shortcut is pressed twice: the client's
/// in-process selection opens the session. Verify the final source and restore the
/// target once if the client's delayed selection changed the shortcut history (ADR 0093).
///
/// One attempt per selection. An app that still does not acknowledge is not
/// repaired again for a while, so a front app without a text input context never
/// flashes the shortcut on every switch. Typing or clicking before the window ends
/// postpones the attempt until the user pauses (ADR 0070).
@MainActor
public final class InputMethodSessionRepair {
    public enum Outcome: Equatable, Sendable {
        /// The server confirmed the selection; nothing was pressed.
        case acknowledged
        /// Pressed, then the server confirmed the selection.
        case repaired
        /// Pressed, still no confirmation. The app is not repaired again.
        case unrepaired
        /// Not pressed: shortcut or permission unavailable, or the front app changed.
        case skipped
    }

    public static let acknowledgementTimeout: TimeInterval = 0.25
    public static let pressInterval: TimeInterval = 0.05
    /// How long an app that stayed silent after both presses is left alone (ADR 0070).
    public static let unrepairedRetryInterval: TimeInterval = 600

    public enum Trigger { case selection, activation, firstLetter }

    private struct Pending {
        let target: String
        let context: AnyHashable
        let trigger: Trigger
        var acknowledged = false
    }

    private let scheduler: Scheduling
    private let canRepair: () -> Bool
    private let currentContext: () -> AnyHashable?
    private let pressShortcut: () -> Bool
    private let currentSourceID: () -> String?
    private let selectSource: (String) -> Bool
    private var pending: Pending?
    private var generation = 0
    private var activation = 0
    private var awaitingKeyIn: AnyHashable?
    /// App → exclusion token; a later exclusion of the same app outlives an earlier expiry.
    private var unrepairedContexts: [AnyHashable: Int] = [:]
    private var exclusionCount = 0
    /// Source notifications during a repair report the intermediate source; ignore them.
    public private(set) var isRepairing = false
    public var onRepairStarted: ((Trigger) -> Void)?
    public var onFinished: ((Outcome) -> Void)?

    public init(scheduler: Scheduling, canRepair: @escaping () -> Bool,
                currentContext: @escaping () -> AnyHashable?, pressShortcut: @escaping () -> Bool,
                currentSourceID: @escaping () -> String?, selectSource: @escaping (String) -> Bool) {
        self.scheduler = scheduler
        self.canRepair = canRepair
        self.currentContext = currentContext
        self.pressShortcut = pressShortcut
        self.currentSourceID = currentSourceID
        self.selectSource = selectSource
    }

    /// Invalidate the old request even if the user returns to the same PID before
    /// its timer fires. Ghostty can return with Hangul already selected, so no
    /// selection will start a session check. Allow for a late activation (269 ms
    /// in the Dec 13 trace) plus the server's confirmation delay.
    public func appActivated(watchHangulIn context: AnyHashable?) {
        activation += 1
        awaitingKeyIn = nil
        if isRepairing { finish(.skipped) } else { cancel() }
        guard let context, currentContext() == context, unrepairedContexts[context] == nil else { return }
        awaitingKeyIn = context
        let token = activation
        scheduler.schedule(after: 5) { [weak self] in
            guard let self, self.activation == token else { return }
            self.awaitingKeyIn = nil
        }
        guard currentSourceID() == InputMethodIntegration.hangulID else { return }
        pending = Pending(target: InputMethodIntegration.hangulID, context: context, trigger: .activation)
        startWindow()
    }

    public func cancelTerminalWatch() {
        awaitingKeyIn = nil
        if !isRepairing, let pending, pending.trigger != .selection { cancel() }
    }

    /// Invoke after KeyHue's own successful selection, with the source current before it.
    public func selected(sourceID: String, previousID: String?) {
        guard !isRepairing else { return }
        guard InputMethodIntegration.isMode(sourceID),
              previousID != sourceID, let context = currentContext(),
              unrepairedContexts[context] == nil else {
            cancel()
            return
        }
        pending = Pending(target: sourceID, context: context, trigger: .selection)
        startWindow()
    }

    /// A session of the front app confirmed `modeID` (ADR 0062, 0070).
    public func acknowledged(modeID: String, keyDelivered: Bool = false) {
        // The front app has an input method session after all; a past silence no longer applies.
        guard let context = currentContext() else { return }
        unrepairedContexts[context] = nil
        // The IMK reply can beat our listen-only keyboard tap to the main queue.
        if keyDelivered, modeID == InputMethodIntegration.hangulID, awaitingKeyIn == context {
            awaitingKeyIn = nil
        }
        guard var current = pending, current.target == modeID, context == current.context else { return }
        if isRepairing {
            current.acknowledged = true
            pending = current
            return
        }
        guard current.trigger != .firstLetter || keyDelivered else { return }
        cancel()
        onFinished?(.acknowledged)
    }

    /// A key or click by the user. Pressing the shortcut now could interleave with
    /// typing, so the window restarts. Keys typed without a session stay raw; the
    /// repair still runs once the user pauses (ADR 0070).
    public func interaction(isLetter: Bool = false) {
        guard !isRepairing else { return }
        if isLetter, let context = awaitingKeyIn, currentContext() == context,
           currentSourceID() == InputMethodIntegration.hangulID {
            // A mode callback alone does not prove Ghostty routed its keys to IMK.
            awaitingKeyIn = nil
            pending = Pending(target: InputMethodIntegration.hangulID, context: context, trigger: .firstLetter)
        }
        guard pending != nil else { return }
        startWindow()
    }

    /// Server restart or reinstall: earlier silences say nothing about the new server.
    public func forgetUnrepairedApps() {
        unrepairedContexts.removeAll()
    }

    private func startWindow() {
        generation += 1
        let request = generation
        let delay = pending?.trigger == .activation ? 0.5 : Self.acknowledgementTimeout
        scheduler.schedule(after: delay) { [weak self] in
            self?.windowEnded(request)
        }
    }

    private func exclude(_ context: AnyHashable) {
        exclusionCount += 1
        let token = exclusionCount
        unrepairedContexts[context] = token
        scheduler.schedule(after: Self.unrepairedRetryInterval) { [weak self] in
            guard let self, self.unrepairedContexts[context] == token else { return }
            self.unrepairedContexts[context] = nil
        }
    }

    private func cancel() {
        generation += 1
        pending = nil
    }

    private func windowEnded(_ request: Int) {
        guard request == generation, let current = pending else { return }
        guard currentContext() == current.context,
              current.trigger == .selection || currentSourceID() == current.target, canRepair() else {
            cancel()
            onFinished?(.skipped)
            return
        }
        awaitingKeyIn = nil
        isRepairing = true
        onRepairStarted?(current.trigger)
        guard pressShortcut() else { return finish(.skipped) }
        scheduler.schedule(after: Self.pressInterval) { [weak self] in
            guard let self, request == self.generation else { return }
            guard self.currentContext() == current.context, self.canRepair() else { return self.finish(.skipped) }
            // Return through the client's own switching shortcut, then verify the result.
            _ = self.pressShortcut()
            self.checkAfterShortcuts(request, mayRestore: true)
        }
    }

    private func checkAfterShortcuts(_ request: Int, mayRestore: Bool) {
        scheduler.schedule(after: Self.acknowledgementTimeout) { [weak self] in
            guard let self, request == self.generation, var current = self.pending else { return }
            guard self.currentContext() == current.context else { return self.finish(.skipped) }
            // A client's delayed restoration can change the previous-source history
            // between presses. Two presses alone do not guarantee the target (KakaoTalk,
            // 2026-10-21: Hangul repair ended on ABC). Restore once, then verify again.
            if self.currentSourceID() != current.target {
                if mayRestore, self.canRepair() {
                    current.acknowledged = false
                    self.pending = current
                    if self.selectSource(current.target) {
                        self.checkAfterShortcuts(request, mayRestore: false)
                        return
                    }
                }
                self.exclude(current.context)
                self.finish(.unrepaired)
            } else if current.acknowledged {
                self.finish(.repaired)
            } else {
                self.exclude(current.context)
                self.finish(.unrepaired)
            }
        }
    }

    private func finish(_ outcome: Outcome) {
        isRepairing = false
        cancel()
        onFinished?(outcome)
    }
}
