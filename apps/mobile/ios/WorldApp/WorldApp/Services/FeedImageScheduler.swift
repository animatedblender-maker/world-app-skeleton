import Foundation
import UIKit

/// Priority decode/download queue for Home Feed photos.
///
/// Unlike fire-and-forget `Task.detached` storms, this scheduler:
/// - ranks **visible > next > ahead > far**
/// - caps concurrency (higher than the global ImageCache gate for feed)
/// - drops stale work when the finger moves (generation / keep-set)
/// - posts `.feedImageDidDecode` so cells paint the instant bytes hit memory
///
/// This is the missing half of Feed Media Plane v2 — Plane decides *what*,
/// Scheduler decides *order and cancel*.
actor FeedImageScheduler {
    static let shared = FeedImageScheduler()

    enum Priority: Int, Comparable {
        case far = 0
        case ahead = 1
        case next = 2
        case visible = 3

        static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct Job: Equatable {
        let url: URL
        let identity: String
        let maxPixelSize: CGFloat
        var priority: Priority
        let generation: UInt64
    }

    private var queue: [Job] = []
    private var inflightIdentities = Set<String>()
    private var active = 0
    private let maxConcurrent = 8
    private var generation: UInt64 = 0
    /// Identities we still care about (near-viewport). Others are cancelled when dequeued.
    private var keepIdentities = Set<String>()

    func bumpGeneration() {
        generation &+= 1
        // Drop far work from previous finger position.
        queue.removeAll { $0.priority <= .ahead }
    }

    func currentGeneration() -> UInt64 { generation }

    /// Replace the keep-set and enqueue jobs. Higher priority wins if already queued.
    func schedule(
        urls: [URL],
        maxPixelSize: CGFloat,
        priority: Priority,
        keepIdentities: Set<String>? = nil
    ) {
        if let keep = keepIdentities {
            self.keepIdentities = keep
            queue.removeAll { job in
                !keep.contains(job.identity) && job.priority < .visible
            }
        }
        let gen = generation
        for url in urls {
            let identity = ImageCache.stableIdentityPublic(for: url)
            if ImageCache.shared.imageIfCached(for: url, maxPixelSize: maxPixelSize) != nil {
                continue
            }
            if inflightIdentities.contains(identity) { continue }
            if let idx = queue.firstIndex(where: { $0.identity == identity }) {
                if priority > queue[idx].priority {
                    queue[idx].priority = priority
                }
                continue
            }
            queue.append(
                Job(
                    url: url,
                    identity: identity,
                    maxPixelSize: maxPixelSize,
                    priority: priority,
                    generation: gen
                )
            )
        }
        queue.sort { $0.priority > $1.priority }
        pump()
    }

    private func pump() {
        while active < maxConcurrent, !queue.isEmpty {
            // Prefer highest priority; skip stale gen / outside keep-set.
            queue.sort { $0.priority > $1.priority }
            guard let job = queue.first else { return }
            queue.removeFirst()
            if job.generation != generation, job.priority < .visible {
                continue
            }
            if !keepIdentities.isEmpty,
               !keepIdentities.contains(job.identity),
               job.priority < .next {
                continue
            }
            if inflightIdentities.contains(job.identity) { continue }
            inflightIdentities.insert(job.identity)
            active += 1
            let url = job.url
            let pixels = job.maxPixelSize
            let identity = job.identity
            Task.detached(priority: job.priority == .visible ? .userInitiated : .utility) {
                let image = await ImageCache.shared.image(for: url, maxPixelSize: pixels)
                await FeedImageScheduler.shared.jobFinished(identity: identity)
                if image != nil {
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .feedImageDidDecode,
                            object: nil,
                            userInfo: [
                                "identity": identity,
                                "url": url.absoluteString,
                                "pixels": Int(pixels),
                            ]
                        )
                    }
                }
            }
        }
    }

    private func jobFinished(identity: String) {
        inflightIdentities.remove(identity)
        active = max(0, active - 1)
        pump()
    }
}

extension Notification.Name {
    static let feedImageDidDecode = Notification.Name("matterya.feedImageDidDecode")
}
