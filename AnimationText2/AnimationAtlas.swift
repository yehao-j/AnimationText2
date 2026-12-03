import CoreText
import Metal
import UIKit

/// 控件在 bounds 外仍需显示的左右空间，例如阴影。
protocol MetalAnimationHorizontalOverflowProviding {
    var horizontalAnimationOverflow: CGFloat { get }
}

enum MetalInlineViewShadow {
    private static let color = UIColor.red.cgColor
    private static let opacity: Float = 0.65
    private static let radius: CGFloat = 5
    private static let offset = CGSize(width: 0, height: 6)

    static let horizontalOverflow = radius * 3
    static let topOverflow = horizontalOverflow - offset.height
    static let bottomOverflow = horizontalOverflow + offset.height

    static func apply(to layer: CALayer) {
        layer.shadowColor = color
        layer.shadowOpacity = opacity
        layer.shadowRadius = radius
        layer.shadowOffset = offset
        layer.shadowPath = nil
    }

    static func render(_ image: UIImage, in context: CGContext, at origin: CGPoint) {
        let layer = CALayer()
        layer.bounds.size = image.size
        layer.contents = image.cgImage
        layer.contentsScale = image.scale
        apply(to: layer)
        // 离屏图集的 base space 使用像素，Y 轴方向与 UIKit 相反。
        layer.shadowRadius *= image.scale
        layer.shadowOffset = CGSize(width: offset.width * image.scale, height: -offset.height * image.scale)
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: 1, y: -1)
        layer.render(in: context)
    }
}

struct AnimationInstance {
    var origin: SIMD2<Float>
    let size: SIMD2<Float>
    let uvOrigin: SIMD2<Float>
    let uvSize: SIMD2<Float>
    let blurUVOrigin: SIMD2<Float>
    let blurUVSize: SIMD2<Float>
    let delay: Float
    let endTime: Float
    let hidesAfterAnimation: Float
    let inlineSegmentIndex: Int32
}

struct StandaloneViewLayout {
    let view: UIView
    var frame: CGRect
    let horizontalOverflow: CGFloat
    let showsInlineShadow: Bool
    let usesBlur: Bool
    let startTime: Float
    let endTime: Float
    let completion: (() -> Void)?
}

struct AnimationItemHeight {
    let delay: Float
    let height: CGFloat
}

struct AnimationContentSegment {
    let contentOffsetY: CGFloat
    let renderOffsetY: CGFloat
    let displayOffsetY: CGFloat
    let visibleHeight: CGFloat
    let standaloneViewLayouts: [StandaloneViewLayout]
    let nativeBottomPadding: CGFloat
    let snapshotBottomPadding: CGFloat
}

struct AnimationAtlas {
    let texture: MTLTexture
    let instances: [AnimationInstance]
    let itemHeights: [AnimationItemHeight]
    let contentSegments: [AnimationContentSegment]
    /// 每个 contentSegment 内最后一个动画单元的完成时刻；contentView 据此各自上报完成。
    let segmentAnimationEnds: [Float]
    /// 按动画实例生成顺序排列的 delay；流式追加重建时旧实例沿用这些时刻，保证不重播。
    let sequenceDelays: [Float]
    let blurAtlasSize: CGSize
    let horizontalRenderPadding: CGFloat
    let itemDuration: Float
    let hasEnd: Bool
    let pixelsPerPoint: Float
    let maxBlur: Float
}

enum AnimationAtlasError: LocalizedError {
    case cannotCreateContext
    case cannotCreateTexture
    case atlasOverflow

    var errorDescription: String? {
        switch self {
        case .cannotCreateContext: return "无法创建动画图集上下文"
        case .cannotCreateTexture: return "无法创建 Metal 动画纹理"
        case .atlasOverflow: return "动画图集超出纹理尺寸限制"
        }
    }
}

enum AnimationAtlasBuilder {
    private static var lineColors: [Int: UIColor] = [:]

    private struct TextItem {
        let itemIndex: Int
        let range: NSRange
    }

    private struct TextLayout {
        var glyphsByItem: [Int: [PositionedGlyph]] = [:]
        var inlineFrames: [Int: CGRect] = [:]
        var standaloneFrames: [Int: CGRect] = [:]
        var itemHeights: [Int: CGFloat] = [:]
        var lineFrames: [CGRect] = []
    }

    private struct TextSegment {
        let glyphsByItem: [Int: [PositionedGlyph]]
        let inlineFrames: [Int: CGRect]
        let itemHeights: [Int: CGFloat]
        let lineFrames: [CGRect]
        let height: CGFloat
    }

    private struct AttributedTextContent {
        let attributedText: NSMutableAttributedString
        let textItems: [TextItem]
        let inlineItems: [Int: InlineItem]
    }

    private struct InlineItem {
        let itemIndex: Int
        let size: CGSize
    }

