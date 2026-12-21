// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Vision
import simd

private func percentile(_ values: [Double], _ fraction: Double = 0.5) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let position = Double(sorted.count - 1) * fraction
    let i = Int(position)
    let weight = position - Double(i)
    return sorted[i] * (1-weight) + sorted[min(i+1, sorted.count-1)] * weight
}

private func strength(_ level: Double, above threshold: Double, full: Double,
                      limits: ClosedRange<Double>) -> Double {
    guard level > threshold else { return 0 }
    let fraction = min(1,(level-threshold)/(full-threshold))
    return (limits.lowerBound + fraction * (limits.upperBound-limits.lowerBound)).rounded()
}

enum ScreenFinder {
    static func find(_ input: CGImage, aspect: Aspect) async throws -> Frame? {
        var request = DetectRectanglesRequest()
        request.minimumSize = 0.30
        request.minimumAspectRatio = 0.25
        request.maximumObservations = 12
        request.quadratureToleranceDegrees = 32
        request.minimumConfidence = 0.35
        let rectangles = try await request.perform(on:input,orientation:.up)
        try Task.checkCancellation()
        var largest = 0.20
        var chosen: Frame?
        for rect in rectangles {
            let points = [rect.topLeft,rect.topRight,rect.bottomRight,rect.bottomLeft].map { Point($0.x,1-$0.y) }
            let center = points.reduce(Point.zero,+)/4
            let frame = Frame(corners:points.map { center+($0-center)*0.985 },aspect:aspect)
            let a = points[2]-points[0], b = points[3]-points[1]
            let area = abs(a.x*b.y-b.x*a.y)/2
            if frame.valid && area > largest { chosen = frame; largest = area }
        }
        return chosen
    }

    // Reject rectangles inside ordinary scenery. Require an unlit border on multiple sides.
    static func isProjection(_ frame: Frame, grid: [Float], movie: Movie) -> Bool {
        let c = frame.corners
        let d = c[2]-c[0], e = c[3]-c[1]
        let area = abs(d.x*e.y-d.y*e.x)/2
        guard (0.34...0.955).contains(area) else { return false }
        let center = c.reduce(Point.zero,+)/4
        var darkSides = 0
        for k in 0..<4 {
            var dark = 0, lit = 0
            for j in 1...20 {
                let p = c[k]+(c[(k+1)%4]-c[k])*(Double(j)/21)
                let outside = p+(p-center)*0.08
                let inside = p+(center-p)*0.16
                guard outside.x>0, outside.x<1, outside.y>0, outside.y<1 else { continue }
                if grid[gridIndex(movie.orientation,outside)] < 0.105 { dark += 1 }
                if grid[gridIndex(movie.orientation,inside)] > 0.14 { lit += 1 }
            }
            if dark >= 16 && lit >= 8 { darkSides += 1 }
        }
        return darkSides >= 3
    }

    static func consensus(_ candidates: [Frame], of total: Int, size: Size) -> Frame? {
        guard candidates.count >= 2, candidates.count*3 >= total*2 else { return nil }
        let points = (0..<4).map { i in
            Point(percentile(candidates.map { $0.corners[i].x }),percentile(candidates.map { $0.corners[i].y }))
        }
        // A shifting frame is better left uncropped than fixed at the wrong position.
        for candidate in candidates {
            for i in 0..<4 where simd_distance(points[i],candidate.corners[i]) > 0.021 { return nil }
        }
        func distance(_ a: Int, _ b: Int) -> Double {
            simd_length((points[a]-points[b])*Point(Double(size.w),Double(size.h)))
        }
        let ratio = (distance(0,1)+distance(2,3))/(distance(0,3)+distance(1,2))
        let shapes: [Aspect] = [.wide,.classic,.scope,.flat,.square]
        func error(_ aspect: Aspect) -> Double { abs(log(ratio / aspect.value(size))) }
        guard let aspect = shapes.min(by:{ error($0)<error($1) }), error(aspect) < 0.075 else { return nil }
        let detected = Frame(corners:points,aspect:aspect)
        return detected.valid ? detected : nil
    }
}

