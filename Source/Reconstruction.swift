// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AVFoundation
import CoreGraphics
import simd

// One immutable selection shared by the editor and each export snapshot.
// Converted files are retained only while a look or a running job needs them.
final class ReferenceSource: Sendable {
    let movie: Movie?
    let photo: CVReadOnlyPixelBuffer?
    private let temporary: URL?

    init(movie:Movie?, image:CGImage?, ownsConversion:Bool=false) throws {
        self.movie=movie
        temporary=ownsConversion && movie?.temporary == true ? movie?.url:nil
        if let image {
            let w=image.width,h=image.height
            let pool=try CVMutablePixelBuffer.Pool(pixelBufferAttributes:Size(w:w,h:h).attributes)
            let mutable=try pool.makeMutablePixelBuffer()
            try mutable.withUnsafeBuffer { pixel in
                guard CVPixelBufferLockBaseAddress(pixel,[]) == 0 else {throw Problem("Cannot read reference photo.")}
                defer {CVPixelBufferUnlockBaseAddress(pixel,[])}
                let flags=CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
                guard let space=CGColorSpace(name:CGColorSpace.coreMedia709),
                      let context=CGContext(data:CVPixelBufferGetBaseAddress(pixel),width:w,height:h,
                        bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(pixel),
                        space:space,bitmapInfo:flags) else { throw Problem("Unsupported reference image.") }
                context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            }
            photo=CVReadOnlyPixelBuffer(mutable)
        } else { photo=nil }
    }
    deinit { if let temporary {try? FileManager.default.removeItem(at:temporary)} }
}

struct ReconstructionLevels: Sendable, Equatable {
    var color=0.0, detail=0.0, highlights=0.0, shadows=0.0, temporal=0.0
    var usesPixels:Bool {color+detail+highlights+shadows>0}
    var summary:String {
        "Color \(Int(color)) · Detail \(Int(detail)) · Highlights \(Int(highlights)) · Shadows \(Int(shadows)) · Temporal \(Int(temporal))"
    }
}

// Measurements from geometrically verified native-resolution patches.
// blur is the mixing weight of a low-pass kernel fitted in the forward
// direction (trailer -> recording). It is never a synthesized texture.
struct CaptureProfile: Sendable {
    var support:Float=0, blur:Float=0, detail:Float=0, bright:Float=0, dark:Float=0
    var color:Float=0, confidence:Float=0

    static func aggregate(_ values:[CaptureProfile]) -> CaptureProfile {
        guard !values.isEmpty else {return .init()}
        func quantile(_ key:KeyPath<Self,Float>,_ fraction:Double=0.5) -> Float {
            let ordered=values.map{$0[keyPath:key]}.sorted()
            return ordered[Int((Double(ordered.count-1)*fraction).rounded())]
        }
        return .init(support:quantile(\.support),blur:quantile(\.blur),
                     detail:quantile(\.detail,0.7),bright:quantile(\.bright,0.8),dark:quantile(\.dark,0.8),
                     color:quantile(\.color),confidence:quantile(\.confidence))
    }

    func levels(temporal:Double) -> ReconstructionLevels {
        func strength(_ evidence:Float,_ cap:Double) -> Double {
            let v=Double(max(0,min(1,evidence)))
            return v<0.035 ? 0 : min(cap,(cap*sqrt(v)).rounded())
        }
        let reliability=min(1,support*4)*confidence
        return .init(color:strength(color,94),detail:strength(detail*reliability,88),
                     highlights:strength(bright*reliability,90),shadows:strength(dark*reliability,84),
                     temporal:temporal)
    }
}

struct ReferenceTrack: Sendable {
    let asset: ReferenceSource
    let center: Double
    let origin: Double
    let start: Double
    let end: Double
    let mapping: simd_float3x3
    let quality: Float

    // Alignment.modelPoint maps the reference active rectangle into the movie.
    // Invert it, including black margins, user crop, perspective and rotation.
    static func transform(movie:Movie, frame:Frame, box:[Float], dest:[Float],
                          alignment:Alignment, asset:ReferenceSource) -> simd_float3x3 {
        func rect(_ b:[Float])->simd_float3x3 {
            .init(columns:(SIMD3(b[2],0,0),SIMD3(0,b[3],0),SIMD3(b[0],b[1],1)))
        }
        let offset=alignment.modelPoint(.zero)
        let a=rect([offset.x,offset.y,alignment.scale.x,alignment.scale.y])
        let toRef=asset.movie?.orientation ?? matrix_identity_float3x3
        let fromSensor=frame.transform(orientation:movie.orientation).inverse
        return toRef * rect(dest) * a.inverse * rect(box).inverse * fromSensor
    }