    private final class InlineViewMetrics {
        let width: CGFloat

        init(width: CGFloat) {
            self.width = width
        }
    }

    private struct PositionedGlyph {
        let glyph: CGGlyph
        let font: CTFont
        let baseline: CGPoint
        let localBounds: CGRect
    }

    private struct GlyphKey: Hashable {
        let glyph: CGGlyph
        let fontName: String
        let pointSize: Float
        let baseline: CGPoint
    }

    private enum RasterKey: Hashable {
        case text(String, [GlyphKey])
        case view(Int)
        case lineBackground(Int)
    }

    private struct Raster {
        let size: CGSize
        let draw: (CGContext, CGRect) -> Void
    }

    private struct Description {
        let key: RasterKey
        let bounds: CGRect
        let delay: Float
        let participatesInTimeline: Bool
        /// true 表示动画结束后丢弃 Metal 快照、由真实 view 接管显示；false 则快照保持最终帧。
        let hidesAfterAnimation: Bool
        let inlineViewCenterY: CGFloat?
    }

    static func build(
        items: [MetalAnimationItem],
        configuration: AnimationConfig,
        contentRect: CGRect,
        viewportSize: CGSize,
        contentScale: CGFloat,
        existingDelays: [Float],
        elapsed: Float,
        device: MTLDevice
    ) throws -> AnimationAtlas {
        let font = configuration.font
        let lineHeight = configuration.resolvedLineHeight
        let textColor = configuration.textColor
        let letterSpacing = configuration.letterSpacing
        let lineSpacing = configuration.resolvedLineSpacing
        let showsRandomLineColors = configuration.showsRandomLineColors
        let maxBlur = max(0, configuration.maxBlur)
        let itemDuration = configuration.resolvedDuration
        let stagger = configuration.stagger
        let scale = max(1, contentScale)
        // sequence 是动画实例的生成序号（空白文本不产生实例、不占序号）。旧实例沿用
        // existingDelays，新实例从 max(队尾 delay + stagger, 当前已播时间) 起依次错开；
        // 整段重置即 existingDelays = []、elapsed = 0 的特例。
        let firstNewDelay = max(
            (existingDelays.last ?? -stagger) + stagger,
            elapsed
        )
        func delay(for sequence: Int) -> Float {
            if sequence < existingDelays.count { return existingDelays[sequence] }
            return firstNewDelay + Float(sequence - existingDelays.count) * stagger
        }
        let measuredContentHeight = measureContentHeight(
            items: items,
            font: font,
            textAlignment: configuration.textAlignment,
            lineHeight: lineHeight,
            textColor: textColor,
            letterSpacing: letterSpacing,
            lineSpacing: lineSpacing,
            contentRect: contentRect
        )
        let layoutHeight = max(viewportSize.height, measuredContentHeight)
        let layoutContentRect = CGRect(
            x: contentRect.minX,
            y: contentRect.minY,
            width: contentRect.width,
            height: layoutHeight
        )
        let layoutViewportSize = CGSize(width: viewportSize.width, height: layoutHeight)
        let textLayout = layoutText(
            items: items,
            font: font,
            textAlignment: configuration.textAlignment,
            lineHeight: lineHeight,
            textColor: textColor,
            letterSpacing: letterSpacing,
            lineSpacing: lineSpacing,
            contentRect: layoutContentRect,
            viewportSize: layoutViewportSize
        )
        let glyphsByItem = textLayout.glyphsByItem

        var descriptions: [Description] = []
        var standaloneViewLayouts: [StandaloneViewLayout] = []
        var itemHeights: [AnimationItemHeight] = []
        var rasters: [RasterKey: Raster] = [:]

        for (itemIndex, item) in items.enumerated() {
            let itemDelay = delay(for: itemHeights.count)
            switch item {
            case .text(let text):
                guard let description = makeTextDescription(
                    text: text,
                    textColor: textColor,
                    glyphs: glyphsByItem[itemIndex] ?? [],
                    delay: itemDelay,
                    rasters: &rasters
                ) else { continue }
                descriptions.append(description)
            case .inlineView(let view, _, let usesBlur, let completion),
                 .standaloneView(let view, _, let usesBlur, let completion):
                guard let frame = textLayout.inlineFrames[itemIndex] ?? textLayout.standaloneFrames[itemIndex] else {
                    continue
                }
                let showsInlineShadow = textLayout.inlineFrames[itemIndex] != nil
                let viewOverflow = (view as? MetalAnimationHorizontalOverflowProviding)?.horizontalAnimationOverflow ?? 0
                let overflow = max(viewOverflow, showsInlineShadow ? MetalInlineViewShadow.horizontalOverflow : 0)
                standaloneViewLayouts.append(StandaloneViewLayout(
                    view: view,
                    frame: frame,
                    horizontalOverflow: overflow,
                    showsInlineShadow: showsInlineShadow,
                    usesBlur: usesBlur,
                    startTime: itemDelay,
                    endTime: itemDelay + itemDuration,
                    completion: completion
                ))
                if usesBlur {
                    descriptions.append(makeViewDescription(
                        view: view,
                        itemIndex: itemIndex,
                        frame: frame,
                        horizontalOverflow: overflow,
                        showsInlineShadow: showsInlineShadow,
                        viewportHeight: layoutViewportSize.height,
                        contentScale: scale,
                        delay: itemDelay,
                        rasters: &rasters
                    ))
                }
            case .end:
                continue
            }
            itemHeights.append(AnimationItemHeight(delay: itemDelay, height: textLayout.itemHeights[itemIndex]!))
        }

        let contentSegments = makeContentSegments(
            textLayout: textLayout,
            standaloneViewLayouts: standaloneViewLayouts,
            layoutHeight: layoutHeight,
            segmentHeight: viewportSize.height,
            lineSpacing: lineSpacing
        )
        var segmentAnimationEnds = [Float](repeating: 0, count: contentSegments.count)
        itemHeights = itemHeights.map { itemHeight in
            let segmentIndex = contentSegments.lastIndex {
                itemHeight.height > $0.contentOffsetY
            } ?? 0
            segmentAnimationEnds[segmentIndex] = max(
                segmentAnimationEnds[segmentIndex],
                itemHeight.delay + itemDuration
            )
            return AnimationItemHeight(
                delay: itemHeight.delay,
                height: itemHeight.height + contentSegments[segmentIndex].displayOffsetY
            )
        }

        if showsRandomLineColors {
            let backgrounds = textLayout.lineFrames.enumerated().map { lineIndex, frame in
                let key = RasterKey.lineBackground(lineIndex)
                let color: UIColor
                if let existingColor = lineColors[lineIndex] {
                    color = existingColor
                } else {
                    color = UIColor(
                        hue: .random(in: 0...1),
                        saturation: 0.7,
                        brightness: 1,
                        alpha: 0.5
                    )
                    lineColors[lineIndex] = color
                }
                rasters[key] = Raster(size: frame.size) { context, rect in
                    context.setFillColor(color.cgColor)
                    context.fill(rect)
                }
                return Description(
                    key: key,
                    bounds: CGRect(
                        x: frame.minX,
                        y: layoutViewportSize.height - frame.maxY,
                        width: frame.width,
                        height: frame.height
                    ),
                    delay: 0,
                    participatesInTimeline: false,
                    hidesAfterAnimation: false,
                    inlineViewCenterY: nil
                )
            }
            descriptions.insert(contentsOf: backgrounds, at: 0)
        }

        return try makeAtlas(
            descriptions: descriptions,
            itemHeights: itemHeights,
            contentSegments: contentSegments,
            segmentAnimationEnds: segmentAnimationEnds,
            rasters: rasters,
            hasEnd: items.contains { item in
                if case .end = item { return true }
                return false
            },
            maxBlur: maxBlur,
            itemDuration: itemDuration,
            viewportWidth: viewportSize.width,
            contentScale: scale,
            device: device
        )
    }

