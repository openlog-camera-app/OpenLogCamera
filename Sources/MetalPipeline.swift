import Foundation
import Metal
import CoreVideo
import QuartzCore

struct PreviewParams {
    var srcKind: UInt32 = 0, displayMode: UInt32 = 0, rot: UInt32 = 0
    var drawW: UInt32 = 0, drawH: UInt32 = 0, srcW: UInt32 = 0, srcH: UInt32 = 0
    var zebraOn: UInt32 = 0, zebraLevel: Float = 0.95, peakOn: UInt32 = 0, falseColorOn: UInt32 = 0
    var monitorEncoded: UInt32 = 1
}

struct SourceTextures {
    let y: MTLTexture, c: MTLTexture
    let holders: [CVMetalTexture]   // keep alive until GPU work completes
}

final class MetalPipeline {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private var cache: CVMetalTextureCache!
    private let recordPSO: MTLComputePipelineState
    private let previewPSO: MTLComputePipelineState
    private let analysisPSO: MTLComputePipelineState
    let histBuf: MTLBuffer, waveBuf: MTLBuffer
    private(set) var lutTexture: MTLTexture
    private let identityLUT: MTLTexture
    private let lutLock = NSLock()

    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(), let lib = d.makeDefaultLibrary() else { return nil }
        device = d; queue = q
        guard CVMetalTextureCacheCreate(nil, nil, d, nil, &cache) == kCVReturnSuccess,
              let r = lib.makeFunction(name: "openlogRecord"), let p = lib.makeFunction(name: "previewKernel"), let a = lib.makeFunction(name: "analysisKernel"),
              let rp = try? d.makeComputePipelineState(function: r), let pp = try? d.makeComputePipelineState(function: p),
              let ap = try? d.makeComputePipelineState(function: a),
              let hb = d.makeBuffer(length: 4 * 1024, options: .storageModeShared), let wb = d.makeBuffer(length: 4 * 256 * 128, options: .storageModeShared)
        else { return nil }
        recordPSO = rp; previewPSO = pp; analysisPSO = ap; histBuf = hb; waveBuf = wb
        // identity 2x2x2 LUT as a safe default
        var idv: [Float16] = []
        for i in 0..<8 { idv.append(Float16(i & 1)); idv.append(Float16((i >> 1) & 1)); idv.append(Float16((i >> 2) & 1)); idv.append(Float16(1)) }
        let lut = CubeLUT(title: "identity", size: 2, rgba16f: idv)
        identityLUT = LUTParser.makeTexture(lut, device: d)!
        lutTexture = identityLUT
    }

    func setLUT(_ lut: CubeLUT?) {
        let t = lut.flatMap { LUTParser.makeTexture($0, device: device) } ?? identityLUT
        lutLock.lock(); lutTexture = t; lutLock.unlock()
    }
    private func currentLUT() -> MTLTexture { lutLock.lock(); defer { lutLock.unlock() }; return lutTexture }

    func textures(_ pb: CVPixelBuffer, writable: Bool) -> SourceTextures? {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let ten = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let pfY: MTLPixelFormat = ten ? .r16Unorm : .r8Unorm, pfC: MTLPixelFormat = ten ? .rg16Unorm : .rg8Unorm
        let usage = writable ? (MTLTextureUsage.shaderWrite.rawValue | MTLTextureUsage.shaderRead.rawValue) : MTLTextureUsage.shaderRead.rawValue
        let attrs = [kCVMetalTextureUsage as String: usage] as CFDictionary
        var ty: CVMetalTexture?, tc: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, attrs, pfY, CVPixelBufferGetWidthOfPlane(pb, 0), CVPixelBufferGetHeightOfPlane(pb, 0), 0, &ty) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, attrs, pfC, CVPixelBufferGetWidthOfPlane(pb, 1), CVPixelBufferGetHeightOfPlane(pb, 1), 1, &tc) == kCVReturnSuccess,
              let a = ty, let b = tc, let ta = CVMetalTextureGetTexture(a), let tb = CVMetalTextureGetTexture(b) else { return nil }
        return SourceTextures(y: ta, c: tb, holders: [a, b])
    }

    /// HLG 10-bit camera buffer -> OpenLog V1 10-bit buffer. Returns the command buffer (already committed).
    func encodeRecord(src: CVPixelBuffer, dst: CVPixelBuffer) -> (MTLCommandBuffer, [CVMetalTexture])? {
        guard let s = textures(src, writable: false), let d = textures(dst, writable: true), let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { return nil }
        e.setComputePipelineState(recordPSO)
        e.setTexture(s.y, index: 0); e.setTexture(s.c, index: 1); e.setTexture(d.y, index: 2); e.setTexture(d.c, index: 3)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: (CVPixelBufferGetWidth(src) + 1) / 2, height: (CVPixelBufferGetHeight(src) + 1) / 2, depth: 1)
        e.dispatchThreads(grid, threadsPerThreadgroup: tg); e.endEncoding()
        cb.commit()
        return (cb, s.holders + d.holders)
    }

    /// Preview into a drawable plus (optionally) histogram/waveform analysis. Completion gives the analysis arrays.
    func encodePreview(src: CVPixelBuffer, drawable: CAMetalDrawable, params: PreviewParams, analyze: Bool,
                       completion: @escaping ([UInt32], [UInt32]) -> Void) -> Bool {
        guard let s = textures(src, writable: false), let cb = queue.makeCommandBuffer() else { return false }
        var p = params
        p.drawW = UInt32(drawable.texture.width); p.drawH = UInt32(drawable.texture.height)
        p.srcW = UInt32(CVPixelBufferGetWidth(src)); p.srcH = UInt32(CVPixelBufferGetHeight(src))
        if analyze, let blit = cb.makeBlitCommandEncoder() {
            blit.fill(buffer: histBuf, range: 0..<histBuf.length, value: 0); blit.fill(buffer: waveBuf, range: 0..<waveBuf.length, value: 0); blit.endEncoding()
        }
        guard let e = cb.makeComputeCommandEncoder() else { return false }
        e.setComputePipelineState(previewPSO)
        e.setTexture(s.y, index: 0); e.setTexture(s.c, index: 1); e.setTexture(currentLUT(), index: 2); e.setTexture(drawable.texture, index: 3)
        e.setBytes(&p, length: MemoryLayout<PreviewParams>.size, index: 0)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        e.dispatchThreads(MTLSize(width: drawable.texture.width, height: drawable.texture.height, depth: 1), threadsPerThreadgroup: tg)
        if analyze {
            e.setComputePipelineState(analysisPSO)
            e.setTexture(s.y, index: 0); e.setTexture(s.c, index: 1)
            e.setBuffer(histBuf, offset: 0, index: 0); e.setBuffer(waveBuf, offset: 0, index: 1)
            e.setBytes(&p, length: MemoryLayout<PreviewParams>.size, index: 2)
            e.dispatchThreads(MTLSize(width: (Int(p.srcW) + 3) / 4, height: (Int(p.srcH) + 3) / 4, depth: 1), threadsPerThreadgroup: tg)
        }
        e.endEncoding()
        cb.present(drawable)
        let holders = s.holders
        cb.addCompletedHandler { [histBuf, waveBuf] _ in
            _ = holders
            if analyze {
                let h = Array(UnsafeBufferPointer(start: histBuf.contents().assumingMemoryBound(to: UInt32.self), count: 1024))
                let w = Array(UnsafeBufferPointer(start: waveBuf.contents().assumingMemoryBound(to: UInt32.self), count: 256 * 128))
                completion(h, w)
            } else { completion([], []) }
        }
        cb.commit()
        return true
    }
}
