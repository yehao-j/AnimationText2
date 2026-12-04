import CoreText
import Metal
import UIKit

/// 控件在 bounds 外仍需显示的左右空间，例如阴影。
protocol MetalAnimationHorizontalOverflowProviding {
    var horizontalAnimationOverflow: CGFloat { get }
}

struct AnimationInstance {
    let origin: SIMD2<Float>
    let size: SIMD2<Float>
    let uvOrigin: SIMD2<Float>
    let uvSize: SIMD2<Float>
    let blurUVOrigin: SIMD2<Float>
    let blurUVSize: SIMD2<Float>
    let delay: Float
}

struct StandaloneViewLayout {
    let itemIndex: Int
    let view: UIView
    let frame: CGRect
    let overflow: UIEdgeInsets
    let inlineContainer: MetalInlineViewContainer?
    var usesBlur: Bool
    let startTime: Float
    let endTime: Float
    let completion: (() -> Void)?

    var snapshotBounds: CGRect {
        CGRect(
            x: -overflow.left,
            y: -overflow.top,
            width: frame.width + overflow.left + overflow.right,
            height: frame.height + overflow.top + overflow.bottom
        )
    }
}

struct AnimationItemHeight {
    let itemIndex: Int
    let delay: Float
    let height: CGFloat
}

struct AnimationTextImage {
    let itemIndex: Int
    let image: CGImage
    let frame: CGRect
}

struct AnimationAtlas {
    fileprivate(set) var texture: MTLTexture?
    fileprivate(set) var instances: [AnimationInstance]
    fileprivate(set) var instanceFrames: [CGRect]
    fileprivate(set) var instanceItemIndices: [Int]
    fileprivate(set) var textImages: [Int: AnimationTextImage]
    let itemHeights: [AnimationItemHeight]
    let standaloneViewLayouts: [StandaloneViewLayout]
    let lineFrames: [CGRect]
    let horizontalRenderPadding: CGFloat
    let nativeOverflow: UIEdgeInsets
    let blurAtlasSize: CGSize
    let itemDuration: Float
    let hasEnd: Bool
    let pixelsPerPoint: Float
    let maxBlur: Float
    let itemCount: Int
    fileprivate let layoutBreaks: Set<Int>
    fileprivate let itemGeometry: [Int: AnimationItemGeometry]
    fileprivate var rasterImages: [AnimationRasterKey: CGImage]

    mutating func releaseRasters() {
        texture = nil
        instances = []
        instanceFrames = []
        instanceItemIndices = []
        textImages = [:]
        rasterImages = [:]
    }
}

fileprivate struct AnimationGlyphKey: Hashable {
    let glyph: CGGlyph
    let fontName: String
    let pointSize: Float
    let baseline: CGPoint
}

fileprivate enum AnimationRasterKey: Hashable {
    case text(String, [AnimationGlyphKey])
    case view(Int, CGRect)
}