    private static func measureContentHeight(
        items: [MetalAnimationItem],
        font: UIFont,
        textAlignment: NSTextAlignment,
        lineHeight: CGFloat,
        textColor: UIColor,
        letterSpacing: CGFloat,
        lineSpacing: CGFloat,
        contentRect: CGRect
    ) -> CGFloat {
        var height: CGFloat = 0
        var index = 0
        while index < items.count {
            if case .standaloneView(let view, _, _, _) = items[index] {
                height += max(0, view.bounds.height) + lineSpacing
                index += 1
                continue
            }

            let segmentStart = index
            while index < items.count {
                if case .standaloneView = items[index] { break }
                index += 1
            }
            let content = makeAttributedText(
                items: items,
                range: segmentStart..<index,
                font: font,
                textAlignment: textAlignment,
                lineHeight: lineHeight,
                letterSpacing: letterSpacing,
                lineSpacing: lineSpacing,
                textColor: textColor
            )
            guard content.attributedText.length > 0 else { continue }
            let framesetter = CTFramesetterCreateWithAttributedString(content.attributedText)
            let suggestedSize = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: content.attributedText.length),
                nil,
                CGSize(width: contentRect.width, height: CGFloat.greatestFiniteMagnitude),
                nil
            )
            let textHeight = ceil(suggestedSize.height)
            height += textHeight
            if textHeight > 0 {
                height += lineSpacing
            }
        }
        return height
    }

    private static func makeContentSegments(
        textLayout: TextLayout,
        standaloneViewLayouts: [StandaloneViewLayout],
        layoutHeight: CGFloat,
        segmentHeight: CGFloat,
        lineSpacing: CGFloat
    ) -> [AnimationContentSegment] {
        let rowFrames = (textLayout.lineFrames + Array(textLayout.standaloneFrames.values)).sorted {
            $0.minY < $1.minY
        }
        var contentOffsets: [CGFloat] = [0]
        var currentOffset: CGFloat = 0
        var currentSegmentHasRows = false
        for frame in rowFrames {
            if currentSegmentHasRows && frame.maxY - currentOffset > segmentHeight {
                currentOffset = frame.minY
                contentOffsets.append(currentOffset)
                currentSegmentHasRows = false
            }
            currentSegmentHasRows = true
        }

        var layoutsBySegment = Array(
            repeating: [StandaloneViewLayout](),
            count: contentOffsets.count
        )
        for layout in standaloneViewLayouts {
            let segmentIndex = contentOffsets.lastIndex {
                layout.frame.midY >= $0
            } ?? 0
            var localLayout = layout
            localLayout.frame.origin.y -= contentOffsets[segmentIndex]
            layoutsBySegment[segmentIndex].append(localLayout)
        }

        return contentOffsets.enumerated().map { index, contentOffset in
            let visibleHeight = index + 1 < contentOffsets.count
                ? contentOffsets[index + 1] - contentOffset
                : segmentHeight
            let layouts = layoutsBySegment[index]
            return AnimationContentSegment(
                contentOffsetY: contentOffset,
                renderOffsetY: contentOffset + segmentHeight - layoutHeight,
                displayOffsetY: CGFloat(index) * lineSpacing,
                visibleHeight: visibleHeight,
                standaloneViewLayouts: layouts,
                nativeBottomPadding: layouts.contains(where: \.showsInlineShadow) ? MetalInlineViewShadow.bottomOverflow : 0,
                snapshotBottomPadding: layouts.contains { $0.showsInlineShadow && $0.usesBlur } ? MetalInlineViewShadow.bottomOverflow : 0
            )
        }
    }

    private static func layoutText(
        items: [MetalAnimationItem],
        font: UIFont,
        textAlignment: NSTextAlignment,
        lineHeight: CGFloat,
        textColor: UIColor,
        letterSpacing: CGFloat,
        lineSpacing: CGFloat,
        contentRect: CGRect,
        viewportSize: CGSize
    ) -> TextLayout {
        var layout = TextLayout()
        var cursorY = contentRect.maxY
        var index = 0

        while index < items.count {
            if case .standaloneView(let view, let alignment, _, _) = items[index] {
                let size = view.bounds.size
                let width = min(max(0, size.width), viewportSize.width)
                let height = max(0, size.height)
                let x: CGFloat
                switch alignment {
                case .left:
                    x = 0
                case .center:
                    x = (viewportSize.width - width) / 2
                case .right:
                    x = viewportSize.width - width
                }
                let frame = CGRect(
                    x: x,
                    y: viewportSize.height - cursorY,
                    width: width,
                    height: height
                )
                layout.standaloneFrames[index] = frame
                layout.itemHeights[index] = frame.maxY
                cursorY -= height + lineSpacing
                index += 1
                continue
            }

            let segmentStart = index
            while index < items.count {
                if case .standaloneView = items[index] { break }
                index += 1
            }
            let segment = layoutTextSegment(
                items: items,
                range: segmentStart..<index,
                font: font,
                textAlignment: textAlignment,
                lineHeight: lineHeight,
                textColor: textColor,
                letterSpacing: letterSpacing,
                lineSpacing: lineSpacing,
                contentRect: contentRect,
                viewportHeight: viewportSize.height,
                top: cursorY
            )
            for (itemIndex, glyphs) in segment.glyphsByItem {
                layout.glyphsByItem[itemIndex, default: []].append(contentsOf: glyphs)
            }
            for (itemIndex, frame) in segment.inlineFrames {
                layout.inlineFrames[itemIndex] = frame
            }
            for (itemIndex, height) in segment.itemHeights {
                layout.itemHeights[itemIndex] = height
            }
            layout.lineFrames.append(contentsOf: segment.lineFrames)
            cursorY -= segment.height
            if segment.height > 0 {
                cursorY -= lineSpacing
            }
        }
        return layout
    }

    private static func layoutTextSegment(
        items: [MetalAnimationItem],
        range: Range<Int>,
        font: UIFont,
        textAlignment: NSTextAlignment,
        lineHeight: CGFloat,
        textColor: UIColor,
        letterSpacing: CGFloat,
        lineSpacing: CGFloat,
        contentRect: CGRect,
        viewportHeight: CGFloat,
        top: CGFloat
    ) -> TextSegment {
        let content = makeAttributedText(
            items: items,
            range: range,
            font: font,
            textAlignment: textAlignment,
            lineHeight: lineHeight,
            letterSpacing: letterSpacing,
            lineSpacing: lineSpacing,
            textColor: textColor
        )
        let attributedText = content.attributedText
        let textItems = content.textItems
        let inlineItems = content.inlineItems

        guard attributedText.length > 0 else {
            return TextSegment(
                glyphsByItem: [:],
                inlineFrames: [:],
                itemHeights: [:],
                lineFrames: [],
                height: 0
            )
        }

        let framesetter = CTFramesetterCreateWithAttributedString(attributedText)
        let suggestedSize = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attributedText.length),
            nil,
            CGSize(width: contentRect.width, height: CGFloat.greatestFiniteMagnitude),
            nil
        )
        let textHeight = ceil(suggestedSize.height)
        let visibleHeight = min(textHeight, max(0, top - contentRect.minY))
        var glyphsByItem: [Int: [PositionedGlyph]] = [:]
        var inlineFrames: [Int: CGRect] = [:]
        var itemHeights: [Int: CGFloat] = [:]
        var lineFrames: [CGRect] = []

        if visibleHeight > 0 {
            let frameRect = CGRect(
                x: contentRect.minX,
                y: top - visibleHeight,
                width: contentRect.width,
                height: visibleHeight
            )
            let path = CGPath(rect: frameRect, transform: nil)
            let frame = CTFramesetterCreateFrame(
                framesetter,
                CFRange(location: 0, length: attributedText.length),
                path,
                nil
            )
            let lines = CTFrameGetLines(frame) as! [CTLine]
            var lineOrigins = [CGPoint](repeating: .zero, count: lines.count)
            CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &lineOrigins)

            for (lineIndex, line) in lines.enumerated() {
                let lineTop = top - CGFloat(lineIndex) * (lineHeight + lineSpacing)
                lineFrames.append(CGRect(
                    x: frameRect.minX,
                    y: viewportHeight - lineTop,
                    width: frameRect.width,
                    height: lineHeight
                ))
                let itemHeight = lineFrames[lineIndex].maxY
                let runs = CTLineGetGlyphRuns(line) as! [CTRun]
                for run in runs {
                    let runRange = CTRunGetStringRange(run)
                    if let inlineItem = inlineItems[runRange.location] {
                        var position = CGPoint.zero
                        CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                        let displayHeight = max(0, inlineItem.size.height)
                        inlineFrames[inlineItem.itemIndex] = CGRect(
                            x: frameRect.minX + lineOrigins[lineIndex].x + position.x,
                            y: viewportHeight - lineTop + (lineHeight - displayHeight) / 2,
                            width: inlineItem.size.width,
                            height: displayHeight
                        )
                        itemHeights[inlineItem.itemIndex] = itemHeight
                        continue
                    }

                    let attributes = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any]
                    let runUIFont = attributes?[.font] as? UIFont ?? font
                    let runFont = runUIFont as CTFont
                    let glyphCount = CTRunGetGlyphCount(run)
                    var glyphs = [CGGlyph](repeating: 0, count: glyphCount)
                    var positions = [CGPoint](repeating: .zero, count: glyphCount)
                    var stringIndices = [CFIndex](repeating: 0, count: glyphCount)
                    CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
                    CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
                    CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &stringIndices)

                    for index in 0..<glyphCount {
                        guard let textItem = textItem(at: stringIndices[index], in: textItems) else {
                            continue
                        }
                        var localBounds = CGRect.zero
                        var glyph = glyphs[index]
                        CTFontGetBoundingRectsForGlyphs(runFont, .default, &glyph, &localBounds, 1)
                        guard localBounds.width > 0, localBounds.height > 0 else { continue }

                        let baseline = CGPoint(
                            x: frameRect.minX + lineOrigins[lineIndex].x + positions[index].x,
                            y: frameRect.minY + lineOrigins[lineIndex].y + positions[index].y
                        )
                        glyphsByItem[textItem.itemIndex, default: []].append(PositionedGlyph(
                            glyph: glyph,
                            font: runFont,
                            baseline: baseline,
                            localBounds: localBounds
                        ))
                        itemHeights[textItem.itemIndex] = max(
                            itemHeights[textItem.itemIndex] ?? 0,
                            itemHeight
                        )
                    }
                }
            }
        }
        return TextSegment(
            glyphsByItem: glyphsByItem,
            inlineFrames: inlineFrames,
            itemHeights: itemHeights,
            lineFrames: lineFrames,
            height: textHeight
        )
    }

    private static func makeAttributedText(
        items: [MetalAnimationItem],
        range: Range<Int>,
        font: UIFont,
        textAlignment: NSTextAlignment,
        lineHeight: CGFloat,
        letterSpacing: CGFloat,
        lineSpacing: CGFloat,
        textColor: UIColor
    ) -> AttributedTextContent {
        let attributedText = NSMutableAttributedString()
        var textItems: [TextItem] = []
        var inlineItems: [Int: InlineItem] = [:]

        // 间距实现为定宽空格：右间距在行尾被 CoreText 悬挂处理，不计行宽，
        // 因此不会把 inline view 挤到下一行；间距空格不注册 TextItem，光栅化时自动跳过。
        func appendSpacing(width: CGFloat) {
            let delegate = makeInlineViewDelegate(width: width)
            attributedText.append(NSAttributedString(
                string: " ",
                attributes: [kCTRunDelegateAttributeName as NSAttributedString.Key: delegate]
            ))
        }

        for itemIndex in range {
            switch items[itemIndex] {
            case .text(let text):
                textItems.append(TextItem(
                    itemIndex: itemIndex,
                    range: NSRange(location: attributedText.length, length: text.utf16.count)
                ))
                attributedText.append(NSAttributedString(string: text))
            case .inlineView(let view, let spacing, _, _):
                let size = view.bounds.size
                if spacing > 0, itemIndex != items.startIndex {
                    appendSpacing(width: spacing)
                }
                inlineItems[attributedText.length] = InlineItem(itemIndex: itemIndex, size: size)
                let delegate = makeInlineViewDelegate(width: max(0, size.width))
                attributedText.append(NSAttributedString(
                    string: "\u{FFFC}",
                    attributes: [kCTRunDelegateAttributeName as NSAttributedString.Key: delegate]
                ))
                if spacing > 0 {
                    appendSpacing(width: spacing)
                }
            case .standaloneView, .end:
                continue
            }
        }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = textAlignment
        paragraphStyle.minimumLineHeight = lineHeight
        paragraphStyle.maximumLineHeight = lineHeight
        paragraphStyle.lineSpacing = lineSpacing
        paragraphStyle.lineBreakMode = .byCharWrapping
        attributedText.addAttributes([
            .font: font,
            .kern: letterSpacing,
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle
        ], range: NSRange(location: 0, length: attributedText.length))
        return AttributedTextContent(
            attributedText: attributedText,
            textItems: textItems,
            inlineItems: inlineItems
        )
    }

    private static func makeInlineViewDelegate(width: CGFloat) -> CTRunDelegate {
        var callbacks = CTRunDelegateCallbacks(
            version: kCTRunDelegateCurrentVersion,
            dealloc: { pointer in
                Unmanaged<InlineViewMetrics>.fromOpaque(pointer).release()
            },
            getAscent: { _ in 0 },
            getDescent: { _ in 0 },
            getWidth: { pointer in
                Unmanaged<InlineViewMetrics>.fromOpaque(pointer).takeUnretainedValue().width
            }
        )
        let metrics = InlineViewMetrics(width: width)
        return CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(metrics).toOpaque())!
    }

    private static func textItem(at stringIndex: Int, in items: [TextItem]) -> TextItem? {
        var lowerBound = 0
        var upperBound = items.count

        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            let range = items[middle].range
            if stringIndex < range.location {
                upperBound = middle
            } else if stringIndex >= NSMaxRange(range) {
                lowerBound = middle + 1
            } else {
                return items[middle]
            }
        }
        return nil
    }

    private static func makeTextDescription(
        text: String,
        textColor: UIColor,
        glyphs: [PositionedGlyph],
        delay: Float,
        rasters: inout [RasterKey: Raster]
    ) -> Description? {
        guard let firstGlyph = glyphs.first else { return nil }

        var bounds = firstGlyph.localBounds.offsetBy(
            dx: firstGlyph.baseline.x,
            dy: firstGlyph.baseline.y
        )
        for glyph in glyphs.dropFirst() {
            bounds = bounds.union(glyph.localBounds.offsetBy(
                dx: glyph.baseline.x,
                dy: glyph.baseline.y
            ))
        }

        let drawings = glyphs.map {
            PositionedGlyph(
                glyph: $0.glyph,
                font: $0.font,
                baseline: CGPoint(
                    x: $0.baseline.x - bounds.minX,
                    y: $0.baseline.y - bounds.minY
                ),
                localBounds: $0.localBounds
            )
        }
        let glyphKeys = drawings.map {
            GlyphKey(
                glyph: $0.glyph,
                fontName: CTFontCopyPostScriptName($0.font) as String,
                pointSize: Float(CTFontGetSize($0.font)),
                baseline: $0.baseline
            )
        }
        let key = RasterKey.text(text, glyphKeys)
        if rasters[key] == nil {
            rasters[key] = Raster(size: bounds.size) { context, rect in
                context.setFillColor(textColor.cgColor)
                for drawing in drawings {
                    var glyph = drawing.glyph
                    var position = CGPoint(
                        x: rect.minX + drawing.baseline.x,
                        y: rect.minY + drawing.baseline.y
                    )
                    CTFontDrawGlyphs(drawing.font, &glyph, &position, 1, context)
                }
            }
        }
        return Description(
            key: key,
            bounds: bounds,
            delay: delay,
            participatesInTimeline: true,
            hidesAfterAnimation: false,
            inlineViewCenterY: nil
        )
    }

    private static func makeViewDescription(
        view: UIView,
        itemIndex: Int,
        frame: CGRect,
        horizontalOverflow: CGFloat,
        showsInlineShadow: Bool,
        viewportHeight: CGFloat,
        contentScale: CGFloat,
        delay: Float,
        rasters: inout [RasterKey: Raster]
    ) -> Description {
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let key = RasterKey.view(itemIndex)
        let topOverflow = showsInlineShadow ? MetalInlineViewShadow.topOverflow : 0
        let bottomOverflow = showsInlineShadow ? MetalInlineViewShadow.bottomOverflow : 0
        var snapshotFrame = frame.insetBy(dx: -horizontalOverflow, dy: 0)
        snapshotFrame.origin.y -= topOverflow
        snapshotFrame.size.height += topOverflow + bottomOverflow
        let drawView: (CGContext) -> Void = { context in
            if view is MetalAnimationHorizontalOverflowProviding {
                // drawHierarchy 会把控件自身 bounds 外的阴影切掉。
                view.layer.render(in: context)
            } else {
                UIGraphicsPushContext(context)
                let drewHierarchy = view.drawHierarchy(
                    in: CGRect(origin: .zero, size: frame.size),
                    afterScreenUpdates: true
                )
                UIGraphicsPopContext()
                if !drewHierarchy { view.layer.render(in: context) }
            }
        }
        rasters[key] = Raster(size: snapshotFrame.size) { context, rect in
            context.saveGState()
            context.clip(to: rect)
            if showsInlineShadow {
                let format = UIGraphicsImageRendererFormat()
                format.scale = contentScale
                format.preferredRange = .standard
                let rasterSize = CGSize(
                    width: ceil(rect.width * contentScale) / contentScale,
                    height: ceil(rect.height * contentScale) / contentScale
                )
                let snapshot = UIGraphicsImageRenderer(size: rasterSize, format: format).image { rendererContext in
                    let context = rendererContext.cgContext
                    context.translateBy(x: horizontalOverflow, y: topOverflow)
                    drawView(context)
                }
                MetalInlineViewShadow.render(snapshot, in: context, at: CGPoint(x: rect.minX, y: rect.maxY))
            } else {
                context.translateBy(x: rect.minX + horizontalOverflow, y: rect.maxY - topOverflow)
                context.scaleBy(x: 1, y: -1)
                drawView(context)
            }
            context.restoreGState()
        }
        return Description(
            key: key,
            bounds: CGRect(
                x: snapshotFrame.minX,
                y: viewportHeight - snapshotFrame.maxY,
                width: snapshotFrame.width,
                height: snapshotFrame.height
            ),
            delay: delay,
            participatesInTimeline: true,
            hidesAfterAnimation: true,
            inlineViewCenterY: showsInlineShadow ? frame.midY : nil
        )
    }

    private static func makeAtlas(
        descriptions: [Description],
        itemHeights: [AnimationItemHeight],
        contentSegments: [AnimationContentSegment],
        segmentAnimationEnds: [Float],
        rasters: [RasterKey: Raster],
        hasEnd: Bool,
        maxBlur: Float,
        itemDuration: Float,
        viewportWidth: CGFloat,
        contentScale: CGFloat,
        device: MTLDevice
    ) throws -> AnimationAtlas {
        let paddingInPixels = Int(ceil(CGFloat(maxBlur) * contentScale)) + 2
        let atlasWidth = 2048
        var x = 0
        var y = 0
        var rowHeight = 0
        var pixelRectsByKey: [RasterKey: CGRect] = [:]

        for (key, raster) in rasters {
            let width = Int(ceil(raster.size.width * contentScale)) + paddingInPixels * 2
            let height = Int(ceil(raster.size.height * contentScale)) + paddingInPixels * 2
            if width > atlasWidth { throw AnimationAtlasError.atlasOverflow }
            if x + width > atlasWidth {
                x = 0
                y += rowHeight
                rowHeight = 0
            }
            pixelRectsByKey[key] = CGRect(x: x, y: y, width: width, height: height)
            x += width
            rowHeight = max(rowHeight, height)
        }

        let atlasHeight = max(1, y + rowHeight)
        guard atlasHeight <= 16_384 else { throw AnimationAtlasError.atlasOverflow }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: atlasWidth,
            height: atlasHeight,
            bitsPerComponent: 8,
            bytesPerRow: atlasWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AnimationAtlasError.cannotCreateContext
        }

        context.setAllowsAntialiasing(true)
        context.setShouldSmoothFonts(true)
        context.scaleBy(x: contentScale, y: contentScale)

        for (key, pixelRect) in pixelRectsByKey {
            guard let raster = rasters[key] else { continue }
            let padding = CGFloat(paddingInPixels) / contentScale
            let contentRect = CGRect(
                x: pixelRect.minX / contentScale + padding,
                y: pixelRect.minY / contentScale + padding,
                width: raster.size.width,
                height: raster.size.height
            )
            raster.draw(context, contentRect)
        }

        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: atlasWidth,
            height: atlasHeight,
            mipmapped: false
        )
        textureDescriptor.usage = .shaderRead
        textureDescriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: textureDescriptor), let data = context.data else {
            throw AnimationAtlasError.cannotCreateTexture
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, atlasWidth, atlasHeight),
            mipmapLevel: 0,
            withBytes: data,
            bytesPerRow: atlasWidth * 4
        )

        let blurAtlasWidth = atlasWidth
        var blurX = 0
        var blurY = 0
        var blurRowHeight = 0
        let blurPixelRects = descriptions.map { description -> CGRect in
            let pixelRect = pixelRectsByKey[description.key]!
            let width = Int(pixelRect.width)
            let height = Int(pixelRect.height)
            if blurX + width > blurAtlasWidth {
                blurX = 0
                blurY += blurRowHeight
                blurRowHeight = 0
            }
            let blurPixelRect = CGRect(x: blurX, y: blurY, width: width, height: height)
            blurX += width
            blurRowHeight = max(blurRowHeight, height)
            return blurPixelRect
        }
        let blurAtlasHeight = max(1, blurY + blurRowHeight)
        guard blurAtlasHeight <= 16_384 else { throw AnimationAtlasError.atlasOverflow }

        let paddingInPoints = CGFloat(paddingInPixels) / contentScale
        let instances = descriptions.enumerated().map { index, description in
            let pixelRect = pixelRectsByKey[description.key]!
            let blurPixelRect = blurPixelRects[index]
            let hidesAfterAnimation: Float = description.hidesAfterAnimation ? 1 : 0
            let inlineSegmentIndex = description.inlineViewCenterY.flatMap { centerY in
                contentSegments.lastIndex { centerY >= $0.contentOffsetY }
            }
            let absoluteOrigin = CGPoint(
                x: description.bounds.minX - paddingInPoints,
                y: description.bounds.minY - paddingInPoints
            )
            let size = CGSize(
                width: pixelRect.width / contentScale,
                height: pixelRect.height / contentScale
            )
            return AnimationInstance(
                origin: SIMD2(Float(absoluteOrigin.x), Float(absoluteOrigin.y)),
                size: SIMD2(Float(size.width), Float(size.height)),
                uvOrigin: SIMD2(
                    Float(pixelRect.minX / CGFloat(atlasWidth)),
                    Float((CGFloat(atlasHeight) - pixelRect.maxY) / CGFloat(atlasHeight))
                ),
                uvSize: SIMD2(
                    Float(pixelRect.width / CGFloat(atlasWidth)),
                    Float(pixelRect.height / CGFloat(atlasHeight))
                ),
                blurUVOrigin: SIMD2(
                    Float(blurPixelRect.minX / CGFloat(blurAtlasWidth)),
                    Float((CGFloat(blurAtlasHeight) - blurPixelRect.maxY) / CGFloat(blurAtlasHeight))
                ),
                blurUVSize: SIMD2(
                    Float(blurPixelRect.width / CGFloat(blurAtlasWidth)),
                    Float(blurPixelRect.height / CGFloat(blurAtlasHeight))
                ),
                delay: description.delay,
                endTime: description.participatesInTimeline
                    ? description.delay + itemDuration
                    : -.greatestFiniteMagnitude,
                hidesAfterAnimation: hidesAfterAnimation,
                inlineSegmentIndex: Int32(inlineSegmentIndex ?? -1)
            )
        }

        // 以实际绘制范围为准，包含阴影、模糊以及比排版边缘更宽的字形。
        let nativeOverflow = contentSegments.lazy.flatMap(\.standaloneViewLayouts).reduce(CGFloat.zero) { padding, layout in
            max(padding, layout.horizontalOverflow - layout.frame.minX, layout.frame.maxX + layout.horizontalOverflow - viewportWidth)
        }
        let renderOverflow = instances.reduce(nativeOverflow) { padding, instance in
            let minX = CGFloat(instance.origin.x)
            let maxX = minX + CGFloat(instance.size.x)
            return max(padding, -minX, maxX - viewportWidth)
        }

        return AnimationAtlas(
            texture: texture,
            instances: instances,
            itemHeights: itemHeights,
            contentSegments: contentSegments,
            segmentAnimationEnds: segmentAnimationEnds,
            sequenceDelays: itemHeights.map(\.delay),
            blurAtlasSize: CGSize(width: blurAtlasWidth, height: blurAtlasHeight),
            horizontalRenderPadding: ceil(renderOverflow * contentScale) / contentScale,
            itemDuration: itemDuration,
            hasEnd: hasEnd,
            pixelsPerPoint: Float(contentScale),
            maxBlur: maxBlur
        )
    }
}
