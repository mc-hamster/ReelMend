// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Accelerate
import simd

struct Alignment: Sendable, Codable {
    // Coordinates refer to normalized active picture, after black-border removal.
    var scale = SIMD2<Float>(repeating:1)
    var shift = SIMD2<Float>.zero

    func modelPoint(_ p: SIMD2<Float>) -> SIMD2<Float> {
        (p-0.5)*scale+0.5+shift
    }
}

struct Candidate: Sendable {
    let source: Int
    let reference: Int
    let coarse: Float
    let score: Float
    let transform: Alignment
    let second: Float
    var backing = 0
}

extension MatchFrame {
    // Normalize both global structure and local contrast. Suppress the corners
    // and lower image where channel marks and subtitles tend to appear.
    func descriptor() -> [Float]? {
        var blocks=[Float](repeating:0,count:126)
        for y in 0..<9 {
            for x in 1...14 {
                var total=0
                let j=y*144+x*3
                for k in 0..<3 {
                    let b=j+k*48
                    total+=Int(luma[b])+Int(luma[b+1])+Int(luma[b+2])
                }
                blocks[y*14+x-1]=Float(total)/9
            }
        }
        let mean=blocks.reduce(0,+)/126
        var energy:Float=0, localEnergy:Float=0
        var values=[Float](repeating:0,count:252)
        for y in 0..<9 {
            for x in 0..<14 {
                let p=y*14+x
                let weight:Float = y==8 ? 0.16 : y==7 || y==0 ? 0.62 : 1
                let around=blocks[max(0,y-1)*14+x]+blocks[min(8,y+1)*14+x]+blocks[y*14+max(0,x-1)]+blocks[y*14+min(13,x+1)]
                let v=(blocks[p]-mean)*weight
                let edge=(blocks[p]-around*0.25)*weight
                values[p]=v; values[p+126]=edge
                energy+=v*v; localEnergy+=edge*edge
            }
        }
        guard energy>126*25,localEnergy>126*1.5 else { return nil }
        let g=sqrt(0.58/energy),l=sqrt(0.42/localEnergy)
        for i in 0..<126 { values[i]*=g; values[i+126]*=l }
        return values
    }

    @inline(__always) func at(_ x:Float,_ y:Float)->Float {
        let a=max(0,min(46.9999,x)), b=max(0,min(25.9999,y))
        let i=Int(a), j=Int(b), p=j*48+i
        let dx=a-Float(i),dy=b-Float(j)
        return (Float(luma[p])*(1-dx)+Float(luma[p+1])*dx)*(1-dy)
             + (Float(luma[p+48])*(1-dx)+Float(luma[p+49])*dx)*dy
    }

    // The comparison uses signed gradient direction as well as normalized
    // luma. Similar color palettes or two bright objects alone are insufficient.
    func similarity(_ r: MatchFrame, _ warp:Alignment, sparse:Bool=false) -> Float {
        var dot:Float=0, ax:Float=0,bx:Float=0,a:Float=0,b:Float=0
        var gd:Float=0, ga:Float=0, gb:Float=0, n:Float=0
        let sx=warp.scale.x,sy=warp.scale.y
        let dx=warp.shift.x*48+23.5*(1-sx),dy=warp.shift.y*27+13*(1-sy)
        let step=sparse ? 2:1
        for row in stride(from:2,through:21,by:step) {
            let y=Float(row)*sy+dy
            for col in stride(from:4,through:43,by:step) {
                let x=Float(col)*sx+dx
                let p=row*48+col
                let u=at(x,y),v=Float(r.luma[p])
                dot+=u*v; ax+=u*u; bx+=v*v; a+=u; b+=v; n+=1
                let gx=at(x+sx,y)-at(x-sx,y),gy=at(x,y+sy)-at(x,y-sy)
                let hx=Float(r.luma[p+1])-Float(r.luma[p-1])
                let hy=Float(r.luma[p+48])-Float(r.luma[p-48])
                gd+=gx*hx+gy*hy; ga+=gx*gx+gy*gy; gb+=hx*hx+hy*hy
            }
        }
        let aa=ax-a*a/n, bb=bx-b*b/n
        guard aa>n*18, bb>n*18, ga>n*8,gb>n*8 else {return 0}
        let lum=(dot-a*b/n)/sqrt(aa*bb)
        return min(1,0.46*lum+0.54*gd/sqrt(ga*gb))
    }

