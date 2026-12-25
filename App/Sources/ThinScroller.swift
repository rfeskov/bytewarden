import AppKit
import SwiftUI

/// The app's own slim scroll bar, in place of the system scroller (which is wide and always shown with a mouse or
/// "Show scroll bars: Always"). A thin rounded thumb at the trailing edge, shown only while the pointer is over the
/// scroll view or while it scrolls; it can be dragged.
///
/// The thumb is a plain AppKit layer moved by the clip view's own scroll notifications, not a SwiftUI view: any view
/// that re-renders in every scroll frame makes SwiftUI rebuild the window's whole display list, which measured at
/// ~13 ms a frame on the codes page (`--bench-codes`). Only the rare chrome changes (hover, widen, drag) cross into
/// SwiftUI, through `ThumbChrome`.
struct ThinScroller: ViewModifier {
    @State private var nativeDriver = NativeScrollDriver()
    @State private var chrome = ThumbChrome()

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.never)
            .background { NativeScrollProbe(driver: nativeDriver) }
            .onScrollPhaseChange { _, phase in chrome.scrolling = phase.isScrolling }
            .overlay(alignment: .topTrailing) {
                // Only the thumb is hit-testable. A full-size overlay would swallow clicks on the rows.
                ThumbHost(chrome: chrome, driver: nativeDriver)
                    .frame(width: 16)
            }
    }
}

/// The thumb's appearance, changed only rarely (a few times per gesture): shown while the pointer is over the scroll
/// view, while it scrolls, or while the thumb is dragged; widened on its own hover or drag. Placement is *not* here —
/// it changes every frame and lives entirely in the layer.
@MainActor @Observable
final class ThumbChrome {
    var hovering = false
    var scrolling = false
    var dragging = false
    var thumbHover = false

    /// `thumbHover` keeps the thumb steady while the pointer is on its strip: hiding it there would hand the pointer
    /// back to the content, whose hover then shows it again — a show/hide loop that reads as blinking.
    var visible: Bool { hovering || scrolling || dragging || thumbHover }
    var widened: Bool { thumbHover || dragging }
}

/// A SwiftUI wrapper so the chrome's rare changes reach the layer view; the per-frame scroll position never does.
private struct ThumbHost: View {
    let chrome: ThumbChrome
    let driver: NativeScrollDriver
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Reading the chrome here is what lets its changes through to the representable's update.
        ThumbTrack(driver: driver, dark: scheme == .dark, visible: chrome.visible, widened: chrome.widened,
                   chrome: chrome)
    }
}

private struct ThumbTrack: NSViewRepresentable {
    let driver: NativeScrollDriver
    let dark: Bool
    let visible: Bool
    let widened: Bool
    let chrome: ThumbChrome

    func makeNSView(context: Context) -> TrackView {
        let view = TrackView(driver: driver)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: TrackView, context: Context) { apply(to: view) }

    private func apply(to view: TrackView) {
        view.chrome = chrome
        view.dark = dark
        view.refreshChrome()
    }

    /// Draws the capsule and follows the scroll position by itself, one layer write per scroll notification.
    final class TrackView: NSView {
        private let driver: NativeScrollDriver
        weak var chrome: ThumbChrome?
        var dark = false

        private let capsule = CAShapeLayer()
        private var observing = false
        private var link: CADisplayLink?
        private var syncProxy: SyncProxy?

        init(driver: NativeScrollDriver) {
            self.driver = driver
            super.init(frame: .zero)
            wantsLayer = true
            capsule.fillColor = NSColor.black.cgColor // recoloured per appearance in `refreshChrome`
            capsule.opacity = 0
            // A frame change animates through the "bounds" and "position" actions: both off, so the thumb follows
            // the content in place; only the chrome (opacity, via a transaction in `refreshChrome`) fades.
            capsule.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(),
                               "isHidden": NSNull()]
            layer?.addSublayer(capsule)
        }

        required init?(coder: NSCoder) { fatalError("no xibs") }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        override func layout() {
            super.layout()
            attach()
            if chrome?.visible ?? false { startSyncing() } // a start that waited for the window
            refreshFrame()
        }

