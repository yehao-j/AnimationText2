import Metal
import UIKit

enum MetalStandaloneViewAlignment {
    case left
    case center
    case right
}

struct HorizontalSpacing {
    let left: CGFloat
    let right: CGFloat

    init(_ spacing: CGFloat) {
        self.init(left: spacing, right: spacing)
    }

    init(left: CGFloat, right: CGFloat) {
        self.left = left
        self.right = right
    }
}

struct VerticalSpacing {
    let top: CGFloat
    let bottom: CGFloat

    init(_ spacing: CGFloat) {
        self.init(top: spacing, bottom: spacing)
    }

    init(top: CGFloat, bottom: CGFloat) {
        self.top = top
        self.bottom = bottom
    }
}

enum MetalAnimationItem {
    case text(String)
    /// 作为行内元素紧跟前一个元素排版，按 view.bounds.size 与同一行文字垂直居中。
    /// 没有可见字形时按行高居中，阴影只扩展绘制范围。
    /// horizontalSpacing 分别控制左右间距。首个 item 省略左间距，行尾的右间距悬挂在行宽之外。
    /// usesBlur 默认开启，用 Metal 快照播放模糊入场，结束后显示原始 view。
    /// 关闭时由原始 view 直接淡入并移动。两种模式均在入场结束时回调 completion。
    case inlineView(
        UIView,
        horizontalSpacing: HorizontalSpacing = .init(0),
        usesBlur: Bool = true,
        completion: (() -> Void)? = nil
    )
    /// 原生 View 独占一行并按 alignment 对齐；直接读取 view.bounds.size，宽度夹紧到 MetalAnimationView 宽度。
    /// verticalSpacing 在 view 本体的上下留白，计入该行的内容高度。
    /// usesBlur 与 inlineView 相同，关闭时直接显示原始 view 的位移和淡入动画。
    case standaloneView(
        UIView,
        alignment: MetalStandaloneViewAlignment = .left,
        verticalSpacing: VerticalSpacing = .init(0),
        usesBlur: Bool = true,
        completion: (() -> Void)? = nil
    )
    /// 标记流式内容结束。所有入场动画完成后触发 onAnimationComplete。
    case end
}

extension MetalAnimationItem {
    var hasVisibleContent: Bool {
        switch self {
        case .text(let text):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .inlineView, .standaloneView:
            return true
        case .end:
            return false
        }
    }
}

extension MetalAnimationItem {
    /// 把一段文本拆成动画单元：英文/数字按单词，汉字、标点及其他符号逐字，连续空白合并为一个单元。
    /// 空白单元只参与排版占位，没有可见字形，因此不生成动画实例、不占动画时间槽位。
    static func tokenize(_ text: String) -> [MetalAnimationItem] {
        var items: [MetalAnimationItem] = []
        var word = ""
        var whitespace = ""

        func flushWord() {
            guard !word.isEmpty else { return }
            items.append(.text(word))
            word = ""
        }
        func flushWhitespace() {
            guard !whitespace.isEmpty else { return }
            items.append(.text(whitespace))
            whitespace = ""
        }

        for character in text {
            if character.isWhitespace {
                flushWord()
                whitespace.append(character)
            } else if character.isWordCharacter {
                flushWhitespace()
                word.append(character)
            } else {
                flushWord()
                flushWhitespace()
                items.append(.text(String(character)))
            }
        }
        flushWord()
        flushWhitespace()
        return items
    }
}

private extension Character {
    var isWordCharacter: Bool {
        guard isLetter || isNumber else { return false }
        return !unicodeScalars.contains { $0.isCJKIdeograph }
    }
}

private extension Unicode.Scalar {
    var isCJKIdeograph: Bool {
        switch value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x2A6DF, 0x2A700...0x2EBEF:
            return true
        default:
            return false
        }
    }
}

final class MetalAnimationView: UIView {
    private let metalView: MetalContentView
    private var renderer: AnimationRenderer?
    private var storedItems: [MetalAnimationItem] = []
    private var lastContentScale: CGFloat = 0
    private var lastReportedContentHeight: CGFloat?

