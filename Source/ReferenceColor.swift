// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import simd
import CoreGraphics

struct ColorTransform: Equatable,Sendable {
    var red: SIMD4<Float> = [1,0,0,0]
    var green: SIMD4<Float> = [0,1,0,0]
    var blue: SIMD4<Float> = [0,0,1,0]

    func linear(_ v:SIMD3<Float>) -> SIMD3<Float> {
        let x=SIMD4(v,1)
        return .init(simd_dot(x,red),simd_dot(x,green),simd_dot(x,blue))
    }
    // Fit in log odds so a darker reference does not flatten the toe or
    // shoulder. The same transfer is used in the final Metal pass.
    static func encode(_ a: SIMD3<Float>) -> SIMD3<Float> {
        let u=simd_clamp(a,SIMD3(repeating:0.002),SIMD3(repeating:0.998))
        let x=u/(1-u)
        return .init(logf(x.x),logf(x.y),logf(x.z))
    }
    func apply(_ v:SIMD3<Float>) -> SIMD3<Float> {
        let z=linear(Self.encode(v))
        let predicted=1/(1+SIMD3<Float>(expf(-z.x),expf(-z.y),expf(-z.z)))
        let delta=predicted-v
        let dy=simd_dot(delta,SIMD3(0.2126,0.7152,0.0722))
        let chroma=delta-dy
        let scale=min(1,0.075/max(0.001,simd_reduce_max(simd_abs(chroma))))
        let result=v+max(-0.36,min(0.36,dy))+chroma*scale
        return simd_clamp(result,.zero,SIMD3(repeating:1))
    }
    func blend(_ b:ColorTransform, amount:Float) -> ColorTransform {
        .init(red:red+(b.red-red)*amount,green:green+(b.green-green)*amount,blue:blue+(b.blue-blue)*amount)
    }
}

// Strength for material outside matched shots. Fit the brightness and color
// response independently. A cast that improves skin can damage dark neutrals.
struct SharedResponse: Sendable {
    var light=SIMD4<Float>(0.32,0.52,0.64,0.64)
    var tint=SIMD4<Float>(0.12,0.30,0.64,0.64)
    static let weights=SIMD3<Float>(0.2126,0.7152,0.0722)
    static func zone(_ y:Float)->Int { y<0.08 ? 0 : y<0.18 ? 1 : y<0.64 ? 2 : 3 }

    // Samples are predictions on entire time groups omitted during fitting.
    // Limit each frame's contribution and require coverage across locations.
    struct Calibration {
        private var losses=Array(repeating:Array(repeating:Float(0),count:36),count:4)
        private var groups=Array(repeating:Set<Int>(),count:4)
        private var mass=SIMD4<Float>.zero
        mutating func record(_ model:ColorTransform, _ pair:MatchedPair) {
            let factor=1/Float(max(1,pair.validation.count))
            for item in pair.validation {
                let idx=SharedResponse.zone(simd_dot(item.x,SharedResponse.weights))
                let delta=model.apply(item.x)-item.x
                let dy=simd_dot(delta,SharedResponse.weights)
                let chroma=delta-dy
                let baseline=item.x-item.y
                groups[idx].insert(Int(pair.sourceTime/12))
                mass[idx]+=factor
                for i in 0...5 {
                    let level=baseline+dy*(Float(i)/5)
                    for j in 0...5 {
                        let e=simd_abs(level+chroma*(Float(j)/5))
                        losses[idx][i*6+j]+=factor*min(0.35,(e.x+e.y+e.z)/3)
                    }
                }
            }
        }

        func response() -> SharedResponse {
            var result=SharedResponse()
            for z in 0..<4 where groups[z].count>=4 && mass[z]>0.4 {
                var best=Float.infinity, selected=0
                for k in 0..<36 {
                    let l=Float(k/6)/5-result.light[z],c=Float(k%6)/5-result.tint[z]
                    let value=losses[z][k]/mass[z]+0.0015*(l*l+c*c)
                    if value<best {best=value;selected=k}
                }
                let confidence=min(0.90,Float(groups[z].count)/14)
                result.light[z]+=confidence*(Float(selected/6)/5-result.light[z])
                result.tint[z]+=confidence*(Float(selected%6)/5-result.tint[z])
            }
            return result
        }
    }

    // Same smooth transitions as the Metal implementation.
    func projected(_ x:SIMD3<Float>, model:ColorTransform, amount:Float)->SIMD3<Float> {
        let y=simd_dot(x,Self.weights)
        func blend(_ v:SIMD4<Float>)->Float {
            func smooth(_ a:Float,_ b:Float)->Float {
                let t=min(1,max(0,(y-a)/(b-a)))
                return t*t*(3-2*t)
            }
            var g=v.x+(v.y-v.x)*smooth(0.040,0.117)
            g+=(v.z-g)*smooth(0.12,0.25)
            return g+(v.w-g)*smooth(0.5,0.78)
        }
        let delta=model.apply(x)-x
        let dy=simd_dot(delta,Self.weights)
        let value=x+amount*(dy*blend(light)+(delta-dy)*blend(tint))
        return simd_clamp(value,.zero,.one)
    }
}