private func gridIndex(_ transform: simd_float3x3, _ p: Point) -> Int {
    let v = transform * SIMD3(Float(p.x),Float(p.y),1)
    let x = min(191,max(0,Int(192*v.x/v.z)))
    let y = min(107,max(0,Int(108*v.y/v.z)))
    return y*192+x
}

private struct SequenceStats {
    var frames = 0
    var tracker = Tracker()
    var spectrum = BandScan()
    var steps: [Double] = []
    var bands: [Double] = []
    var shakes: [Double] = []
    var lastLight = 0.0
    var lastMotion = Point.zero
    var reversals = 0
    var changes = 0
    var pairs = 0
    var toneGrids: [[Float]] = []
    var peak: [Float] = []
    var detail: [SIMD4<Float>] = []
    var model: ModelResponse?
    var bestScore = -1.0

    mutating func append(_ light: [Float], _ detail: [SIMD4<Float>]) -> Bool {
        frames += 1
        spectrum.add(light)
        let m = tracker.update(light, Tuning(flicker:100,bands:100,steady:100))
        if m.useHistory {
            pairs += 1
            let delta = Double(m.lightChange)
            // Suppress smooth fades. A flash on a cut should not set the whole clip's strength.
            if delta*lastLight < 0 && min(abs(delta),abs(lastLight))>0.012 { reversals += 1 }
            steps.append(abs(delta))
            bands.append(Double(m.bandChange))
            let move = m.matchQuality >= 0.18 ? Point(Double(m.movement.x)*192,Double(m.movement.y)*108) : .zero
            if simd_dot(move,lastMotion) < -0.065 { changes += 1 }
            shakes.append(simd_length(move-lastMotion))
            lastMotion = move
            lastLight = delta
        } else {
            lastMotion = .zero
            lastLight = 0
        }
        guard !detail.isEmpty else { return false }
        toneGrids.append(light)
        let score = Double(light.reduce(0,+))/Double(light.count)
        guard score > bestScore else { return false }
        bestScore = score
        self.detail = detail
        peak = light
        return true
    }

    var flicker: Double {
        guard pairs>=4, reversals>=max(2,pairs/7) else { return 0 }
        return percentile(steps,0.65)
    }
    var rolling: Double { pairs>=4 ? percentile(bands,0.60) : 0 }
    var jitter: Double {
        guard pairs>=4, changes>=max(2,pairs/7) else { return 0 }
        return percentile(shakes,0.65)
    }
}

// Restrict level estimates to active picture. Keep genuine near-black pixels
// inside the image, trimming only contiguous nearly black edges. The four
// margins are in displayed coordinates, after the selected perspective warp.
private func activePicture(_ grid: [Float], _ indices: [Int]) -> [Float] {
    let w = 182, h = 100
    var x0 = 0, x1 = w, y0 = 0, y1 = h
    let raster = indices.map { grid[$0] }
    func margin(_ first: Int, _ stride: Int, _ n: Int) -> Bool {
        var nonBlack = 0
        for i in 0..<n {
            if raster[first+i*stride] > 0.018 { nonBlack += 1 }
            if nonBlack > n/50 { return false }
        }
        return true
    }
    while y0 < h/4 && margin(y0*w,1,w) { y0 += 1 }
    while y1 > 3*h/4 && margin((y1-1)*w,1,w) { y1 -= 1 }
    // A single black edge may be image content. Only treat paired strips as bars.
    if y0==0 || y1==h { y0=0; y1=h }
    while x0 < w/4 && margin(y0*w+x0,w,y1-y0) { x0 += 1 }
    while x1 > 3*w/4 && margin(y0*w+x1-1,w,y1-y0) { x1 -= 1 }
    if x0==0 || x1==w { x0=0; x1=w }
    var visible: [Float] = []
    visible.reserveCapacity((x1-x0)*(y1-y0))
    for y in y0..<y1 { visible.append(contentsOf:raster[(y*w+x0)..<(y*w+x1)]) }
    return visible
}

