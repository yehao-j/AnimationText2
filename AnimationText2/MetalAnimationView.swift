import Metal
import UIKit

enum MetalStandaloneViewAlignment {
    case left
    case center
    case right
}

enum MetalAnimationItem {
    case text(String)
    /// 作为行内元素紧跟前一个元素排版，按 view.bounds.size 与同一行文字垂直居中。
    /// 没有可见字形时按行高居中，阴影只扩展绘制范围。
    /// spacing 为 view 两侧各留出的间距。view 是首个 item 时不加左侧间距；右侧间距用行尾空格
    /// 实现，view 排到行尾时间距悬挂不显示，也不会把 view 挤到下一行。
    /// usesBlur 默认开启，用 Metal 快照播放模糊入场，结束后显示原始 view。
    /// 关闭时由原始 view 直接淡入并移动。两种模式均在入场结束时回调 completion。
    case inlineView(
        UIView,
        spacing: CGFloat = 0,
        usesBlur: Bool = true,
        completion: (() -> Void)? = nil
    )
    /// 原生 View 独占一行并按 alignment 对齐；直接读取 view.bounds.size，宽度夹紧到 MetalAnimationView 宽度。
    /// usesBlur 与 inlineView 相同，关闭时直接显示原始 view 的位移和淡入动画。
    case standaloneView(
        UIView,
        alignment: MetalStandaloneViewAlignment = .left,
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
    private let contentViewport = UIView()
    private var horizontalRenderPadding: CGFloat = 0
    private var topRenderPadding: CGFloat = 0
    private var bottomRenderPadding: CGFloat = 0
    private var renderer: AnimationRenderer?
    private var storedItems: [MetalAnimationItem] = []
    private var lastContentScale: CGFloat = 0
    private var lastReportedContentHeight: CGFloat?
    private var restoreClippingWorkItem: DispatchWorkItem?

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
    /// 每行首个 item 渲染前回调截至该行的累计高度，相同高度不重复回调。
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
            device: device, renderer: renderer
        )
        super.init(frame: frameRect)
        backgroundColor = .clear
        addSubview(contentViewport)
        contentViewport.addSubview(metalView)
        metalView.onNeedsLayout = { [weak self] in self?.layoutItemsIfNeeded() }
        updateContentViewport()
        configureRenderer()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateContentViewport()
    }

    private func updateContentViewport() {
        // 扩展裁切范围，同时让子视图继续使用原来的排版坐标。
        var viewport = bounds.insetBy(dx: -horizontalRenderPadding, dy: 0)
        viewport.origin.y -= topRenderPadding
        viewport.size.height += topRenderPadding + bottomRenderPadding
        contentViewport.bounds = viewport
        contentViewport.center = CGPoint(x: viewport.midX, y: viewport.midY)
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
        let preservingTimeline = canPreserveTimeline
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
            restoreClippingWorkItem?.cancel()
            restoreClippingWorkItem = nil
            contentViewport.clipsToBounds = false
            if !preservingTimeline {
                didReportAnimationComplete = false
                lastReportedContentHeight = nil
                updateRenderedHeight(0, notify: false)
            }
            horizontalRenderPadding = atlas.horizontalRenderPadding
            topRenderPadding = atlas.nativeOverflow.top
            bottomRenderPadding = atlas.nativeOverflow.bottom
            updateContentViewport()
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
        restoreClippingWorkItem?.cancel()
        restoreClippingWorkItem = nil
        didReportAnimationComplete = false
        contentViewport.clipsToBounds = false
        horizontalRenderPadding = 0
        topRenderPadding = 0
        bottomRenderPadding = 0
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
            guard reachedEnd, !self.needsContentLayout else { return }
            self.restoreClippingWorkItem?.cancel()
            let restoreClipping = DispatchWorkItem { [weak self] in
                guard let self, self.fadeAnimator == nil else { return }
                self.contentViewport.clipsToBounds = true
            }
            self.restoreClippingWorkItem = restoreClipping
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: restoreClipping)
            guard !self.didReportAnimationComplete else { return }
            self.didReportAnimationComplete = true
            self.onAnimationComplete?()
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
        updateContentViewport()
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

    func overflow(for view: UIView) -> UIEdgeInsets {
        view.layoutIfNeeded()
        let content = visualBounds(of: view.layer)
        let rect = content.offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
        let overflow = (view as? MetalAnimationHorizontalOverflowProviding)?.horizontalAnimationOverflow ?? 0
        let visualRect = hasShadow(view.layer) ? rect : MetalInlineViewShadow.visualBounds(of: rect)
        return UIEdgeInsets(
            top: max(0, ceil(-visualRect.minY)),
            left: max(0, overflow, ceil(-visualRect.minX)),
            bottom: max(0, ceil(visualRect.maxY - view.bounds.height)),
            right: max(0, overflow, ceil(visualRect.maxX - view.bounds.width))
        )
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
        if hasShadow(view.layer) {
            shadowView.layer.shadowOpacity = 0
        } else {
            MetalInlineViewShadow.apply(to: shadowView.layer)
        }
    }

    private func visualBounds(of layer: CALayer) -> CGRect {
        guard !layer.masksToBounds else { return layer.bounds }
        let bounds = (layer.sublayers ?? []).reduce(into: layer.bounds) { bounds, child in
            guard !child.isHidden, child.opacity > 0 else { return }
            bounds = bounds.union(layer.convert(visualBounds(of: child), from: child))
        }
        return shadowBounds(bounds, on: layer)
    }

    private func shadowBounds(_ bounds: CGRect, on layer: CALayer) -> CGRect {
        guard hasShadow(layer) else { return bounds }
        let radius = layer.shadowRadius * 3
        let shadow = (layer.shadowPath?.boundingBoxOfPath ?? bounds)
            .insetBy(dx: -radius, dy: -radius)
            .offsetBy(dx: layer.shadowOffset.width, dy: layer.shadowOffset.height)
        return bounds.union(shadow)
    }

    private func hasShadow(_ layer: CALayer) -> Bool {
        layer.shadowOpacity > 0 && (layer.shadowColor?.alpha ?? 0) > 0
    }
}

