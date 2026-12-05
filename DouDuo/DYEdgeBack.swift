import AVKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 左缘右滑返回上一层：在最左侧放一条窄的透明感应带，只接横向右滑，不叠加到内容手势上。
/// 视频页（UIKit 手势宿主 + 分页 ScrollView）、图集、列表页都用同一套判定，
/// 不依赖系统导航栈的返回手势（本工程大量页面是 fullScreenCover / 隐藏了系统返回键）。
struct DYEdgeBackStrip: ViewModifier {
    var enabled = true
    let action: () -> Void
    @AppStorage(DYEdgeBackWidth.key(.outer, .left)) private var outerLeft = DYEdgeBackWidth.defaultWidth(.outer, .left)
    @AppStorage(DYEdgeBackWidth.key(.inner, .left)) private var innerLeft = DYEdgeBackWidth.defaultWidth(.inner, .left)
    /// 折叠/展开换屏时尺寸类会变，借它让感应带按新屏幕重新取宽度。
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// 感应带宽度：和系统左缘返回相近，避开大部分内容点按区（设置 → 侧滑返回 可按内外屏调）。
    private var stripWidth: CGFloat {
        _ = sizeClass
        return DYEdgeBackWidth.clamped(DYEdgeBackWidth.currentScreen == .inner ? innerLeft : outerLeft)
    }
    /// 松手判定：右滑超过触发距离（默认 52.5pt，原来 70pt 的 0.75 倍），或预测落点超过它的两倍（快速一甩），
    /// 且横向明显大于纵向。
    static func shouldGoBack(translation: CGSize, predicted: CGSize,
                             trigger: CGFloat = DYEdgeBackWidth.trigger) -> Bool {
        let horizontal = abs(translation.width) > abs(translation.height) * 1.2
        return horizontal && (translation.width > trigger || predicted.width > trigger * 2)
    }

    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            if enabled {
                Color.clear
                    .frame(width: stripWidth)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .global).notingSwipeTapGuard()
                            .onEnded { v in
                                if Self.shouldGoBack(translation: v.translation, predicted: v.predictedEndTranslation) {
                                    action()
                                }
                            }
                    )
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("douyin.edge.back")
            }
        }
    }
}

extension View {
    /// 左缘右滑返回上一层（`enabled = false` 时不挂感应带，不占左缘）。
    func dyEdgeBack(enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        modifier(DYEdgeBackStrip(enabled: enabled, action: action))
    }

    /// 面板（评论、分享、更多）打开时：从屏幕**左缘右滑或右缘左滑**都关闭它（返回顺序第 2 / 4 步）。
    /// `guardsLeftEdge`：面板旁边露出的是能横滑的视频分页（内屏右侧评论栏）时，在左缘挂一条独占感应带，
    /// 免得这一滑同时把视频翻页。
    func dyEdgeSwipeClose(enabled: Bool = true, guardsLeftEdge: Bool = false,
                          _ onClose: @escaping () -> Void) -> some View {
        modifier(DYEdgeSwipeClose(enabled: enabled, guardsLeftEdge: guardsLeftEdge, onClose: onClose))
    }
}

/// 侧滑关闭面板。手指按下的位置在窗口左右边缘的感应带里、往里滑过触发距离（或一甩），就关。
///
/// 用 `simultaneousGesture` 而不是盖一条透明带：面板里的评论头像、回复按钮正好贴着左右边，
/// 盖带子会吃掉这些点击；同时识别则点击、竖向滚动照常，只多认一个从边缘开始的横滑。
/// 感应带宽度沿用「侧滑返回」的设置（左侧按内外屏；右侧没有单独设置项，用同一基数），再放宽 8pt
/// （同私信页 DYEdgeSwipeBack），因为这里不占点击，宽一点只会更好滑。
struct DYEdgeSwipeClose: ViewModifier {
    var enabled = true
    var guardsLeftEdge = false
    let onClose: () -> Void
    @AppStorage(DYEdgeBackWidth.key(.outer, .left)) private var outerLeft = DYEdgeBackWidth.defaultWidth(.outer, .left)
    @AppStorage(DYEdgeBackWidth.key(.inner, .left)) private var innerLeft = DYEdgeBackWidth.defaultWidth(.inner, .left)
    @Environment(\.horizontalSizeClass) private var sizeClass

