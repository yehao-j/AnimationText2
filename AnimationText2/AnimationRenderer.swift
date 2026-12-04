import MetalKit
import QuartzCore
import UIKit

private struct AnimationUniforms {
    let time: Float
    let duration: Float
    let travelDistance: Float
    let maxBlurInPixels: Float
    var renderOrigin: SIMD2<Float>
    var viewportSize: SIMD2<Float>
    let atlasTexelSize: SIMD2<Float>
}

final class AnimationRenderer: NSObject {
    private static let textureLimit = 16_384

    private struct Canvas {
        let texture: MTLTexture
        let origin: MTLOrigin

        var bounds: CGRect {
            CGRect(x: origin.x, y: origin.y, width: texture.width, height: texture.height)
        }
    }

    private final class Surface: NSObject, MTKViewDelegate {
        let view: MTKView
        let pixelBounds: CGRect
        private var render: ((CAMetalDrawable) throws -> Void)?
        private var result: Result<Void, Error>?

        init(device: MTLDevice, pixelFormat: MTLPixelFormat, pixelBounds: CGRect, scale: CGFloat) {
            self.pixelBounds = pixelBounds
            view = MTKView(
                frame: CGRect(
                    x: pixelBounds.minX / scale, y: pixelBounds.minY / scale,
                    width: pixelBounds.width / scale, height: pixelBounds.height / scale
                ),
                device: device
            )
            super.init()
            view.isOpaque = false
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.isPaused = true
            view.enableSetNeedsDisplay = false
            view.autoResizeDrawable = false
            view.contentScaleFactor = scale
            view.drawableSize = pixelBounds.size
            view.colorPixelFormat = pixelFormat
            view.framebufferOnly = false // 允许把持久画布的像素复制到 drawable。
            view.presentsWithTransaction = true
            view.layer.zPosition = -0.5
            view.delegate = self
        }

        func present(using render: @escaping (CAMetalDrawable) throws -> Void) throws -> Bool {
            self.render = render
            defer {
                self.render = nil
                result = nil
            }
            view.draw()
            guard let result else { return false }
            try result.get()
            return true
        }

        func draw(in view: MTKView) {
            guard let render, view.currentRenderPassDescriptor != nil, let drawable = view.currentDrawable,
                  drawable.texture.width == Int(pixelBounds.width),
                  drawable.texture.height == Int(pixelBounds.height) else { return }
            result = Result { try render(drawable) }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    }

    var onStats: ((PerformanceSnapshot) -> Void)?
    var onIdle: ((_ reachedEnd: Bool) -> Void)?
    var onItemAnimationStart: ((CGFloat) -> Void)?
    var onError: ((Error) -> Void)?
    var onFrameRequested: (() -> Void)?
    var isRenderingSuspended = false

    private let device: MTLDevice
    private let pixelFormat: MTLPixelFormat
    private let commandQueue: MTLCommandQueue
    private let horizontalPipelineState: MTLRenderPipelineState
    private let verticalPipelineState: MTLRenderPipelineState
    private let settledPipelineState: MTLRenderPipelineState
    private var atlas: AnimationAtlas?
    private var instanceBuffer: MTLBuffer?
    private var horizontalTexture: MTLTexture?
    private var canvas: Canvas?
    private var surface: Surface?
    private var pendingSurface: Surface?
    private var contentWidth: CGFloat = 0
    private var presentedHeight: CGFloat = 0
    private var travelDistance: Float = 0
    private var startTime = CACurrentMediaTime()
    private var layoutVersion = 0
    private var nextHeightIndex = 0
    private var nextItemToSettle = 0
    private var nextInstanceToSettle = 0
    private var settledItems: Set<Int> = []
    private var performanceMonitor = PerformanceMonitor()