fileprivate struct AnimationItemGeometry: Equatable {
    let frame: CGRect
    let glyphs: [AnimationGlyphKey]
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

    private struct Raster {
        let size: CGSize
        let draw: (CGContext, CGRect) -> Void
        var drawSnapshotFallback: ((CGContext, CGRect) -> Void)? = nil
    }

    private struct Description {
        let itemIndex: Int
        let key: AnimationRasterKey
        let bounds: CGRect
        let delay: Float
        let isText: Bool
    }

    static func build(
        items: [MetalAnimationItem],
        configuration: AnimationConfig,
        width: CGFloat,
        contentScale: CGFloat,
        previousAtlas: AnimationAtlas?,
        settledItems: Set<Int>,
        elapsed: Float,
        device: MTLDevice
    ) throws -> AnimationAtlas {
        let font = configuration.font
        let lineHeight = configuration.resolvedLineHeight
        let lineSpacing = configuration.resolvedLineSpacing
        let textColor = configuration.textColor
        let letterSpacing = configuration.letterSpacing
        let maxBlur = configuration.maxBlur.isFinite ? max(0, configuration.maxBlur) : 0
        let itemDuration = configuration.resolvedDuration
        let stagger = configuration.stagger.isFinite ? max(0, configuration.stagger) : 0
        let scale = max(1, contentScale)
        let paddingInPixels = Int(ceil(CGFloat(maxBlur) * scale)) + 2
        let oldTimings = Dictionary(uniqueKeysWithValues: (previousAtlas?.itemHeights ?? []).map {
            ($0.itemIndex, $0.delay)
        })
        var nextDelay = max((previousAtlas?.itemHeights.last?.delay ?? -stagger) + stagger, elapsed)

        func layout(breaks: Set<Int>) -> TextLayout {
            let measuredHeight = measureContentHeight(
                items: items,
                breaks: breaks,
                font: font,
                textAlignment: configuration.textAlignment,
                lineHeight: lineHeight,
                textColor: textColor,
                letterSpacing: letterSpacing,
                lineSpacing: lineSpacing,
                width: width
            )
            return layoutText(
                items: items,
                breaks: breaks,
                font: font,
                textAlignment: configuration.textAlignment,
                lineHeight: lineHeight,
                textColor: textColor,
                letterSpacing: letterSpacing,
                lineSpacing: lineSpacing,
                contentRect: CGRect(x: 0, y: 0, width: width, height: max(1, measuredHeight))
            )
        }

        func geometry(for layout: TextLayout) -> [Int: AnimationItemGeometry] {
            var result = layout.glyphsByItem.mapValues { glyphs in
                let frame = glyphs.reduce(CGRect.null) { bounds, glyph in
                    bounds.union(glyph.localBounds.offsetBy(dx: glyph.baseline.x, dy: glyph.baseline.y))
                }
                return AnimationItemGeometry(
                    frame: pixelAligned(frame, scale: scale),
                    glyphs: glyphs.map { glyphKey($0, relativeTo: frame.origin) }
                )
            }
            for (index, frame) in layout.inlineFrames.merging(layout.standaloneFrames, uniquingKeysWith: { first, _ in first }) {
                result[index] = AnimationItemGeometry(frame: pixelAligned(frame, scale: scale), glyphs: [])
            }
            return result
        }

        var breaks = previousAtlas?.layoutBreaks ?? []
        var textLayout = layout(breaks: breaks)
        var itemGeometry = geometry(for: textLayout)
        if let previousAtlas, previousAtlas.itemCount < items.count,
           previousAtlas.itemHeights.prefix(while: { $0.delay <= elapsed }).contains(where: {
               previousAtlas.itemGeometry[$0.itemIndex] != itemGeometry[$0.itemIndex]
           }) {
            // 续排会改变已入场内容的位置时，从下一行接续，保留屏幕上的字形和原生 view。
            breaks.insert(previousAtlas.itemCount)
            textLayout = layout(breaks: breaks)
            itemGeometry = geometry(for: textLayout)
        }

        var descriptions: [Description] = []
        var standaloneViewLayouts: [StandaloneViewLayout] = []
        var itemHeights: [AnimationItemHeight] = []
        var rasters: [AnimationRasterKey: Raster] = [:]
        var nativeOverflow = previousAtlas?.nativeOverflow ?? .zero
        let travel = itemDuration > 0 && configuration.travelDistance.isFinite
            ? CGFloat(configuration.travelDistance) : 0
        let oldViews = Dictionary(uniqueKeysWithValues: (previousAtlas?.standaloneViewLayouts ?? []).map {
            ($0.itemIndex, $0)
        })

        for (itemIndex, item) in items.enumerated() {
            guard let height = textLayout.itemHeights[itemIndex] else { continue }
            let itemDelay = oldTimings[itemIndex] ?? nextDelay
            switch item {
            case .text(let text):
                if !settledItems.contains(itemIndex),
                   let description = makeTextDescription(
                    itemIndex: itemIndex, text: text, textColor: textColor,
                    glyphs: textLayout.glyphsByItem[itemIndex] ?? [], delay: itemDelay, rasters: &rasters
                   ) {
                    descriptions.append(description)
                }
            case .inlineView(let view, _, let usesBlur, let completion),
                 .standaloneView(let view, _, let usesBlur, let completion):
                guard let frame = textLayout.inlineFrames[itemIndex] ?? textLayout.standaloneFrames[itemIndex] else {
                    continue
                }
                let container: MetalInlineViewContainer?
                let overflow: UIEdgeInsets
                if textLayout.inlineFrames[itemIndex] != nil {
                    let inlineContainer = MetalInlineViewContainer.containing(view) ?? MetalInlineViewContainer()
                    container = inlineContainer
                    if let oldLayout = oldViews[itemIndex], oldLayout.frame.size == frame.size {
                        overflow = oldLayout.overflow
                    } else {
                        overflow = inlineContainer.overflow(for: view)
                    }
                } else {
                    container = nil
                    let horizontal = (view as? MetalAnimationHorizontalOverflowProviding)?.horizontalAnimationOverflow ?? 0
                    overflow = UIEdgeInsets(top: 0, left: horizontal, bottom: 0, right: horizontal)
                }
                let viewLayout = StandaloneViewLayout(
                    itemIndex: itemIndex,
                    view: view,
                    frame: frame,
                    overflow: overflow,
                    inlineContainer: container,
                    usesBlur: usesBlur && (oldViews[itemIndex]?.usesBlur ?? true),
                    startTime: itemDelay,
                    endTime: itemDelay + itemDuration,
                    completion: completion
                )
                standaloneViewLayouts.append(viewLayout)
                if viewLayout.usesBlur && !settledItems.contains(itemIndex) {
                    descriptions.append(makeViewDescription(
                        layout: viewLayout, itemIndex: itemIndex, contentScale: scale,
                        delay: itemDelay, rasters: &rasters
                    ))
                }
                nativeOverflow.top = max(nativeOverflow.top, overflow.top, overflow.top - frame.minY - min(0, travel))
                nativeOverflow.bottom = max(nativeOverflow.bottom, overflow.bottom, frame.maxY - height + overflow.bottom + max(0, travel))
                nativeOverflow.left = max(nativeOverflow.left, overflow.left - frame.minX)
                nativeOverflow.right = max(nativeOverflow.right, frame.maxX + overflow.right - width)
            case .end:
                continue
            }
            itemHeights.append(AnimationItemHeight(itemIndex: itemIndex, delay: itemDelay, height: height))
            if oldTimings[itemIndex] == nil { nextDelay += stagger }
        }

        let rastersFromPreviousLayout = previousAtlas?.pixelsPerPoint == Float(scale)
            ? previousAtlas?.rasterImages ?? [:] : [:]
        let packed = try packRasters(
            descriptions: descriptions, rasters: rasters, previousImages: rastersFromPreviousLayout,
            contentScale: scale, padding: paddingInPixels, device: device
        )
        for index in standaloneViewLayouts.indices
        where packed.missingSnapshots.contains(standaloneViewLayouts[index].itemIndex) {
            standaloneViewLayouts[index].usesBlur = false
        }
        let renderOverflow = packed.frames.reduce(max(nativeOverflow.left, nativeOverflow.right)) { padding, frame in
            max(padding, -frame.minX, frame.maxX - width)
        }
        return AnimationAtlas(
            texture: packed.texture,
            instances: packed.instances,
            instanceFrames: packed.frames,
            instanceItemIndices: packed.itemIndices,
            textImages: packed.textImages,
            itemHeights: itemHeights,
            standaloneViewLayouts: standaloneViewLayouts,
            lineFrames: configuration.showsRandomLineColors ? textLayout.lineFrames : [],
            horizontalRenderPadding: max(previousAtlas?.horizontalRenderPadding ?? 0, ceil(renderOverflow * scale) / scale),
            nativeOverflow: nativeOverflow,
            blurAtlasSize: packed.blurAtlasSize,
            itemDuration: itemDuration,
            hasEnd: items.contains {
                if case .end = $0 { return true }
                return false
            },
            pixelsPerPoint: Float(scale),
            maxBlur: maxBlur,
            itemCount: items.count,
            layoutBreaks: breaks,
            itemGeometry: itemGeometry,
            rasterImages: packed.images
        )
    }

    private static func pixelAligned(_ rect: CGRect, scale: CGFloat) -> CGRect {
        rect.offsetBy(
            dx: (rect.minX * scale).rounded() / scale - rect.minX,
            dy: (rect.minY * scale).rounded() / scale - rect.minY
        )
    }

    private static func glyphKey(_ glyph: PositionedGlyph, relativeTo origin: CGPoint) -> AnimationGlyphKey {
        // 消除 Core Text 切换排版高度时产生的亚像素浮点误差。
        func rounded(_ value: CGFloat) -> CGFloat { (value * 1024).rounded() / 1024 }
        return AnimationGlyphKey(
            glyph: glyph.glyph,
            fontName: CTFontCopyPostScriptName(glyph.font) as String,
            pointSize: Float(CTFontGetSize(glyph.font)),
            baseline: CGPoint(
                x: rounded(glyph.baseline.x - origin.x),
                y: rounded(glyph.baseline.y - origin.y)
            )
        )
    }

    private static func measureContentHeight(
        items: [MetalAnimationItem],
        breaks: Set<Int>,
        font: UIFont,
        textAlignment: NSTextAlignment,
        lineHeight: CGFloat,
        textColor: UIColor,
        letterSpacing: CGFloat,
        lineSpacing: CGFloat,
        width: CGFloat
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
                if index > segmentStart, breaks.contains(index) { break }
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
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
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

    private static func layoutText(
        items: [MetalAnimationItem],
        breaks: Set<Int>,
        font: UIFont,
        textAlignment: NSTextAlignment,
        lineHeight: CGFloat,
        textColor: UIColor,
        letterSpacing: CGFloat,
        lineSpacing: CGFloat,
        contentRect: CGRect
    ) -> TextLayout {
        var layout = TextLayout()
        var cursorY = contentRect.maxY
        var index = 0

        while index < items.count {
            if case .standaloneView(let view, let alignment, _, _) = items[index] {
                let size = view.bounds.size
                let width = min(max(0, size.width), contentRect.width)
                let height = max(0, size.height)
                let x: CGFloat
                switch alignment {
                case .left:
                    x = 0
                case .center:
                    x = (contentRect.width - width) / 2
                case .right:
                    x = contentRect.width - width
                }
                let frame = CGRect(
                    x: x,
                    y: contentRect.height - cursorY,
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
                if index > segmentStart, breaks.contains(index) { break }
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
                viewportHeight: contentRect.height,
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
                let lineFrame = CGRect(
                    x: frameRect.minX,
                    y: viewportHeight - lineTop,
                    width: frameRect.width,
                    height: lineHeight
                )
                lineFrames.append(lineFrame)
                let itemHeight = lineFrame.maxY
                let lineOrigin = lineOrigins[lineIndex]
                var lineInlineItems: [(item: InlineItem, x: CGFloat)] = []
                var lineGlyphBounds = CGRect.null
                let runs = CTLineGetGlyphRuns(line) as! [CTRun]
                for run in runs {
                    let runRange = CTRunGetStringRange(run)
                    if let inlineItem = inlineItems[runRange.location] {
                        var position = CGPoint.zero
                        CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                        lineInlineItems.append((inlineItem, frameRect.minX + lineOrigin.x + position.x))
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
                            x: frameRect.minX + lineOrigin.x + positions[index].x,
                            y: frameRect.minY + lineOrigin.y + positions[index].y
                        )
                        lineGlyphBounds = lineGlyphBounds.union(localBounds.offsetBy(dx: baseline.x, dy: baseline.y))
                        glyphsByItem[textItem.itemIndex, default: []].append(PositionedGlyph(
                            glyph: glyph,
                            font: runFont,
                            baseline: CGPoint(x: baseline.x, y: viewportHeight - baseline.y),
                            localBounds: CGRect(
                                x: localBounds.minX, y: -localBounds.maxY,
                                width: localBounds.width, height: localBounds.height
                            )
                        ))
                        itemHeights[textItem.itemIndex] = max(
                            itemHeights[textItem.itemIndex] ?? 0,
                            itemHeight
                        )
                    }
                }
                // 先对齐 view 本体和文字字形，再在排版之后为阴影扩展绘制范围。
                let centerY = lineGlyphBounds.isNull ? lineFrame.midY : viewportHeight - lineGlyphBounds.midY
                for (item, x) in lineInlineItems {
                    let height = max(0, item.size.height)
                    inlineFrames[item.itemIndex] = CGRect(
                        x: x, y: centerY - height / 2, width: item.size.width, height: height
                    )
                    itemHeights[item.itemIndex] = itemHeight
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
        itemIndex: Int,
        text: String,
        textColor: UIColor,
        glyphs: [PositionedGlyph],
        delay: Float,
        rasters: inout [AnimationRasterKey: Raster]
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

        let glyphKeys = glyphs.map { glyphKey($0, relativeTo: bounds.origin) }
        let key = AnimationRasterKey.text(text, glyphKeys)
        if rasters[key] == nil {
            rasters[key] = Raster(size: bounds.size) { context, rect in
                context.setFillColor(textColor.cgColor)
                for (drawing, key) in zip(glyphs, glyphKeys) {
                    var glyph = drawing.glyph
                    var position = CGPoint(
                        x: rect.minX + key.baseline.x,
                        y: rect.maxY - key.baseline.y
                    )
                    CTFontDrawGlyphs(drawing.font, &glyph, &position, 1, context)
                }
            }
        }
        return Description(
            itemIndex: itemIndex, key: key, bounds: bounds, delay: delay, isText: true
        )
    }

    private static func makeViewDescription(
        layout: StandaloneViewLayout,
        itemIndex: Int,
        contentScale: CGFloat,
        delay: Float,
        rasters: inout [AnimationRasterKey: Raster]
    ) -> Description {
        let view = layout.view
        let frame = layout.frame
        let overflow = layout.overflow
        let snapshotFrame = layout.snapshotBounds.offsetBy(dx: frame.minX, dy: frame.minY)
        let key = AnimationRasterKey.view(itemIndex, layout.snapshotBounds)
        func drawSnapshot(in context: CGContext, rect: CGRect, usingLayer: Bool) {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            context.saveGState()
            defer { context.restoreGState() }
            context.clip(to: rect)
            if let container = layout.inlineContainer {
                let snapshot = container.snapshot(for: layout, scale: contentScale, usingLayer: usingLayer)
                if let image = snapshot.cgImage {
                    context.draw(image, in: CGRect(
                        x: rect.minX, y: rect.maxY - snapshot.size.height,
                        width: snapshot.size.width, height: snapshot.size.height
                    ))
                }
            } else {
                context.translateBy(x: rect.minX + overflow.left, y: rect.maxY)
                context.scaleBy(x: 1, y: -1)
                // drawHierarchy 会切掉控件 bounds 外的阴影，也可能受隐藏容器影响。
                if !usingLayer, !(view is MetalAnimationHorizontalOverflowProviding),
                   view.canCaptureAnimationHierarchy {
                    UIGraphicsPushContext(context)
                    let drewHierarchy = view.drawHierarchy(
                        in: CGRect(origin: .zero, size: frame.size),
                        afterScreenUpdates: true
                    )
                    UIGraphicsPopContext()
                    if drewHierarchy { return }
                }
                context.translateBy(x: -view.bounds.minX, y: -view.bounds.minY)
                view.layer.render(in: context)
            }
        }
        rasters[key] = Raster(
            size: snapshotFrame.size,
            draw: { drawSnapshot(in: $0, rect: $1, usingLayer: false) },
            drawSnapshotFallback: { drawSnapshot(in: $0, rect: $1, usingLayer: true) }
        )
        return Description(
            itemIndex: itemIndex, key: key, bounds: snapshotFrame, delay: delay, isText: false
        )
    }

    private struct PackedRasters {
        var texture: MTLTexture?
        var instances: [AnimationInstance] = []
        var frames: [CGRect] = []
        var itemIndices: [Int] = []
        var textImages: [Int: AnimationTextImage] = [:]
        var images: [AnimationRasterKey: CGImage] = [:]
        var missingSnapshots: Set<Int> = []
        var blurAtlasSize = CGSize.zero
    }

    private struct AtlasPacker {
        let width = 2048
        var x = 0
        var y = 0
        var rowHeight = 0
        var height: Int { max(1, y + rowHeight) }

        mutating func place(width: Int, height: Int) throws -> CGRect {
            guard width <= self.width, height <= 16_384 else { throw AnimationAtlasError.atlasOverflow }
            if x + width > self.width {
                x = 0
                y += rowHeight
                rowHeight = 0
            }
            guard y + height <= 16_384 else { throw AnimationAtlasError.atlasOverflow }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            x += width
            rowHeight = max(rowHeight, height)
            return rect
        }
    }

    private static func hasSnapshotPixels(_ context: CGContext) -> Bool {
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        for row in 0..<context.height {
            let rowStart = bytes.advanced(by: row * context.bytesPerRow)
            for column in 0..<context.width where rowStart[column * 4 + 3] > 0 {
                return true
            }
        }
        return false
    }

    private static func packRasters(
        descriptions: [Description],
        rasters: [AnimationRasterKey: Raster],
        previousImages: [AnimationRasterKey: CGImage],
        contentScale: CGFloat,
        padding: Int,
        device: MTLDevice
    ) throws -> PackedRasters {
        guard !descriptions.isEmpty else { return PackedRasters() }
        var source = AtlasPacker()
        var blur = AtlasPacker()
        var sourceRects: [AnimationRasterKey: CGRect] = [:]
        var blurRects: [CGRect] = []
        var result = PackedRasters()
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        for description in descriptions {
            let key = description.key
            let raster = rasters[key]!
            let width = Int(ceil(raster.size.width * contentScale)) + padding * 2
            let height = Int(ceil(raster.size.height * contentScale)) + padding * 2
            if sourceRects[key] == nil {
                sourceRects[key] = try source.place(width: width, height: height)
            }
            blurRects.append(try blur.place(width: width, height: height))
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: source.width, height: source.height, mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw AnimationAtlasError.cannotCreateTexture
        }
        let paddingInPoints = CGFloat(padding) / contentScale
        // 各字形保留自己的一份像素，完成后可独立交接给 Core Animation 图层。
        for (key, rect) in sourceRects {
            let raster = rasters[key]!
            let width = Int(rect.width)
            let height = Int(rect.height)
            let image: CGImage
            if let cached = previousImages[key], cached.width == width, cached.height == height {
                image = cached
            } else {
                guard let context = CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo
                ) else { throw AnimationAtlasError.cannotCreateContext }
                context.setAllowsAntialiasing(true)
                context.setShouldSmoothFonts(true)
                context.scaleBy(x: contentScale, y: contentScale)
                let contentRect = CGRect(
                    x: paddingInPoints, y: paddingInPoints, width: raster.size.width, height: raster.size.height
                )
                raster.draw(context, contentRect)
                if case .view(let itemIndex, _) = key, !hasSnapshotPixels(context) {
                    raster.drawSnapshotFallback?(context, contentRect)
                    guard hasSnapshotPixels(context) else {
                        // UIKit 可能返回一张透明快照。让原生 view 按同一时间轴直接入场。
                        result.missingSnapshots.insert(itemIndex)
                        continue
                    }
                }
                guard let rasterImage = context.makeImage() else { throw AnimationAtlasError.cannotCreateContext }
                image = rasterImage
            }
            guard let provider = image.dataProvider, let data = provider.data,
                  let bytes = CFDataGetBytePtr(data) else { throw AnimationAtlasError.cannotCreateContext }
            texture.replace(
                region: MTLRegionMake2D(Int(rect.minX), source.height - Int(rect.maxY), width, height),
                mipmapLevel: 0, withBytes: bytes, bytesPerRow: image.bytesPerRow
            )
            result.images[key] = image
        }

        for (description, blurRect) in zip(descriptions, blurRects) {
            guard let image = result.images[description.key] else { continue }
            let rect = sourceRects[description.key]!
            // 光栅区的取整余量位于顶部，和 CGContext 的底对齐一致。
            let frame = pixelAligned(CGRect(
                x: description.bounds.minX - paddingInPoints,
                y: description.bounds.maxY + paddingInPoints - rect.height / contentScale,
                width: rect.width / contentScale,
                height: rect.height / contentScale
            ), scale: contentScale)
            result.frames.append(frame)
            result.itemIndices.append(description.itemIndex)
            if description.isText {
                result.textImages[description.itemIndex] = AnimationTextImage(
                    itemIndex: description.itemIndex, image: image, frame: frame
                )
            }
            result.instances.append(AnimationInstance(
                origin: SIMD2(Float(frame.minX), Float(frame.minY)),
                size: SIMD2(Float(frame.width), Float(frame.height)),
                uvOrigin: SIMD2(Float(rect.minX / CGFloat(source.width)), Float((CGFloat(source.height) - rect.maxY) / CGFloat(source.height))),
                uvSize: SIMD2(Float(rect.width / CGFloat(source.width)), Float(rect.height / CGFloat(source.height))),
                blurUVOrigin: SIMD2(Float(blurRect.minX / CGFloat(blur.width)), Float((CGFloat(blur.height) - blurRect.maxY) / CGFloat(blur.height))),
                blurUVSize: SIMD2(Float(blurRect.width / CGFloat(blur.width)), Float(blurRect.height / CGFloat(blur.height))),
                delay: description.delay
            ))
        }
        guard !result.instances.isEmpty else { return result }
        result.texture = texture
        result.blurAtlasSize = CGSize(width: blur.width, height: blur.height)
        return result
    }
}