    static let slack: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(
                DragGesture(minimumDistance: 10, coordinateSpace: .global).notingSwipeTapGuard()
                    .onEnded { v in
                        guard enabled, Self.closes(v) else { return }
                        DYLiveModel.log("DDEDGECLOSE side=\(Self.edge(of: v.startLocation) ?? "-")")
                        onClose()
                    },
                including: enabled ? .all : .none)
            .overlay(alignment: .leading) {
                if enabled, guardsLeftEdge {
                    Color.clear
                        .frame(width: leftStripWidth)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 8, coordinateSpace: .global).notingSwipeTapGuard()
                                .onEnded { v in
                                    if DYEdgeBackStrip.shouldGoBack(translation: v.translation, predicted: v.predictedEndTranslation) {
                                        onClose()
                                    }
                                }
                        )
                        .accessibilityHidden(true)
                        .accessibilityIdentifier("douyin.edge.closePanel")
                }
            }
    }

    private var leftStripWidth: CGFloat {
        _ = sizeClass
        return DYEdgeBackWidth.clamped(DYEdgeBackWidth.currentScreen == .inner ? innerLeft : outerLeft)
    }

    /// 按下的位置在哪一侧的感应带里（窗口坐标）
    @MainActor static func edge(of start: CGPoint) -> String? {
        let bounds = DYEdgeBackWidth.keyWindowBounds
        guard bounds.width > 0 else { return nil }
        let screen = DYEdgeBackWidth.currentScreen
        let left = CGFloat(DYEdgeBackWidth.width(screen, .left)) + slack
        let right = CGFloat(DYEdgeBackWidth.width(screen, .right)) + slack
        // 窄窗格（分屏 / 浮窗）每侧最多占 1/4
        let cap = bounds.width / 4
        if start.x <= bounds.minX + min(left, cap) { return "left" }
        if start.x >= bounds.maxX - min(right, cap) { return "right" }
        return nil
    }

    /// 从左缘往右、或从右缘往左，滑过触发距离（或一甩），且横向为主
    @MainActor static func closes(_ v: DragGesture.Value) -> Bool {
        guard let side = edge(of: v.startLocation) else { return false }
        let dir: CGFloat = side == "left" ? 1 : -1
        return DYEdgeBackStrip.shouldGoBack(
            translation: CGSize(width: v.translation.width * dir, height: v.translation.height),
            predicted: CGSize(width: v.predictedEndTranslation.width * dir, height: v.predictedEndTranslation.height))
    }
}

// MARK: - 侧滑宽度（左右、内外屏分开）

/// 侧滑返回感应带的宽度。DouDuo 只有左缘返回，所以只存左侧两项；
/// 外屏保持原来的 22pt，内屏左侧默认宽 40%，留出保护壳边框。
enum DYEdgeBackWidth {
    static let defaultBase: Double = 22
    static let widths: ClosedRange<Double> = 12...64

    static func key(_ screen: EdgeBackScreen, _ side: EdgeBackSide) -> String {
        "douyin_edge_back_width_\(screen.rawValue)_\(side.rawValue)"
    }

