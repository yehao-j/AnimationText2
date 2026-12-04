import Metal
import QuartzCore
import UIKit

private struct AnimationUniforms {
    let time: Float
    let duration: Float
    let travelDistance: Float
    let maxBlurInPixels: Float
    let renderOrigin: SIMD2<Float>
    let viewportSize: SIMD2<Float>
    let atlasTexelSize: SIMD2<Float>
}

final class AnimationRenderer: NSObject {
    var onStats: ((PerformanceSnapshot) -> Void)?
    var onIdle: ((_ reachedEnd: Bool) -> Void)?
    var onItemAnimationStart: ((CGFloat) -> Void)?
    var onFrameRequested: (() -> Void)?
    var isRenderingSuspended = false

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let horizontalPipelineState: MTLRenderPipelineState
    private let verticalPipelineState: MTLRenderPipelineState
    private var atlas: AnimationAtlas?
    private var instanceBuffer: MTLBuffer?
    private var horizontalTexture: MTLTexture?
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
        nextHeightIndex = 0
        nextItemToSettle = 0
        nextInstanceToSettle = 0
        settledItems.removeAll()
        performanceMonitor = PerformanceMonitor()
        layoutVersion += 1
    }

    func draw(
        in layer: CAMetalLayer,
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
        let hasActiveNativeView = atlas.standaloneViewLayouts.contains {
            !$0.usesBlur && $0.startTime <= elapsed && elapsed < $0.endTime
        }
        guard firstActive < activeEnd || settledEnd > nextItemToSettle || hasActiveNativeView else {
            if settledEnd == atlas.itemHeights.count { finish(hasEnd: atlas.hasEnd) }
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if firstActive < activeEnd {
            let activeRange = firstActive..<activeEnd
            guard present(layer: layer, atlas: atlas, activeRange: activeRange, elapsed: elapsed) else {
                CATransaction.commit()
                return
            }
            layer.isHidden = false
        } else {
            layer.isHidden = true
        }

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
        if let snapshot = performanceMonitor.frameRendered(at: now, itemCount: atlas.itemHeights.count) {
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
        layer: CAMetalLayer, atlas: AnimationAtlas, activeRange: Range<Int>, elapsed: Float
    ) -> Bool {
        guard let texture = atlas.texture, let instanceBuffer,
              let horizontalTexture = horizontalTexture(for: atlas),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return false }

        // Drawable 只覆盖仍在入场的内容。总内容可以继续增长，已完成像素的图层保持原样。
        let scale = CGFloat(atlas.pixelsPerPoint)
        let travel = CGFloat(travelDistance)
        let activeBounds = atlas.instanceFrames[activeRange].reduce(CGRect.null) { bounds, frame in
            bounds.union(frame).union(frame.offsetBy(dx: 0, dy: travel))
        }
        let x = floor(activeBounds.minX * scale)
        let y = floor(activeBounds.minY * scale)
        let width = ceil(activeBounds.maxX * scale) - x
        let height = ceil(activeBounds.maxY * scale) - y
        let frame = CGRect(x: x / scale, y: y / scale, width: width / scale, height: height / scale)
        let drawableSize = CGSize(width: width, height: height)
        let oldFrame = layer.frame
        let oldDrawableSize = layer.drawableSize
        let oldScale = layer.contentsScale
        if layer.frame != frame { layer.frame = frame }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != drawableSize { layer.drawableSize = drawableSize }
        guard let drawable = layer.nextDrawable(),
              encode(
                drawable: drawable, texture: texture, horizontalTexture: horizontalTexture,
                instanceBuffer: instanceBuffer, activeRange: activeRange, atlas: atlas,
                frame: frame, elapsed: elapsed, commandBuffer: commandBuffer
              ) else {
            layer.frame = oldFrame
            layer.contentsScale = oldScale
            layer.drawableSize = oldDrawableSize
            return false
        }

        commandBuffer.commit()
        commandBuffer.waitUntilScheduled()
        guard commandBuffer.status != .error else {
            layer.frame = oldFrame
            layer.contentsScale = oldScale
            layer.drawableSize = oldDrawableSize
            return false
        }
        drawable.present()
        return true
    }

    private func encode(
        drawable: CAMetalDrawable,
        texture: MTLTexture,
        horizontalTexture: MTLTexture,
        instanceBuffer: MTLBuffer,
        activeRange: Range<Int>,
        atlas: AnimationAtlas,
        frame: CGRect,
        elapsed: Float,
        commandBuffer: MTLCommandBuffer
    ) -> Bool {
        func makePass(texture: MTLTexture, loadAction: MTLLoadAction) -> MTLRenderPassDescriptor {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = loadAction
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            return pass
        }
        var uniforms = AnimationUniforms(
            time: elapsed,
            duration: atlas.itemDuration,
            travelDistance: travelDistance,
            maxBlurInPixels: atlas.maxBlur * atlas.pixelsPerPoint,
            renderOrigin: SIMD2(Float(frame.minX), Float(frame.minY)),
            viewportSize: SIMD2(Float(frame.width), Float(frame.height)),
            atlasTexelSize: SIMD2(1 / Float(texture.width), 1 / Float(texture.height))
        )
        // 每个入场实例会覆盖自己的模糊纹理区域，静态内容不再参与这两个 pass。
        let horizontalPass = makePass(texture: horizontalTexture, loadAction: .dontCare)
        guard let horizontal = commandBuffer.makeRenderCommandEncoder(descriptor: horizontalPass) else {
            return false
        }
        horizontal.setRenderPipelineState(horizontalPipelineState)
        horizontal.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
        horizontal.setVertexBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        horizontal.setFragmentBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        horizontal.setFragmentTexture(texture, index: 0)
        horizontal.drawPrimitives(
            type: .triangle, vertexStart: 0, vertexCount: 6,
            instanceCount: activeRange.count, baseInstance: activeRange.lowerBound
        )
        horizontal.endEncoding()

        let verticalPass = makePass(texture: drawable.texture, loadAction: .clear)
        guard let vertical = commandBuffer.makeRenderCommandEncoder(descriptor: verticalPass) else {
            return false
        }
        vertical.setRenderPipelineState(verticalPipelineState)
        vertical.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
        vertical.setVertexBytes(&uniforms, length: MemoryLayout<AnimationUniforms>.stride, index: 1)
        vertical.setFragmentTexture(horizontalTexture, index: 0)
        vertical.drawPrimitives(
            type: .triangle, vertexStart: 0, vertexCount: 6,
            instanceCount: activeRange.count, baseInstance: activeRange.lowerBound
        )
        vertical.endEncoding()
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
