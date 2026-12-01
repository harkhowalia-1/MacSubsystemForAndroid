// Mac Android Subsystem - Lossless Metal renderer for raw RGBA_8888 / BGRA_8888
// frames delivered over NVDIMM shared memory (`display_shm.bin`).
//
// On Apple Silicon unified memory, renders directly from `MASDisplayShmPool`
// into a `CAMetalLayer` using a zero-copy `MTLBuffer` (`bytesNoCopy`) or
// staging texture upload, performing RGBA->BGRA swizzle and aspect-fit scaling
// in hardware on the GPU.
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import Metal
import QuartzCore

final class MetalDisplayRenderer: @unchecked Sendable {
    let layer = CAMetalLayer()

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let lock = NSLock()

    private var stagingTexture: MTLTexture?
    private var stagingWidth = 0
    private var stagingHeight = 0
    private var stagingFormat: MTLPixelFormat = .rgba8Unorm

    // Zero-copy MTLBuffer wrapping the read-only mmap'd SHM region (Apple Silicon unified memory).
    private var boundPoolPointer: UnsafeMutableRawPointer?
    private var boundShmBuffer: MTLBuffer?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct ViewportUniforms {
        float2 scale;
    };

    vertex VertexOut mas_display_vertex(uint vid [[vertex_id]],
                                        constant ViewportUniforms &u [[buffer(0)]]) {
        const float2 pos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uv[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(pos[vid] * u.scale, 0.0, 1.0);
        out.texCoord = uv[vid];
        return out;
    }

    fragment float4 mas_display_fragment(VertexOut in [[stage_in]],
                                         texture2d<float> tex [[texture(0)]],
                                         sampler samp [[sampler(0)]]) {
        float4 c = tex.sample(samp, in.texCoord);
        return float4(c.rgb, 1.0);
    }
    """

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue

        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vf = library.makeFunction(name: "mas_display_vertex"),
              let ff = library.makeFunction(name: "mas_display_fragment") else { return nil }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        self.pipelineState = pipeline

        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.sAddressMode = .clampToEdge
        sDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: sDesc) else { return nil }
        self.samplerState = sampler

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.displaySyncEnabled = false
        layer.maximumDrawableCount = 3
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
    }

    func updateDrawableSize(bounds: CGRect, scale: CGFloat) {
        let w = max(1, Int((bounds.width * scale).rounded()))
        let h = max(1, Int((bounds.height * scale).rounded()))
        layer.contentsScale = scale
        layer.drawableSize = CGSize(width: w, height: h)
    }

    /// Renders a frame directly from an SHM slot and invokes `onSlotDone` as soon as
    /// the slot bytes are no longer needed (immediately after staging upload or GPU completion).
    func renderShmFrame(
        _ frame: MASDisplayFrameShm,
        pool: MASDisplayShmPool,
        onSlotDone: @escaping @Sendable () -> Void
    ) {
        let width = Int(frame.width)
        let height = Int(frame.height)
        let stride = Int(frame.strideBytes)
        guard width > 0, height > 0, stride >= width * 4 else {
            onSlotDone()
            return
        }
        let byteCount = stride * height
        guard let slotOffset = pool.byteOffset(forSlot: Int(frame.slotIndex)),
              byteCount <= pool.slotSize else {
            onSlotDone()
            return
        }

        let mtlFmt = Self.metalPixelFormat(for: frame.pixelFormat)

        // Attempt zero-copy MTLTexture directly over the mmap'd SHM region (requires
        // stride aligned to Metal's linear texture alignment, typically 16-256 bytes).
        if let zeroCopyTex = makeZeroCopyTexture(
            pool: pool,
            offset: slotOffset,
            width: width,
            height: height,
            stride: stride,
            format: mtlFmt
        ) {
            drawTexture(zeroCopyTex, width: width, height: height, onGPUComplete: onSlotDone)
            return
        }

        // Fallback: upload into reusable MTLTexture and release SHM slot immediately.
        let uploaded: MTLTexture? = pool.withSlotBytes(index: Int(frame.slotIndex), byteCount: byteCount) { raw -> MTLTexture? in
            guard let base = raw.baseAddress else { return nil }
            let tex = ensureStagingTexture(width: width, height: height, format: mtlFmt)
            tex?.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: stride
            )
            return tex
        } ?? nil
        onSlotDone()

        if let tex = uploaded {
            drawTexture(tex, width: width, height: height, onGPUComplete: nil)
        }
    }

    /// Renders an inline RGBA/BGRA frame fallback.
    func renderInlineFrame(
        width: Int,
        height: Int,
        stride: Int,
        format: MASDisplayPixelFormat,
        data: Data
    ) {
        guard width > 0, height > 0, stride >= width * 4, data.count >= stride * height else { return }
        let mtlFmt = Self.metalPixelFormat(for: format)
        guard let tex = ensureStagingTexture(width: width, height: height, format: mtlFmt) else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: stride
            )
        }
        drawTexture(tex, width: width, height: height, onGPUComplete: nil)
    }

    // MARK: - Private

    private static func metalPixelFormat(for fmt: MASDisplayPixelFormat) -> MTLPixelFormat {
        switch fmt {
        case .bgra8888: return .bgra8Unorm
        case .rgba8888, .rgbx8888: return .rgba8Unorm
        }
    }

    private func makeZeroCopyTexture(
        pool: MASDisplayShmPool,
        offset: Int,
        width: Int,
        height: Int,
        stride: Int,
        format: MTLPixelFormat
    ) -> MTLTexture? {
        let align = device.minimumLinearTextureAlignment(for: format)
        guard align > 0, stride % align == 0, offset % align == 0 else { return nil }
        guard let basePtr = pool.mappedBasePointer else { return nil }

        let buffer: MTLBuffer? = lock.withLock {
            if boundPoolPointer != basePtr || boundShmBuffer == nil {
                boundPoolPointer = basePtr
                boundShmBuffer = device.makeBuffer(
                    bytesNoCopy: basePtr,
                    length: pool.regionSize,
                    options: [.storageModeShared],
                    deallocator: nil
                )
            }
            return boundShmBuffer
        }
        guard let buffer else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        return buffer.makeTexture(descriptor: desc, offset: offset, bytesPerRow: stride)
    }

    private func ensureStagingTexture(width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        lock.withLock {
            if let tex = stagingTexture,
               stagingWidth == width,
               stagingHeight == height,
               stagingFormat == format {
                return tex
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            let tex = device.makeTexture(descriptor: desc)
            stagingTexture = tex
            stagingWidth = width
            stagingHeight = height
            stagingFormat = format
            return tex
        }
    }

    private func drawTexture(
        _ texture: MTLTexture,
        width: Int,
        height: Int,
        onGPUComplete: (@Sendable () -> Void)?
    ) {
        guard let drawable = layer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            onGPUComplete?()
            return
        }

        let drawW = Float(drawable.texture.width)
        let drawH = Float(drawable.texture.height)
        let srcAspect = Float(width) / max(Float(height), 1.0)
        let dstAspect = drawW / max(drawH, 1.0)
        var scale: SIMD2<Float>
        if srcAspect > dstAspect {
            scale = SIMD2<Float>(1.0, dstAspect / srcAspect)
        } else {
            scale = SIMD2<Float>(srcAspect / dstAspect, 1.0)
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
            enc.setRenderPipelineState(pipelineState)
            enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
            enc.setFragmentTexture(texture, index: 0)
            enc.setFragmentSamplerState(samplerState, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
        }

        if let onGPUComplete {
            cmdBuf.addCompletedHandler { _ in onGPUComplete() }
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
