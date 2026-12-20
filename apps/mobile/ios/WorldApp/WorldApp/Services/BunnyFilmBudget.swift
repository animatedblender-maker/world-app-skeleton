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

    /// Spec §4.1: current > next 1 > next 2 > previous 1. Cap to pool size.
    /// Splash preload + post-enter Feed keep a deep ahead so the pile survives unlock.
    static func ahead(for surface: Surface) -> Int {
        if ColdOpenGate.isActive { return 1 }
        if splashPreload {
            switch surface {
            // Full first viewport + one peek under the finger.
            case .feed: return isConstrained ? 5 : 7
            case .sparks: return isConstrained ? 3 : 5
            case .hubs: return isConstrained ? 2 : 3
            }
        }
        switch surface {
        case .sparks, .feed:
            // Keep ready neighbors; too-wide ahead caused PlayerRemoteXPC + jetsam (SIGKILL).
            return isConstrained ? 2 : 4
        case .hubs:
            return isConstrained ? 1 : 2
        }
    }

    /// Tip + next that must reach paused frame 0 before enter.
    static func deepTip(for surface: Surface) -> Int {
        if ColdOpenGate.isActive { return 0 }
        if splashPreload {
            // Deep-preroll the whole first viewport so enter is film, not void.
            return isConstrained ? 3 : 5
        }
        switch surface {
        case .sparks, .feed, .hubs:
            return 1
        }
    }

    /// Spec §4.2: default 3 players (prev / current / next); +1 on high-end.
    /// Splash holds more so enter lands on a ready pile.
    static func maxSlots(for surface: Surface) -> Int {
        if splashPreload {
            switch surface {
            case .feed: return isConstrained ? 6 : 8
            case .sparks: return isConstrained ? 4 : 6
            case .hubs: return isConstrained ? 3 : 4
            }
        }
        switch surface {
        case .sparks, .feed:
            return isConstrained ? 4 : 7
        case .hubs:
            return isConstrained ? 2 : 3
        }
    }

    /// Updated from FeedMediaPlane NWPathMonitor (cellular / constrained).
    nonisolated(unsafe) static var networkExpensive = false

    static func maxConcurrentWarms(for surface: Surface) -> Int {
        // Cellular / expensive: serialize warms so tip frame-0 wins over soft pile.
        let expensive = networkExpensive
        if splashPreload {
            switch surface {
            case .feed: return expensive ? 1 : (isConstrained ? 2 : 4)
            case .sparks: return expensive ? 1 : (isConstrained ? 2 : 3)
            case .hubs: return 1
            }
        }
        switch surface {
        case .sparks:
            return expensive ? 1 : (isConstrained ? 2 : 3)
        case .feed, .hubs:
            return expensive || isConstrained ? 1 : 2
        }
    }

    /// Splash enter gate: entire first viewport on frame 0 before glow lifts.
    static var splashReadyTarget: Int {
        isConstrained ? 4 : 6
    }

    /// How many head cards to attach as paused layers under splash (viewport paint).
    static var splashViewportPaintCount: Int {
        isConstrained ? 4 : 6
    }

    static var maxConcurrentWarms: Int { maxConcurrentWarms(for: .feed) }

    /// First-frame warm buffer (seconds). Deepen after play.
    static var forwardBufferWarm: Double { isConstrained ? 0.45 : 0.7 }

    static var peakBitRateWarm: Double { isConstrained ? 600_000 : 900_000 }

    static var forwardBufferPlayingShort: Double { isConstrained ? 1.5 : 2.5 }

    static var forwardBufferPlayingLong: Double { isConstrained ? 6.0 : 10.0 }

    static var peakBitRatePlaying: Double { isConstrained ? 2_000_000 : 3_500_000 }

    /// Behind tip kept claimable for reverse swipe.
    static var behind: Int { 1 }
}
