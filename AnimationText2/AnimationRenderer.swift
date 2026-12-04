import Metal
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
    private struct RenderTarget {
        let layer: CAMetalLayer
        let previousFrame: CGRect
        let previousDrawableSize: CGSize
        let previousScale: CGFloat

        init(layer: CAMetalLayer) {
            self.layer = layer
            previousFrame = layer.frame
            previousDrawableSize = layer.drawableSize
            previousScale = layer.contentsScale
        }

        func restoreGeometry() {
            layer.frame = previousFrame
            layer.contentsScale = previousScale
            layer.drawableSize = previousDrawableSize
        }
    }

    var onStats: ((PerformanceSnapshot) -> Void)?
    var onIdle: ((_ reachedEnd: Bool) -> Void)?
    var onItemAnimationStart: ((CGFloat) -> Void)?
    var onFrameRequested: (() -> Void)?
    var isRenderingSuspended = false

    private let device: MTLDevice
    private let pixelFormat: MTLPixelFormat
    private let commandQueue: MTLCommandQueue
    private let horizontalPipelineState: MTLRenderPipelineState
    private let verticalPipelineState: MTLRenderPipelineState
    private var atlas: AnimationAtlas?
    private var instanceBuffer: MTLBuffer?
    private var horizontalTexture: MTLTexture?
    private var renderLayers: [CAMetalLayer] = []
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
        }
        nextInstanceToSettle = 0
        atlas = newAtlas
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
        clearRenderLayers()
        nextHeightIndex = 0
        nextItemToSettle = 0
        nextInstanceToSettle = 0
        settledItems.removeAll()
        performanceMonitor = PerformanceMonitor()
        layoutVersion += 1
    }

    func clearRenderLayers() {
        renderLayers.forEach { $0.removeFromSuperlayer() }
        renderLayers.removeAll()
    }

    func draw(
        in layer: CALayer,
        updateViews: (Float, Float, [AnimationTextImage]) -> [() -> Void]
    ) {
        guard !isRenderingSuspended, let atlas else { return }
        let version = layoutVersion
        let now = CACurrentMediaTime()
        let elapsed = Float(now - startTime)
        while nextHeightIndex < atlas.itemHeights.count,
              atlas.itemHeights[nextHeightIndex].delay <= elapsed {
            let height = atlas.itemHeights[nextHeightIndex].height
            nextHeightIndex += 1
            onItemAnimationStart?(height)
            guard !isRenderingSuspended, layoutVersion == version else { return }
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
        var textImages: [AnimationTextImage] = []
        while settledEnd < atlas.itemHeights.count,
              atlas.itemHeights[settledEnd].delay + atlas.itemDuration <= elapsed {
            let index = atlas.itemHeights[settledEnd].itemIndex
            if let image = atlas.textImages[index] { textImages.append(image) }
            settledEnd += 1
        }
        let activeNativeViews = atlas.standaloneViewLayouts.filter {
            !$0.usesBlur && $0.startTime <= elapsed && elapsed < $0.endTime
        }
        guard firstActive < activeEnd || settledEnd > nextItemToSettle || !activeNativeViews.isEmpty else {
            if settledEnd == atlas.itemHeights.count { finish(hasEnd: atlas.hasEnd) }
            return
        }

        // 直接入场的原生 view 可以出现在 Metal 实例之间，按内容顺序分批合成。
        var batches: [Range<Int>] = []
        var batchStart = firstActive
        var batchEnd = firstActive
        for view in activeNativeViews {
            while batchEnd < activeEnd, atlas.instanceItemIndices[batchEnd] < view.itemIndex {
                batchEnd += 1
            }
            if batchStart < batchEnd {
                batches.append(batchStart..<batchEnd)
                batchStart = batchEnd
            }
        }
        if batchStart < activeEnd { batches.append(batchStart..<activeEnd) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !batches.isEmpty,
           !present(in: layer, atlas: atlas, batches: batches, activeRange: firstActive..<activeEnd, elapsed: elapsed) {
            CATransaction.commit()
            return
        }
        for renderLayer in renderLayers.dropFirst(batches.count) { renderLayer.isHidden = true }

        // 在显示移除了已完成实例的帧时，同时安装静态像素与对应的原生视图。
        let completions = updateViews(elapsed, travelDistance, textImages)
        CATransaction.commit()
        for timing in atlas.itemHeights[nextItemToSettle..<settledEnd] {
            settledItems.insert(timing.itemIndex)
        }
        nextItemToSettle = settledEnd
        nextInstanceToSettle = firstActive

        for completion in completions {
            guard !isRenderingSuspended, layoutVersion == version else { return }
            completion()
        }
        guard !isRenderingSuspended, layoutVersion == version else { return }
        let drawCallCount = batches.isEmpty ? 0 : 1 + batches.count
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
        clearRenderLayers()
        nextInstanceToSettle = 0
        instanceBuffer = nil
        horizontalTexture = nil
        onIdle?(hasEnd)
    }

    private func present(
        in parentLayer: CALayer, atlas: AnimationAtlas, batches: [Range<Int>],
        activeRange: Range<Int>, elapsed: Float
    ) -> Bool {
        guard let texture = atlas.texture, let instanceBuffer,
              let horizontalTexture = horizontalTexture(for: atlas),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return false }

        while renderLayers.count < batches.count {
            let layer = CAMetalLayer()
            layer.device = device
            layer.pixelFormat = pixelFormat
            layer.isOpaque = false
            layer.isHidden = true
            layer.presentsWithTransaction = true
            parentLayer.addSublayer(layer)
            renderLayers.append(layer)
        }

        var uniforms = AnimationUniforms(
            time: elapsed,
            duration: atlas.itemDuration,
            travelDistance: travelDistance,
            maxBlurInPixels: atlas.maxBlur * atlas.pixelsPerPoint,
            renderOrigin: .zero,
            viewportSize: .zero,
            atlasTexelSize: SIMD2(1 / Float(texture.width), 1 / Float(texture.height))
        )
        // 所有批次共用同一个横向模糊 pass。
        guard encodePass(
            pipeline: horizontalPipelineState, source: texture, destination: horizontalTexture,
            loadAction: .dontCare, instanceBuffer: instanceBuffer, instances: activeRange,
            uniforms: &uniforms, commandBuffer: commandBuffer
        ) else { return false }

        var targets: [(state: RenderTarget, drawable: CAMetalDrawable)] = []
        var didPresent = false
        defer {
            if !didPresent { targets.forEach { $0.state.restoreGeometry() } }
        }
        for (batch, layer) in zip(batches, renderLayers) {
            let state = RenderTarget(layer: layer)
            let frame = updateRenderGeometry(layer: layer, atlas: atlas, instances: batch)
            guard let drawable = layer.nextDrawable() else {
                state.restoreGeometry()
                return false
            }
            targets.append((state, drawable))
            uniforms.renderOrigin = SIMD2(Float(frame.minX), Float(frame.minY))
            uniforms.viewportSize = SIMD2(Float(frame.width), Float(frame.height))
            guard encodePass(
                pipeline: verticalPipelineState, source: horizontalTexture, destination: drawable.texture,
                loadAction: .clear, instanceBuffer: instanceBuffer, instances: batch,
                uniforms: &uniforms, commandBuffer: commandBuffer
            ) else { return false }
        }

        commandBuffer.commit()
        commandBuffer.waitUntilScheduled()
        guard commandBuffer.status != .error else { return false }
        for (batch, target) in zip(batches, targets) {
            target.state.layer.zPosition = CGFloat(atlas.instanceItemIndices[batch.lowerBound])
            target.drawable.present()
            target.state.layer.isHidden = false
        }
        didPresent = true
        return true
    }

    private func updateRenderGeometry(
        layer: CAMetalLayer, atlas: AnimationAtlas, instances: Range<Int>
    ) -> CGRect {
        // Drawable 只覆盖该批次仍在入场的内容。
        let scale = CGFloat(atlas.pixelsPerPoint)
        let travel = CGFloat(travelDistance)
        let activeBounds = atlas.instanceFrames[instances].reduce(CGRect.null) { bounds, frame in
            bounds.union(frame).union(frame.offsetBy(dx: 0, dy: travel))
        }
        let x = floor(activeBounds.minX * scale)
        let y = floor(activeBounds.minY * scale)
        let width = ceil(activeBounds.maxX * scale) - x
        let height = ceil(activeBounds.maxY * scale) - y
        let frame = CGRect(x: x / scale, y: y / scale, width: width / scale, height: height / scale)
        let drawableSize = CGSize(width: width, height: height)
        if layer.frame != frame { layer.frame = frame }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != drawableSize { layer.drawableSize = drawableSize }
        return frame
    }

    private func encodePass(
        pipeline: MTLRenderPipelineState, source: MTLTexture, destination: MTLTexture,
        loadAction: MTLLoadAction, instanceBuffer: MTLBuffer, instances: Range<Int>,
        uniforms: inout AnimationUniforms, commandBuffer: MTLCommandBuffer
    ) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = loadAction
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        encoder.setFragmentTexture(source, index: 0)
        encoder.drawPrimitives(
            type: .triangle, vertexStart: 0, vertexCount: 6,
            instanceCount: instances.count, baseInstance: instances.lowerBound
        )
        encoder.endEncoding()
        return true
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

    var errorDescription: String? {
        switch self {
        case .commandQueueUnavailable: return "无法创建 Metal 命令队列"
        case .shaderUnavailable: return "无法加载 Metal 着色器"
        case .instanceBufferUnavailable: return "无法创建 Metal 动画实例缓冲区"
        }
    }
}
