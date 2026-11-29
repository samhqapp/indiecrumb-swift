import SwiftUI

/// Fades scroll content into whatever sits behind it over 20 pt at each edge with more content past it, and is
/// gone at the end. A mask: paint only, no layout or hit-test change.
enum ScrollEdgeFadeDepth { static let points: CGFloat = 20 }

extension View {
    /// Apply to a ScrollView, List or Form. Before iOS 18 and macOS 15 the content shows without a fade.
    func scrollEdgeFade() -> some View {
        modifier(ScrollEdgeFadeModifier())
    }
}

struct ScrollEdgeFadeModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        // A macOS Form reports no scroll geometry, so every macOS scroll view gets the AppKit fade on its NSScrollView.
        content.background(ScrollViewFinder())
        #else
        if #available(iOS 18, *) { content.modifier(ScrollEdgeFadeMask()) } else { content }
        #endif
    }
}

#if os(macOS)
/// Sits behind the scroll view at its exact frame and installs the fade on the NSScrollView with that frame.
private struct ScrollViewFinder: NSViewRepresentable {
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) { view.attach() }

    final class Finder: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        override func layout() { super.layout(); attach() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func attach() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let root = self.window?.contentView else { return }
                if let scroll = Self.find(in: root, rect: self.convert(self.bounds, to: nil)) { ScrollEdgeFade.install(on: scroll) }
            }
        }

        static func find(in view: NSView, rect: NSRect) -> NSScrollView? {
            for child in view.subviews {
                if let scroll = child as? NSScrollView {
                    let r = scroll.convert(scroll.bounds, to: nil)
                    if abs(r.minX - rect.minX) < 2, abs(r.minY - rect.minY) < 2, abs(r.width - rect.width) < 2,
                       abs(r.height - rect.height) < 2 { return scroll }
                }
                if let found = find(in: child, rect: rect) { return found }
            }
            return nil
        }
    }
}
#endif

@available(iOS 18, macOS 15, *)
private struct ScrollEdgeFadeMask: ViewModifier {
    struct Edges: Equatable {
        var top = false, bottom = false, leading = false, trailing = false
        var insets = EdgeInsets()
    }

    @State private var edges = Edges()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Edges.self, of: Self.edges) { _, next in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { edges = next }
            }
            .mask {
                band(lead: edges.top, trail: edges.bottom, leadInset: edges.insets.top, trailInset: edges.insets.bottom, vertical: true)
                    .mask {
                        band(lead: edges.leading, trail: edges.trailing, leadInset: edges.insets.leading,
                             trailInset: edges.insets.trailing, vertical: false)
                    }
                    .ignoresSafeArea()
            }
    }

    static func edges(_ g: ScrollGeometry) -> Edges {
        let v = g.visibleRect, c = g.contentSize, i = g.contentInsets, slack: CGFloat = 0.5
        return Edges(top: v.minY > -i.top + slack, bottom: v.maxY < c.height + i.bottom - slack,
                     leading: v.minX > -i.leading + slack, trailing: v.maxX < c.width + i.trailing - slack, insets: i)
    }

    /// Hidden inset, fade, full, fade, hidden inset along one axis; a side without more content stays solid.
    private func band(lead: Bool, trail: Bool, leadInset: CGFloat, trailInset: CGFloat, vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        let depth = ScrollEdgeFadeDepth.points
        let start = Color.black.opacity(lead ? 0 : 1), end = Color.black.opacity(trail ? 0 : 1)
        return layout {
            start.frame(width: vertical ? nil : leadInset, height: vertical ? leadInset : nil)
            LinearGradient(colors: [start, .black], startPoint: vertical ? .top : .leading, endPoint: vertical ? .bottom : .trailing)
                .frame(width: vertical ? nil : depth, height: vertical ? depth : nil)
            Color.black
            LinearGradient(colors: [.black, end], startPoint: vertical ? .top : .leading, endPoint: vertical ? .bottom : .trailing)
                .frame(width: vertical ? nil : depth, height: vertical ? depth : nil)
            end.frame(width: vertical ? nil : trailInset, height: vertical ? trailInset : nil)
        }
    }
}

