// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AVFoundation
import simd

// A small geometric fingerprint from the decoded luma plane. Color must not
// participate in retrieval because the transfer between the cameras is unknown.
struct MatchFrame: Sendable, Codable {
    static let width=48, height=27
    let time: Double
    let luma: [UInt8]
    let box: [Float] // normalized x, y, width, height in the upright frame

    static func sample(_ buffer: CVReadOnlyPixelBuffer, time: Double, map: simd_float3x3) -> MatchFrame? {
        buffer.withUnsafeBuffer { p in
            guard CVPixelBufferLockBaseAddress(p,.readOnly)==0 else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(p,.readOnly) }
            guard let base=CVPixelBufferGetBaseAddressOfPlane(p,0)?.assumingMemoryBound(to:UInt8.self) else { return nil }
            let w=CVPixelBufferGetWidthOfPlane(p,0),h=CVPixelBufferGetHeightOfPlane(p,0)
            let stride=CVPixelBufferGetBytesPerRowOfPlane(p,0)
            let iw=Float(w),ih=Float(h)
            @inline(__always) func value(_ u:Float,_ v:Float)->Int {
                let t=map*SIMD3(u,v,1)
                let x=max(0,min(w-1,Int(t.x*iw/t.z)))
                let y=max(0,min(h-1,Int(t.y*ih/t.z)))
                return Int(base[y*stride+x])
            }
            let black=CVPixelBufferGetPixelFormatType(p)==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 6:21
            let box=margins(black:black,read:value)
            var samples=[UInt8](repeating:0,count:width*height)
            for j in 0..<height {
                for i in 0..<width {
                    var sum=0
                    for dy in 0..<3 {
                        for dx in 0..<3 {
                            let u=box[0]+box[2]*((Float(i*3+dx)+0.5)/Float(width*3))
                            let v=box[1]+box[3]*((Float(j*3+dy)+0.5)/Float(height*3))
                            sum += value(u,v)
                        }
                    }
                    samples[j*width+i]=UInt8(sum/9)
                }
            }
            return MatchFrame(time:time,luma:samples,box:box)
        }
    }

    static func margins(black:Int,read:(Float,Float)->Int)->[Float] {
        func edge(_ horizontal:Bool,_ end:Bool)->Int {
            for line in 0..<24 {
                var lit=0
                let c=(Float(line)+0.5)/100
                let z=end ? 1-c:c
                for k in 0..<28 {
                    let x=(Float(k)+0.5)/28
                    if (horizontal ? read(x,z):read(z,x)) > black { lit+=1 }
                    if lit>1 { return line }
                }
            }
            return 24
        }
        func trim(_ horizontal:Bool)->Float {
            let a=edge(horizontal,false),b=edge(horizontal,true)
            return a>=2 && b>=2 && abs(a-b)<=2 && max(a,b)<24 ? Float(min(a,b))/100:0
        }
        let x=trim(false),y=trim(true)
        return [x,y,1-2*x,1-2*y]
    }
}

struct VisualIndex: Sendable, Codable {
    let frames:[MatchFrame]
    let interval:Double
    @concurrent static func scan(_ movie:Movie, frame:Frame, interval:Double, center: Double? = nil, report:Report) async throws -> VisualIndex {
        let asset=movie.asset()
        guard let track=try await asset.loadTracks(withMediaType:.video).first else { throw Problem("No video stream for matching.") }
        let reader=try AVAssetReader(asset:asset)
        let out=AVAssetReaderTrackOutput(track:track,outputSettings:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String:[:] as [String:Any]])
        out.alwaysCopiesSampleData=false
        guard reader.canAdd(out) else { throw Problem("Cannot decode this video for matching.") }
        let frames=reader.outputProvider(for:out)
        let map=frame.transform(orientation:movie.orientation)
        if let center {
            reader.timeRange = .init(start:.init(seconds:max(0,center-0.38),preferredTimescale:60000),
                                     duration:.init(seconds:0.76,preferredTimescale:60000))
        } else {
            reader.timeRange = CMTimeRange(start:.zero,duration:CMTime(seconds:movie.seconds,preferredTimescale:60000))
        }
        try reader.start()
        defer { reader.cancelReading() }
        var samples=[MatchFrame]()
        var due=0.0, last=0.0
        while let sm=try await frames.next() {
            try Task.checkCancellation()
            let time=sm.presentationTimeStamp.seconds
            guard time.isFinite, time+0.00001>=due, case .pixelBuffer(let pixel)=sm.content else { continue }
            if let image=MatchFrame.sample(pixel,time:time,map:map) { samples.append(image) }
            due=max(due+interval,time+0.001)
            let now=ProcessInfo.processInfo.systemUptime
            if now-last>0.35 {
                last=now
                report(min(1,time/movie.seconds),"Scanning \(clockString(time)) of \(clockString(movie.seconds))")
            }
        }
        if let error=reader.error { throw error }
        guard !samples.isEmpty else { throw Problem("No readable frames to match.") }
        return VisualIndex(frames:samples,interval:interval)
    }
}