    /// 触发距离：向内滑多远松手才返回。默认是原来 70pt 的 0.75 倍。
    static let triggerKey = "douyin_edge_back_trigger"
    static let defaultTrigger: Double = 52.5
    static let triggers: ClosedRange<Double> = 30...160
    static var trigger: CGFloat {
        let stored = (UserDefaults.standard.object(forKey: triggerKey) as? NSNumber)?.doubleValue ?? defaultTrigger
        return stored.isFinite ? min(max(stored, triggers.lowerBound), triggers.upperBound) : defaultTrigger
    }
    static func clamped(_ value: Double) -> Double {
        value.isFinite ? min(max(value, widths.lowerBound), widths.upperBound) : defaultBase
    }
    static func defaultWidth(_ screen: EdgeBackScreen, _ side: EdgeBackSide) -> Double {
        EdgeBackWidths.defaultWidth(screen, side, base: defaultBase, clamp: clamped)
    }
    static func width(_ screen: EdgeBackScreen, _ side: EdgeBackSide, defaults: UserDefaults = .standard) -> Double {
        guard let stored = (defaults.object(forKey: key(screen, side)) as? NSNumber)?.doubleValue else {
            return defaultWidth(screen, side)
        }
        return clamped(stored)
    }
    /// 当前活跃窗口所在的屏幕。
    @MainActor static var currentScreen: EdgeBackScreen {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        return EdgeBackScreen.of(window)
    }
    /// 当前 key window 的范围（SwiftUI `.global` 坐标就是它的坐标）
    @MainActor static var keyWindowBounds: CGRect {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.bounds ?? .zero
    }
}

// MARK: - 滑动不当点击

/// A touch that moved like a swipe never ends as a tap, anywhere in the app:
/// a swipe meant for Back that started outside the edge strip, or any other
/// drag that nothing scrolled, must not open whatever the finger started on.
///
/// Once one finger has moved past `slop`:
/// - UIKit: the touch is withdrawn from the views (buttons, controls, list
///   cells), and a scroll view's held-back "down" is dropped. A sideways swipe in a
///   vertical list never scrolls, so on lift the held "down" and "up" would
///   otherwise reach the row together, as a tap.
/// - SwiftUI (iOS 18+): buttons and tap gestures live in one recognizer per
///   hosting view, together with the app's drags. When the swipe is inside a
///   scroll view that did not scroll, has gone `swiftUICancelDistance` and no
///   SwiftUI drag reported itself (`notingSwipeTapGuard()`), that recognizer
///   is reset, which calls the tap off.
///
/// Gesture recognizers keep their touches, so scrolling, paging, pinching,
/// context menus and the app's pans work as before. Sliders, switches and
/// other tracking controls, text, web views, the system video player and
/// views marked `swipeTapGuardExempt()` keep their drags.
final class SwipeTapGuard: UIGestureRecognizer, UIGestureRecognizerDelegate {
    static let slop: CGFloat = 14
    /// Every drag in the app starts well before this (their minimum distances
    /// are at most 24pt), so by now a drag has had its chance to report.
    static let swiftUICancelDistance: CGFloat = 40

    private nonisolated(unsafe) static var dragNoted = false
    /// A SwiftUI drag started during the current touch: leave SwiftUI alone.
    nonisolated static func noteDrag() { dragNoted = true }