    private var didReportAnimationComplete = false
    private var playbackID = UUID()
    private var fadeAnimator: UIViewPropertyAnimator?
    private var fadeCompletions: [() -> Void] = []

    private var needsContentLayout = false
    private var isLayingOutContent = false
    private var canPreserveTimeline = false
    private var appendLayoutScheduled = false

    var onStats: ((PerformanceSnapshot) -> Void)?
    /// 收到 .end 且所有 item 的入场动画完成后，每轮播放回调一次。
    var onAnimationComplete: (() -> Void)?
    /// 每行首个 item 呈现时回调截至该行的累计高度，相同高度不重复回调。
    var onRenderedContentHeight: ((CGFloat) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var initializationError: String?

    /// 是否渲染新增内容，默认为 true。false 时只缓存 item，切回 true 后按顺序接续渲染。
    /// 已开始的动画继续播放；reset() 保留此开关。需在主线程修改。
    var isRenderingEnabled = true {
        didSet {
            guard isRenderingEnabled, !oldValue else { return }
            layoutItemsIfNeeded()
        }
    }

    /// 整段设置会重置内容并从头播放；流式追加请用 `append(items:)`。
    var items: [MetalAnimationItem] {
        get { storedItems }
        set {
            storedItems = newValue
            invalidateContentLayout()
        }
    }
    /// 排版与动画配置；修改配置或其中的属性后重新排版并从头播放。
    var configuration: AnimationConfig {
        didSet { invalidateContentLayout() }
    }

    /// contentHeight 保留给已有调用方，内容高度由播放进度决定。
    init(
        frame frameRect: CGRect,
        contentHeight _: CGFloat? = nil,
        configuration: AnimationConfig = .init()
    ) {
        precondition(frameRect.width > 0, "MetalAnimationView 需要有效的 frame，width 不能为 0")
        self.configuration = configuration
        let device = MTLCreateSystemDefaultDevice()
        if let device {
            do {
                renderer = try AnimationRenderer(device: device, pixelFormat: .bgra8Unorm)
            } catch {
                initializationError = error.localizedDescription
            }
        } else {
            initializationError = "这台设备不支持 Metal"
        }
        metalView = MetalContentView(
            frame: CGRect(x: 0, y: 0, width: frameRect.width, height: 0),
            renderer: renderer
        )
        super.init(frame: frameRect)
        backgroundColor = .clear
        clipsToBounds = false
        addSubview(metalView)
        metalView.onNeedsLayout = { [weak self] in self?.layoutItemsIfNeeded() }
        configureRenderer()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 流式追加 item（文本拆分由外部完成）。已显示的内容不重播，新 item 接续当前动画
    /// 时间轴；同一 runloop 内的多次追加合并为一次排版重建。isRenderingEnabled 为 false 时
    /// 仅缓存，开启后统一渲染。淡出期间忽略追加。需在主线程调用。
    func append(items newItems: [MetalAnimationItem]) {
        guard fadeAnimator == nil, !newItems.isEmpty else { return }
        storedItems.append(contentsOf: newItems)
        needsContentLayout = true
        scheduleContentLayout()
    }

    private func scheduleContentLayout() {
        guard isRenderingEnabled, !appendLayoutScheduled, !storedItems.isEmpty else { return }
        appendLayoutScheduled = true
        let expectedPlayback = playbackID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.playbackID == expectedPlayback else { return }
            self.appendLayoutScheduled = false
            self.layoutItemsIfNeeded()
        }
    }

    func layoutItemsIfNeeded() {
        guard !isLayingOutContent, isRenderingEnabled, fadeAnimator == nil,
              let renderer, !items.isEmpty, bounds.width > 0 else { return }
        let contentScale = metalView.renderScale
        guard needsContentLayout || contentScale != lastContentScale else { return }
        let preservingTimeline = canPreserveTimeline && contentScale == lastContentScale
        let layoutItems = storedItems
        let layoutPlayback = playbackID
        // drawHierarchy(afterScreenUpdates:) 可能会同步触发 UIKit 重新布局。
        isLayingOutContent = true
        defer {
            isLayingOutContent = false
            if needsContentLayout, layoutPlayback != playbackID || layoutItems.count != storedItems.count {
                scheduleContentLayout()
            }
        }

        do {
            let atlas = try renderer.layout(
                items: layoutItems, configuration: configuration, width: bounds.width,
                contentScale: contentScale, preservingTimeline: preservingTimeline
            )
            guard layoutPlayback == playbackID else {
                if storedItems.isEmpty { renderer.reset() }
                return
            }
            lastContentScale = contentScale
            needsContentLayout = layoutItems.count != storedItems.count
            canPreserveTimeline = true
            if !preservingTimeline {
                didReportAnimationComplete = false
                lastReportedContentHeight = nil
                updateRenderedHeight(0, notify: false)
            }
            metalView.apply(atlas, preservingTimeline: preservingTimeline)
            metalView.isPaused = false
        } catch {
            onError?(error.localizedDescription)
        }
    }

    func replay() {
        invalidateContentLayout()
    }

    /// 冻结已渲染的内容（含原生 view 的入场进度）并整体淡出，再清空本轮内容和时间轴，在主线程回调。
    /// 保留 configuration 和对外事件回调；新一轮内容可在 completion 中直接 append。
    /// 淡出期间忽略 append，排队中的内容不再排版或入场；重复调用共用一次淡出，依次执行 completion。
    /// reset、replay 或整段替换内容会取消淡出及其回调。需在主线程调用。
    func fadeOutAndReset(duration: TimeInterval = 0.22, completion: @escaping () -> Void) {
        fadeCompletions.append(completion)
        guard fadeAnimator == nil else { return }

        let expectedPlayback = playbackID
        let finish = { [weak self] in
            guard let self, self.playbackID == expectedPlayback else { return }
            let completions = self.fadeCompletions
            self.reset()
            let resetPlayback = self.playbackID
            for completion in completions {
                guard self.playbackID == resetPlayback else { return }
                completion()
            }
        }
        let duration = duration.isFinite ? max(0, duration) : 0.22
        guard !storedItems.isEmpty, window != nil, !isHidden, alpha > 0.01,
              duration > 0, UIView.areAnimationsEnabled else {
            finish()
            return
        }

        let animator = UIViewPropertyAnimator(duration: duration, curve: .easeOut) { [weak self] in
            self?.alpha = 0
        }
        animator.addCompletion { position in
            guard position == .end else { return }
            finish()
        }
        fadeAnimator = animator
        renderer?.isRenderingSuspended = true
        metalView.isPaused = true
        animator.startAnimation()
    }

    /// 清除上一轮流式内容和时间轴，下一次 append 从头播放。
    func reset() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        playbackID = UUID()
        renderer?.reset()
        metalView.isPaused = true
        metalView.clearContent()
        cancelFadeOut()
        storedItems = []
        needsContentLayout = true
        canPreserveTimeline = false
        appendLayoutScheduled = false
        lastContentScale = 0
        lastReportedContentHeight = nil
        didReportAnimationComplete = false
        updateRenderedHeight(0, notify: false)
    }

