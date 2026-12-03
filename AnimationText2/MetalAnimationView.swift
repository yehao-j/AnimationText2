import MetalKit
import UIKit

enum MetalStandaloneViewAlignment {
    case left
    case center
    case right
}

enum MetalAnimationItem {
    case text(String)
    /// 作为行内元素紧跟前一个元素排版，直接读取 view.bounds.size，并在当前行内垂直居中；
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
    /// 标记流式内容结束。所有分段的入场动画完成后触发 onAnimationComplete。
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
    private var metalViews: [MetalContentView] = []
    private let contentHeight: CGFloat
    private var device: MTLDevice?
    private var renderer: AnimationRenderer?
    private var storedItems: [MetalAnimationItem] = []
    private var lastContentScale: CGFloat = 0
    private var lastReportedContentHeight: CGFloat?
    private var completedSegmentIndexes: Set<Int> = []

    private var didReportAnimationComplete = false
    private var playbackID = UUID()
    private var fadeAnimator: UIViewPropertyAnimator?
    private var fadeCompletions: [() -> Void] = []

    private var needsContentLayout = false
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
    override var backgroundColor: UIColor? {
        didSet { metalViews.forEach { $0.backgroundColor = backgroundColor } }
    }
    /// 排版与动画配置；修改配置或其中的属性后重新排版并从头播放。
    var configuration: AnimationConfig {
        didSet { invalidateContentLayout() }
    }

    init(
        frame frameRect: CGRect,
        contentHeight: CGFloat,
        configuration: AnimationConfig = .init()
    ) {
        // 排版宽度与单个 Metal 画布高度在创建时确定且不再变化，必须传入有效值。
        precondition(frameRect.width > 0, "MetalAnimationView 需要有效的 frame，width 不能为 0")
        precondition(contentHeight > 0, "MetalAnimationView 需要有效的 contentHeight，contentHeight 不能为 0")
        self.configuration = configuration
        self.contentHeight = contentHeight
        self.device = MTLCreateSystemDefaultDevice()
        if let metalDevice =  self.device {
            do {
                renderer = try AnimationRenderer(device: metalDevice, pixelFormat: .bgra8Unorm)
            } catch {
                initializationError = error.localizedDescription
            }
        } else {
            initializationError = "这台设备不支持 Metal"
        }
        super.init(frame: frameRect)
        backgroundColor = .clear
        configureRenderer()
        appendMetalView()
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
        guard isRenderingEnabled, !appendLayoutScheduled else { return }
        appendLayoutScheduled = true
        let expectedPlayback = playbackID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.playbackID == expectedPlayback else { return }
            self.appendLayoutScheduled = false
            self.layoutItemsIfNeeded()
        }
    }

    func layoutItemsIfNeeded() {
        guard isRenderingEnabled, fadeAnimator == nil, let renderer, !items.isEmpty,
              bounds.width > 0, contentHeight > 0 else { return }
        let contentScale = metalViews[0].contentScaleFactor
        guard needsContentLayout || contentScale != lastContentScale else { return }
        let preservingTimeline = needsContentLayout && canPreserveTimeline

        do {
            let contentSegments = try renderer.layout(
                items: items,
                configuration: configuration,
                contentRect: CGRect(x: 0, y: 0, width: bounds.width, height: contentHeight),
                viewportSize: CGSize(width: bounds.width, height: contentHeight),
                contentScale: contentScale,
                preservingTimeline: preservingTimeline
            )
            updateMetalViews(with: contentSegments, preservingTimeline: preservingTimeline)
            lastContentScale = contentScale
            needsContentLayout = false
            canPreserveTimeline = true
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
        metalViews.forEach { $0.isPaused = true }
        animator.startAnimation()
    }

    /// 清除上一轮流式内容和时间轴，下一次 append 从头播放。
    func reset() {
        playbackID = UUID()
        cancelFadeOut()
        storedItems = []
        needsContentLayout = true
        canPreserveTimeline = false
        appendLayoutScheduled = false
        lastContentScale = 0
        lastReportedContentHeight = nil
        completedSegmentIndexes.removeAll()
        didReportAnimationComplete = false
        clipsToBounds = false
        renderer?.reset()
        metalViews.forEach {
            $0.isPaused = true
            $0.clearContent()
            $0.removeFromSuperview()
        }
        metalViews.removeAll()
        appendMetalView().isPaused = true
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
        renderer?.onSegmentComplete = { [weak self] segmentIndex in
            guard let self else { return }
            self.completedSegmentIndexes.insert(segmentIndex)
            // 序号 0 的 contentView 负责驱动整体事件（高度回调、性能统计），
            // 要等所有分段都完成后才能暂停，因此不在这里单独停掉它。
            if segmentIndex != 0, self.metalViews.indices.contains(segmentIndex) {
                self.metalViews[segmentIndex].isPaused = true
            }
            guard self.completedSegmentIndexes.count == self.metalViews.count else { return }
            self.metalViews.forEach { $0.isPaused = true }
            guard !self.needsContentLayout, !self.didReportAnimationComplete else { return }
            self.didReportAnimationComplete = true
            let expectedPlayback = self.playbackID
            self.onAnimationComplete?()
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.playbackID == expectedPlayback, self.fadeAnimator == nil else { return }
                self.clipsToBounds = true
            }
        }
        renderer?.onItemAnimationStart = { [weak self] height in
            guard let self else { return }
            guard self.lastReportedContentHeight != height else { return }
            self.lastReportedContentHeight = height
            self.frame.size.height = height
            self.onRenderedContentHeight?(height)
        }
    }

    @discardableResult
    private func appendMetalView() -> MetalContentView {
        let index = metalViews.count
        let metalView = MetalContentView(
            frame: CGRect(x: 0, y: 0, width: bounds.width, height: contentHeight),
            device: device,
            renderer: renderer,
            segmentIndex: index
        )
        
        metalView.backgroundColor = backgroundColor
        metalView.onNeedsLayout = { [weak self] in
            self?.layoutItemsIfNeeded()
        }
        metalViews.append(metalView)
        addSubview(metalView)
        return metalView
    }

    private func updateMetalViews(
        with contentSegments: [AnimationContentSegment],
        preservingTimeline: Bool
    ) {
        completedSegmentIndexes.removeAll()
        if !preservingTimeline { didReportAnimationComplete = false }
        while metalViews.count < contentSegments.count {
            appendMetalView()
        }
        while metalViews.count > contentSegments.count {
            metalViews.removeLast().removeFromSuperview()
        }
        var y: CGFloat = 0
        for (index, segment) in contentSegments.enumerated() {
            let metalView = metalViews[index]
            metalView.frame.origin.y = y
            metalView.applyStandaloneViewLayouts(
                segment.standaloneViewLayouts,
                preservingTimeline: preservingTimeline
            )
            metalView.isPaused = false
            y += segment.visibleHeight + configuration.resolvedLineSpacing
        }
    }

    private func invalidateContentLayout() {
        if fadeAnimator != nil {
            playbackID = UUID()
            appendLayoutScheduled = false
            cancelFadeOut()
        }
        needsContentLayout = true
        canPreserveTimeline = false
        layoutItemsIfNeeded()
    }
}