    /// Puts a guard on every window, now and as windows appear.
    @MainActor static func installOnAllWindows() {
        for scene in UIApplication.shared.connectedScenes {
            for window in (scene as? UIWindowScene)?.windows ?? [] { install(on: window) }
        }
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main
        ) { note in
            MainActor.assumeIsolated {
                if let window = note.object as? UIWindow { install(on: window) }
            }
        }
    }
    private nonisolated(unsafe) static var observer: NSObjectProtocol?

    @MainActor static func install(on window: UIWindow) {
        guard window.gestureRecognizers?.contains(where: { $0 is SwipeTapGuard }) != true else { return }
        window.addGestureRecognizer(SwipeTapGuard())
    }

    private var start: CGPoint?
    private var swiftUICancelled = false
    private let scrollViews = NSHashTable<UIScrollView>.weakObjects()
    private let swiftUIRecognizers = NSHashTable<UIGestureRecognizer>.weakObjects()

    init() {
        super.init(target: nil, action: nil)
        delegate = self
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard start == nil, touches.count == 1, event.allTouches?.count ?? 0 <= 1,
              let touch = touches.first, let view else {
            if state == .possible { state = .failed }
            return
        }
        Self.dragNoted = false
        start = touch.location(in: view)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let view, let touch = touches.first else { return }
        let point = touch.location(in: view)
        let distance = hypot(point.x - start.x, point.y - start.y)
        switch state {
        case .possible:
            if event.allTouches?.count ?? 0 > 1 {
                state = .failed
                return
            }
            guard distance > Self.slop else { return }
            if Self.keepsDrag(touch, at: start, in: view) {
                state = .failed
                return
            }
            for recognizer in touch.gestureRecognizers ?? [] {
                if Self.holdsTouches(recognizer) {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                } else if Self.isSwiftUIResponder(recognizer) {
                    swiftUIRecognizers.add(recognizer)
                }
            }
            var ancestor = touch.view
            while let current = ancestor {
                if let scrollView = current as? UIScrollView { scrollViews.add(scrollView) }
                ancestor = current.superview
            }
            // A SwiftUI drag that already owns the swipe (a pager) keeps it
            // whole; cancelling under it leaves the next taps swallowed.
            // Otherwise SwiftUI's own views get their taps from the
            // recognizer above, except List rows, whose cells select on the
            // touch itself.
            cancelsTouchesInView = Self.dragNoted == false
                && (Self.isSwiftUIView(touch.view) == false || Self.isInCell(touch.view))
            state = .began
        case .began, .changed:
            state = .changed
            guard swiftUICancelled == false, distance > Self.swiftUICancelDistance,
                  Self.dragNoted == false, scrollViewsAreStill else { return }
            swiftUICancelled = true
            for recognizer in swiftUIRecognizers.allObjects {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
        default:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .began || state == .changed ? .ended : .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .began || state == .changed ? .cancelled : .failed
    }

    override func reset() {
        super.reset()
        start = nil
        cancelsTouchesInView = true
        swiftUICancelled = false
        scrollViews.removeAllObjects()
        swiftUIRecognizers.removeAllObjects()
    }

    /// Never in anyone's way: it only takes the touch away from views.
    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    override func canPrevent(_ prevented: UIGestureRecognizer) -> Bool { false }

    /// The touch is inside a scroll view, and none of them is scrolling.
    private var scrollViewsAreStill: Bool {
        let all = scrollViews.allObjects
        return all.isEmpty == false && all.allSatisfy {
            let state = $0.panGestureRecognizer.state
            return state != .began && state != .changed
        }
    }

    /// UIScrollView's private recognizer that delays touches to its content.
    private static func holdsTouches(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer.delaysTouchesBegan && recognizer.view is UIScrollView
            && (recognizer is UIPanGestureRecognizer) == false
    }

    private static let swiftUIBundle = Bundle(for: UIHostingController<EmptyView>.self)

    /// A view SwiftUI made itself (not a UIKit view hosted inside it).
    private static func isSwiftUIView(_ view: UIView?) -> Bool {
        guard let view else { return false }
        return Bundle(for: type(of: view)) == swiftUIBundle
    }

    private static func isInCell(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if candidate is UICollectionViewCell || candidate is UITableViewCell { return true }
            current = candidate.superview
        }
        return false
    }

    /// SwiftUI's recognizer that runs a hosting view's gestures.
    private static func isSwiftUIResponder(_ recognizer: UIGestureRecognizer) -> Bool {
        NSStringFromClass(type(of: recognizer)).contains("ResponderGestureRecognizer")
    }

    /// Views whose own drag is the point of touching them.
    private static func keepsDrag(_ touch: UITouch, at start: CGPoint, in window: UIView) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UITextInput || current is UIDatePicker || current is UIPickerView {
                return true
            }
            // Sliders, switches, scrubbers: controls that track the finger.
            // Plain buttons are what the guard is for.
            if current is UIControl, (current is UIButton) == false {
                return true
            }
            if NSStringFromClass(type(of: current)).hasPrefix("WK") { return true }
            view = current.superview
        }
        // The system video player's scrubber and controls.
        var responder: UIResponder? = touch.view
        while let current = responder {
            if current is AVPlayerViewController { return true }
            responder = current.next
        }
        return SwipeTapGuardExemption.contains(start, in: window)
    }
}