    private func cancelFadeOut() {
        let animator = fadeAnimator
        fadeAnimator = nil
        fadeCompletions.removeAll()
        if animator?.state == .active { animator?.stopAnimation(true) }
        renderer?.isRenderingSuspended = false
        alpha = 1
    }

    private func configureRenderer() {
        renderer?.onStats = { [weak self] snapshot in
            self?.onStats?(snapshot)
        }
        renderer?.onIdle = { [weak self] reachedEnd in
            guard let self else { return }
            self.metalView.isPaused = true
            guard reachedEnd, !self.needsContentLayout, !self.didReportAnimationComplete else { return }
            self.didReportAnimationComplete = true
            self.onAnimationComplete?()
        }
        renderer?.onError = { [weak self] error in
            self?.metalView.isPaused = true
            self?.onError?(error.localizedDescription)
        }
        renderer?.onItemAnimationStart = { [weak self] height in
            self?.updateRenderedHeight(height)
        }
    }

    private func updateRenderedHeight(_ height: CGFloat, notify: Bool = true) {
        if notify {
            if let previous = lastReportedContentHeight, previous >= height { return }
            lastReportedContentHeight = height
        }
        frame.size.height = height
        metalView.updateHeight(height, width: bounds.width)
        if notify { onRenderedContentHeight?(height) }
    }

