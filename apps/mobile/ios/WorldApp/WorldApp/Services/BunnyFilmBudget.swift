import Foundation

/// Locked Instagram-class budgets for `BunnyFilmEngine`.
/// One table — do not retune daily. Tip deep finishes before far-ahead steals Bunny QUIC.
enum BunnyFilmBudget {
    /// Sole film path for Feed / Sparks / Hubs progressive MP4. Maze deleted.
    static var engineEnabled: Bool = true

    enum Surface: String {
        case feed
        case sparks
        case hubs
    }

    private static var physicalGB: Double {
        Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
    }

    private static var isConstrained: Bool { physicalGB < 3.6 }

    /// True while Matterya splash is covering Feed — warm a pile before enter.
    private static var splashPreload: Bool { SplashPreloadGate.isActive }

    /// Spec §4.1 light: tip + next. Fat ahead piles lag scroll.
    /// Splash preload wins over ColdOpen — enter must keep tip+neighbors claimable.
    static func ahead(for surface: Surface) -> Int {
        if splashPreload {
            switch surface {
            case .feed: return isConstrained ? 2 : 3
            case .sparks: return isConstrained ? 2 : 3
            case .hubs: return isConstrained ? 1 : 2
            }
        }
        if ColdOpenGate.isActive { return 1 }
        switch surface {
        case .sparks:
            return isConstrained ? 2 : 3
        case .feed:
            // Match Sparks: tip + next + one more already on frame 0 while scrolling.
            return isConstrained ? 2 : 3
        case .hubs:
            return isConstrained ? 1 : 2
        }
    }

    static func deepTip(for surface: Surface) -> Int {
        if splashPreload {
            return isConstrained ? 1 : 2
        }
        if ColdOpenGate.isActive { return 0 }
        switch surface {
        case .sparks, .feed:
            // Tip + immediate next both deep-buffer (instant play on enter) — Sparks parity.
            return isConstrained ? 1 : 2
        case .hubs:
            return 1
        }
    }

    /// Must fit tip + ahead + behind (+1 spare for claim/handoff overlap).
    /// Undersizing this caused permanent `warmSkip reason=cap` storms and black tips
    /// (neighbors never ready; tip thrash-evicted under prepare).
    static func maxSlots(for surface: Surface) -> Int {
        let need = 1 + ahead(for: surface) + behind + 1
        switch surface {
        case .sparks:
            return max(need, isConstrained ? 4 : 6)
        case .feed:
            return max(need, isConstrained ? 4 : 5)
        case .hubs:
            return max(need, isConstrained ? 3 : 4)
        }
    }

    /// Updated from FeedMediaPlane NWPathMonitor (cellular / constrained).
    nonisolated(unsafe) static var networkExpensive = false

    static func maxConcurrentWarms(for surface: Surface) -> Int {
        let expensive = networkExpensive
        if splashPreload {
            return expensive ? 1 : (isConstrained ? 1 : 2)
        }
        switch surface {
        case .sparks:
            return expensive ? 1 : (isConstrained ? 1 : 2)
        case .feed, .hubs:
            // Parallel tip+next — serial warm=1 left the next card cold for seconds.
            return expensive ? 1 : 2
        }
    }

    static var splashReadyTarget: Int {
        isConstrained ? 2 : 3
    }

    static var splashViewportPaintCount: Int {
        isConstrained ? 2 : 3
    }

    static var maxConcurrentWarms: Int { maxConcurrentWarms(for: .feed) }

    /// First-frame warm buffer (seconds). Keep short so readyToPlay lands under the finger.
    static var forwardBufferWarm: Double { isConstrained ? 0.30 : 0.45 }

    static var peakBitRateWarm: Double { isConstrained ? 600_000 : 900_000 }

    static var forwardBufferPlayingShort: Double { isConstrained ? 1.5 : 2.5 }

    static var forwardBufferPlayingLong: Double { isConstrained ? 6.0 : 10.0 }

    static var peakBitRatePlaying: Double { isConstrained ? 2_000_000 : 3_500_000 }

    /// Behind tip kept claimable for reverse swipe.
    static var behind: Int { 1 }
}