/// Areas whose drags must keep their touches.
@MainActor enum SwipeTapGuardExemption {
    fileprivate static let markers = NSHashTable<UIView>.weakObjects()

    static func contains(_ point: CGPoint, in window: UIView) -> Bool {
        markers.allObjects.contains { marker in
            guard marker.window === window else { return false }
            return marker.convert(marker.bounds, to: window).contains(point)
        }
    }
}

private struct SwipeTapGuardExemptMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        SwipeTapGuardExemption.markers.add(view)
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

extension View {
    /// Keeps this area's own drags from being taken away by `SwipeTapGuard`.
    func swipeTapGuardExempt() -> some View {
        background(SwipeTapGuardExemptMarker().accessibilityHidden(true))
    }
}

extension Gesture where Value == DragGesture.Value {
    /// Tells `SwipeTapGuard` this drag is running, so it leaves SwiftUI alone.
    func notingSwipeTapGuard() -> _ChangedGesture<Self> {
        onChanged { _ in SwipeTapGuard.noteDrag() }
    }
}

// MARK: - Strip width per edge and screen

/// The screen a window is on. The iPhone Duo's inner screen (and an iPad) is
/// at least 600 pt on its short side; the outer screen and every other iPhone
/// are narrower.
enum EdgeBackScreen: String, CaseIterable, Identifiable, Sendable {
    case outer, inner
    var id: String { rawValue }
    var title: String { self == .outer ? "外屏" : "内屏" }

    static func of(size: CGSize) -> Self {
        min(size.width, size.height) >= 600 ? .inner : .outer
    }

    @MainActor static func of(_ window: UIWindow?) -> Self {
        guard let window else { return .outer }
        return of(size: window.windowScene?.screen.bounds.size ?? window.bounds.size)
    }
}

enum EdgeBackSide: String, CaseIterable, Identifiable, Sendable {
    case left, right
    var id: String { rawValue }
    var title: String { self == .left ? "左侧" : "右侧" }
}

enum EdgeBackWidths {
    /// On the inner screen the case's raised rim runs along the left edge, so
    /// its strip starts 40% wider than the others.
    static let innerLeftFactor = 1.4

    /// `base` is the width the app used for every edge before (or the one the
    /// person had set); three edges keep it, the inner screen's left one grows.
    static func defaultWidth(_ screen: EdgeBackScreen, _ side: EdgeBackSide, base: Double,
                             clamp: (Double) -> Double = { $0 }) -> Double {
        guard screen == .inner, side == .left else { return clamp(base) }
        return clamp((base * innerLeftFactor).rounded())
    }
}

/// While a width slider moves: a see-through band along that edge of the
/// window, exactly as wide as the strip, so the width is judged on the screen
/// itself.
@MainActor enum EdgeWidthPreview {
    private static weak var band: EdgeWidthBandView?
    private static var hideWork: DispatchWorkItem?

    static func show(side: EdgeBackSide, width: CGFloat, text: String) {
        hideWork?.cancel()
        hideWork = nil
        guard let window = keyWindow() else { return }
        let view: EdgeWidthBandView
        if let band, band.superview === window {
            view = band
        } else {
            band?.removeFromSuperview()
            view = EdgeWidthBandView(frame: window.bounds)
            view.alpha = 0
            window.addSubview(view)
            band = view
            UIView.animate(withDuration: 0.15) { view.alpha = 1 }
        }
        window.bringSubviewToFront(view)
        view.update(side: side, width: width, text: text)
    }