    private func invalidateContentLayout() {
        playbackID = UUID()
        appendLayoutScheduled = false
        if fadeAnimator != nil { cancelFadeOut() }
        needsContentLayout = true
        canPreserveTimeline = false
        if storedItems.isEmpty {
            reset()
        } else {
            layoutItemsIfNeeded()
        }
    }
}

private enum MetalInlineViewShadow {
    private static let color = UIColor.red.cgColor
    private static let opacity: Float = 0.65
    private static let radius: CGFloat = 5
    private static let offset = CGSize(width: -10, height: 10)

    static func apply(to layer: CALayer) {
        layer.shadowColor = color
        layer.shadowOpacity = opacity
        layer.shadowRadius = radius
        layer.shadowOffset = offset
        layer.shadowPath = nil
    }

    static func visualBounds(of rect: CGRect) -> CGRect {
        let shadow = rect.insetBy(dx: -radius * 3, dy: -radius * 3)
            .offsetBy(dx: offset.width, dy: offset.height)
        return rect.union(shadow)
    }
}

final class MetalInlineViewContainer: UIView {
    private let shadowView = UIView()

    init() {
        super.init(frame: .zero)
        addSubview(shadowView)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func containing(_ view: UIView) -> MetalInlineViewContainer? {
        view.superview?.superview as? MetalInlineViewContainer
    }

    func place(_ layout: StandaloneViewLayout) {
        configure(layout)
        center = CGPoint(x: layout.frame.minX + bounds.midX, y: layout.frame.minY + bounds.midY)
    }

    private func configure(_ layout: StandaloneViewLayout) {
        let size = layout.frame.size
        bounds = layout.snapshotBounds
        shadowView.frame = CGRect(origin: .zero, size: size)
        if layout.view.superview !== shadowView {
            shadowView.addSubview(layout.view)
        }
        layout.view.center = CGPoint(x: shadowView.bounds.midX, y: shadowView.bounds.midY)
        updateShadow(for: layout.view)
        layout.view.setNeedsLayout()
        layout.view.layoutIfNeeded()
    }

    func snapshot(for layout: StandaloneViewLayout, scale: CGFloat, usingLayer: Bool) -> UIImage {
        let originalCenter = center
        let originalTransform = transform
        let originalAlpha = alpha
        let wasHidden = isHidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        configure(layout)
        transform = .identity
        alpha = 1
        defer {
            isHidden = wasHidden
            alpha = originalAlpha
            transform = originalTransform
            center = originalCenter
            CATransaction.commit()
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.preferredRange = .standard
        let rect = CGRect(origin: .zero, size: bounds.size)
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            if !usingLayer, canCaptureAnimationHierarchy,
               drawHierarchy(in: rect, afterScreenUpdates: true) { return }

            // 直接绘制模型图层，父视图的隐藏状态和裁切范围不会影响快照。
            isHidden = false
            context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
            layer.render(in: context.cgContext)
        }
    }

    private func updateShadow(for view: UIView) {
        if view.layer.hasAnimationShadow {
            shadowView.layer.shadowOpacity = 0
        } else {
            MetalInlineViewShadow.apply(to: shadowView.layer)
        }
    }
}

private extension CALayer {
    var animationVisualBounds: CGRect {
        guard !masksToBounds else { return bounds }
        let content = (sublayers ?? []).reduce(into: bounds) { content, child in
            guard !child.isHidden, child.opacity > 0 else { return }
            content = content.union(convert(child.animationVisualBounds, from: child))
        }
        guard hasAnimationShadow else { return content }
        let radius = shadowRadius * 3
        let shadow = (shadowPath?.boundingBoxOfPath ?? content)
            .insetBy(dx: -radius, dy: -radius)
            .offsetBy(dx: shadowOffset.width, dy: shadowOffset.height)
        return content.union(shadow)
    }