    func align(_ r: MatchFrame) -> (Float,Alignment) {
        var winner=Alignment()
        var best=similarity(r,winner,sparse:true)
        for (sx,sy) in [(1,1),(0.94,0.94),(1.06,1.06),(1,0.94),(1,1.06)] as [(Float,Float)] {
            for y in -1...1 {
                for x in -1...1 {
                    let t=Alignment(scale:.init(sx,sy),shift:.init(Float(x)/48,Float(y)/27))
                    let value=similarity(r,t,sparse:true)
                    if value>best { best=value;winner=t }
                }
            }
        }
        for s: Float in [0.018,0.009,0.004] {
            for j in 0..<4 {
                let start=winner
                for sign:Float in [-1,1] {
                    var t=start
                    if j<2 { t.shift[j]+=s*sign } else { t.scale[j-2]+=2*s*sign }
                    let value=similarity(r,t,sparse:true)
                    if value>best { best=value;winner=t }
                }
            }
        }
        return (similarity(r,winner),winner)
    }
}

enum FrameSearch {
    static func retrieve(source:VisualIndex, references:[MatchFrame], video:Bool,
                         report:Report) throws -> [Candidate] {
        var a=[Float](), keys=[Int]()
        a.reserveCapacity(source.frames.count*252)
        for (i,frame) in source.frames.enumerated() {
            if i%100==0 { try Task.checkCancellation() }
            guard let vector=frame.descriptor() else { continue }
            keys.append(i);a.append(contentsOf:vector)
        }
        guard !keys.isEmpty else {return []}
        let m=keys.count
        var best=[Candidate]()
        for first in stride(from:0,to:references.count,by:24) {
            try Task.checkCancellation()
            var b=[Float](),refs=[Int]()
            for i in first..<min(first+24,references.count) {
                if let vector=references[i].descriptor() {
                    b.append(contentsOf:vector);refs.append(i)
                }
            }
            guard !refs.isEmpty else {continue}
            var scores=[Float](repeating:0,count:refs.count*m)
            cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasTrans,Int32(refs.count),Int32(m),252,1,b,252,a,252,0,&scores,Int32(m))
            for (row,id) in refs.enumerated() {
                try Task.checkCancellation()
                var options=[(Float,Int)]()
                for j in 0..<m {
                    let v=scores[row*m+j]
                    if v>0.47 { options.append((v,keys[j])) }
                }
                options.sort { $0.0>$1.0 }
                var candidates=[(Float,Int,Alignment,Float)]()
                for (value,idx) in options {
                    if candidates.contains(where:{abs(source.frames[idx].time-source.frames[$0.1].time)<0.75}) {continue}
                    let (s,warp)=source.frames[idx].align(references[id])
                    candidates.append((s,idx,warp,value))
                    if candidates.count>=5 {break}
                }
                candidates.sort { $0.0>$1.0 }
                if let winner=candidates.first, winner.0>0.59 {
                    let t=source.frames[winner.1].time
                    let second=candidates.dropFirst().first(where:{ abs(source.frames[$0.1].time-t)>3 })?.0 ?? 0
                    best.append(Candidate(source:winner.1,reference:id,coarse:winner.3,score:winner.0,transform:winner.2,second:second))
                }
            }
            report(Double(first+refs.count)/Double(references.count),"Checking visual matches")
        }
        if video {
            // Confirm adjacent material locally. Reference edits can jump
            // anywhere in the movie, so never enforce a global time offset.
            let frozen=best
            for (i,c) in frozen.enumerated() {
                let ref=references[c.reference].time, ti=source.frames[c.source].time
                for other in frozen where c.reference != other.reference {
                    let dt=references[other.reference].time-ref
                    if abs(dt)>2.0 {continue}
                    let ds=source.frames[other.source].time-ti
                    if ds*dt>=0 && abs(ds-dt)<max(0.45,source.interval*1.8) && other.score>0.68 {
                        best[i].backing+=1
                    }
                }
            }
        }
        return best.sorted { $0.score>$1.score }
    }
}