#if os(macOS)
import AppKit
import QuartzCore

/// The same fade for an AppKit scroll view: a layer mask on the clip view, updated only on scroll, resize, or
/// content-size change.
@MainActor
package final class ScrollEdgeFade {
    private static var key = 0
    private weak var scroll: NSScrollView?
    private weak var document: NSView?
    private var observers: [any NSObjectProtocol] = []
    private var documentObserver: (any NSObjectProtocol)?
    private var edges: [Bool] = []
    private let vertical = CAGradientLayer()
    private let horizontal = CAGradientLayer()

    /// One fade per scroll view, kept alive by it.
    package static func install(on scroll: NSScrollView) {
        guard objc_getAssociatedObject(scroll, &key) == nil else { return }
        objc_setAssociatedObject(scroll, &key, ScrollEdgeFade(scroll: scroll), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private init(scroll: NSScrollView) {
        self.scroll = scroll
        vertical.mask = horizontal
        horizontal.startPoint = CGPoint(x: 0, y: 0.5); horizontal.endPoint = CGPoint(x: 1, y: 0.5)
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
        update()
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        if let documentObserver { NotificationCenter.default.removeObserver(documentObserver) }
    }

    func update() {
        guard let scroll else { return }
        let clip = scroll.contentView
        bind(clip.documentView)
        var top = false, bottom = false, left = false, right = false
        if let doc = clip.documentView {
            let b = clip.bounds, d = doc.frame, slack: CGFloat = 0.5
            top = clip.isFlipped ? b.minY > d.minY + slack : b.maxY < d.maxY - slack
            bottom = clip.isFlipped ? b.maxY < d.maxY - slack : b.minY > d.minY + slack
            left = b.minX > d.minX + slack
            right = b.maxX < d.maxX - slack
        }
        apply([top, bottom, left, right], clip)
    }

    private func bind(_ doc: NSView?) {
        guard doc !== document else { return }
        if let documentObserver { NotificationCenter.default.removeObserver(documentObserver) }
        documentObserver = nil
        document = doc
        guard let doc else { return }
        doc.postsFrameChangedNotifications = true
        documentObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
            object: doc, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
    }

    private func apply(_ next: [Bool], _ clip: NSClipView) {
        if clip.layer == nil { clip.wantsLayer = true }
        guard let layer = clip.layer else { return }
        let animate = edges != next && layer.mask === vertical && next.contains(true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        edges = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard next.contains(true) else {
            if layer.mask === vertical { layer.mask = nil }
            return
        }
        if layer.mask !== vertical { layer.mask = vertical }
        let bounds = layer.bounds
        vertical.frame = bounds
        horizontal.frame = CGRect(origin: .zero, size: bounds.size)
        let topIsMinY: CGFloat = layer.contentsAreFlipped() ? 1 : 0
        vertical.startPoint = CGPoint(x: 0.5, y: 1 - topIsMinY)
        vertical.endPoint = CGPoint(x: 0.5, y: topIsMinY)
        vertical.locations = Self.stops(length: bounds.height)
        horizontal.locations = Self.stops(length: bounds.width)
        CATransaction.setDisableActions(!animate)
        CATransaction.setAnimationDuration(0.18)
        vertical.colors = Self.colors(lead: next[0], trail: next[1])
        horizontal.colors = Self.colors(lead: next[2], trail: next[3])
    }

    static func stops(length: CGFloat) -> [NSNumber] {
        guard length > 0 else { return [0, 0, 1, 1] }
        let depth = min(ScrollEdgeFadeDepth.points, length / 2) / length
        return [0, depth, 1 - depth, 1].map { NSNumber(value: Double($0)) }
    }

    static func colors(lead: Bool, trail: Bool) -> [CGColor] {
        let solid = CGColor(gray: 0, alpha: 1), clear = CGColor(gray: 0, alpha: 0)
        return [lead ? clear : solid, solid, solid, trail ? clear : solid]
    }
}
#endif