private struct PictureStats {
    var low: Double
    var nearBlack: Double
    var shadow: Double
    var mid: Double
    var high: Double
    var noise: Double
    var softness: Double
    var chroma: Double
    var softFraction: Double
    var edgeFraction: Double
    var modelResponse: Double
    var lowArea: Double
    var highArea: Double
    var cast: Point?
    var blackBias: Point?
    init?(_ sequence: SequenceStats, transform: simd_float3x3) {
        var indices = [Int](), texture = [Double](), edges = [Double](), color = [Double]()
        var near = [Double](), responses = [Double]()
        var slopes = [Double]()
        var darkRed = [Double](), darkBlue = [Double]()
        var warm = [Double](), green = [Double]()
        guard !sequence.detail.isEmpty else { return nil }
        for y in 4..<104 {
            for x in 5..<187 {
                let i = gridIndex(transform, Point((Double(x)+0.5)/192,(Double(y)+0.5)/108))
                indices.append(i)
                let rgb = sequence.detail[i*2], grad = sequence.detail[i*2+1]
                let light = Double(sequence.peak[i])
                guard light > 0.014 else { continue }
                // Exclude true black, hard edges and strongly colored lights.
                if light<0.114 && max(grad.y,grad.w)<0.045 && max(rgb.x,rgb.y,rgb.z)<0.27 {
                    darkRed.append(Double(rgb.x-rgb.y))
                    darkBlue.append(Double(rgb.z-rgb.y))
                }
                guard light>0.055,light<0.94 else { continue }
                if max(grad.y,grad.w)<0.105 {
                    texture.append(Double(rgb.w)*255)
                    near.append(Double(max(grad.x,grad.z))*255)
                }
                let span = max(grad.y,grad.w)
                if span>0.072 {
                    slopes.append(Double(max(grad.x,grad.z)/span))
                    if let model = sequence.model { responses.append(Double(model.lumaChange[i])) }
                }
                if span > 0.14 { edges.append(Double(max(grad.x,grad.z)/span)) }
                let spread = max(rgb.x,rgb.y,rgb.z)-min(rgb.x,rgb.y,rgb.z)
                color.append(Double(spread))
                if light>0.28, spread<0.115, max(rgb.x,rgb.y,rgb.z)<0.97 {
                    warm.append(Double((rgb.x-rgb.z)/(rgb.x+rgb.z+0.01)))
                    green.append(Double((2*rgb.y-rgb.x-rgb.z)/(3*rgb.y+0.01)))
                }
            }
        }
        // Use multiple phases of a brightness pulse for tone, even though a bright
        // representative is useful for finding the physical edges of the screen.
        var lows = [Double](), mids = [Double](), highs = [Double]()
        var shadowArea = [Double](), highlightArea = [Double]()
        var floorArea = [Double](), shadowCodes = [Double]()
        for grid in sequence.toneGrids {
            let values = activePicture(grid,indices).sorted()
            guard values.count>2700 else { continue }
            floorArea.append(Double(values.count(where:{ $0<=0.012 }))/Double(values.count))
            shadowCodes.append(Double(values[values.count/20]))
            shadowArea.append(Double(values.count(where:{ $0<0.245 }))/Double(values.count))
            highlightArea.append(Double(values.count(where:{ $0>0.78 }))/Double(values.count))
            lows.append(Double(values[values.count*12/1000]))
            mids.append(Double(values[values.count/2]))
            highs.append(Double(values[values.count*993/1000]))
        }
        guard !mids.isEmpty else { return nil }
        edgeFraction = Double(slopes.count)/Double(indices.count)
        softFraction = Double(slopes.count(where: { $0<0.57 }))/Double(max(1,slopes.count))
        modelResponse = percentile(responses,0.78)
        lowArea = percentile(shadowArea)
        highArea = percentile(highlightArea)
        nearBlack = percentile(floorArea)
        shadow = percentile(shadowCodes)
        low = percentile(lows,0.3)
        mid = percentile(mids)
        high = percentile(highs,0.75)
        // Upper quartile of a unit-norm mixed derivative, excluding high-gradient regions.
        let fine = percentile(texture,0.75)/1.15
        // Lossy compression can suppress the highest frequencies. Bound the
        // wider estimate using the fine-scale response to avoid counting smooth gradients.
        let coarse = min(fine*3.4,percentile(near)/1.49)
        noise = texture.count>500 ? max(fine,coarse) : 0
        softness = edges.count>90 ? 1-percentile(edges,0.87) : 0
        chroma = percentile(color,0.7)
        if darkRed.count>=max(220,indices.count/50) {
            blackBias = Point(percentile(darkRed),percentile(darkBlue))
        }
        if warm.count > max(320,indices.count/10) {
            cast = Point(percentile(warm),percentile(green))
        }
    }
}

