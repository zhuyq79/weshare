import Foundation

/// Overall progress of a batch of transfers, counted in files. The size of a
/// queued Photos item is unknown until it is exported right before sending,
/// so a batch cannot be measured in bytes. Files in flight contribute their
/// own fraction, which keeps the bar moving during a large video.
public struct BatchProgress: Equatable, Sendable {
    /// Files in the batch. Cancelled ones are not counted.
    public var total = 0
    public var succeeded = 0
    public var failed = 0
    /// Sum of the fractions (0...1 each) of the files being sent right now.
    public var inFlightWork = 0.0
    /// Seconds the batch has spent transferring.
    public var elapsed: TimeInterval = 0

    public init() {}

    public var finished: Int { succeeded + failed }

    public var isComplete: Bool { finished >= total }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, work / Double(total))
    }

    /// Seconds left at the average pace so far. Nil until that pace means
    /// something: a few files (or 5% of a small batch) and ten seconds in.
    public var secondsRemaining: TimeInterval? {
        guard !isComplete, elapsed >= 10, work > 0, work >= min(3, 0.05 * Double(total)) else { return nil }
        return elapsed * (Double(total) - work) / work
    }

    /// Files' worth of work done, including the sent part of files in flight.
    private var work: Double { Double(finished) + inFlightWork }
}

public enum TimeLeft {
    /// "about 12 min left". Deliberately coarse: the estimate behind it is.
    public static func text(seconds: TimeInterval) -> String {
        guard seconds >= 60 else { return "less than a minute left" }
        let minutes = Int((seconds / 60).rounded())
        guard minutes >= 60 else { return "about \(minutes) min left" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "about \(hours) hr left" : "about \(hours) hr \(rest) min left"
    }
}

/// Measures time spent working: the span between `pause` and `resume` is
/// left out. Used so the hours an app spends suspended in the background do
/// not count as slow progress.
public struct ActiveStopwatch: Equatable, Sendable {
    private var startedAt: Date
    private var pausedAt: Date?

    public init(startedAt: Date, paused: Bool = false) {
        self.startedAt = startedAt
        pausedAt = paused ? startedAt : nil
    }

    public mutating func pause(at now: Date) {
        if pausedAt == nil { pausedAt = now }
    }

    public mutating func resume(at now: Date) {
        guard let paused = pausedAt else { return }
        startedAt += now.timeIntervalSince(paused)
        pausedAt = nil
    }

    public func elapsed(at now: Date) -> TimeInterval {
        (pausedAt ?? now).timeIntervalSince(startedAt)
    }
}
