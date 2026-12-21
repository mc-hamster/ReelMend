// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreML
import Accelerate
import CoreVideo
import Metal

/// Per-render Core ML context. 384-pixel tiles carry a 34-pixel halo on every
/// side so a convolution never sees padding at an internal seam.
final class NeuralDetail {
    private let net: MLModel
    private let side = 384
    private let halo = 34
    private let input: CVPixelBuffer
    private let provider: MLDictionaryFeatureProvider
    private let device: MTLDevice
    private var current: MTLTexture?
    private var prior: MTLTexture?

    init(device: MTLDevice) throws {
        self.device = device
        let configuration = MLModelConfiguration()
        // Keep the residual on the validated Metal / CPU path. Automatic
        // device selection can shift the predicted midpoint.
        configuration.computeUnits = .cpuAndGPU
        let url = Bundle.main.url(forResource:"Detail",withExtension:"mlmodelc")
            ?? URL(fileURLWithPath:"../Detail.mlmodelc",isDirectory:true)
        net = try MLModel(contentsOf:url,configuration:configuration)
        var buffer: CVPixelBuffer?
        let rc = CVPixelBufferCreate(nil,side,side,kCVPixelFormatType_32BGRA,
                    [kCVPixelBufferIOSurfacePropertiesKey:[:] as [String:Any]] as CFDictionary,&buffer)
        guard rc==0,let buffer else { throw Problem("Could not allocate a Core ML image.") }
        input = buffer
        provider = try MLDictionaryFeatureProvider(dictionary:["image":MLFeatureValue(pixelBuffer:buffer)])
    }