    init(device: MTLDevice, pixelFormat: MTLPixelFormat) throws {
        self.device = device
        self.pixelFormat = pixelFormat
        guard let commandQueue = device.makeCommandQueue() else {
            throw RendererError.commandQueueUnavailable
        }
        self.commandQueue = commandQueue

        guard let library = device.makeDefaultLibrary(),
              let horizontalVertex = library.makeFunction(name: "horizontalAnimationVertex"),
              let settledVertex = library.makeFunction(name: "settledTextVertex"),
              let horizontalFragment = library.makeFunction(name: "animationHorizontalFragment"),
              let verticalVertex = library.makeFunction(name: "verticalAnimationVertex"),
              let verticalFragment = library.makeFunction(name: "animationVerticalFragment") else {
            throw RendererError.shaderUnavailable
        }

        let horizontalDescriptor = MTLRenderPipelineDescriptor()
        horizontalDescriptor.vertexFunction = horizontalVertex
        horizontalDescriptor.fragmentFunction = horizontalFragment
        horizontalDescriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
        horizontalPipelineState = try device.makeRenderPipelineState(descriptor: horizontalDescriptor)

        let verticalDescriptor = MTLRenderPipelineDescriptor()
        verticalDescriptor.vertexFunction = verticalVertex
        verticalDescriptor.fragmentFunction = verticalFragment
        verticalDescriptor.colorAttachments[0].pixelFormat = pixelFormat
        let verticalAttachment = verticalDescriptor.colorAttachments[0]!
        verticalAttachment.isBlendingEnabled = true
        verticalAttachment.sourceRGBBlendFactor = .one
        verticalAttachment.sourceAlphaBlendFactor = .one
        verticalAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        verticalAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        verticalPipelineState = try device.makeRenderPipelineState(descriptor: verticalDescriptor)
        verticalDescriptor.vertexFunction = settledVertex
        verticalDescriptor.fragmentFunction = horizontalFragment
        settledPipelineState = try device.makeRenderPipelineState(descriptor: verticalDescriptor)
        super.init()
    }

    @objc func displayLinkFired() {
        onFrameRequested?()
    }

    func layout(
        items: [MetalAnimationItem],
        configuration: AnimationConfig,
        width: CGFloat,
        contentScale: CGFloat,
        preservingTimeline: Bool
    ) throws -> AnimationAtlas {
        let elapsed = preservingTimeline ? Float(max(0, CACurrentMediaTime() - startTime)) : 0
        let newAtlas = try AnimationAtlasBuilder.build(
            items: items,
            configuration: configuration,
            width: width,
            contentScale: contentScale,
            previousAtlas: preservingTimeline ? atlas : nil,
            settledItems: preservingTimeline ? settledItems : [],
            elapsed: elapsed,
            device: device
        )
        let byteCount = newAtlas.instances.count * MemoryLayout<AnimationInstance>.stride
        let buffer = byteCount == 0 ? nil : device.makeBuffer(
            bytes: newAtlas.instances, length: byteCount, options: .storageModeShared
        )
        if byteCount > 0 && buffer == nil { throw RendererError.instanceBufferUnavailable }

        if !preservingTimeline {
            startTime = CACurrentMediaTime() + configuration.startDelay
            nextHeightIndex = 0
            nextItemToSettle = 0
            settledItems.removeAll()
            clearCanvas()
        }
        nextInstanceToSettle = 0
        atlas = newAtlas
        contentWidth = width
        instanceBuffer = buffer
        travelDistance = configuration.travelDistance.isFinite ? configuration.travelDistance : 0
        layoutVersion += 1
        return newAtlas
    }

    func reset() {
        isRenderingSuspended = false
        atlas = nil
        instanceBuffer = nil
        horizontalTexture = nil
        clearCanvas()
        nextHeightIndex = 0
        nextItemToSettle = 0
        nextInstanceToSettle = 0
        settledItems.removeAll()
        performanceMonitor = PerformanceMonitor()
        layoutVersion += 1
    }

    private func clearCanvas() {
        surface?.view.removeFromSuperview()
        pendingSurface?.view.removeFromSuperview()
        surface = nil
        pendingSurface = nil
        canvas = nil
        presentedHeight = 0
    }

