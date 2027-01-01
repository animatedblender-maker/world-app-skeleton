import Foundation

/// Splash-class Bunny budgets: under glow and ~2.5s after unlock settle.
/// Cleared only from `unlockAutoplayAfterFirstPaint` — not on splash dismiss.
/// Readable from any isolation (BunnyFilmBudget statics) without hopping to MainActor.
enum SplashPreloadGate {
    private static let lock = NSLock()
    private static var active = false

    static func begin() {
        lock.lock()
        active = true
        lock.unlock()
    }

    static func clear() {
        lock.lock()
        active = false
        lock.unlock()
    }

    static var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }
}