    var hasAnimationShadow: Bool {
        shadowOpacity > 0 && (shadowColor?.alpha ?? 0) > 0
    }
}

extension UIView {
    func animationOverflow(includesDefaultInlineShadow: Bool = false) -> UIEdgeInsets {
        layoutIfNeeded()
        let content = layer.animationVisualBounds.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let visualBounds = includesDefaultInlineShadow && !layer.hasAnimationShadow
            ? MetalInlineViewShadow.visualBounds(of: content) : content
        let horizontal = (self as? MetalAnimationHorizontalOverflowProviding)?.horizontalAnimationOverflow ?? 0
        return UIEdgeInsets(
            top: max(0, ceil(-visualBounds.minY)),
            left: max(0, horizontal, ceil(-visualBounds.minX)),
            bottom: max(0, ceil(visualBounds.maxY - bounds.height)),
            right: max(0, horizontal, ceil(visualBounds.maxX - bounds.width))
        )
    }

    var canCaptureAnimationHierarchy: Bool {
        guard let window else { return false }
        var ancestor: UIView? = self
        while let view = ancestor {
            guard !view.isHidden, view.alpha > 0 else { return false }
            if view.clipsToBounds || view === window {
                guard view.bounds.contains(convert(bounds, to: view)) else { return false }
            }
            ancestor = view.superview
        }
        return true
    }
}

private final class MetalContentView: UIView {
    var onNeedsLayout: (() -> Void)?
    var renderScale: CGFloat { window?.screen.scale ?? contentScaleFactor }
    var isPaused = true {
        didSet { displayLink?.isPaused = isPaused || window == nil }
    }

    private let backgroundLayer = CALayer()
    private let renderer: AnimationRenderer?
    private var displayLink: CADisplayLink?
    private var lineFrames: [CGRect] = []
    private var lineBackgrounds: [CALayer] = []
    private var visibleLineCount = 0
    private var standaloneViewLayouts: [StandaloneViewLayout] = []
    private var appliedLayouts: [ObjectIdentifier: StandaloneViewLayout] = [:]
    private var completedViews = Set<ObjectIdentifier>()
    private var standaloneContainers: [ObjectIdentifier: UIView] = [:]
    init(frame frameRect: CGRect, renderer: AnimationRenderer?) {
        self.renderer = renderer
        super.init(frame: frameRect)
        clipsToBounds = false
        backgroundLayer.zPosition = -1
        layer.addSublayer(backgroundLayer)

        if let renderer {
            addSubview(renderer.drawingView)
            renderer.onFrameRequested = { [weak self] in self?.draw() }
            let link = CADisplayLink(target: renderer, selector: #selector(AnimationRenderer.displayLinkFired))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.isPaused = isPaused || window == nil
        if window != nil { onNeedsLayout?() }
    }

    func updateHeight(_ height: CGFloat, width: CGFloat) {
        frame.size = CGSize(width: width, height: height)
        updateLineBackgrounds()
    }

    func apply(_ atlas: AnimationAtlas, preservingTimeline: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // 单个透明 Metal 层在原生控件之上，已落定控件的阴影不会盖住后续的快照和文字。
        renderer?.drawingView.layer.zPosition = CGFloat(atlas.itemCount)
        lineFrames = atlas.lineFrames
        standaloneViewLayouts = atlas.standaloneViewLayouts
        layoutStandaloneViews(preservingTimeline: preservingTimeline)
        updateLineBackgrounds()
    }

    func clearContent() {
        lineFrames = []
        updateLineBackgrounds()
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            if let container = standaloneContainers[identifier], container.superview === self,
               layout.view.isDescendant(of: container) {
                layout.view.removeFromSuperview()
            }
        }
        standaloneViewLayouts.removeAll()
        completedViews.removeAll()
        appliedLayouts.removeAll()
        standaloneContainers.values.forEach { $0.removeFromSuperview() }
        standaloneContainers.removeAll()
        updateHeight(0, width: bounds.width)
    }

    private func updateLineBackgrounds() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let height = bounds.height + 0.001
        var visibleCount = min(visibleLineCount, lineFrames.count)
        while visibleCount > 0 && lineFrames[visibleCount - 1].maxY > height {
            visibleCount -= 1
        }
        while visibleCount < lineFrames.count && lineFrames[visibleCount].maxY <= height {
            visibleCount += 1
        }
        for index in visibleCount..<max(visibleCount, visibleLineCount) {
            lineBackgrounds[index].isHidden = true
        }
        for index in min(visibleCount, visibleLineCount)..<visibleCount {
            if index == lineBackgrounds.count {
                let background = CALayer()
                background.backgroundColor = UIColor(
                    hue: .random(in: 0...1), saturation: 0.7, brightness: 1, alpha: 0.1
                ).cgColor
                lineBackgrounds.append(background)
                backgroundLayer.addSublayer(background)
            }
            let background = lineBackgrounds[index]
            background.frame = lineFrames[index]
            background.isHidden = false
        }
        visibleLineCount = visibleCount
    }