    private var reduced: CVPixelBuffer?
    func infer(_ pixel: CVPixelBuffer, fast: Bool) throws -> (MTLTexture,MTLTexture) {
        let w = CVPixelBufferGetWidth(pixel), h = CVPixelBufferGetHeight(pixel)
        // Fast operates on at most two analysis tiles. The original raster
        // remains the base at every output size. Only the learned correction is resized.
        let scale = min(1,632/Double(max(w,h)),316/Double(min(w,h)))
        if !fast || scale >= 1 { return try tiles(pixel) }
        let dw = max(1,Int(Double(w)*scale)), dh = max(1,Int(Double(h)*scale))
        if reduced.map({CVPixelBufferGetWidth($0) != dw || CVPixelBufferGetHeight($0) != dh}) ?? true {
            var temp: CVPixelBuffer?
            guard CVPixelBufferCreate(nil,dw,dh,kCVPixelFormatType_32BGRA,nil,&temp)==0 else { throw Problem("AI workspace unavailable.") }
            reduced = temp
        }
        guard let reduced else { throw Problem("AI workspace unavailable.") }
        try resize(pixel,reduced)
        return try tiles(reduced)
    }
    private func resize(_ src: CVPixelBuffer, _ dst: CVPixelBuffer) throws {
        guard CVPixelBufferLockBaseAddress(src,.readOnly) == 0 else { throw Problem("Cannot access the source frame.") }
        defer { CVPixelBufferUnlockBaseAddress(src,.readOnly) }
        guard CVPixelBufferLockBaseAddress(dst,[]) == 0 else { throw Problem("Cannot access AI workspace.") }
        defer { CVPixelBufferUnlockBaseAddress(dst,[]) }
        func image(_ buf: CVPixelBuffer) -> vImage_Buffer {
            vImage_Buffer(data:CVPixelBufferGetBaseAddress(buf),height:UInt(CVPixelBufferGetHeight(buf)),
                          width:UInt(CVPixelBufferGetWidth(buf)),rowBytes:CVPixelBufferGetBytesPerRow(buf))
        }
        var a = image(src), b = image(dst)
        let rc = vImageScale_ARGB8888(&a,&b,nil,vImage_Flags(kvImageHighQualityResampling))
        guard rc==kvImageNoError else { throw Problem("Could not prepare AI detail.") }
    }
    private func tiles(_ pixel: CVPixelBuffer) throws -> (MTLTexture,MTLTexture) {
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        if current?.width != width*2 || current?.height != height*2 {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:width*2,height:height*2,mipmapped:false)
            desc.storageMode = .shared
            desc.usage = .shaderRead
            current = device.makeTexture(descriptor:desc)
            prior = device.makeTexture(descriptor:desc)
        }
        guard let current,let prior else { throw Problem("Insufficient GPU memory for AI detail.") }
        guard CVPixelBufferLockBaseAddress(pixel,.readOnly)==kCVReturnSuccess else { throw Problem("Unreadable input frame.") }
        defer { CVPixelBufferUnlockBaseAddress(pixel,.readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else { throw Problem("Missing video data.") }
        let strideIn = CVPixelBufferGetBytesPerRow(pixel)
        let step = side-2*halo
        for top in stride(from:0,to:height,by:step) {
            for left in stride(from:0,to:width,by:step) {
                try Task.checkCancellation()
                try autoreleasepool {
                    // Clamp the outer video border. The model consumes RGB from a BGRA pixel buffer.
                    let ox = max(0,min(width-side,left-halo))
                    let oy = max(0,min(height-side,top-halo))
                    guard CVPixelBufferLockBaseAddress(input,[]) == kCVReturnSuccess else { throw Problem("AI tile unavailable.") }
                    guard let target = CVPixelBufferGetBaseAddress(input) else {
                        CVPixelBufferUnlockBaseAddress(input,[])
                        throw Problem("Missing AI tile.")
                    }
                    let strideOut = CVPixelBufferGetBytesPerRow(input)
                    for y in 0..<side {
                        let src = base.advanced(by:min(oy+y,height-1)*strideIn+ox*4)
                        let dst = target.advanced(by:y*strideOut)
                        memcpy(dst,src,min(side,width)*4)
                        if width<side {
                            for x in width..<side { memcpy(dst.advanced(by:x*4),src.advanced(by:(width-1)*4),4) }
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(input,[])
                    let prediction = try net.prediction(from:provider)
                    guard let tile = prediction.featureValue(for:"residual")?.imageBufferValue,
                          CVPixelBufferGetWidth(tile)==side*2, CVPixelBufferGetHeight(tile)==side*2,
                          CVPixelBufferGetPixelFormatType(tile)==kCVPixelFormatType_OneComponent8,
                          CVPixelBufferLockBaseAddress(tile,.readOnly)==kCVReturnSuccess else {
                        throw Problem("Unexpected Core ML output format.")
                    }
                    defer { CVPixelBufferUnlockBaseAddress(tile,.readOnly) }
                    guard let result = CVPixelBufferGetBaseAddress(tile) else { throw Problem("Missing AI result.") }
                    let row = CVPixelBufferGetBytesPerRow(tile)
                    let start = result.advanced(by:(top-oy)*2*row+(left-ox)*2)
                    let region = MTLRegionMake2D(left*2,top*2,min(width-left,step)*2,min(height-top,step)*2)
                    current.replace(region:region,mipmapLevel:0,withBytes:start,bytesPerRow:row)
                }
            }
        }
        self.prior = current
        self.current = prior
        return (current,prior)
    }
}

/// Characterize the network's actual predictions at preview scale. The grid is
/// in sensor coordinates so the final crop can also be applied to these scores.
struct ModelResponse {
    let lumaChange: [Float]

    init(texture: MTLTexture) {
        let w = texture.width, h = texture.height
        var bytes = [UInt8](repeating:0, count:w*h)
        bytes.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!,bytesPerRow:w,from:MTLRegionMake2D(0,0,w,h),mipmapLevel:0)
        }
        var values = [Float](repeating:0,count:192*108)
        for j in 0..<108 {
            for i in 0..<192 {
                let x = min(w-1,(2*i+1)*w/384), y = min(h-1,(2*j+1)*h/216)
                let a = max(0,x-2), b = min(w-1,x+2)
                let c = max(0,y-2), d = min(h-1,y+2)
                let avg = (Int(bytes[y*w+a])+Int(bytes[y*w+b])+Int(bytes[c*w+x])+Int(bytes[d*w+x]))/4
                values[j*192+i] = abs(Float(bytes[y*w+x])-Float(avg))*0.5
            }
        }
        lumaChange = values
    }
}
