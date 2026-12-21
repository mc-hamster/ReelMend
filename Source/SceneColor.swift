// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import simd

// Shot-local estimates in the same Rec.709 signal domain as the Metal filters.
// No hard-coded locations, faces, timecodes or references to particular media.
struct SceneColor {
    private var previous: SIMD4<Float>?
    private var previousHist: [Float] = []

    // x: extra black offset, y: contrast boost, z: highlight restraint, w: cast confidence
    private var previousBias = SIMD2<Float>.zero
    mutating func estimate(_ colors: UnsafeBufferPointer<SIMD4<Float>>, mapping: simd_float3x3,
                           base: Float, strength: Float, temporal: Bool, fps: Double) -> (SIMD4<Float>,SIMD2<Float>) {
        var hist = [Float](repeating:0,count:256)
        var count:Float = 0
        var strong:Float = 0
        var highlights:Float = 0
        var nearBlack:Float = 0
        var sample = [SIMD4<Float>]()
        sample.reserveCapacity(4200)
        for y in stride(from:4,to:104,by:2) {
            for x in stride(from:8,to:184,by:2) {
                let v=mapping*SIMD3((Float(x)+0.5)/192,(Float(y)+0.5)/108,1)
                let i=max(0,min(191,Int(192*v.x/v.z)))
                let j=max(0,min(107,Int(108*v.y/v.z)))
                let rgb=colors[192*j+i]
                let l=rgb.w
                if l<0.008 { continue }
                count+=1
                hist[min(255,max(0,Int(l*255+0.5)))]+=1
                let peak=max(rgb.x,rgb.y,rgb.z), floor=min(rgb.x,rgb.y,rgb.z)
                if peak-floor>0.35 { strong+=1 }
                if peak>0.958 { highlights+=1 }
                if l<0.027 { nearBlack+=1 }
                if l<0.39 { sample.append(rgb) }
            }
        }
        guard count>650 else { previous=nil; previousHist=[]; return (.zero,.zero) }
        var sum:Float=0, bins=[Float](repeating:0,count:16)
        for i in 0..<256 {
            bins[i/16]+=hist[i]/count
            sum+=hist[i]
            hist[i]=sum/count
        }
        func q(_ fraction:Float) -> Float { Float(hist.firstIndex { $0>=fraction } ?? 255)/255 }
        func unit(_ x:Float)->Float { min(1,max(0,x)) }
        let low=q(0.018), lower=q(0.12), mid=q(0.5), upper=q(0.88), high=q(0.982)
        let range=high-low
        let support=unit((range-0.14)/0.25)*unit((0.84-mid)/0.20)
        let haze=unit((low-0.028)/0.18)
        let blackTarget=min(0.208,0.98*low+0.17*lower)
        let extra=max(-min(0.03,base),blackTarget-base)
        let boost=unit((0.78-(upper-lower))/0.50)*unit((mid-0.13)/0.21)
        let highlight=unit((high-0.77)/0.19)*unit(highlights/count*6)
        let highKey=unit((mid-0.36)/0.27)
        let depth = min(0.90,0.48*boost+0.46*haze+0.16*highKey)
        let darkGuard=extra>0 ? 1-unit(nearBlack/count*22) : 0.65
        // Estimate an additive chroma error in dark areas. A dominant
        // monochromatic light is more likely a creative grade than spill.
        let threshold=min(0.34,max(0.090,min(lower+0.045,low+0.12)))
        var bias=SIMD2<Float>.zero, weight:Float=0, variation:Float=0
        for s in sample where s.w<threshold {
            let d=SIMD2(s.x-s.y,s.z-s.y)
            let w=unit((threshold-s.w)/0.05)*unit((0.38-simd_length(d))/0.18)
            bias+=d*w
            variation+=simd_length(d)*w
            weight+=w
        }
        bias/=max(weight,1)
        let coherence=simd_length(bias)*weight/max(0.001,variation)
        let confidence=unit((coherence-0.30)/0.50)*unit(weight/175)
        let coloredLight=unit((strong/count-0.25)/0.40)
        let biasSize=simd_length(bias)
        let balance=confidence*unit((biasSize-0.009)/0.025)*(1-coloredLight)*unit((0.27-biasSize)/0.08)
        bias*=min(1,0.155/max(0.001,biasSize))
        let target=SIMD4<Float>(extra*darkGuard,depth,highlight*0.5+highKey*0.65,balance)*support*strength
        var change:Float=0
        for (a,b) in zip(previousHist,bins) { change+=abs(a-b) }
        previousHist=bins
        var control=target
        if temporal,let old=previous,change<0.76 {
            // Smooth measurements inside a shot. Cap changes so a subtitle
            // or a moving specular highlight cannot cause rapid pumping.
            let speed=Float(1-exp(-1/(0.52*max(12,fps))))
            let limit=SIMD4<Float>(0.0028,0.015,0.012,0.022)
            control=old+simd_clamp((target-old)*speed,-limit,limit)
            bias=previousBias+simd_clamp((bias-previousBias)*speed,SIMD2(repeating:-0.0025),SIMD2(repeating:0.0025))
        }
        previous=control
        previousBias=bias
        return (control,bias)
    }
}