    /// Fades the band out after `delay`, unless it is shown again first.
    static func hide(after delay: TimeInterval = 0.6) {
        hideWork?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { fade() } }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Shown for a moment: a step from VoiceOver or a reset.
    static func flash(side: EdgeBackSide, width: CGFloat, text: String) {
        show(side: side, width: width, text: text)
        hide(after: 1)
    }

    /// What the band's label says: the edge, its width, and a note when the
    /// slider is for the other screen (the band then only shows the size).
    static func label(screen: EdgeBackScreen, side: EdgeBackSide, width: Double) -> String {
        var text = "\(screen.title)\(side.title) \(Int(width.rounded())) pt"
        if let window = keyWindow(), EdgeBackScreen.of(window) != screen {
            text += " · 当前在\(EdgeBackScreen.of(window).title)"
        }
        return text
    }

    private static func fade() {
        hideWork = nil
        guard let view = band else { return }
        band = nil
        UIView.animate(withDuration: 0.25, animations: { view.alpha = 0 }) { _ in view.removeFromSuperview() }
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        return (active + scenes).lazy.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? active.first?.windows.first
    }
}

private final class EdgeWidthBandView: UIView {
    private let fill = UIView()
    private let line = UIView()
    private let label = UILabel()
    private let pill = UIView()
    private var side: EdgeBackSide = .left
    private var width: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        pill.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        pill.layer.cornerRadius = 10
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        [fill, line, pill].forEach(addSubview)
        pill.addSubview(label)
        tintColorDidChange()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        fill.backgroundColor = tintColor.withAlphaComponent(0.3)
        line.backgroundColor = tintColor.withAlphaComponent(0.95)
    }

    func update(side: EdgeBackSide, width: CGFloat, text: String) {
        self.side = side
        self.width = width
        label.text = text
        setNeedsLayout()
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let strip = min(max(0, width), bounds.width)
        let left = side == .left
        fill.frame = CGRect(x: left ? 0 : bounds.width - strip, y: 0, width: strip, height: bounds.height)
        line.frame = CGRect(x: left ? strip - 1 : bounds.width - strip - 1, y: 0, width: 2, height: bounds.height)
        let size = label.sizeThatFits(CGSize(width: bounds.width, height: 40))
        let pillSize = CGSize(width: size.width + 20, height: size.height + 10)
        let x = left ? strip + 10 : bounds.width - strip - 10 - pillSize.width
        pill.frame = CGRect(origin: CGPoint(x: x, y: (bounds.height - pillSize.height) / 2), size: pillSize)
        label.frame = pill.bounds.insetBy(dx: 10, dy: 5)
    }
}

/// The width slider for one edge of one screen. Moving it shows the band.
struct EdgeWidthSlider: View {
    let screen: EdgeBackScreen
    let side: EdgeBackSide
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(screen.title)\(side.title)")
                Spacer(minLength: 8)
                Text("\(Int(value.rounded())) pt")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: tracked, in: range, step: step) { isEditing in
                editing = isEditing
                if isEditing { preview() } else { EdgeWidthPreview.hide() }
            }
            .accessibilityLabel("\(screen.title)\(side.title)侧滑宽度")
            .accessibilityValue("\(Int(value.rounded())) 点")
        }
        .onDisappear { EdgeWidthPreview.hide(after: 0) }
    }

    private var tracked: Binding<Double> {
        Binding(get: { value }, set: { next in
            value = next
            if editing { preview() } else { flash() }
        })
    }

    private func preview() {
        EdgeWidthPreview.show(side: side, width: value,
                              text: EdgeWidthPreview.label(screen: screen, side: side, width: value))
    }

    private func flash() {
        EdgeWidthPreview.flash(side: side, width: value,
                               text: EdgeWidthPreview.label(screen: screen, side: side, width: value))
    }
}
