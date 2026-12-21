// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Metal
import CoreVideo
import CoreGraphics
import simd

private struct Controls {
    var matrix: simd_float3x3
    var detail, light, motion, shift, cycle, balance, scene, chroma: SIMD4<Float>
    var referenceR, referenceG, referenceB, referenceMix: SIMD4<Float>
}

// Each GPU instance is confined to one serial render or preview job.
final class GPU {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let measure, inspectDetail, clean, finish, packVideo10: MTLComputePipelineState
    private var deepSurface: MTLTexture?
    private let cache: CVMetalTextureCache
    private let grid: MTLBuffer
    private let colors: MTLBuffer
    private var scene = SceneColor()
    private var history: MTLTexture?
    private var next: MTLTexture?
    private var neural: NeuralDetail?
    private var contextNet: NeuralDetail?
    private var contextSource: CVReadOnlyPixelBuffer?
    private var previewContext: MTLTexture?
    private var previewSource: CVReadOnlyPixelBuffer?
    private var previewFast = true
    private var previewDetail: MTLTexture?
    private var tracker = Tracker()
    private var recent: MTLTexture?
    private var usable = 0
    private var cursor = 0
    private var heldPeriod = 0
    private(set) var referenceMix = 0

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let colors = d.makeBuffer(length:192*108*16,options:.storageModeShared),
              let grid = d.makeBuffer(length:192*108*4,options:.storageModeShared) else {
            throw Problem("A Mac with Metal is required.")
        }
        device = d; queue = q; self.grid = grid; self.colors = colors
        var ref: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil,nil,d,nil,&ref)
        guard let ref else { throw Problem("Metal texture cache unavailable.") }
        cache = ref
        let url = Bundle.main.url(forResource:"Restore",withExtension:"metal") ?? URL(fileURLWithPath:"Restore.metal")
        let library = try d.makeLibrary(source:String(contentsOf:url,encoding:.utf8),options:nil)
        func shader(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name:name) else { throw Problem("Missing GPU filter \(name).") }
            return try d.makeComputePipelineState(function:fn)
        }
        packVideo10 = try shader("packVideo10")
        inspectDetail = try shader("inspectDetail")
        measure = try shader("measure"); clean = try shader("clean"); finish = try shader("finishFrame")
    }
    private func texture(_ buffer: CVPixelBuffer) throws -> (CVMetalTexture,MTLTexture) {
        var cv: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(nil,cache,buffer,nil,.bgra8Unorm,
                            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),0,&cv)
        guard rc==0, let cv, let tex = CVMetalTextureGetTexture(cv) else {
            throw Problem("Metal cannot map the pixel buffer (\(rc)).")
        }
        return (cv,tex)
    }
    private func plane(_ dst: CVPixelBuffer,_ index: Int) throws -> (CVMetalTexture, MTLTexture) {
        var ref: CVMetalTexture?
        let rc=CVMetalTextureCacheCreateTextureFromImage(nil,cache,dst,nil,index==0 ? .r16Unorm : .rg16Unorm,
            CVPixelBufferGetWidthOfPlane(dst,index),CVPixelBufferGetHeightOfPlane(dst,index),index,&ref)
        guard rc==0,let ref,let texture=CVMetalTextureGetTexture(ref) else { throw Problem("Cannot map 10-bit video plane. Choose HEVC or H.264.") }
        return (ref,texture)
    }

    private func dispatch(_ p: MTLComputePipelineState, _ cmd: MTLCommandBuffer, _ w: Int, _ h: Int,
                          _ body: (MTLComputeCommandEncoder)->Void) throws {
        guard let encoder = cmd.makeComputeCommandEncoder() else { throw Problem("GPU is busy.") }
        encoder.setComputePipelineState(p); body(encoder)
        let x = p.threadExecutionWidth
        encoder.dispatchThreads(.init(width:w,height:h,depth:1),
                                threadsPerThreadgroup:.init(width:x,height:min(8,p.maxTotalThreadsPerThreadgroup/x),depth:1))
        encoder.endEncoding()
    }
    private func complete(_ cmd: MTLCommandBuffer) throws {
        cmd.commit(); cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
    }
    private func measureLuma(_ src: MTLTexture) throws -> [Float] {
        guard let cmd = queue.makeCommandBuffer() else { throw Problem("GPU is busy.") }
        try dispatch(measure,cmd,192,108) { e in
            e.setTexture(src,index:0)
            e.setBuffer(grid,offset:0,index:0)
            e.setBuffer(colors,offset:0,index:1)
        }
        try complete(cmd)
        let data = UnsafeBufferPointer(start:grid.contents().assumingMemoryBound(to:Float.self),count:192*108)
        return Array(data)
    }

    func inspect(_ source: CVReadOnlyPixelBuffer, detail: Bool) throws -> ([Float],[SIMD4<Float>]) {
        try source.withUnsafeBuffer { input in
            try autoreleasepool {
                let (cv,src) = try texture(input)
                defer { withExtendedLifetime(cv) {} }
                let light = try measureLuma(src)
                guard detail else { return (light,[]) }
                let count = 2*192*108
                guard let buf = device.makeBuffer(length:count*MemoryLayout<SIMD4<Float>>.stride,options:.storageModeShared),
                      let cmd = queue.makeCommandBuffer() else { throw Problem("Insufficient GPU memory for analysis.") }
                try dispatch(inspectDetail,cmd,192,108) { e in
                    e.setTexture(src,index:0)
                    e.setBuffer(buf,offset:0,index:0)
                }
                try complete(cmd)
                return (light, Array(UnsafeBufferPointer(start:buf.contents().assumingMemoryBound(to:SIMD4<Float>.self),count:count)))
            }
        }
    }

    func probe(_ source: CVReadOnlyPixelBuffer) throws -> ModelResponse {
        if neural == nil { neural = try NeuralDetail(device:device) }
        guard let neural else { throw Problem("Model unavailable for analysis.") }
        return try source.withUnsafeBuffer { input in
            let (features,_) = try neural.infer(input,fast:true)
            return ModelResponse(texture:features)
        }
    }

    func render(_ source: CVReadOnlyPixelBuffer, movie: Movie, settings s: Settings,
                pool: CVMutablePixelBuffer.Pool, temporal: Bool = true, time:Double = 0) throws -> CVReadOnlyPixelBuffer {
        let output = try pool.makeMutablePixelBuffer()
        try source.withUnsafeBuffer { input in
            try output.withUnsafeBuffer { dst in
                try autoreleasepool {
                    let (srcCV,src) = try texture(input)
                    var refs=[srcCV]
                    let out: MTLTexture
                    let deep = CVPixelBufferGetPixelFormatType(dst)==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    if deep {
                        let w=CVPixelBufferGetWidth(dst),h=CVPixelBufferGetHeight(dst)
                        if deepSurface?.width != w || deepSurface?.height != h {
                            let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,width:w,height:h,mipmapped:false)
                            desc.storageMode = .private
                            desc.usage=[.shaderWrite,.shaderRead]
                            deepSurface=device.makeTexture(descriptor:desc)
                        }
                        guard let deepSurface else { throw Problem("Insufficient GPU memory for 10-bit export.") }
                        out=deepSurface
                    } else {
                        let (dstCV,view) = try texture(dst)
                        refs.append(dstCV)
                        out=view
                    }
                    defer { withExtendedLifetime(refs) {} }
                    if next?.width != src.width || next?.height != src.height {
                        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,width:src.width,height:src.height,mipmapped:false)
                        desc.usage = [.shaderRead,.shaderWrite]; desc.storageMode = .private
                        history = device.makeTexture(descriptor:desc); next = device.makeTexture(descriptor:desc)
                        tracker = Tracker()
                    }
                    guard let history,let next,let cmd = queue.makeCommandBuffer() else { throw Problem("Insufficient GPU memory.") }
                    let t = s.tune
                    var fix = Correction()
                    let mapping = s.frame.transform(orientation:movie.orientation)
                    var correction = SIMD4<Float>.zero, bias = SIMD2<Float>.zero
                    var grade = ColorTransform()
                    var influence:Float=0
                    let useReference = s.useReference && s.reference != nil && s.referenceStrength>0 && s.reference?.frame == s.frame
                    if useReference || t.sceneDepth>0 || temporal && (t.flicker+t.bands+t.steady+t.noise+s.aiDetail+t.smoothColor)>0 {
                        let map = try measureLuma(src)
                        if temporal { fix = tracker.update(map,t) }
                        if useReference, let look=s.reference {
                            (grade,influence) = look.color(for:time,light:map,map:mapping,extend:s.extendReference)
                        }
                        if t.sceneDepth>0 {
                            let samples = UnsafeBufferPointer(start:colors.contents().assumingMemoryBound(to:SIMD4<Float>.self),count:192*108)
                            (correction,bias) = scene.estimate(samples,mapping:mapping,base:Float(t.black/100),
                                            strength:Float(t.sceneDepth/100),temporal:temporal,fps:movie.fps)
                        }
                    }
                    referenceMix = Int((influence * Float(s.referenceStrength)).rounded())
                    let period = temporal && t.bands>0 ? t.bandPeriod : 0
                    let layers = max(1,period-1)
                    let rw = period>0 ? src.width : 1, rh = period>0 ? src.height : 1
                    if recent?.width != rw || recent?.height != rh || heldPeriod != period {
                        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:rw,height:rh,mipmapped:false)
                        desc.textureType = .type2DArray
                        desc.arrayLength = layers
                        desc.storageMode = .private
                        desc.usage = .shaderRead
                        recent = device.makeTexture(descriptor:desc)
                        heldPeriod = period
                        usable = 0
                        cursor = 0
                    }
                    guard let recent else { throw Problem("Insufficient memory for exposure correction.") }
                    if !fix.useHistory { usable = 0; cursor = 0 }
                    var c = Controls(matrix:s.frame.transform(orientation:movie.orientation),
                        detail:.init(Float(t.noise/100),Float(t.sharp/100),fix.useHistory ? 1:0,Float(t.contrast/50)),
                        light:.init(Float(t.shadows/58),exp2f(Float(t.exposure)),Float(1+t.saturation/100),Float(t.temperature/350)),
                        motion:.init(fix.movement.x,fix.movement.y,Float(t.tint/420),Float(1-t.steady*0.00064)),
                        shift:.init(fix.offset.x,fix.offset.y,Float(t.black/100),Float(t.localTone/100)),
                        cycle:.init(Float(usable),Float(t.bands/100),Float(s.aiDetail/100),0),
                        balance:.init(Float(t.neutralBlacks/100),Float(t.smoothColor/100),0,0),
                        scene:correction,chroma:.init(bias.x,bias.y,0,0),
                        referenceR:grade.red,referenceG:grade.green,referenceB:grade.blue,
                        referenceMix:.init(influence*Float(s.referenceStrength/100),0,0,0))
                    try dispatch(clean,cmd,src.width,src.height) { e in
                        e.setTexture(src,index:0); e.setTexture(history,index:1); e.setTexture(next,index:2); e.setTexture(recent,index:3)
                        e.setBytes(&c,length:MemoryLayout<Controls>.stride,index:0)
                        fix.rowGain.withUnsafeBytes { e.setBytes($0.baseAddress!,length:$0.count,index:1) }
                    }
                    if period>0 {
                        guard let copy = cmd.makeBlitCommandEncoder() else { throw Problem("Could not cache the band cycle.") }
                        copy.copy(from:src,sourceSlice:0,sourceLevel:0,sourceOrigin:.init(x:0,y:0,z:0),
                                  sourceSize:.init(width:rw,height:rh,depth:1),to:recent,destinationSlice:cursor,
                                  destinationLevel:0,destinationOrigin:.init(x:0,y:0,z:0))
                        copy.endEncoding()
                        cursor = (cursor+1)%layers
                        usable = min(layers,usable+1)
                    }
                    var detail = src, prior = src, context = src, lastContext = src
                    if s.aiDetail>0 {
                        if neural == nil { neural = try NeuralDetail(device:device) }
                        guard let neural else { throw Problem("AI model unavailable.") }
                        if !temporal, previewSource === source, previewFast == s.aiFast, let cached = previewDetail {
                            detail = cached
                        } else {
                            (detail,prior) = try neural.infer(input,fast:s.aiFast)
                            if !temporal {
                                previewSource = source
                                previewFast = s.aiFast
                                previewDetail = detail
                            }
                        }
                    }
                    // Native input can look smooth because the network treats mild
                    // blur as noise. Also recover structure at a wider spatial scale.
                    if s.aiDetail>0 && !s.aiFast && (max(src.width,src.height)>632 || min(src.width,src.height)>316) {
                        if !temporal, let cached = previewContext,
                           contextSource === source {
                            context = cached
                        } else {
                            if contextNet == nil { contextNet = try NeuralDetail(device:device) }
                            guard let contextNet else { throw Problem("Context model unavailable.") }
                            (context,lastContext) = try contextNet.infer(input,fast:true)
                            if !temporal { previewContext = context; contextSource = source }
                        }
                        c.cycle.w = 1
                    }
                    try dispatch(finish,cmd,out.width,out.height) { e in
                        e.setTexture(next,index:0); e.setTexture(out,index:1)
                        e.setTexture(detail,index:2); e.setTexture(prior,index:3); e.setTexture(history,index:4)
                        e.setTexture(context,index:5); e.setTexture(lastContext,index:6)
                        e.setBytes(&c,length:MemoryLayout<Controls>.stride,index:0)
                    }
                    if deep {
                        let (yCV,y)=try plane(dst,0)
                        let (uvCV,uv)=try plane(dst,1)
                        refs += [yCV,uvCV]
                        try dispatch(packVideo10,cmd,uv.width,uv.height) { e in
                            e.setTexture(out,index:0); e.setTexture(y,index:1); e.setTexture(uv,index:2)
                        }
                    }
                    try complete(cmd)
                    self.history = next; self.next = history
                }
            }
        }
        return CVReadOnlyPixelBuffer(output)
    }
    /// AVFoundation delivers display-encoded BGRA and our Metal output keeps
    /// that transfer function. Tag the existing bytes as Rec. 709, as the video
    /// writer does. Interpreting these values as linear light applies gamma twice.
    func still(_ input: CVReadOnlyPixelBuffer) throws -> CGImage {
        try input.withUnsafeBuffer { pixel in
            guard CVPixelBufferGetPixelFormatType(pixel)==kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(pixel,.readOnly)==kCVReturnSuccess else {
                throw Problem("Cannot read the rendered frame.")
            }
            defer { CVPixelBufferUnlockBaseAddress(pixel,.readOnly) }
            let w=CVPixelBufferGetWidth(pixel), h=CVPixelBufferGetHeight(pixel)
            let row=CVPixelBufferGetBytesPerRow(pixel)
            // Copy while locked so a later pool reuse cannot alter a visible still.
            let layout = CGBitmapInfo.byteOrder32Little.union(.init(rawValue:CGImageAlphaInfo.noneSkipFirst.rawValue))
            guard let ptr=CVPixelBufferGetBaseAddress(pixel),
                  let space=CGColorSpace(name:CGColorSpace.coreMedia709),
                  let provider=CGDataProvider(data:Data(bytes:ptr,count:row*h) as CFData),
                  let im=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:row,
                                 space:space,bitmapInfo:layout,provider:provider,decode:nil,
                                 shouldInterpolate:true,intent:.defaultIntent) else {
                throw Problem("Could not display frame.")
            }
            return im
        }
    }
}
