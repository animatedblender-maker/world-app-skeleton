import SwiftUI

/// Eager ±1 gallery — neighbors stay mounted; pages use FeedInstantPhoto.
struct MatteryaImageGallery: View {
    let urls: [URL]
    var maxPixelSize: CGFloat = 540
    var onZoomingChanged: ((Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onTapPage: ((Int) -> Void)? = nil

    @State private var page = 0
    @State private var dragX: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            ZStack(alignment: .bottom) {
                ZStack {
                    ForEach(eagerIndices, id: \.self) { index in
                        FeedInstantPhoto(
                            url: urls[index],
                            maxPixelSize: maxPixelSize,
                            contentMode: .fit,
                            placeholder: AnyView(gallerySkeleton),
                            onZoomingChanged: { zooming in
                                onZoomingChanged?(zooming)
                            },
                            onTap: {
                                if let onTapPage { onTapPage(index) }
                                else { onTap?() }
                            }
                        )
                        .frame(width: w)
                        .offset(x: CGFloat(index - page) * w + dragX)
                        .allowsHitTesting(index == page)
                    }
                }
                .frame(width: w, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(pageDrag(width: w))
                .onAppear { warmNeighbors(around: page) }
                .onChange(of: page) { _, newPage in warmNeighbors(around: newPage) }

                if urls.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(0..<urls.count, id: \.self) { index in
                            Circle()
                                .fill(index == page ? Theme.ink : Theme.ink.opacity(0.28))
                                .frame(width: index == page ? 7 : 5, height: index == page ? 7 : 5)
                                .animation(.easeOut(duration: 0.18), value: page)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Theme.border.opacity(0.6), lineWidth: 0.5))
                    .padding(.bottom, 10)

                    Text("\(page + 1)/\(urls.count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.surface)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.ink.opacity(0.55), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var eagerIndices: [Int] {
        guard !urls.isEmpty else { return [] }
        var set = Set<Int>([0, page])
        for o in [-1, 1] {
            let i = page + o
            if urls.indices.contains(i) { set.insert(i) }
        }
        return set.sorted()
    }

    private func pageDrag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                dragX = value.translation.width
            }
            .onEnded { value in
                let predicted = value.predictedEndTranslation.width
                let delta = abs(predicted) > abs(value.translation.width)
                    ? predicted : value.translation.width
                var next = page
                if delta < -width * 0.22, page < urls.count - 1 { next = page + 1 }
                else if delta > width * 0.22, page > 0 { next = page - 1 }
                withAnimation(.interpolatingSpring(stiffness: 280, damping: 32)) {
                    page = next
                    dragX = 0
                }
            }
    }

    private var gallerySkeleton: some View {
        Rectangle()
            .fill(Theme.canvasMuted)
            .overlay {
                ProgressView()
                    .tint(Theme.inkMuted)
                    .scaleEffect(0.85)
            }
    }

    private func warmNeighbors(around index: Int) {
        var batch: [URL] = []
        for offset in [-1, 0, 1, 2] {
            let i = index + offset
            guard urls.indices.contains(i) else { continue }
            batch.append(urls[i])
        }
        Task {
            await FeedImageScheduler.shared.schedule(
                urls: batch,
                maxPixelSize: maxPixelSize,
                priority: .visible
            )
        }
    }
}
