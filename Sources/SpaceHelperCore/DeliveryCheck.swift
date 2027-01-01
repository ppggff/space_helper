import CoreServices
import Darwin
import Foundation

/// Confirms that an event stream still delivers. The system can disconnect a
/// client or lose events without any notice, so a small file is touched
/// regularly and its event has to come back.
final class DeliveryCheck {
    struct Policy {
        var interval: TimeInterval = 30
        var timeout: TimeInterval = 10
        /// Limit for one read of the journal. A read without an answer is repeated.
        var lookup: TimeInterval = 60
        /// A stream that still replays history is checked after this long without an event.
        var silence: TimeInterval = 300
    }

    enum Finding {
        /// The journal has the event, but the stream did not deliver it. Also
        /// reported when the system replaced its journal.
        case disconnected
        /// Two journal reads did not find the check file's event.
        case lost
        /// Close the uncertain interval at the next confirmed probe.
        case resumed
    }

    private let file: String
    private let policy: Policy
    private let touch: (String) -> Bool
    /// `confirmed` is a cursor: events up to it have reached the stream.
    /// Returns false when the finding could not be handled and has to be repeated.
    private let report: (Finding, _ confirmed: UInt64) -> Bool
    private let readJournalID: () -> String?
    private let queue = DispatchQueue(label: "space-helper.delivery-check", qos: .utility)
    private var journalID: String?
    private var replaying = false
    private var losing = false
    private var stopped = false
    private var confirmed: UInt64 = 0
    private var pending: UInt64?
    private var step: UInt64 = 0
    private var journal: FSEventsWatcher?

    init(file: String, policy: Policy, touch: @escaping (String) -> Bool = DeliveryCheck.touch,
         journalID readJournalID: @escaping () -> String? = { nil },
         report: @escaping (Finding, UInt64) -> Bool) {
        self.file = file
        self.policy = policy
        self.touch = touch
        self.report = report
        self.readJournalID = readJournalID
        journalID = readJournalID()
    }

    /// `history` is where a stream starts that replays the journal first.
    func start(history: UInt64? = nil) {
        queue.async { [self] in
            confirmed = history ?? FSEventsGetCurrentEventId()
            replaying = history != nil
            schedule(after: replaying ? policy.silence : policy.interval) { $0.send() }
        }
    }

    /// Current events only arrive after the history.
    func receivedHistory(done: Bool) {
        queue.async { [self] in
            guard replaying else { return }
            pending = nil
            replaying = !done
            if done { confirmed = FSEventsGetCurrentEventId() }
            schedule(after: done ? policy.interval : policy.silence) { $0.send() }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            advance()
        }
    }

    func received(_ eventID: UInt64) {
        queue.async { [self] in
            guard let pending, eventID > pending else { return }
            if losing { _ = report(.resumed, confirmed) }
            losing = false
            confirmed = pending
            finish()
        }
    }

    private func send() {
        if let current = readJournalID(), current != journalID {
            // Without an earlier ID there is nothing to compare with.
            if journalID == nil || handled(.disconnected) { journalID = current }
        }
        let cursor = FSEventsGetCurrentEventId()
        guard touch(file) else {
            schedule(after: policy.interval) { $0.send() }
            return
        }
        pending = cursor
        schedule(after: policy.timeout) { $0.readJournal(since: cursor) }
    }

    private func readJournal(since cursor: UInt64, isRepeated: Bool = false) {
        let folder = (file as NSString).deletingLastPathComponent
        let reader = FSEventsWatcher(paths: [folder], sinceWhen: cursor) { [weak self] events in
            guard let self else { return }
            self.queue.async {
                guard self.pending == cursor else { return }
                if events.contains(where: { $0.path == self.file && $0.eventID > cursor }) {
                    self.conclude(.disconnected)
                } else if events.contains(where: { $0.flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 }) {
                    // The journal can end just before an event that is still being written.
                    if isRepeated { self.conclude(.lost) }
                    else { self.schedule(after: self.policy.timeout) { $0.readJournal(since: cursor, isRepeated: true) } }
                }
            }
        }
        schedule(after: policy.lookup) { $0.readJournal(since: cursor, isRepeated: isRepeated) }
        journal = reader
        _ = reader.start()
    }

    private func conclude(_ finding: Finding) {
        if handled(finding), let pending { confirmed = pending }
        finish()
    }

    private func handled(_ finding: Finding) -> Bool {
        guard report(finding, confirmed) else { return false }
        losing = finding == .lost
        if finding == .disconnected { replaying = false }
        return true
    }

    private func finish() {
        pending = nil
        schedule(after: policy.interval) { $0.send() }
    }

    /// Replaces whatever was scheduled before.
    private func schedule(after delay: TimeInterval, _ body: @escaping (DeliveryCheck) -> Void) {
        advance()
        guard !stopped else { return }
        let step = step
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.step == step else { return }
            body(self)
        }
    }

    private func advance() {
        step &+= 1
        journal?.stop()
        journal = nil
    }

    static func touch(_ file: String) -> Bool {
        if utimes(file, nil) == 0 { return true }
        guard errno == ENOENT else { return false }
        _ = mkdir((file as NSString).deletingLastPathComponent, 0o700)
        let descriptor = open(file, O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return utimes(file, nil) == 0
    }
}