extension UIView {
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

    private let renderLayer = CAMetalLayer()
    private let backgroundLayer = CALayer()
    private let settledTextLayer = CALayer()
    private let standaloneContentView = UIView()
    private let renderer: AnimationRenderer?
    private var displayLink: CADisplayLink?
    private var lineFrames: [CGRect] = []
    private var lineBackgrounds: [CALayer] = []
    private var visibleLineCount = 0
    private var standaloneViewLayouts: [StandaloneViewLayout] = []
    private var appliedLayouts: [ObjectIdentifier: StandaloneViewLayout] = [:]
    private var completedViews = Set<ObjectIdentifier>()
    private var standaloneContainers: [ObjectIdentifier: UIView] = [:]
    private var nativeOverflow = UIEdgeInsets.zero
    private var horizontalPadding: CGFloat = 0

    init(frame frameRect: CGRect, device: MTLDevice?, renderer: AnimationRenderer?) {
        self.renderer = renderer
        super.init(frame: frameRect)
        layer.addSublayer(backgroundLayer)
        layer.addSublayer(settledTextLayer)
        renderLayer.device = device
        renderLayer.pixelFormat = .bgra8Unorm
        renderLayer.isOpaque = false
        renderLayer.isHidden = true
        renderLayer.presentsWithTransaction = true
        layer.addSublayer(renderLayer)
        standaloneContentView.clipsToBounds = true
        addSubview(standaloneContentView)

        if let renderer {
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
        var nativeBounds = bounds.insetBy(dx: -horizontalPadding, dy: 0)
        nativeBounds.origin.y -= nativeOverflow.top
        nativeBounds.size.height += nativeOverflow.top + nativeOverflow.bottom
        standaloneContentView.bounds = nativeBounds
        standaloneContentView.center = CGPoint(x: nativeBounds.midX, y: nativeBounds.midY)
        updateLineBackgrounds()
    }

    func apply(_ atlas: AnimationAtlas, preservingTimeline: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if !preservingTimeline {
            renderLayer.isHidden = true
            settledTextLayer.sublayers = nil
        }
        lineFrames = atlas.lineFrames
        nativeOverflow = atlas.nativeOverflow
        horizontalPadding = atlas.horizontalRenderPadding
        standaloneViewLayouts = atlas.standaloneViewLayouts
        layoutStandaloneViews(preservingTimeline: preservingTimeline)
        updateHeight(bounds.height, width: bounds.width)
    }

    func clearContent() {
        renderLayer.isHidden = true
        settledTextLayer.sublayers = nil
        lineFrames = []
        updateLineBackgrounds()
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            if let container = standaloneContainers[identifier], container.superview === standaloneContentView,
               layout.view.isDescendant(of: container) {
                layout.view.removeFromSuperview()
            }
        }
        standaloneViewLayouts.removeAll()
        completedViews.removeAll()
        appliedLayouts.removeAll()
        standaloneContentView.subviews.forEach { $0.removeFromSuperview() }
        standaloneContainers.removeAll()
        nativeOverflow = .zero
        horizontalPadding = 0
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
            if let container = standaloneContainers[identifier], container.superview === standaloneContentView {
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
               old.overflow == layout.overflow, existingContainer?.superview === standaloneContentView {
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
            if container !== existingContainer, existingContainer?.superview === standaloneContentView {
                existingContainer?.removeFromSuperview()
            }
            if container.superview !== standaloneContentView {
                container.isHidden = true
                standaloneContentView.addSubview(container)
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
            container.isHidden = true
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
        renderer?.draw(in: renderLayer) { elapsed, travel, textImages in
            for text in textImages {
                let textLayer = CALayer()
                textLayer.frame = text.frame
                textLayer.contents = text.image
                textLayer.contentsScale = CGFloat(text.image.width) / text.frame.width
                settledTextLayer.addSublayer(textLayer)
            }
            return updateViews(at: elapsed, travelDistance: travel)
        }
    }
}
