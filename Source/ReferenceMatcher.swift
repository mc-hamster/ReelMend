// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import simd

// Display-referred colors at a common resolution. Geometry is expressed
// separately from the restoration framing and never changes the output crop.
private struct Swatch {
    static let w=192, h=108
    let bytes:[UInt8]
    let preview:CGImage
    init(_ image:CGImage) throws {
        let w=Self.w,h=Self.h
        guard let space=CGColorSpace(name:CGColorSpace.coreMedia709),
              let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue),
              let ptr=ctx.data else { throw Problem("Unable to sample reference colors.") }
        ctx.interpolationQuality = .high
        ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        bytes=Array(UnsafeBufferPointer(start:ptr.assumingMemoryBound(to:UInt8.self),count:4*w*h))
        guard let cg=ctx.makeImage() else { throw Problem("Could not prepare a reference preview.") }
        preview=cg
    }
    func sample(_ x:Int,_ y:Int) -> SIMD3<Float> {
        let i=4*(max(0,min(Self.h-1,y))*Self.w+max(0,min(Self.w-1,x)))
        return SIMD3(Float(bytes[i]),Float(bytes[i+1]),Float(bytes[i+2]))/255
    }
    func pixel(_ u:SIMD2<Float>,box:[Float]) -> SIMD3<Float> {
        let x=Int((box[0]+u.x*box[2])*Float(Self.w))
        let y=Int((box[1]+u.y*box[3])*Float(Self.h))
        return sample(x,y)
    }
    func patch(_ u:SIMD2<Float>,box:[Float]) -> (SIMD3<Float>,Float) {
        let x=Int((box[0]+u.x*box[2])*Float(Self.w))
        let y=Int((box[1]+u.y*box[3])*Float(Self.h))
        var sum=SIMD3<Float>.zero, sq:Float=0
        for j in -2...2 {
            for i in -2...2 {
                let c=sample(x+i,y+j)
                sum+=c; sq+=simd_length_squared(c)
            }
        }
        let mean=sum/25
        return (mean,max(0,sq/25-simd_length_squared(mean)))
    }
    func fingerprint(time:Double) -> MatchFrame {
        let box=MatchFrame.margins(black:6) { x,y in
            let value=sample(Int(x*192),Int(y*108))
            return Int(255*simd_dot(value,SIMD3(0.2126,0.7152,0.0722)))
        }
        var grid=[UInt8]()
        for y in 0..<27 {
            for x in 0..<48 {
                let p=SIMD2((Float(x)+0.5)/48,(Float(y)+0.5)/27)
                let c=patch(p,box:box).0
                grid.append(UInt8(clamping:Int(16+219*simd_dot(c,SIMD3(0.2126,0.7152,0.0722)))))
            }
        }
        return MatchFrame(time:time,luma:grid,box:box)
    }
}

struct MatchedPair: Identifiable,Sendable {
    let id=UUID()
    let sourceTime:Double
    let referenceTime:Double?
    let name:String
    let similarity:Float
    let sourceAspect:Double
    let referenceAspect:Double
    let sourceImage:CGImage
    let referenceImage:CGImage
    let anchor:ReferenceAnchor
    let patches:[Patch]
    let validation:[Patch]
    var before:Float { ColorFit.error(ColorTransform(),validation) }
    var after:Float { ColorFit.error(anchor.grade,validation) }
}

struct MatchReport: Sendable {
    let matches:[MatchedPair]
    let sourceCount:Int
    let referenceCount:Int
    let framing:Frame
    let names:[String]

    // A common curve must predict previously unseen frame pairs, not just
    // bring its training colors closer. Test by holding out entire time groups.
    func look(excluding:Set<UUID>=[]) -> ReferenceLook? {
        let pairs=matches.filter{ !excluding.contains($0.id) }
        guard !pairs.isEmpty else { return nil }
        var common:ColorTransform?
        var calibration=SharedResponse.Calibration()
        let groups=Dictionary(grouping:pairs){Int($0.sourceTime/12)}
        if groups.count>=4 {
            let ordered=groups.keys.sorted()
            var changes=[Float]()
            for fold in 0..<3 {
                let train=ordered.enumerated().filter { $0.offset%3 != fold }.flatMap{groups[$0.element] ?? []}
                let test=ordered.enumerated().filter { $0.offset%3 == fold }.flatMap{groups[$0.element] ?? []}
                let model=ColorFit.fit(train.flatMap { $0.patches })
                for pair in test {
                    calibration.record(model,pair)
                    let base=pair.before
                    changes.append((base-ColorFit.error(model,pair.validation))/max(0.015,base))
                }
            }
            if changes.count(where:{$0>0.04})*3>=changes.count*2 && changes.sorted()[changes.count/2]>0.10 {
                common=ColorFit.fit(pairs.flatMap { $0.patches })
            }
        }
        let anchors=pairs.map { $0.anchor }
        let profile=CaptureProfile.aggregate(anchors.map(\.profile))
        let reliable=anchors.filter{$0.profile.support>0.10 && $0.profile.blur>0.12}
        let shared=groups.count>=4 && reliable.count*3>=anchors.count*2 ? profile.blur : 0
        return ReferenceLook(frame:framing,common:common,anchors:anchors,profile:profile,sharedBlur:shared,response:calibration.response())
    }
}