    func draw(in parent: UIView, updateViews: (Float, Float) -> [() -> Void]) {
        guard !isRenderingSuspended, let atlas else { return }
        let version = layoutVersion
        let now = CACurrentMediaTime()
        let elapsed = Float(now - startTime)
        var heightEnd = nextHeightIndex
        var height = presentedHeight
        while heightEnd < atlas.itemHeights.count, atlas.itemHeights[heightEnd].delay <= elapsed {
            height = max(height, atlas.itemHeights[heightEnd].height)
            heightEnd += 1
        }

        var firstActive = nextInstanceToSettle
        while firstActive < atlas.instances.count,
              atlas.instances[firstActive].delay + atlas.itemDuration <= elapsed {
            firstActive += 1
        }
        var activeEnd = firstActive
        while activeEnd < atlas.instances.count, atlas.instances[activeEnd].delay < elapsed {
            activeEnd += 1
        }
        var settledEnd = nextItemToSettle
        while settledEnd < atlas.itemHeights.count,
              atlas.itemHeights[settledEnd].delay + atlas.itemDuration <= elapsed {
            settledEnd += 1
        }
        let animatingNativeViews = atlas.standaloneViewLayouts.contains {
            !$0.usesBlur && $0.startTime <= elapsed && elapsed < $0.endTime
        }
        let needsMetalFrame = height > presentedHeight || firstActive < activeEnd
            || firstActive > nextInstanceToSettle
        guard needsMetalFrame || settledEnd > nextItemToSettle || animatingNativeViews else {
            if settledEnd == atlas.itemHeights.count { finish(hasEnd: atlas.hasEnd) }
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var drawCallCount = 0
        do {
            if needsMetalFrame {
                guard let count = try present(
                    in: parent, atlas: atlas, height: height,
                    settledRange: nextInstanceToSettle..<firstActive,
                    activeRange: firstActive..<activeEnd, elapsed: elapsed
                ) else {
                    CATransaction.commit()
                    return
                }
                drawCallCount = count
            }
        } catch {
            CATransaction.commit()
            onError?(error)
            return
        }

        // 在同一个事务中呈现文字的最终像素，并显示接替快照的原生控件。
        let completions = updateViews(elapsed, travelDistance)
        let heights = atlas.itemHeights[nextHeightIndex..<heightEnd]
        for timing in atlas.itemHeights[nextItemToSettle..<settledEnd] {
            settledItems.insert(timing.itemIndex)
        }
        presentedHeight = height
        nextHeightIndex = heightEnd
        nextItemToSettle = settledEnd
        nextInstanceToSettle = firstActive
        CATransaction.commit()

        for timing in heights {
            guard !isRenderingSuspended, layoutVersion == version else { return }
            onItemAnimationStart?(timing.height)
        }
        for completion in completions {
            guard !isRenderingSuspended, layoutVersion == version else { return }
            completion()
        }
        guard !isRenderingSuspended, layoutVersion == version else { return }
        if let snapshot = performanceMonitor.frameRendered(
            at: now, itemCount: atlas.itemHeights.count, drawCallCount: drawCallCount
        ) {
            onStats?(snapshot)
        }
        guard !isRenderingSuspended, layoutVersion == version else { return }
        if settledEnd == atlas.itemHeights.count { finish(hasEnd: atlas.hasEnd) }
    }

    private func finish(hasEnd: Bool) {
        atlas?.releaseRasters()
        nextInstanceToSettle = 0
        instanceBuffer = nil
        horizontalTexture = nil
        onIdle?(hasEnd)
    }

    private func present(
        in parent: UIView, atlas: AnimationAtlas, height: CGFloat,
        settledRange: Range<Int>, activeRange: Range<Int>, elapsed: Float
    ) throws -> Int? {
        let scale = CGFloat(atlas.pixelsPerPoint)
        let pixelBounds = renderBounds(
            scale: scale, height: height, atlas: atlas, settledRange: settledRange, activeRange: activeRange
        )
        guard pixelBounds.width <= CGFloat(Self.textureLimit), pixelBounds.height <= CGFloat(Self.textureLimit) else {
            throw RendererError.canvasTooLarge
        }
        let target: Surface
        if let surface, surface.pixelBounds == pixelBounds {
            target = surface
        } else if let pendingSurface, pendingSurface.pixelBounds == pixelBounds {
            target = pendingSurface
        } else {
            pendingSurface?.view.removeFromSuperview()
            target = Surface(device: device, pixelFormat: pixelFormat, pixelBounds: pixelBounds, scale: scale)
            // 扩高时保留当前画面，直到新尺寸的完整首帧可以呈现。
            parent.insertSubview(target.view, at: 0)
            pendingSurface = target
        }
        let replacesSurface = surface !== target
        var drawCallCount = 0
        var presentedCanvas: Canvas?
        let didPresent = try target.present { [self] drawable in
            let nextCanvas = try canvasCovering(pixelBounds)
            guard let commandBuffer = commandQueue.makeCommandBuffer() else { throw RendererError.encodingFailed }
            if canvas?.texture !== nextCanvas.texture {
                try clear(nextCanvas.texture, commandBuffer: commandBuffer)
                if let canvas {
                    try copy(
                        canvas.texture, from: MTLOrigin(), size: canvas.bounds.size,
                        to: nextCanvas.texture,
                        at: MTLOrigin(x: canvas.origin.x - nextCanvas.origin.x,
                                      y: canvas.origin.y - nextCanvas.origin.y, z: 0),
                        commandBuffer: commandBuffer
                    )
                }
            }

            let settledText = settledRange.filter { atlas.instanceIsText[$0] }
            if settledText.isEmpty && activeRange.isEmpty {
                try copyToDrawable(nextCanvas, pixelBounds: pixelBounds, drawable: drawable, commandBuffer: commandBuffer)
            } else {
                guard let texture = atlas.texture, let instanceBuffer else { throw RendererError.encodingFailed }
                var uniforms = AnimationUniforms(
                    time: elapsed, duration: atlas.itemDuration, travelDistance: travelDistance,
                    maxBlurInPixels: atlas.maxBlur * atlas.pixelsPerPoint,
                    renderOrigin: .zero, viewportSize: .zero,
                    atlasTexelSize: SIMD2(1 / Float(texture.width), 1 / Float(texture.height))
                )
                if !settledText.isEmpty {
                    setViewport(nextCanvas.bounds, scale: scale, uniforms: &uniforms)
                    drawCallCount += try encodeSettledText(
                        settledText, source: texture, canvas: nextCanvas.texture,
                        instanceBuffer: instanceBuffer, uniforms: &uniforms, commandBuffer: commandBuffer
                    )
                }
                try copyToDrawable(nextCanvas, pixelBounds: pixelBounds, drawable: drawable, commandBuffer: commandBuffer)
                if !activeRange.isEmpty {
                    guard let horizontalTexture = horizontalTexture(for: atlas) else {
                        throw RendererError.encodingFailed
                    }
                    try encodePass(
                        pipeline: horizontalPipelineState, source: texture, destination: horizontalTexture,
                        loadAction: .dontCare, instanceBuffer: instanceBuffer, instances: activeRange,
                        uniforms: &uniforms, commandBuffer: commandBuffer
                    )
                    setViewport(pixelBounds, scale: scale, uniforms: &uniforms)
                    try encodePass(
                        pipeline: verticalPipelineState, source: horizontalTexture, destination: drawable.texture,
                        loadAction: .load, instanceBuffer: instanceBuffer, instances: activeRange,
                        uniforms: &uniforms, commandBuffer: commandBuffer
                    )
                    drawCallCount += 2
                }
            }

            commandBuffer.commit()
            if replacesSurface || !settledText.isEmpty {
                commandBuffer.waitUntilCompleted()
            } else {
                commandBuffer.waitUntilScheduled()
            }
            guard commandBuffer.status != .error else {
                throw commandBuffer.error ?? RendererError.encodingFailed
            }
            drawable.present()
            presentedCanvas = nextCanvas
        }
        guard didPresent, let presentedCanvas else { return nil }
        canvas = presentedCanvas
        if replacesSurface {
            surface?.view.removeFromSuperview()
            surface = target
            pendingSurface = nil
        }
        return drawCallCount
    }

    private func renderBounds(
        scale: CGFloat, height: CGFloat, atlas: AnimationAtlas,
        settledRange: Range<Int>, activeRange: Range<Int>
    ) -> CGRect {
        let padding = ceil(CGFloat(atlas.maxBlur) * scale) + 2
        let travel = CGFloat(travelDistance) * scale
        // 为本行文字预留完整的模糊和位移范围，同一行追加时复用现有 drawable 尺寸。
        var bounds = CGRect(
            x: -padding, y: -padding + min(0, travel),
            width: ceil(contentWidth * scale) + padding * 2,
            height: max(1, ceil(height * scale)) + padding * 2 + abs(travel)
        ).integral
        if let surface { bounds = bounds.union(surface.pixelBounds) }
        for index in settledRange.lowerBound..<activeRange.upperBound {
            var frame = atlas.instanceFrames[index]
            if activeRange.contains(index) {
                frame = frame.union(frame.offsetBy(dx: 0, dy: CGFloat(travelDistance)))
            }
            bounds = bounds.union(CGRect(
                x: frame.minX * scale, y: frame.minY * scale,
                width: frame.width * scale, height: frame.height * scale
            ).integral)
        }
        return bounds
    }

    private func canvasCovering(_ pixelBounds: CGRect) throws -> Canvas {
        if let canvas, canvas.bounds.contains(pixelBounds) { return canvas }
        let bounds = canvas.map { $0.bounds.union(pixelBounds) } ?? pixelBounds
        guard bounds.width <= CGFloat(Self.textureLimit), bounds.height <= CGFloat(Self.textureLimit) else {
            throw RendererError.canvasTooLarge
        }
        let requiredHeight = Int(bounds.height)
        let oldHeight = canvas?.texture.height ?? 0
        let height = requiredHeight > oldHeight
            ? min(Self.textureLimit, max(requiredHeight, oldHeight + oldHeight / 2)) : oldHeight
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: Int(bounds.width), height: height, mipmapped: false
        )
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw RendererError.canvasUnavailable
        }
        texture.label = "Retained text canvas"
        return Canvas(texture: texture, origin: MTLOrigin(x: Int(bounds.minX), y: Int(bounds.minY), z: 0))
    }

