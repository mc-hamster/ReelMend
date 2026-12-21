// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import simd

struct Correction {
    var rowGain = [Float](repeating: 1, count: 108)
    var useHistory = false
    var movement = SIMD2<Float>.zero
    var matchQuality: Float = 0
    var lightChange: Float = 0
    var bandChange: Float = 0
    var offset = SIMD2<Float>.zero
}

// Measure relative light on a sparse image. Corrections operate on the original sensor rows.
struct Tracker {
    private var previous: [Float] = []
    private var gain: Float = 0
    private var row = [Float](repeating: 0, count: 108)
    private var displacement = SIMD2<Float>.zero

    mutating func update(_ image: [Float], _ t: Tuning) -> Correction {
        defer { previous = image }
        var result = Correction()
        guard !previous.isEmpty else { return result }
        let a = image.reduce(0,+)/Float(image.count)
        let b = previous.reduce(0,+)/Float(previous.count)
        let ratio = b/max(0.001,a)
        var residual: Float = 0
        for i in stride(from: 0, to: image.count, by: 3) {
            residual += abs(image[i]*ratio-previous[i])
        }
        residual *= 3/Float(image.count)
        // Reject cuts, near-black frames, and large exposure steps.
        guard a > 0.026, b > 0.026, (0.56...1.8).contains(ratio),
              residual < min(0.155,0.052+0.32*b) else {
            gain = 0; row = .init(repeating: 0, count: 108); displacement = .zero
            return result
        }
        result.useHistory = true
        let stability = Float(t.steady/100)
        let shift = stability > 0 ? estimate(image,ratio,quality:&result.matchQuality) : .zero
        result.movement = shift / SIMD2(192,108)
        let limit = SIMD2<Float>(repeating:0.028)
        displacement = simd_clamp(0.82*(displacement+result.movement), -limit, limit)
        result.offset = displacement*stability
        guard t.flicker > 0 || t.bands > 0 else { return result }
        // A median of corresponding block log-ratios resists small moving objects and letterbox bars.
        var diffs = [Float](repeating:0,count:108)
        var medians = [Float]()
        let dx = Int(shift.x.rounded()), dy = Int(shift.y.rounded())
        var blocks = [Float]()
        for y in 0..<108 {
            blocks.removeAll(keepingCapacity:true)
            if (0..<108).contains(y-dy) {
                for x in stride(from: 8, to: 183, by: 8) {
                    var cur: Float = 0, old: Float = 0
                    let j = y*192+x, k = (y-dy)*192+x-dx
                    for i in 0..<8 { cur += image[j+i]; old += previous[k+i] }
                    if min(cur,old)>0.32 && max(cur,old)<7.6 {
                        blocks.append(logf((old+0.08)/(cur+0.08)))
                    }
                }
            }
            if blocks.count>=5 {
                blocks.sort()
                diffs[y] = blocks[blocks.count/2]
                medians.append(diffs[y])
            } else { diffs[y] = .nan }
        }
        medians.sort()
        let delta = medians.count >= 18 ? medians[medians.count/2] : 0
        result.lightChange = delta
        gain = max(-0.25,min(0.25,0.80*(gain+delta)))
        for y in 0..<108 {
            var band: Float = 0
            for j in max(0,y-2)...min(107,y+2) where diffs[j].isFinite {
                band += max(-0.17,min(0.17,diffs[j]-delta))*0.2
            }
            result.bandChange += abs(band)/108
            row[y] = max(-0.14,min(0.14,0.72*(row[y]+band)))
            result.rowGain[y] = expf(gain*Float(t.flicker/100)+row[y]*Float(t.bands/100))
        }
        return result
    }

    // Truncated mean absolute differences, followed by a three-sample subpixel fit.
    private func estimate(_ current: [Float], _ ratio: Float, quality: inout Float) -> SIMD2<Float> {
        func score(_ dx: Int, _ dy: Int) -> Float {
            var sum: Float = 0
            for y in stride(from: 8,to: 100,by: 3) {
                let a = 192*y, b = 192*(y-dy)-dx
                for x in stride(from: 9,to: 184,by: 3) {
                    sum += min(0.09,abs(current[a+x]*ratio-previous[b+x]))
                }
            }
            return sum
        }
        let idle = score(0,0)
        var best = idle, u = 0, v = 0
        for y in -4...4 {
            for x in -5...5 {
                let s = score(x,y)+Float(x*x+y*y)*0.015
                if s < best { best = s; u = x; v = y }
            }
        }
        quality = 1 - best / max(0.001,idle)
        guard best < idle*0.96 || (u==0 && v==0) else { return .zero }
        func refine(_ left: Float, _ right: Float) -> Float {
            max(-0.5,min(0.5,(left-right)*0.5/max(0.05,left+right-2*best)))
        }
        return .init(Float(u)+refine(score(u-1,v),score(u+1,v)),Float(v)+refine(score(u,v-1),score(u,v+1)))
    }
}