    // Grow a seed in both directions only while the two timelines agree.
    // Never extrapolate a single offset across the trailer's edit points.
    static func interval(source:VisualIndex, refs:[MatchFrame], index:Int,
                         best:MatchFrame, warp:Alignment, fps:Double) -> (Double,Double) {
        let seed=refs[index]
        func edge(_ direction:Int)->Double {
            var stop=best.time+Double(direction)*(refs.count==1 ? 0.38 : 1.1/fps)
            var last=seed, i=index+direction
            while refs.indices.contains(i) {
                let ref=refs[i], dt=ref.time-seed.time
                guard abs(dt)<7,abs(last.time-ref.time)<0.65,
                      ref.similarity(last,Alignment())>0.28 else {break}
                let predicted=best.time+dt
                var lo=0,hi=source.frames.count
                while lo<hi {
                    let mid=(lo+hi)/2
                    if source.frames[mid].time<predicted {lo=mid+1} else {hi=mid}
                }
                var score:Float=0
                for j in [lo-1,lo] where source.frames.indices.contains(j) {
                    let item=source.frames[j]
                    if abs(item.time-predicted)<=min(0.28,source.interval+0.015) {
                        score=max(score,item.similarity(ref,warp))
                    }
                }
                guard score>0.60 else {break}
                stop=predicted
                last=ref
                i+=direction
            }
            return stop
        }
        return (edge(-1),edge(1))
    }

    func weight(at t:Double)->Float {
        guard t>=start,t<=end else {return 0}
        let age=abs(t-center)
        let fade=asset.photo == nil ? min(1,max(0,(min(t-start,end-t)+0.035)/0.16)) : max(0,1-age/0.38)
        return quality*Float(max(fade,1-age/0.11))
    }
}

struct ReferenceSample: Sendable {
    let pixels:CVReadOnlyPixelBuffer
    let mapping:simd_float3x3
    let quality:Float
    let identity:Double
}

struct FrameContext: Sendable {
    var before:CVReadOnlyPixelBuffer?
    var after:CVReadOnlyPixelBuffer?
    var guide:ReferenceSample?
}

extension Settings {
    var usesRecovery:Bool {
        useReference && reference?.frame==frame && reconstruction.usesPixels
    }
}

// A reader belongs to one contiguous export or one still request. Sequential
// decoding avoids a fresh keyframe seek for every frame in a matched scene.
final class ReferenceFeed {
    private var reader:AVAssetReader?
    private var samples:Samples?
    private var source:URL?
    private var last:Opened?
    private func reset() {
        reader?.cancelReading()
        reader=nil; samples=nil; last=nil; source=nil
    }
    deinit { reader?.cancelReading() }

    func guide(_ settings:Settings, at time:Double) async throws -> ReferenceSample? {
        guard settings.usesRecovery, let anchors=settings.reference?.anchors else { return nil }
        var best:ReferenceTrack?, score:Float=0
        for anchor in anchors {
            let t=anchor.track
            let value=t.weight(at:time)
            if value>score {best=t; score=value}
        }
        guard let best else { if reader != nil {reset()}; return nil }
        let pixel:CVReadOnlyPixelBuffer
        if let still=best.asset.photo { pixel=still }
        else if let movie=best.asset.movie {
            let target=best.origin+(time-best.center)
            guard target>=0,target<movie.seconds else {return nil}
            let tolerance=0.51/movie.fps
            if source != movie.url || last == nil || target < (last?.time ?? 0)-tolerance ||
                target > (last?.time ?? 0)+0.45 {
                reset()
                let asset=movie.asset()
                guard let track=try await asset.loadTracks(withMediaType:.video).first else {
                    throw Problem("Reference unavailable. Reopen the reference or turn off reconstruction.")
                }
                let stream=try AVAssetReader(asset:asset)
                samples=try Media.videoProvider(stream,track)
                stream.timeRange = .init(start:.init(seconds:max(0,target-0.10),preferredTimescale:60000),duration:.positiveInfinity)
                try stream.start()
                reader=stream; source=movie.url
            }
            while (last?.time ?? -.infinity)<target-tolerance, let sample=try await samples?.next() {
                try Task.checkCancellation()
                if case .pixelBuffer(let p)=sample.content {
                    last=Opened(movie:movie,pixel:p,time:sample.presentationTimeStamp.seconds)
                }
            }
            guard let last,abs(last.time-target)<=1.1/movie.fps else {return nil}
            pixel=last.pixel
        } else {return nil}
        return ReferenceSample(pixels:pixel,mapping:best.mapping,quality:score,identity:best.center)
    }
}