actor ReferenceMatcher {
    private var cache:(URL,Frame,VisualIndex)?

    func match(movie:Movie, settings:Settings, references:[URL], report:@escaping Report) async throws -> MatchReport {
        guard !references.isEmpty else { throw Problem("Select a local reference clip or stills.") }
        for url in references {
            guard url.isFileURL else { throw Problem("Choose local reference files.") }
            guard url.standardizedFileURL != movie.original.standardizedFileURL else {
                throw Problem("Choose a separate color reference.")
            }
        }
        let source:VisualIndex
        if let cached=cache, cached.0==movie.url && cached.1==settings.frame {
            source=cached.2
        } else {
            source=try await VisualIndex.scan(movie,frame:settings.frame,interval:Self.interval(movie.seconds)) { f,t in report(f*0.63,t) }
            try Task.checkCancellation()
            cache=(movie.url,settings.frame,source)
        }
        var pairs=[MatchedPair](), total=0
        for (i,url) in references.enumerated() {
            try Task.checkCancellation()
            let fraction=0.36/Double(references.count)
            let base=0.63+Double(i)*fraction
            let step:Report = { f,t in report(base+fraction*max(0,f),t) }
            let result:MatchReport
            let kind=UTType(filenameExtension:url.pathExtension)
            if kind?.conforms(to:.movie) != true && kind?.conforms(to:.video) != true,
               let src=CGImageSourceCreateWithURL(url as CFURL,nil),
               let image=CGImageSourceCreateThumbnailAtIndex(src,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:3840] as CFDictionary) {
                let input=try Swatch(image)
                result=try await Self.verify(movie:movie,settings:settings,source:source,reference:nil,photo:image,
                    name:url.lastPathComponent,images:[input.fingerprint(time:0)],report:step)
            } else {
                let ref=try await Media.open(url,report:step).movie
                let retained=try ReferenceSource(movie:ref,image:nil,ownsConversion:true)
                let index=try await VisualIndex.scan(ref,frame:Frame(),interval:max(Self.referenceInterval(ref.seconds),ref.seconds/1400)) { f,t in
                    step(f*0.15,"Reference · "+t)
                }
                result=try await Self.verify(movie:movie,settings:settings,source:source,reference:ref,photo:nil,
                    name:url.lastPathComponent,images:index.frames,retained:retained,report:step)
            }
            total+=result.referenceCount
            for pair in result.matches {
                if let prior=pairs.firstIndex(where:{abs($0.sourceTime-pair.sourceTime)<(movie.seconds<15 ? 0.35:1.0)}) {
                    if pair.similarity>pairs[prior].similarity { pairs[prior]=pair }
                } else { pairs.append(pair) }
            }
        }
        try Task.checkCancellation()
        return MatchReport(matches:pairs.sorted{$0.sourceTime<$1.sourceTime},sourceCount:source.frames.count,
            referenceCount:total,framing:settings.frame,names:references.map{$0.lastPathComponent})
    }

    static func interval(_ seconds:Double) -> Double { seconds<90 ? 0.09 : max(0.25,seconds/60000) }
    static func referenceInterval(_ seconds:Double) -> Double { seconds<30 ? 0.12 : 0.32 }

    // The production and regression paths call the same matching and estimation code.
    @concurrent static func verify(movie:Movie, settings:Settings,source:VisualIndex,reference:Movie?,photo:CGImage?,
                       name:String,images:[MatchFrame],retained:ReferenceSource?=nil,report:Report) async throws -> MatchReport {
        let candidates=try FrameSearch.retrieve(source:source,references:images,video:reference != nil){ f,t in report(0.15+0.39*f,t) }
        var chosen=[Candidate]()
        let spacing=movie.seconds<15 ? 0.35 : 1.60
        for c in candidates {
            let score=c.score, margin=score-c.second
            guard (score>=0.82 && margin>0.065) ||
                  (score>=0.725 && c.backing>0 && margin>0.04) ||
                  (score>=0.90 && c.backing>=2) else { continue }
            let time=source.frames[c.source].time
            if chosen.contains(where:{abs(source.frames[$0.source].time-time)<spacing}) { continue }
            chosen.append(c)
            if chosen.count==120 {break}
        }
        let asset=try retained ?? ReferenceSource(movie:reference,image:photo)
        let gpu=try GPU()
        let pool=try CVMutablePixelBuffer.Pool(pixelBufferAttributes:Size(w:576,h:324).attributes)
        var base=settings
        base.reference=nil
        base.aiDetail=0
        var pairs=[MatchedPair]()
        for (i,c) in chosen.enumerated() {
            try Task.checkCancellation()
            report(0.54+0.45*Double(i)/Double(chosen.count),"Refining pair \(i+1) of \(chosen.count)")
            let r=images[c.reference], initial=source.frames[c.source]
            let burst=try await VisualIndex.scan(movie,frame:settings.frame,interval:0,center:initial.time){_,_ in}
            var best=initial,score=c.score, alignment=c.transform
            // Check every actual presentation timestamp in a short window.
            for item in burst.frames {
                let v=item.similarity(r,c.transform)
                if v>score { score=v;best=item }
            }
            let polished=best.align(r)
            if polished.0>score { score=polished.0;alignment=polished.1 }
            guard score>0.80,let descriptor=best.descriptor() else {continue}
            let sample=try await Media.frame(movie,at:best.time)
            let src=try Swatch(gpu.still(gpu.render(sample.pixel,movie:movie,settings:base,pool:pool,temporal:false)))
            let dest:Swatch
            let donor:CVReadOnlyPixelBuffer
            if let ref=reference {
                let data=try await Media.frame(ref,at:r.time)
                donor=data.pixel
                dest=try Swatch(gpu.still(gpu.render(data.pixel,movie:ref,settings:Settings(tune:Tuning()),pool:pool,temporal:false)))
            } else if let photo,let still=asset.photo { donor=still;dest=try Swatch(photo) } else {continue}
            var train=[Patch](), check=[Patch]()
            var lit=0, dark=0
            for y in 2..<20 {
                for x in 3..<37 {
                    let uv=SIMD2((Float(x)+0.5)/40,(Float(y)+0.5)/24)
                    let srcUV=alignment.modelPoint(uv)
                    guard simd_reduce_min(srcUV)>0.04, simd_reduce_max(srcUV)<0.96 else {continue}
                    let (p,pv)=src.patch(srcUV,box:best.box)
                    let (q,qv)=dest.patch(uv,box:r.box)
                    // Subtitles, corner logos, high-contrast edges, clipped colors and
                    // flat black regions contribute no training samples.
                    guard pv<0.015,qv<0.015,simd_reduce_max(p)<0.985,simd_reduce_max(q)<0.985,
                          simd_reduce_max(p)>0.045,simd_reduce_max(q)>0.025 else {continue}
                    let value=simd_dot(p,SIMD3(0.2126,0.7152,0.0722))
                    if value>0.32 {lit+=1} else {dark+=1}
                    let patch=Patch(x:p,y:q)
                    if (x+2*y)%4==0 {check.append(patch)} else {train.append(patch)}
                }
            }
            guard train.count>=58,check.count>=18,lit>=6,dark>=6 else {continue}
            let correction=ColorFit.fit(train)
            let prior=ColorFit.error(ColorTransform(),check),after=ColorFit.error(correction,check)
            let goodColor = after < prior*0.96 && after<0.135
            let quality=min(1,max(0,(score-0.72)*4.3))
            let transform=ReferenceTrack.transform(movie:movie,frame:settings.frame,box:best.box,
                                                   dest:r.box,alignment:alignment,asset:asset)
            var profile=try gpu.calibrate(sample.pixel,guide:ReferenceSample(pixels:donor,mapping:transform,quality:quality,identity:sample.time))
            profile.confidence=quality
            if goodColor {
                let gain=(prior-after)/max(0.015,prior)
                profile.color=min(1,0.12+0.60*gain+min(0.28,prior*2))*min(1,0.70+0.4*quality)
            }
            // Matching may still carry spatial evidence when both grades agree.
            guard goodColor || (prior<0.060 && score>0.90 && profile.support>0.25 &&
                                max(profile.detail,profile.bright,profile.dark)>0.12) else {continue}
            let span=ReferenceTrack.interval(source:source,refs:images,index:c.reference,best:best,warp:alignment,fps:movie.fps)
            let track=ReferenceTrack(asset:asset,center:sample.time,origin:r.time,start:span.0,end:span.1,mapping:transform,quality:quality)
            let anchor=ReferenceAnchor(sourceTime:sample.time,box:best.box,descriptor:descriptor,
                                       grade:goodColor ? correction:ColorTransform(),track:track,profile:profile)
            let refAspect=photo.map{Double($0.width)/Double($0.height)} ?? reference?.size.ratio ?? movie.size.ratio
            pairs.append(MatchedPair(sourceTime:sample.time,referenceTime:reference == nil ? nil:r.time,
                        name:name,similarity:score,sourceAspect:settings.frame.aspect.value(movie.size),
                        referenceAspect:refAspect,sourceImage:src.preview,referenceImage:dest.preview,
                        anchor:anchor,patches:train,validation:check))
        }
        return MatchReport(matches:pairs.sorted{$0.sourceTime<$1.sourceTime},sourceCount:source.frames.count,
                           referenceCount:images.count,framing:settings.frame,names:[name])
    }
}
