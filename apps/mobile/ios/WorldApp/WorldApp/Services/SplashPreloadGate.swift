import Foundation

/// Active while Matterya splash covers Feed — deep warm before enter.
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