        /// Finds the native scroll view once (through the probe, as `NativeScrollDriver` does) and follows its clip
        /// view's scroll position and its document's size. The pane's hover is tracked here too — in AppKit, not
        /// SwiftUI: `.onHover` only fires on boundary crossings, so a page that appeared under a still pointer never
        /// learned the pointer was over it, and its thumb stayed hidden until the pointer actually left and returned.
        private func attach() {
            guard !observing, let scroll = driver.resolve(), let document = scroll.documentView else { return }
            observing = true
            // The system scroller turns these on for its own sake. SwiftUI's own scrolling may not move the clip
            // view every frame, so alongside the notifications a display link re-checks while the thumb shows.
            scroll.contentView.postsBoundsChangedNotifications = true
            document.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(scrollChanged), name: NSView.boundsDidChangeNotification,
                               object: scroll.contentView)
            center.addObserver(self, selector: #selector(scrollChanged), name: NSView.frameDidChangeNotification,
                               object: document)
            let paneArea = NSTrackingArea(rect: .zero,
                                          options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                          owner: self, userInfo: [Self.paneHover: true])
            scroll.contentView.addTrackingArea(paneArea)
            paneTracking = paneArea
        }

        private static let paneHover: Int = 1
        private static let stripHover: Int = 2
        private var paneTracking: NSTrackingArea?

        @objc private func scrollChanged() { refreshFrame() }

        /// While the thumb shows, a display link re-syncs it every frame: SwiftUI can scroll by other means than
        /// clip-view bounds (then no notification comes), and a stale thumb jumping under a still pointer reads as
        /// blinking. The link only reads AppKit state and writes the layer, and stops when the thumb hides (it also
        /// rests on its own while the window is not on screen).
        private func startSyncing() {
            guard link == nil, let window else { return }
            let proxy = SyncProxy(view: self)
            link = window.displayLink(target: proxy, selector: #selector(SyncProxy.frame))
            syncProxy = proxy
        }

        private func stopSyncing() {
            link?.invalidate()
            link = nil
            syncProxy = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopSyncing() }
        }

        private final class SyncProxy: NSObject {
            weak var view: TrackView?
            init(view: TrackView) { self.view = view }
            @objc func frame() { view?.refreshFrame() }
        }

        /// Called on every scroll notification and display-link tick: geometry math and one layer write, no SwiftUI
        /// involved.
        func refreshFrame() {
            guard window != nil, let scroll = driver.resolve(), let document = scroll.documentView else { return }
            let container = scroll.contentView.bounds.height
            let content = document.frame.height
            guard content > container + 1 else { capsule.isHidden = true; return }
            capsule.isHidden = false
            let track = bounds.height - 12
            let height = max(36, track * (container / content))
            let maxOffset = max(content - container, 1)
            let offset = scroll.contentView.bounds.origin.y + scroll.contentInsets.top
            let progress = min(max(offset / maxOffset, 0), 1)
            let width: CGFloat = chrome?.widened ?? false ? 7 : 5
            // Bottom-up view space: the track starts 6 pt below the top edge and runs down the trailing edge.
            let y = bounds.height - 6 - height - (track - height) * progress
            let rect = CGRect(x: bounds.width - width - 3, y: y, width: width, height: height)
            guard rect != capsule.frame else { return }
            capsule.frame = rect
            capsule.path = CGPath(roundedRect: CGRect(origin: .zero, size: rect.size),
                                  cornerWidth: width / 2, cornerHeight: width / 2, transform: nil)
        }

        /// The rare chrome changes: colour, widen, fade.
        func refreshChrome() {
            let widened = chrome?.widened ?? false
            let ink = dark ? 0.45 : 0.35
            let quiet = dark ? 0.28 : 0.22
            capsule.fillColor = NSColor.labelColor.withAlphaComponent(widened ? ink : quiet).cgColor
            let shown = chrome?.visible ?? false
            shown ? startSyncing() : stopSyncing()
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            capsule.opacity = shown ? 1 : 0
            CATransaction.commit()
            refreshFrame() // the width and colour depend on `widened`
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                      owner: self, userInfo: [Self.stripHover: true])
            addTrackingArea(area)
        }

        override func mouseEntered(with event: NSEvent) { hover(event, true) }
        override func mouseExited(with event: NSEvent) { hover(event, false) }

        private func hover(_ event: NSEvent, _ inside: Bool) {
            if event.trackingArea?.userInfo?.keys.contains(Self.paneHover) == true {
                chrome?.hovering = inside
            } else {
                chrome?.thumbHover = inside
            }
        }

        private var grabY: CGFloat = 0
        private var grabProgress: CGFloat = 0

        /// A press on the thumb starts the drag even when the window is not the active one.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            chrome?.dragging = true
            grabY = event.locationInWindow.y
            grabProgress = progress()
        }

        // Measured in window space: the thumb moves under the pointer, so its own space would cancel the drag out.
        override func mouseDragged(with event: NSEvent) {
            guard let scroll = driver.resolve(), let document = scroll.documentView else { return }
            let track = bounds.height - 12
            let thumbHeight = max(36, track * (scroll.contentView.bounds.height / max(document.frame.height, 1)))
            let delta = (grabY - event.locationInWindow.y) / max(track - thumbHeight, 1)
            driver.scroll(to: min(max(grabProgress + delta, 0), 1))
        }

        override func mouseUp(with event: NSEvent) { chrome?.dragging = false }

        private func progress() -> CGFloat {
            guard let scroll = driver.resolve(), let document = scroll.documentView else { return 0 }
            let maxOffset = max(document.frame.height - scroll.contentView.bounds.height, 1)
            let offset = scroll.contentView.bounds.origin.y + scroll.contentInsets.top
            return min(max(offset / maxOffset, 0), 1)
        }

        /// Only the thumb takes clicks, and only while it is showing.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard (chrome?.visible ?? false), !isHiddenOrHasHiddenAncestor, point.x > bounds.width - 16 else { return nil }
            return super.hitTest(point)
        }
    }
}