private final class MetalContentView: MTKView, MTKViewDelegate {
    var onNeedsLayout: (() -> Void)?
    private let renderer: AnimationRenderer?
    private let segmentIndex: Int
    private var standaloneViewLayouts: [StandaloneViewLayout] = []
    private var completedViews = Set<ObjectIdentifier>()
    private var standaloneContainers: [ObjectIdentifier: UIView] = [:]

    init(
        frame frameRect: CGRect,
        device: MTLDevice?,
        renderer: AnimationRenderer?,
        segmentIndex: Int
    ) {
        self.renderer = renderer
        self.segmentIndex = segmentIndex
        super.init(frame: frameRect, device: device)
        colorPixelFormat = .bgra8Unorm
        clipsToBounds = true
        clearColor = MTLClearColor(red: 0.965, green: 0.957, blue: 0.935, alpha: 1)
        framebufferOnly = true
        enableSetNeedsDisplay = false
        isPaused = false
        preferredFramesPerSecond = 60
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var backgroundColor: UIColor? {
        didSet {
            guard let backgroundColor else {
                clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                return
            }
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            guard backgroundColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return }
            clearColor = MTLClearColor(
                red: Double(red),
                green: Double(green),
                blue: Double(blue),
                alpha: Double(alpha)
            )
        }
    }

    func applyStandaloneViewLayouts(
        _ layouts: [StandaloneViewLayout],
        preservingTimeline: Bool
    ) {
        standaloneViewLayouts = layouts
        // 这一分段的所有帧按事务呈现，避免异步帧抢在交接帧之前显示。
        presentsWithTransaction = !layouts.isEmpty
        layoutStandaloneViews(preservingTimeline: preservingTimeline)
    }

    func clearContent() {
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            if let container = standaloneContainers[identifier], layout.view.superview === container {
                layout.view.removeFromSuperview()
            }
        }
        standaloneViewLayouts.removeAll()
        completedViews.removeAll()
        standaloneContainers.values.forEach { $0.removeFromSuperview() }
        standaloneContainers.removeAll()
        presentsWithTransaction = false
    }

    private func layoutStandaloneViews(preservingTimeline: Bool) {
        let validIdentifiers = Set(standaloneViewLayouts.map { ObjectIdentifier($0.view) })
        let staleIdentifiers = standaloneContainers.keys.filter { !validIdentifiers.contains($0) }
        for identifier in staleIdentifiers {
            standaloneContainers[identifier]?.removeFromSuperview()
            standaloneContainers.removeValue(forKey: identifier)
        }

        var newIdentifiers = Set<ObjectIdentifier>()
        for layout in standaloneViewLayouts {
            let identifier = ObjectIdentifier(layout.view)
            let container: UIView
            if let existingContainer = standaloneContainers[identifier] {
                container = existingContainer
            } else {
                container = UIView()
                container.isHidden = true
                container.addSubview(layout.view)
                addSubview(container)
                standaloneContainers[identifier] = container
                newIdentifiers.insert(identifier)
            }
            container.bounds.size = layout.frame.size
            container.center = CGPoint(x: layout.frame.midX, y: layout.frame.midY)
            layout.view.center = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
            layout.view.setNeedsLayout()
            layout.view.layoutIfNeeded()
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

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        onNeedsLayout?()
        if isPaused {
            draw(in: view)
        }
    }

    func draw(in view: MTKView) {
        renderer?.draw(in: view, segmentIndex: segmentIndex, updateViews: updateViews)
    }
}
