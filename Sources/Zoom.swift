import SwiftUI
import UIKit

// MARK: - Full-screen viewer

/// The translated screenshot full screen: pinch to zoom, drag to move,
/// double-tap to zoom in or out, tap a line for its details.
struct ZoomViewer: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let image: UIImage
    @State private var showOriginal = false
    @State private var selected: TextBlock?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color.goldLight)
                        .frame(width: 40, height: 40)
                        .background(Color.panel, in: Circle())
                }
                .accessibilityLabel("Close")
                Picker("View", selection: $showOriginal) {
                    Text("Translated").tag(false)
                    Text("Original").tag(true)
                }
                .pickerStyle(.segmented)
                if let share = state.shareImage {
                    ShareLink(item: Image(uiImage: share),
                              preview: SharePreview("Roshe Lens translation", image: Image(uiImage: share))) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.goldLight)
                            .frame(width: 40, height: 40)
                            .background(Color.panel, in: Circle())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            ZoomView(aspect: image.size.height / max(image.size.width, 1)) {
                OverlayView(image: image, blocks: state.blocks, showOriginal: showOriginal) { selected = $0 }
            }

            Text("Pinch to zoom · double-tap to zoom in or out · tap a line for details")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.vertical, 8)
                .padding(.horizontal, 14)
        }
        .background(Color.black.ignoresSafeArea())
        .tint(.gold)
        .sheet(item: $selected) { b in
            DetailSheet(block: b)
        }
    }
}

// MARK: - Zoomable container

/// Wraps any SwiftUI view in a UIScrollView so it zooms and pans like Photos.
struct ZoomView<Content: View>: UIViewRepresentable {
    /// Content height divided by width.
    let aspect: CGFloat
    let content: Content

    init(aspect: CGFloat, @ViewBuilder content: () -> Content) {
        self.aspect = aspect
        self.content = content()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ZoomScrollView {
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        let sv = ZoomScrollView(hostView: host.view)
        sv.aspect = aspect
        sv.delegate = context.coordinator
        context.coordinator.host = host
        context.coordinator.scrollView = sv

        let doubleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        sv.addGestureRecognizer(doubleTap)
        return sv
    }

    func updateUIView(_ sv: ZoomScrollView, context: Context) {
        context.coordinator.host?.rootView = content
        if sv.aspect != aspect {
            sv.aspect = aspect
            sv.setNeedsLayout()
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var host: UIHostingController<Content>?
        weak var scrollView: ZoomScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { host?.view }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ZoomScrollView)?.centerContent()
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            // Lay the picture out again at its new size, so text is redrawn sharp
            // instead of being a stretched, blurry copy.
            (scrollView as? ZoomScrollView)?.rebaseZoom()
        }

        @objc func doubleTapped(_ g: UITapGestureRecognizer) {
            guard let sv = scrollView, let v = host?.view else { return }
            if sv.isZoomedIn {
                sv.setZoomScale(sv.minimumZoomScale, animated: true)
            } else {
                let point = g.location(in: v)
                let scale: CGFloat = 2.8
                let size = CGSize(width: sv.bounds.width / scale, height: sv.bounds.height / scale)
                sv.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
            }
        }
    }
}

final class ZoomScrollView: UIScrollView {
    let hostView: UIView
    var aspect: CGFloat = 1
    private var laidOutFor: CGSize = .zero

    init(hostView: UIView) {
        self.hostView = hostView
        super.init(frame: .zero)
        minimumZoomScale = 1
        maximumZoomScale = 6
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        addSubview(hostView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var fitSize: CGSize = .zero
    let maxZoom: CGFloat = 6

    var isZoomedIn: Bool { hostView.frame.width > fitSize.width + 1 }

    override func layoutSubviews() {
        super.layoutSubviews()
        let key = CGSize(width: bounds.width, height: bounds.height * 1000 + aspect)
        if key != laidOutFor, bounds.width > 0, bounds.height > 0 {
            laidOutFor = key
            resetToFit()
        }
        centerContent()
    }

    /// Fit the whole screenshot on screen.
    func resetToFit() {
        hostView.transform = .identity
        zoomScale = 1
        let w = min(bounds.width, bounds.height / aspect)
        fitSize = CGSize(width: w, height: w * aspect)
        hostView.frame = CGRect(origin: .zero, size: fitSize)
        contentSize = fitSize
        minimumZoomScale = 1
        maximumZoomScale = maxZoom
        contentOffset = .zero
        centerContent()
    }

    /// After a pinch ends, make the zoomed size the real size of the picture,
    /// so SwiftUI draws it again at full sharpness.
    func rebaseZoom() {
        guard fitSize.width > 0 else { return }
        let size = hostView.frame.size
        let offset = contentOffset
        hostView.transform = .identity
        hostView.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        let current = size.width / fitSize.width
        minimumZoomScale = 1 / current
        maximumZoomScale = maxZoom / current
        zoomScale = 1
        contentOffset = offset
        centerContent()
    }

    /// Keeps the picture in the middle when it is smaller than the screen.
    func centerContent() {
        let dx = max(0, (bounds.width - contentSize.width) / 2)
        let dy = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }
}