    private func clear(_ texture: MTLTexture, commandBuffer: MTLCommandBuffer) throws {
        try makeEncoder(for: texture, loadAction: .clear, commandBuffer: commandBuffer).endEncoding()
    }

    private func copyToDrawable(
        _ canvas: Canvas, pixelBounds: CGRect, drawable: CAMetalDrawable, commandBuffer: MTLCommandBuffer
    ) throws {
        try copy(
            canvas.texture,
            from: MTLOrigin(x: Int(pixelBounds.minX) - canvas.origin.x,
                            y: Int(pixelBounds.minY) - canvas.origin.y, z: 0),
            size: pixelBounds.size, to: drawable.texture, at: MTLOrigin(), commandBuffer: commandBuffer
        )
    }

    private func copy(
        _ source: MTLTexture, from origin: MTLOrigin, size: CGSize,
        to destination: MTLTexture, at destinationOrigin: MTLOrigin, commandBuffer: MTLCommandBuffer
    ) throws {
        guard let encoder = commandBuffer.makeBlitCommandEncoder() else { throw RendererError.encodingFailed }
        encoder.copy(
            from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin,
            sourceSize: MTLSize(width: Int(size.width), height: Int(size.height), depth: 1),
            to: destination, destinationSlice: 0, destinationLevel: 0, destinationOrigin: destinationOrigin
        )
        encoder.endEncoding()
    }