    private func layoutStandaloneViews(preservingTimeline: Bool) {
        let validIdentifiers = Set(standaloneViewLayouts.map { ObjectIdentifier($0.view) })
        let staleIdentifiers = standaloneContainers.keys.filter { !validIdentifiers.contains($0) }
        for identifier in staleIdentifiers {
            if let container = standaloneContainers[identifier], container.superview === self {
                container.removeFromSuperview()
            }
            standaloneContainers.removeValue(forKey: identifier)
            appliedLayouts.removeValue(forKey: identifier)
        }

        var newIdentifiers = Set<ObjectIdentifier>()
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            let existingContainer = standaloneContainers[identifier]
            if preservingTimeline, let old = appliedLayouts[identifier], old.frame == layout.frame,
               old.overflow == layout.overflow, let existingContainer, existingContainer.superview === self,
               layout.view.isDescendant(of: existingContainer) {
                continue
            }
            appliedLayouts[identifier] = layout
            let container: UIView
            if let inlineContainer = layout.inlineContainer {
                inlineContainer.place(layout)
                container = inlineContainer
            } else {
                container = existingContainer.flatMap { $0 is MetalInlineViewContainer ? nil : $0 } ?? UIView()
                container.bounds.size = layout.frame.size
                container.center = CGPoint(x: layout.frame.midX, y: layout.frame.midY)
                if layout.view.superview !== container {
                    container.addSubview(layout.view)
                }
                layout.view.center = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
                layout.view.setNeedsLayout()
                layout.view.layoutIfNeeded()
            }
            if container !== existingContainer, existingContainer?.superview === self {
                existingContainer?.removeFromSuperview()
            }
            container.layer.zPosition = CGFloat(layout.itemIndex)
            if container.superview !== self {
                container.isHidden = true
                addSubview(container)
                newIdentifiers.insert(identifier)
            }
            standaloneContainers[identifier] = container
        }
        if preservingTimeline {
            completedViews.formIntersection(validIdentifiers)
        } else {
            completedViews.removeAll()
        }
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            guard !preservingTimeline || newIdentifiers.contains(identifier),
                  let container = standaloneContainers[identifier] else { continue }
            container.isHidden = !completedViews.contains(identifier)
            container.alpha = 1
            container.transform = .identity
        }
    }

    private func updateViews(at elapsed: Float, travelDistance: Float) -> [() -> Void] {
        var completions: [() -> Void] = []
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            guard !completedViews.contains(identifier), elapsed >= layout.startTime,
                  let container = standaloneContainers[identifier] else { continue }
            if elapsed >= layout.endTime {
                container.transform = .identity
                container.alpha = 1
                container.isHidden = false
                completedViews.insert(identifier)
                if let completion = layout.completion { completions.append(completion) }
            } else if !layout.usesBlur {
                // 与 Metal shader 的三次缓出和 smoothstep 淡入共用同一进度。
                let progress = (elapsed - layout.startTime) / (layout.endTime - layout.startTime)
                let remaining = 1 - progress
                let offset = travelDistance * remaining * remaining * remaining
                let fade = min(progress / 0.16, 1)
                container.transform = CGAffineTransform(translationX: 0, y: CGFloat(offset))
                container.alpha = CGFloat(fade * fade * (3 - 2 * fade))
                container.isHidden = false
            }
        }
        return completions
    }

    private func draw() {
        guard window != nil, !isPaused else { return }
        renderer?.draw { elapsed, travel in
            updateViews(at: elapsed, travelDistance: travel)
        }
    }
}