extension View {
    /// Hides the system scroller and shows the app's slim one on hover or while scrolling.
    func thinScroller() -> some View { modifier(ThinScroller()) }
}

/// Resolve the native scroll view belonging to this modifier, without intercepting pointer events.
@MainActor private final class NativeScrollDriver {
    weak var probe: NSView?
    weak private var cached: NSScrollView?

    /// The scroll view this modifier was attached to, found once and remembered.
    func resolve() -> NSScrollView? {
        if let cached, cached.window != nil { return cached }
        guard let probe else { return nil }
        var ancestor: NSView? = probe
        while let view = ancestor {
            if let native = view as? NSScrollView { cached = native; return native }
            // The background is often a sibling of the Form's scroll view, not its descendant.
            let candidates = scrollViews(in: view).filter { native in
                let frame = native.convert(native.bounds, to: probe)
                let overlap = frame.intersection(probe.bounds)
                let area = min(frame.width * frame.height, probe.bounds.width * probe.bounds.height)
                return area > 0 && !overlap.isNull && overlap.width * overlap.height >= area * 0.5
            }
            if candidates.count == 1 { cached = candidates[0]; return candidates[0] }
            if candidates.count > 1 { return nil }
            ancestor = view.superview
        }
        return nil
    }

    func scroll(to progress: CGFloat) -> Bool {
        guard let scroll = resolve(), let document = scroll.documentView else { return false }
        let clip = scroll.contentView
        let minimum = -scroll.contentInsets.top
        let maximum = max(minimum, document.frame.height - clip.bounds.height + scroll.contentInsets.bottom)
        let fraction = document.isFlipped ? progress : 1 - progress
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: minimum + (maximum - minimum) * fraction))
        scroll.reflectScrolledClipView(clip)
        return true
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap { scrollViews(in: $0) }
    }
}

private struct NativeScrollProbe: NSViewRepresentable {
    let driver: NativeScrollDriver
    func makeNSView(context: Context) -> NSView {
        let view = Probe()
        driver.probe = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { driver.probe = view }
    private final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
