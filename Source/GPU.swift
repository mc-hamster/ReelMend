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
    var recovery, availability, sharedLight, sharedTint: SIMD4<Float>
}

// Each GPU instance is confined to one serial render or preview job.
final class GPU {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let measure, inspectDetail, clean, finish, packVideo10: MTLComputePipelineState
    private var deepSurface: MTLTexture?
    private let measureLocalColor, applyLocalColor: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private let blockFlow, projectReference, captureProbe, recoverSignal, regularizeField: MTLComputePipelineState
    private var working=[String:MTLTexture]()
    private var motionVotes: MTLBuffer?
    private var lastGuide:Double?
    private var signalIndex=0
    private var lastTime = -1.0
    private(set) var recoverySupport=SIMD3<Float>.zero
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
        measureLocalColor=try shader("measureLocalColor")
        applyLocalColor=try shader("applyLocalColor")
        blockFlow=try shader("blockFlow")
        regularizeField=try shader("regularizeField")
        projectReference=try shader("projectReference")
        captureProbe=try shader("captureProbe")
        recoverSignal=try shader("recoverSignal")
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

    private func workTexture(_ name:String,_ w:Int,_ h:Int) throws -> MTLTexture {
        if let old=working[name],old.width==w && old.height==h {return old}
        let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,width:w,height:h,mipmapped:false)
        desc.usage=[.shaderRead,.shaderWrite]
        desc.storageMode = .private
        guard let texture=device.makeTexture(descriptor:desc) else {throw Problem("Insufficient memory for reconstruction.")}
        working[name]=texture
        return texture
    }

    private struct Motion {
        let field:MTLTexture
        let image:MTLTexture
        let confidence:Float
        let profile:CaptureProfile
    }

    private func motion(_ raw:MTLTexture,_ other:CVReadOnlyPixelBuffer,_ name:String,
                        transform:simd_float3x3?=nil, measureBlur:Bool=false,
                        retain:inout [CVMetalTexture]) throws -> Motion {
        var mapped:(CVMetalTexture,MTLTexture)?
        try other.withUnsafeBuffer { pixel in mapped=try texture(pixel) }
        guard let (handle,input)=mapped else {throw Problem("Cannot map the reconstruction frame.")}
        retain.append(handle)
        let width=(raw.width+11)/12,height=(raw.height+11)/12,count=width*height
        let field=try workTexture(name,width,height)
        guard let cmd=queue.makeCommandBuffer() else {throw Problem("Could not measure local motion.")}
        var image=input
        if var transform {
            image=try workTexture("projected",raw.width,raw.height)
            try dispatch(projectReference,cmd,raw.width,raw.height) { encoder in
                encoder.setTexture(input,index:0)
                encoder.setTexture(image,index:1)
                encoder.setBytes(&transform,length:MemoryLayout<simd_float3x3>.stride,index:0)
            }
        }
        if (motionVotes?.length ?? 0)<count*8 {motionVotes=device.makeBuffer(length:count*8,options:.storageModeShared)}
        guard let motionVotes else {throw Problem("Motion analysis buffer unavailable.")}
        var nearby:UInt32=transform == nil ? 1:0
        try dispatch(blockFlow,cmd,width,height) { encoder in
            encoder.setTexture(raw,index:0);encoder.setTexture(image,index:1);encoder.setTexture(field,index:2)
            encoder.setBuffer(motionVotes,offset:0,index:0)
            encoder.setBytes(&nearby,length:4,index:1)
        }
        var aligned=field
        if transform != nil {
            aligned=try workTexture("smoothed",width,height)
            try dispatch(regularizeField,cmd,width,height){encoder in
                encoder.setTexture(field,index:0); encoder.setTexture(aligned,index:1)
            }
        }
        var measurements:MTLBuffer?
        if measureBlur {
            guard let buffer=device.makeBuffer(length:count*16,options:.storageModeShared) else {throw Problem("Capture analysis buffer unavailable.")}
            measurements=buffer
            try dispatch(captureProbe,cmd,width,height){encoder in
                encoder.setTexture(raw,index:0);encoder.setTexture(image,index:1);encoder.setTexture(aligned,index:2)
                encoder.setBuffer(buffer,offset:0,index:0)
            }
        }
        try complete(cmd)
        let votes=motionVotes.contents().assumingMemoryBound(to:SIMD2<Float>.self)
        var support:Float=0,distance:Float=0, samples:Float=0
        for y in (height/10)..<(height-height/8) {
            for x in (width/12)..<(width-width/12) {
                let vote=votes[y*width+x]
                support+=vote.x
                distance+=min(0.4,vote.y)
                samples+=1
            }
        }
        support/=max(1,samples);distance/=max(1,samples)
        let confidence:Float
        if nearby != 0 {
            confidence=min(1,max(0,(support-0.30)*3.0))*min(1,max(0,(0.145-distance)*15))
        } else {
            confidence=min(1,max(0,(support-0.035)*8))*min(1,max(0,(0.32-distance)*10))
        }
        var profile=CaptureProfile(support:support)
        if let measurements {
            let p=measurements.contents().assumingMemoryBound(to:SIMD4<Float>.self)
            var mass:Float=0, blur:Float=0, light:Float=0, dark:Float=0
            for i in 0..<count {
                let v=p[i], weight=votes[i].x
                mass+=weight*v.y
                blur+=weight*v.y*v.x
                light+=weight*v.z
                dark+=weight*v.w
            }
            profile.blur=mass>4 ? blur/mass:0
            profile.detail=min(1,profile.blur*1.35)*min(1,mass/max(1,samples)*32)
            let brightFraction=light/max(1,samples), shadowFraction=dark/max(1,samples)
            profile.bright=brightFraction/(brightFraction+0.008)
            profile.dark=shadowFraction/(shadowFraction+0.018)
        }
        return Motion(field:aligned,image:image,confidence:confidence,profile:profile)
    }

    func calibrate(_ source:CVReadOnlyPixelBuffer,guide:ReferenceSample) throws -> CaptureProfile {
        try source.withUnsafeBuffer { input in
            let (cv,raw)=try texture(input)
            var retained=[cv]
            defer {withExtendedLifetime(retained){}}
            return try motion(raw,guide.pixels,"donor",transform:guide.mapping,measureBlur:true,retain:&retained).profile
        }
    }

    private func evidence(_ src:MTLTexture, context:FrameContext, temporal:Bool, time:Double,
                          levels:SIMD4<Float>, ai:Float, retain:inout [CVMetalTexture]) throws -> (Motion?,Motion?,MTLTexture?,Float) {
        let strength=levels.w
        func neighbor(_ pixel:CVReadOnlyPixelBuffer?,_ name:String) throws -> Motion? {
            guard strength>0,let pixel else {return nil}
            return try motion(src,pixel,name,retain:&retain)
        }
        let previous=try neighbor(context.before,"past")
        let following=try neighbor(context.after,"future")
        let continuity=temporal && time>lastTime && time-lastTime<0.14
        lastTime=time
        guard let guide=context.guide else {
            lastGuide=nil
            return (previous,following,nil,0)
        }
        let local=try motion(src,guide.pixels,"donor",transform:guide.mapping,retain:&retain)
        let confidence=guide.quality*local.confidence
        guard confidence>0.01 else {
            lastGuide=nil
            return (previous,following,nil,0)
        }
        let next=try workTexture("signal\(signalIndex)",src.width,src.height)
        let prior=working["signal\(1-signalIndex)"]
        let historyWeight=continuity && lastGuide==guide.identity && prior != nil ? (previous?.confidence ?? 0)*strength*0.70 : 0
        var gains=SIMD4<Float>(confidence,historyWeight,ai,0)
        var levels=levels
        guard let cmd=queue.makeCommandBuffer() else {throw Problem("Could not align reference detail.")}
        try dispatch(recoverSignal,cmd,src.width,src.height) { encoder in
            encoder.setTexture(src,index:0);encoder.setTexture(local.image,index:1)
            encoder.setTexture(local.field,index:2);encoder.setTexture(previous?.field ?? local.field,index:3)
            encoder.setTexture(prior ?? src,index:4);encoder.setTexture(next,index:5)
            encoder.setBytes(&gains,length:16,index:0)
            encoder.setBytes(&levels,length:16,index:1)
        }
        try complete(cmd)
        signalIndex=1-signalIndex
        lastGuide=guide.identity
        return (previous,following,next,confidence)
    }

    func render(_ source: CVReadOnlyPixelBuffer, movie: Movie, settings s: Settings,
                pool: CVMutablePixelBuffer.Pool, temporal: Bool = true, time:Double = 0, context frames:FrameContext = FrameContext()) throws -> CVReadOnlyPixelBuffer {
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
                    var influence:Float=0, sharedFraction:Float=0
                    let useReference = s.useReference && s.reference != nil && s.referenceStrength>0 && s.reference?.frame == s.frame
                    let levels=s.reconstruction
                    let temporalAmount=Float(levels.temporal/100)
                    let recovery=SIMD4<Float>(Float(levels.detail/100),Float(levels.highlights/100),Float(levels.shadows/100),temporalAmount)
                    let (past,future,signal,matched)=try evidence(src,context:frames,temporal:temporal,time:time,levels:recovery,ai:Float(s.aiDetail/100),retain:&refs)
                    let previousWeight=past?.confidence ?? 0,nextWeight=future?.confidence ?? 0
                    recoverySupport=SIMD3(matched,previousWeight,nextWeight)
                    let blur:Float = s.usesRecovery && s.extendReference ? (s.reference?.sharedBlur ?? 0):0
                    if useReference || t.sceneDepth>0 || temporal && (t.flicker+t.bands+t.steady+t.noise+s.aiDetail+t.smoothColor)>0 {
                        let map = try measureLuma(src)
                        if temporal { fix = tracker.update(map,t) }
                        if useReference, let look=s.reference {
                            (grade,influence,sharedFraction) = look.color(for:time,light:map,map:mapping,extend:s.extendReference)
                        }
                        if t.sceneDepth>0 {
                            let samples = UnsafeBufferPointer(start:colors.contents().assumingMemoryBound(to:SIMD4<Float>.self),count:192*108)
                            (correction,bias) = scene.estimate(samples,mapping:mapping,base:Float(t.black/100),
                                            strength:Float(t.sceneDepth/100),temporal:temporal,fps:movie.fps)
                        }
                    }
                    let response=s.reference?.response ?? SharedResponse()
                    let maxShared=max(simd_reduce_max(response.light),simd_reduce_max(response.tint))
                    referenceMix = Int((influence * Float(s.referenceStrength)*(1-sharedFraction*(1-maxShared))).rounded())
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
                        referenceMix:.init(influence*Float(s.referenceStrength/100),sharedFraction,0,0),
                        recovery:recovery,availability:.init(previousWeight,nextWeight,matched,blur),
                        sharedLight:response.light,sharedTint:response.tint)
                    try dispatch(clean,cmd,src.width,src.height) { e in
                        e.setTexture(src,index:0); e.setTexture(history,index:1); e.setTexture(next,index:2); e.setTexture(recent,index:3)
                        e.setTexture(past?.image ?? src,index:4);e.setTexture(future?.image ?? src,index:5)
                        e.setTexture(past?.field ?? src,index:6);e.setTexture(future?.field ?? src,index:7)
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
                    let localColor=matched>0 && c.referenceMix.x>0
                    let baseOutput=localColor ? try workTexture("baseOutput",out.width,out.height) : out
                    try dispatch(finish,cmd,out.width,out.height) { e in
                        e.setTexture(next,index:0); e.setTexture(baseOutput,index:1)
                        e.setTexture(detail,index:2); e.setTexture(prior,index:3); e.setTexture(history,index:4)
                        e.setTexture(context,index:5); e.setTexture(lastContext,index:6)
                        e.setTexture(signal ?? src,index:7)
                        e.setBytes(&c,length:MemoryLayout<Controls>.stride,index:0)
                    }
                    if localColor, let canvas=working["projected"],let field=working["smoothed"] {
                        let grid=try workTexture("localColor",max(1,src.width/22),max(1,src.height/22))
                        try dispatch(measureLocalColor,cmd,grid.width,grid.height) { e in
                            e.setTexture(baseOutput,index:0);e.setTexture(canvas,index:1)
                            e.setTexture(field,index:2);e.setTexture(grid,index:3)
                            e.setBytes(&c,length:MemoryLayout<Controls>.stride,index:0)
                        }
                        var weight=c.referenceMix.x
                        try dispatch(applyLocalColor,cmd,out.width,out.height) { e in
                            e.setTexture(baseOutput,index:0);e.setTexture(grid,index:1);e.setTexture(out,index:2)
                            e.setBytes(&weight,length:4,index:0)
                        }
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