struct AutoResult: Sendable {
    let tune: Tuning
    let aiDetail: Double
    let temporalRecovery: Double
    let aiReason: String
    let toneReason: String
    let blackReason: String
    let frame: Frame
    let sections: Int
    let count: Int
    let framing: String
    let changes: [String]
    let metrics: [String]
    func applying(to settings: Settings) -> Settings {
        var s = settings
        s.tune = tune
        s.aiDetail = aiDetail
        s.frame = frame
        s.reconstruction = s.reference?.profile.levels(temporal:temporalRecovery) ?? .init(temporal:temporalRecovery)
        return s
    }
    var summary: String {
        changes.isEmpty ? "No clear defects found" : changes.joined(separator:" · ")
    }
}

enum AutoAnalyzer {
    // Evenly distributed bursts preserve adjacent frame timing. Never compare across seeks.
    @concurrent static func scan(_ movie: Movie, framing: Frame, report: Report) async throws -> AutoResult {
        let asset = movie.asset()
        guard let track = try await asset.loadTracks(withMediaType:.video).first else {
            throw Problem("No video track for Auto.")
        }
        let estimate = max(1,movie.seconds*movie.fps)
        let sections = min(12, max(1,Int(min(12,ceil(estimate/30)))))
        let span = movie.seconds/Double(sections)
        let burst = min(span,30/max(movie.fps,1))
        let gpu = try GPU()
        let scale = min(1,960/Double(max(movie.size.w,movie.size.h)))
        let size = Size(w:max(1,Int(Double(movie.size.w)*scale)),h:max(1,Int(Double(movie.size.h)*scale)))
        let pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes:size.attributes)
        var samples = [SequenceStats]()
        var candidates = [Frame]()
        let preserve = framing != Frame()
        for i in 0..<sections {
            try Task.checkCancellation()
            let start = Double(i)*span+(span-burst)/2
            report(Double(i)/Double(sections+1),"Section \(i+1) of \(sections)  ·  \(clockString(start))")
            let reader = try AVAssetReader(asset:asset)
            let provider = try Media.videoProvider(reader,track)
            reader.timeRange = CMTimeRange(start:.init(seconds:start,preferredTimescale:60000),
                                           duration:.init(seconds:burst,preferredTimescale:60000))
            try reader.start()
            defer { reader.cancelReading() }
            var section = SequenceStats()
            var candidate: CGImage?
            var keyframe: CVReadOnlyPixelBuffer?
            while section.frames < 32, let item = try await provider.next() {
                try Task.checkCancellation()
                guard case .pixelBuffer(let pixel) = item.content else { continue }
                let (light,detail) = try gpu.inspect(pixel,detail:section.frames%7==0)
                if section.append(light,detail) {
                    keyframe = pixel
                    if preserve { continue }
                    let oriented = try gpu.render(pixel,movie:movie,settings:.init(tune:Tuning()),pool:pool,temporal:false)
                    candidate = try gpu.still(oriented)
                }
            }
            guard section.frames>0 else { continue }
            if let keyframe,section.bestScore > 0.025 {
                try Task.checkCancellation()
                section.model = try gpu.probe(keyframe)
            }
            if let candidate, let frame = try? await ScreenFinder.find(candidate,aspect:.source),
               ScreenFinder.isProjection(frame,grid:section.peak,movie:movie) {
                candidates.append(frame)
            }
            samples.append(section)
        }
        try Task.checkCancellation()
        guard !samples.isEmpty else { throw Problem("Auto could not read any frames. Your settings were kept.") }
        report(Double(sections)/Double(sections+1),"Checking levels, detail and screen edges…")
        let screen = ScreenFinder.consensus(candidates,of:samples.count,size:movie.size)
        let frame = screen ?? framing
        let matrix = frame.transform(orientation:movie.orientation)
        let pictures = samples.compactMap { PictureStats($0,transform:matrix) }
        return decide(samples,pictures,frame,screen != nil,preserve,movie.fps)
    }

    private static func decide(_ samples:[SequenceStats], _ pictures:[PictureStats], _ frame: Frame,
                               _ crop: Bool, _ preserve: Bool, _ fps: Double) -> AutoResult {
        var t = Tuning()
        var changes = [String]()
        let good = samples.filter { $0.pairs >= max(4,$0.frames/2) }
        func repeated(_ values:[Double]) -> Double {
            let positive = values.filter { $0>0 }
            guard positive.count*3 >= values.count else { return 0 }
            return percentile(positive)
        }
        let flicker = repeated(good.map { $0.flicker })
        let band = percentile(good.map { $0.rolling })
        let jitter = repeated(good.map { $0.jitter })
        t.flicker = strength(flicker,above:0.021,full:0.14,limits:35...96)
        t.bands = strength(band,above:0.018+min(0.024,flicker*0.2),full:0.088,limits:22...92)
        t.steady = strength(jitter,above:0.42,full:4,limits:22...88)
        let wave = BandScan.consensus(samples.compactMap { $0.spectrum.match(fps:fps) },total:samples.count)
        if let wave {
            t.bandPeriod = wave.period
            t.bands = 100
        }
        if crop { changes.append("Framing") }
        if t.flicker>0 { changes.append("Flicker") }
        if t.bands>0 { changes.append(wave != nil ? "Traveling flicker":"Bands") }
        if t.steady>0 { changes.append("Shake") }
        let noise = percentile(pictures.map { $0.noise })
        let soft = percentile(pictures.map { $0.softness })
        // A sharp, textureless or very noisy shot has little reliable structure
        // to reconstruct. Check both the source edges and the network response.
        let eligible = pictures.filter { $0.edgeFraction>0.012 && $0.high-$0.low>0.16 }
        let aiVotes = eligible.map { p -> Double in
            guard p.noise<7.5, p.modelResponse>1.5, p.softFraction>0.40 else { return 0 }
            let blurred = max(0,min(1,(p.softness-0.135)/0.44))
            let broad = max(0,min(1,(p.softFraction-0.49)/0.46))
            let projected = (crop || wave != nil) && p.softFraction>0.53
            if blurred == 0 && !projected { return 0 }
            let support = min(1, (p.modelResponse-1.5)/4)
            let noiseGuard = max(0.15,min(1,(7.5-p.noise)/5))
            let predictionGuard = min(1,21/max(1,p.modelResponse))
            let weighted = 12+31*blurred+12*broad+(projected ? 5:0)
            return min(54,weighted*support*noiseGuard*predictionGuard)
        }
        let vote = percentile(aiVotes,0.55)
        let aiDetail = vote>=10 ? vote.rounded() : 0.0
        let aiReason: String
        if aiDetail>0 {
            aiReason = "Soft edges with a usable model response in \(aiVotes.count(where: { $0>=10 }))/\(eligible.count) detailed samples."
            changes.append("AI detail")
        } else if noise>=7.5 {
            aiReason = "Noise obscures fine detail. Denoising takes priority."
        } else if eligible.isEmpty {
            aiReason = "Too few reliable edges to reconstruct."
        } else {
            aiReason = "Edges look clear or the model found too little recoverable texture."
        }
        t.noise = strength(noise,above:1.9,full:10,limits:16...68)
        if t.noise>0 { changes.append("Noise") }
        if noise<7 { t.sharp = strength(soft,above:0.37,full:0.66,limits:10...29) }
        if aiDetail>0 { t.sharp = (t.sharp*0.28).rounded() }
        if t.sharp>0 && aiDetail==0 { changes.append("Soft edges") }
        let exposed = pictures.filter { $0.high-$0.low>0.14 && $0.mid>0.055 }
        let dark = percentile(exposed.map { $0.low },0.2)
        let bright = percentile(exposed.map { $0.high },0.85)
        let mid = percentile(exposed.map { $0.mid })
        let color = percentile(exposed.map { $0.chroma })
        // Estimate local tone within each shot. A dark scene followed by a
        // bright scene is not itself evidence of high within-shot contrast.
        let toneVotes = exposed.map { p -> Double in
            let shadow = min(1,p.lowArea/0.44)
            let highlight = min(1,p.highArea/0.1)
            let span = min(1,max(0,(p.high-p.low-0.55)/0.34))
            let darkBias = max(0,min(1,(0.5-p.mid)/0.30))
            let mixed = (32*shadow+11*darkBias+6*highlight)*span*min(1,highlight*2.4)
            let harsh = min(1,max(0,(p.high-0.86)/0.12))*highlight*min(1,shadow*3)*18
            let dim = p.mid<0.27 ? min(17,(0.27-p.mid)*125)*min(1,shadow*2) : 0
            return min(48,max(mixed,harsh,dim))*max(0.35,min(1,(12-p.noise)/8))
        }
        let tone = percentile(toneVotes,0.60)
        t.localTone = tone>=6 ? tone.rounded() : 0
        let toneReason: String
        if t.localTone>0 {
            let lowShare = Int((100*percentile(exposed.map { $0.lowArea })).rounded())
            let highShare = Int((100*percentile(exposed.map { $0.highArea })).rounded())
            toneReason = "Typical shot has \(lowShare)% shadows and \(highShare)% highlights. Balancing local contrast."
            changes.append("Local tone")
        } else {
            toneReason = exposed.isEmpty ? "Insufficient tonal variation for local changes." : "No persistent need for extra shadow or highlight adjustment."
        }
        // Establish ONE stable dark anchor from the lower end of many
        // shots. A high-key scene or a title card is a poor black reference.
        // Combine the 1.2nd and 5th percentiles to limit the correction in
        // a clip that alternates between lifted blacks and genuine darkness.
        // Banding alone is not proof of a raised floor. Require actual
        // shadow/highlight evidence even when the light cycles rapidly.
        let references = exposed.filter { p in
            p.high-p.low>0.32 && p.low<0.26 && p.mid<0.74 &&
            (p.high>0.79 || crop || (p.low<0.16 && p.high>0.61)) &&
            (p.chroma<0.58 || crop)
        }
        let floor = percentile(references.map { $0.low },0.35)
        let toe = percentile(references.map { $0.shadow },0.22)
        let raised = references.count { $0.low>0.018 && $0.nearBlack<0.009 }
        let blackReason: String
        if !references.isEmpty, raised*3>=references.count*2, floor>0.018, toe>0.024 {
            let pedestal = min(floor*1.14, toe*0.94)
            let noiseGuard = max(0.60,min(1,(13-noise)/8))
            t.black = min(23,max(1,(pedestal*100*noiseGuard).rounded()))
            // Anchor the ends before recovering texture in the lower midtones.
            t.contrast = min(23,(6 + 1.25*t.black).rounded())
            if color>0.04 && color<0.27 { t.saturation = min(10,t.black) }
            blackReason = "Raised blacks in \(raised) of \(references.count) usable samples. Black point \(Int(t.black))%, contrast +\(Int(t.contrast))."
        } else {
            blackReason = "No consistent raised black level. Kept the existing shadow range."
        }
        // Only infer a near-black cast from repeated evidence across the clip.
        // No global white-balance change based on a single warm or cool shot.
        let shadows = exposed.compactMap { $0.blackBias }
        // A nearly neutral sample has no meaningful hue direction. Require
        // a measurable cast in at least half the shadow-bearing sections.
        let biases = shadows.filter { simd_length($0)>0.02 }
        if biases.count>=3 && biases.count*2>=shadows.count && (wave != nil || crop || t.black>0) {
            let typical = Point(percentile(biases.map { $0.x }),percentile(biases.map { $0.y }))
            let amount = simd_length(typical)
            let agreeing = biases.filter { simd_dot($0,typical) > amount * max(0.010,0.55*simd_length($0)) }
            if amount>0.020 && agreeing.count*10>=7*biases.count {
                t.neutralBlacks = min(60,round(28 + 420*amount))
                changes.append("Shadow color")
            }
        }
        if !exposed.isEmpty {
            // Compensate a low white point, but leave low-key shots low-key.
            let correctedWhite = (bright-t.black/100)/max(0.75,1-t.black/100)
            if mid<0.30 && bright<0.86 {
                t.exposure = (min(0.65,log2(0.91/max(0.1,correctedWhite)))*20).rounded()/20
            } else if t.black>0 && correctedWhite<0.87 && bright>0.60 {
                t.exposure = (min(0.38,log2(0.925/max(0.1,correctedWhite)))*20).rounded()/20
            }
            if mid<0.22 { t.shadows = min(38,round((0.25-mid)*180)) }
            if t.localTone>0 { t.shadows = (t.shadows * (1-t.localTone/70)).rounded() }
            if t.black>0 { changes.append("Black point") }
            else if t.exposure+t.shadows>0 { changes.append("Levels") }
            let neutral = exposed.compactMap { $0.cast }
            // Require independent, consistent near-neutral areas. Do not gray-balance a single shot.
            if neutral.count >= 3 && neutral.count*3 >= 2*exposed.count && color>0.045 && color<0.32 {
                func bias(_ v: [Double]) -> Double {
                    let m = percentile(v)
                    guard abs(m)>0.037, v.filter({ abs($0-m)<0.021 }).count*4>=3*v.count else { return 0 }
                    return m
                }
                t.temperature = max(-16,min(16,round(-205*bias(neutral.map { $0.x }))))
                t.tint = max(-16,min(16,round(238*bias(neutral.map { $0.y }))))
                if abs(t.temperature)+abs(t.tint)>0 { changes.append("Color cast") }
            }
        }
        // Change the shot-local correction only where the scan indicates a
        // projected or hazy capture. Clean and neutral presets remain available.
        let colorEvidence = color>0.025 || t.neutralBlacks>0
        if crop || t.black>=3 || (wave != nil && colorEvidence) {
            let liftSpread = max(0,percentile(exposed.map { $0.low },0.85)-floor)
            let depth = 52 + min(24,liftSpread*260) + (wave != nil ? 12:0)
            t.sceneDepth = min(90,depth.rounded())
            if colorEvidence { t.smoothColor = min(84,round(41+min(20,color*95)+(wave != nil ? 19:0))) }
            changes.append("Scene color")
        }
        let framing = preserve ? "Kept your framing." : crop ? "Screen found across multiple sections. Check the \(frame.aspect.rawValue) crop." : "No consistent screen boundary. Kept the full image."
        var metrics = [
            String(format:"Brightness change %.1f%%   ·   Row variation %.1f%%",flicker*100,band*100),
            String(format:"Jitter %.2f grid pixels   ·   Noise %.1f / 255",jitter,noise),
            exposed.isEmpty ? "Limited tonal range. Levels left neutral." : String(format:"Dark and light reference levels %.0f%% – %.0f%%",dark*100,bright*100),
            good.isEmpty ? "Too few comparable frames for motion correction." : "Motion checked in \(good.count) of \(samples.count) sections."
        ]
        if let wave {
            metrics.insert(String(format:"Moving bands near %.1f Hz · %d-frame correction",wave.frequency,wave.period),at:0)
        }
        // Repeated, trackable frames make fusion safer. Strong jitter and
        // cuts lower the vote even when the picture is noisy or soft.
        let stability=percentile(samples.map { Double($0.pairs)/Double(max(1,$0.frames-1)) })
        let need=min(1,max(0,(noise-1.2)/7)+max(0,soft-0.28)*0.8+t.bands/240+t.flicker/300+t.smoothColor/380)
        let temporal = stability<0.4 || need<0.08 ? 0 : (min(82,82*sqrt(need)*stability/(1+jitter*0.5))).rounded()
        if temporal>0 {changes.append("Temporal recovery")}
        return AutoResult(tune:t,aiDetail:aiDetail,temporalRecovery:temporal,aiReason:aiReason,toneReason:toneReason,blackReason:blackReason,frame:frame,sections:samples.count,count:samples.reduce(0){ $0+$1.frames },
                          framing:framing,changes:changes,metrics:metrics)
    }
}
