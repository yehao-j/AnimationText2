import Metal
import MetalKit
import QuartzCore
import UIKit

struct AnimationUniforms {
    var time: Float
    var duration: Float
    var travelDistance: Float
    var maxBlurInPixels: Float
    var renderOffsetX: Float
    var renderOffsetY: Float
    var viewportSize: SIMD2<Float>
    var atlasTexelSize: SIMD2<Float>
    var visibleYRangeInPixels: SIMD2<Float>
    var segmentIndex: Int32
}

final class AnimationRenderer: NSObject {
    var onStats: ((PerformanceSnapshot) -> Void)?
    var onSegmentComplete: ((Int) -> Void)?
    var onItemAnimationStart: ((CGFloat) -> Void)?
    /// 淡出时保留最后呈现的画面，同时拦截 MTKView 尺寸变化触发的手动重绘。
    var isRenderingSuspended = false

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let horizontalPipelineState: MTLRenderPipelineState
    private let verticalPipelineState: MTLRenderPipelineState
    private var atlas: AnimationAtlas?
    private var instanceBuffer: MTLBuffer?
    private var horizontalTexture: MTLTexture?
    private var configuration = AnimationConfig()
    private var startTime = CACurrentMediaTime()
    private var nextItemHeightIndex = 0
    private var completionReported: [Bool] = []
    var debugInstanceCount: Int { atlas?.instances.count ?? 0 }
    var horizontalRenderPadding: CGFloat { atlas?.horizontalRenderPadding ?? 0 }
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
        verticalAttachment.rgbBlendOperation = .add
        verticalAttachment.alphaBlendOperation = .add
        verticalAttachment.sourceRGBBlendFactor = .one
        verticalAttachment.sourceAlphaBlendFactor = .one
        verticalAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        verticalAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        verticalPipelineState = try device.makeRenderPipelineState(descriptor: verticalDescriptor)
        super.init()
    }

    @discardableResult
    func layout(
        items: [MetalAnimationItem],
        configuration: AnimationConfig,
        contentRect: CGRect,
        viewportSize: CGSize,
        contentScale: CGFloat,
        preservingTimeline: Bool
    ) throws -> [AnimationContentSegment] {
        // 流式追加：保留 startTime 与旧实例的 delay，旧内容保持最终态不重播，
        // 新实例从当前已播时间（或队尾）接续。
        let elapsed = preservingTimeline ? Float(max(0, CACurrentMediaTime() - startTime)) : 0
        let atlas = try AnimationAtlasBuilder.build(
            items: items,
            configuration: configuration,
            contentRect: contentRect,
            viewportSize: viewportSize,
            contentScale: contentScale,
            existingDelays: preservingTimeline ? atlas?.sequenceDelays ?? [] : [],
            elapsed: elapsed,
            device: device
        )
        let byteCount = atlas.instances.count * MemoryLayout<AnimationInstance>.stride
        instanceBuffer = byteCount == 0 ? nil : device.makeBuffer(
            bytes: atlas.instances,
            length: byteCount,
            options: .storageModeShared
        )
        self.atlas = atlas
        self.configuration = configuration
        completionReported = [Bool](repeating: false, count: atlas.contentSegments.count)
        if !preservingTimeline { replay() }
        return atlas.contentSegments
    }

    func replay() {
        startTime = CACurrentMediaTime() + configuration.startDelay
        nextItemHeightIndex = 0
    }

    func reset() {
        isRenderingSuspended = false
        atlas = nil
        instanceBuffer = nil
        horizontalTexture = nil
        completionReported = []
        performanceMonitor = PerformanceMonitor()
        replay()
    }

    func draw(
        in view: MTKView,
        segmentIndex: Int,
        horizontalRenderPadding: CGFloat,
        updateViews: (Float, Float) -> [() -> Void]
    ) {
        guard !isRenderingSuspended, let atlas, atlas.contentSegments.indices.contains(segmentIndex) else { return }
        let contentSegment = atlas.contentSegments[segmentIndex]
        let now = CACurrentMediaTime()
        let elapsed = Float(now - startTime)
        if segmentIndex == 0 {
            while nextItemHeightIndex < atlas.itemHeights.count {
                let itemHeight = atlas.itemHeights[nextItemHeightIndex]
                guard itemHeight.delay <= max(0, elapsed) else { break }
                nextItemHeightIndex += 1
                onItemAnimationStart?(itemHeight.height)
                guard !isRenderingSuspended, self.atlas?.texture === atlas.texture else { return }
            }
        }

        guard let renderPassDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        if atlas.instances.isEmpty {
            // 即使全部内容由 UIKit 绘制，也要清除上一帧的 Metal 内容。
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
                return
            }
            encoder.endEncoding()
        } else {
            guard let instanceBuffer, let horizontalTexture = horizontalTexture(for: atlas),
                  encodeInstances(
                    in: view, atlas: atlas, segmentIndex: segmentIndex, elapsed: elapsed,
                    horizontalRenderPadding: horizontalRenderPadding,
                    instanceBuffer: instanceBuffer, horizontalTexture: horizontalTexture,
                    commandBuffer: commandBuffer, renderPassDescriptor: renderPassDescriptor
                  ) else { return }
        }

        if view.presentsWithTransaction {
            // 同一事务呈现移除快照的 Metal 帧，并显示对应的 UIKit 视图。
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            guard commandBuffer.status != .error else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            drawable.present()
            let completions = updateViews(elapsed, configuration.travelDistance)
            CATransaction.commit()
            for completion in completions {
                guard !isRenderingSuspended else { return }
                completion()
            }
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        guard !isRenderingSuspended else { return }
        if segmentIndex == 0,
           let snapshot = performanceMonitor.frameRendered(at: now, itemCount: atlas.itemHeights.count) {
            onStats?(snapshot)
        }
        reportCompletion(of: segmentIndex, in: atlas, at: elapsed)
    }

    private func encodeInstances(
        in view: MTKView,
        atlas: AnimationAtlas,
        segmentIndex: Int,
        elapsed: Float,
        horizontalRenderPadding: CGFloat,
        instanceBuffer: MTLBuffer,
        horizontalTexture: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        renderPassDescriptor: MTLRenderPassDescriptor
    ) -> Bool {
        let horizontalPass = MTLRenderPassDescriptor()
        horizontalPass.colorAttachments[0].texture = horizontalTexture
        horizontalPass.colorAttachments[0].loadAction = .clear
        horizontalPass.colorAttachments[0].storeAction = .store
        horizontalPass.colorAttachments[0].clearColor = MTLClearColor(
            red: 0, green: 0, blue: 0, alpha: 0
        )
        guard let horizontalEncoder = commandBuffer.makeRenderCommandEncoder(
            descriptor: horizontalPass
        ) else {
            return false
        }

        let contentSegment = atlas.contentSegments[segmentIndex]
        let scaleY = view.drawableSize.height / view.bounds.height
        let topInPixels = max(0, ceil(contentSegment.snapshotOverflow.top * scaleY))
        let bottomInPixels = min(
            view.drawableSize.height,
            max(topInPixels, ceil((contentSegment.snapshotOverflow.top + contentSegment.visibleHeight) * scaleY))
        )
        var uniforms = AnimationUniforms(
            time: elapsed,
            duration: atlas.itemDuration,
            travelDistance: configuration.travelDistance,
            maxBlurInPixels: atlas.maxBlur * atlas.pixelsPerPoint,
            renderOffsetX: Float(horizontalRenderPadding),
            renderOffsetY: Float(contentSegment.renderOffsetY + contentSegment.snapshotOverflow.bottom),
            viewportSize: SIMD2(Float(view.bounds.width), Float(view.bounds.height)),
            atlasTexelSize: SIMD2(
                1 / Float(atlas.texture.width),
                1 / Float(atlas.texture.height)
            ),
            visibleYRangeInPixels: SIMD2(Float(topInPixels), Float(bottomInPixels)),
            segmentIndex: Int32(segmentIndex)
        )

        horizontalEncoder.setRenderPipelineState(horizontalPipelineState)
        horizontalEncoder.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
        horizontalEncoder.setVertexBytes(
            &uniforms,
            length: MemoryLayout<AnimationUniforms>.stride,
            index: 1
        )
        horizontalEncoder.setFragmentBytes(
            &uniforms,
            length: MemoryLayout<AnimationUniforms>.stride,
            index: 1
        )
        horizontalEncoder.setFragmentTexture(atlas.texture, index: 0)
        horizontalEncoder.drawPrimitives(
            type: .triangle,
            vertexStart: 0,
            vertexCount: 6,
            instanceCount: atlas.instances.count
        )
        horizontalEncoder.endEncoding()

        guard let verticalEncoder = commandBuffer.makeRenderCommandEncoder(
            descriptor: renderPassDescriptor
        ) else {
            return false
        }
        verticalEncoder.setRenderPipelineState(verticalPipelineState)
        if !contentSegment.standaloneViewLayouts.contains(where: \.usesBlur) {
            verticalEncoder.setScissorRect(MTLScissorRect(
                x: 0, y: 0, width: Int(view.drawableSize.width), height: Int(bottomInPixels)
            ))
        }
        verticalEncoder.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
        verticalEncoder.setVertexBytes(
            &uniforms,
            length: MemoryLayout<AnimationUniforms>.stride,
            index: 1
        )
        verticalEncoder.setFragmentTexture(horizontalTexture, index: 0)
        verticalEncoder.drawPrimitives(
            type: .triangle,
            vertexStart: 0,
            vertexCount: 6,
            instanceCount: atlas.instances.count
        )
        verticalEncoder.endEncoding()
        return true
    }

    private func reportCompletion(of segmentIndex: Int, in atlas: AnimationAtlas, at elapsed: Float) {
        guard !isRenderingSuspended, self.atlas?.texture === atlas.texture,
              atlas.hasEnd,
              segmentIndex != 0 || nextItemHeightIndex == atlas.itemHeights.count,
              !completionReported[segmentIndex],
              elapsed >= atlas.segmentAnimationEnds[segmentIndex] else { return }
        completionReported[segmentIndex] = true
        onSegmentComplete?(segmentIndex)
    }

    private func horizontalTexture(for atlas: AnimationAtlas) -> MTLTexture? {
        let width = Int(atlas.blurAtlasSize.width)
        let height = Int(atlas.blurAtlasSize.height)
        if let horizontalTexture,
           horizontalTexture.width == width,
           horizontalTexture.height == height {
            return horizontalTexture
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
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

    var errorDescription: String? {
        switch self {
        case .commandQueueUnavailable: return "无法创建 Metal 命令队列"
        case .shaderUnavailable: return "无法加载 Metal 着色器"
        }
    }
}