struct ReferenceAnchor: Sendable {
    let sourceTime:Double
    let box:[Float]
    let descriptor:[Float]
    let grade:ColorTransform
    let track:ReferenceTrack
    let profile:CaptureProfile
}
struct ReferenceLook: Sendable,Equatable {
    let id=UUID()
    let frame:Frame
    let common:ColorTransform?
    let anchors:[ReferenceAnchor]
    let profile:CaptureProfile
    let sharedBlur:Float
    let response:SharedResponse
    // A time window is an upper bound. Individual regions can still fail the
    // reverse match. Merge overlaps so a second reference never doubles it.
    var eligibleSeconds:Double {
        var end=0.0, total=0.0
        for item in anchors.map(\.track).sorted(by:{$0.start<$1.start}) {
            total += max(0,item.end-max(item.start,end))
            end=max(end,item.end)
        }
        return total
    }
    static func ==(a:Self,b:Self) -> Bool { a.id==b.id }

    // Limit transfers to the matched shot by testing both time and appearance.
    // Time alone would color a different shot at every nearby edit.
    func color(for time:Double, light:[Float], map:simd_float3x3, extend:Bool) -> (ColorTransform,Float,Float) {
        let base=extend ? common : nil
        let fallback: (ColorTransform,Float,Float) = (base ?? ColorTransform(),base == nil ? 0:1,base == nil ? 0:1)
        let close=anchors.filter { abs(time-$0.sourceTime)<7 }
        guard light.count==192*108,
              let box=close.min(by:{abs(time-$0.sourceTime)<abs(time-$1.sourceTime)})?.box else {return fallback}
        var grid=[UInt8](repeating:0,count:48*27)
        for y in 0..<27 {
            for x in 0..<48 {
                let v=map*SIMD3(box[0]+box[2]*(Float(x)+0.5)/48,box[1]+box[3]*(Float(y)+0.5)/27,1)
                let i=min(191,max(0,Int(v.x/v.z*192))),j=min(107,max(0,Int(v.y/v.z*108)))
                grid[y*48+x]=UInt8(clamping:Int(16+219*light[j*192+i]))
            }
        }
        guard let d=MatchFrame(time:time,luma:grid,box:[]).descriptor() else { return fallback }
        var total:Float=0, weight:Float=0
        var grade=ColorTransform()
        for anchor in close {
            var correlation:Float=0
            for k in 0..<d.count { correlation+=anchor.descriptor[k]*d[k] }
            let age=Float(abs(time-anchor.sourceTime))
            let confidence=min(1,max(0,(correlation-0.57)/0.28))*min(1,(7-age)*0.5)
            let portion=confidence*confidence*(3-2*confidence)
            let contribution=portion*portion/(0.25+age)
            guard contribution>0 else { continue }
            total+=contribution
            grade=grade.blend(anchor.grade,amount:contribution/total)
            weight=max(weight,portion)
        }
        guard total>0 else { return fallback }
        if let base {return (base.blend(grade,amount:weight),1,1-weight)}
        return (grade,weight,0)
    }
}

struct Patch: Sendable {
    let x:SIMD3<Float>
    let y:SIMD3<Float>
}

enum ColorFit {
    // Regularized 3x3 channel mixing with a limited additive offset. Reject
    // outlying patches iteratively so logos, subtitles, moving mouths and
    // slight registration errors do not set the grade.
    static func fit(_ samples:[Patch]) -> ColorTransform {
        guard samples.count>=36 else { return ColorTransform() }
        var estimate=ColorTransform()
        for iteration in 0..<4 {
            let penalty=Double(samples.count)*0.025
            let prior=SIMD4(penalty,penalty,penalty,penalty*2)
            var normal=simd_double4x4(diagonal:prior)
            var target=normal
            for sample in samples {
                let e=simd_length(estimate.apply(sample.x)-sample.y)
                let w:Double = iteration==0 ? 1 : 1/(1+pow(Double(e)/0.13,2))
                let p=SIMD4<Double>(SIMD3<Double>(ColorTransform.encode(sample.x)),1)
                let q=SIMD4<Double>(SIMD3<Double>(ColorTransform.encode(sample.y)),1)
                for i in 0..<4 {
                    normal[i]+=p*(p[i]*w)
                    target[i]+=p*(q[i]*w)
                }
            }
            let result=normal.inverse*target
            for i in 0..<3 {
                var row=SIMD4<Float>(result[i])
                for j in 0..<3 { row[j]=max(-0.32,min(0.32,row[j])) }
                row[i]=max(0.50,min(1.65,Float(result[i][i])))
                row.w=max(-1.85,min(1.85,row.w))
                switch i {
                case 0:estimate.red=row
                case 1:estimate.green=row
                default:estimate.blue=row
                }
            }
        }
        return estimate
    }

    static func error(_ transform:ColorTransform, _ data:[Patch]) -> Float {
        guard !data.isEmpty else {return 1}
        var sum:Float=0
        for p in data {
            let v=simd_abs(transform.apply(p.x)-p.y)
            sum+=min(0.35,(v.x+v.y+v.z)/3)
        }
        return sum/Float(data.count)
    }
}