    private func setViewport(_ bounds: CGRect, scale: CGFloat, uniforms: inout AnimationUniforms) {
        uniforms.renderOrigin = SIMD2(Float(bounds.minX / scale), Float(bounds.minY / scale))
        uniforms.viewportSize = SIMD2(Float(bounds.width / scale), Float(bounds.height / scale))
    }

    private func encodeSettledText(
        _ indices: [Int], source: MTLTexture, canvas: MTLTexture, instanceBuffer: MTLBuffer,
        uniforms: inout AnimationUniforms, commandBuffer: MTLCommandBuffer
    ) throws -> Int {
        guard let first = indices.first else { return 0 }
        let encoder = try makeEncoder(for: canvas, loadAction: .load, commandBuffer: commandBuffer)
        configure(encoder, pipeline: settledPipelineState, source: source,
                  instanceBuffer: instanceBuffer, uniforms: &uniforms)
        // 只把本帧完成的文字写入画布，原生控件的快照仍是临时内容。
        var start = first
        var end = first + 1
        var drawCalls = 1
        for index in indices.dropFirst() {
            if index != end {
                drawInstances(start..<end, with: encoder)
                start = index
                drawCalls += 1
            }
            end = index + 1
        }
        drawInstances(start..<end, with: encoder)
        encoder.endEncoding()
        return drawCalls
    }

