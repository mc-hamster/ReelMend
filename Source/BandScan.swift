// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import simd

// Estimate a traveling light pattern independently of global exposure. The phase
// changes both along the sensor and in time. A stationary horizon cannot travel.
struct BandScan {
    struct Match {
        let period: Int
        let rows: Int
        let frequency: Double
        let amplitude: Double
        let confidence: Double
    }
    private var previous: [Float] = []
    private var waves: [[SIMD2<Double>]] = Array(repeating:[],count:7)
    private static let basis: [[SIMD2<Double>]] = (1...7).map { k in
        (0..<108).map { y in
            let angle = Double(y*k)*2*Double.pi/108
            return SIMD2(cos(angle),-sin(angle))
        }
    }

    mutating func add(_ grid: [Float]) {
        defer { previous = grid }
        guard !previous.isEmpty else { return }
        var partial = [Double](repeating:0,count:108)
        var moving = 0
        for y in 0..<108 {
            var mean: Float = 0
            for x in 4..<188 {
                let i = y*192+x
                let delta = (grid[i]-previous[i])/(0.156+(grid[i]+previous[i])*0.5)
                mean += min(0.07,max(-0.07,delta))
                if abs(delta)>0.28 { moving += 1 }
            }
            partial[y] = Double(mean)/184
        }
        for k in 0..<7 {
            var component = SIMD2<Double>.zero
            if moving < 8500 {
                for y in 0..<108 { component += Self.basis[k][y] * partial[y] }
            }
            waves[k].append(component*(2.0/108))
        }
    }

    func match(fps: Double) -> Match? {
        let n = waves[0].count
        guard n>=12 else { return nil }
        var best: Match?
        for k in 0..<waves.count {
            let energy = sqrt(waves[k].reduce(0.0){ $0 + simd_length_squared($1) }/Double(n))
            guard energy > 0.0014 else { continue }
            for bin in max(2,n/9)...(n/2) {
                let period = Int((Double(n)/Double(bin)).rounded())
                guard (3...8).contains(period) else { continue }
                var positive = SIMD2<Double>.zero, negative = SIMD2<Double>.zero
                for j in 0..<n {
                    let phase = Double(j*bin)*2*Double.pi/Double(n)
                    let v = waves[k][j], a = v*cos(phase), b = SIMD2(-v.y,v.x)*sin(phase)
                    positive += a+b
                    negative += a-b
                }
                let p = simd_length(positive), m = simd_length(negative)
                let peak = max(p,m)/Double(n)
                let confidence = peak/energy
                guard peak>0.0016,confidence>0.46,max(p,m)>1.35*min(p,m) else { continue }
                let match = Match(period:period,rows:(p>m ? -1:1)*(k+1),frequency:fps*Double(bin)/Double(n),
                                  amplitude:peak,confidence:confidence)
                if best == nil || peak*confidence > best!.amplitude*best!.confidence { best = match }
            }
        }
        return best
    }

    static func consensus(_ matches: [Match], total: Int) -> Match? {
        let groups = Dictionary(grouping:matches) { $0.rows*100+$0.period }
        guard let best = groups.values.max(by:{ $0.count<$1.count }),
              best.count >= min(total,max(2,(total+4)/5)),
              best.count>1 || (best[0].confidence>0.70 && best[0].amplitude>0.005) else { return nil }
        return best.sorted { $0.amplitude<$1.amplitude }[best.count/2]
    }
}