    private func encodePass(
        pipeline: MTLRenderPipelineState, source: MTLTexture, destination: MTLTexture,
        loadAction: MTLLoadAction, instanceBuffer: MTLBuffer, instances: Range<Int>,
        uniforms: inout AnimationUniforms, commandBuffer: MTLCommandBuffer
    ) throws {
        let encoder = try makeEncoder(for: destination, loadAction: loadAction, commandBuffer: commandBuffer)
        configure(encoder, pipeline: pipeline, source: source, instanceBuffer: instanceBuffer, uniforms: &uniforms)
        drawInstances(instances, with: encoder)
        encoder.endEncoding()
    }

    private func makeEncoder(
        for destination: MTLTexture, loadAction: MTLLoadAction, commandBuffer: MTLCommandBuffer
    ) throws -> MTLRenderCommandEncoder {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = loadAction
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw RendererError.encodingFailed
        }
        return encoder
    }

    private func configure(
        _ encoder: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState,
        source: MTLTexture, instanceBuffer: MTLBuffer, uniforms: inout AnimationUniforms
    ) {
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        encoder.setFragmentTexture(source, index: 0)
    }

    private func drawInstances(_ instances: Range<Int>, with encoder: MTLRenderCommandEncoder) {
        encoder.drawPrimitives(
            type: .triangle, vertexStart: 0, vertexCount: 6,
            instanceCount: instances.count, baseInstance: instances.lowerBound
        )
    }

    private func horizontalTexture(for atlas: AnimationAtlas) -> MTLTexture? {
        let width = Int(atlas.blurAtlasSize.width)
        let height = Int(atlas.blurAtlasSize.height)
        if let horizontalTexture, horizontalTexture.width == width, horizontalTexture.height == height {
            return horizontalTexture
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        horizontalTexture = device.makeTexture(descriptor: descriptor)
        return horizontalTexture
    }
}

enum RendererError: LocalizedError {
    case commandQueueUnavailable
    case shaderUnavailable
    case instanceBufferUnavailable
    case canvasTooLarge
    case canvasUnavailable
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .commandQueueUnavailable: return "无法创建 Metal 命令队列"
        case .shaderUnavailable: return "无法加载 Metal 着色器"
        case .instanceBufferUnavailable: return "无法创建 Metal 动画实例缓冲区"
        case .canvasTooLarge: return "文字画布超出 Metal 纹理尺寸限制"
        case .canvasUnavailable: return "无法分配 Metal 文字画布"
        case .encodingFailed: return "无法绘制 Metal 文字画布"
        }
    }
}
