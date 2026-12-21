// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AVFoundation
import simd

struct Problem: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Size: Equatable, Sendable {
    let w: Int
    let h: Int
    var label: String { "\(w) × \(h)" }
    var ratio: Double { Double(w) / Double(h) }
    var attributes: CVPixelBufferCreationAttributes {
        var attrs = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                  size: .init(width: w, height: h), compatibility: [.metalTexture])
        attrs.backing = .ioSurface
        return attrs
    }
}

enum Aspect: String, CaseIterable, Identifiable {
    case source = "Source", wide = "16:9", flat = "1.85:1", scope = "2.39:1", classic = "4:3", square = "1:1"
    var id: Self { self }
    func value(_ size: Size) -> Double {
        switch self {
        case .source: size.ratio
        case .wide: 16.0 / 9
        case .flat: 1.85
        case .scope: 2.39
        case .classic: 4.0 / 3
        case .square: 1
        }
    }
}
enum Recipe: String, CaseIterable, Identifiable {
    case theatre = "Theater", low = "Low light", mild = "Gentle", neutral = "Neutral"
    var id: Self { self }
    var tuning: Tuning {
        switch self {
        case .theatre: Tuning(flicker: 73, bands: 20, noise: 42, sharp: 32, shadows: 8, contrast: 27, saturation: 13, black: 4)
        case .low: Tuning(flicker: 42, bands: 0, noise: 68, sharp: 20, shadows: 48, contrast: 8, saturation: 5)
        case .mild: Tuning(flicker: 25, bands: 0, noise: 22, sharp: 17, shadows: 5, contrast: 6, saturation: 3)
        case .neutral: Tuning()
        }
    }
}
struct Tuning: Equatable, Sendable {
    var flicker = 0.0, bands = 0.0, noise = 0.0, sharp = 0.0, shadows = 0.0
    var contrast = 0.0, saturation = 0.0, exposure = 0.0, temperature = 0.0, tint = 0.0
    var steady = 0.0, black = 0.0
    var bandPeriod = 0
    var localTone = 0.0
    var neutralBlacks = 0.0
    var sceneDepth = 0.0, smoothColor = 0.0
}

typealias Point = SIMD2<Double>
struct Frame: Equatable, Sendable {
    // Clockwise, normalized to the displayed image with a top-left origin.
    var corners: [Point] = [[0,0],[1,0],[1,1],[0,1]]
    var aspect = Aspect.source
    var valid: Bool {
        for n in 0..<4 {
            let a = corners[n], b = corners[(n+1)%4], c = corners[(n+2)%4]
            let u = b-a, v = c-b
            if u.x*v.y-u.y*v.x < 0.015 { return false }
        }
        return true
    }
    func transform(orientation m: simd_float3x3) -> simd_float3x3 {
        // Unit rectangle to a convex quadrilateral by inverse projective sampling.
        let a = corners[0], b = corners[1], c = corners[2], d = corners[3]
        let v = b-c, w = d-c, z = a-b+c-d
        let det = v.x*w.y-w.x*v.y
        let p = (z.x*w.y-w.x*z.y)/det
        let q = (v.x*z.y-z.x*v.y)/det
        let x = b-a+p*b, y = d-a+q*d
        return m * simd_float3x3(columns: (.init(Float(x.x), Float(x.y), Float(p)),
                                          .init(Float(y.x), Float(y.y), Float(q)),
                                          .init(Float(a.x), Float(a.y), 1)))
    }
}
enum Codec: String, CaseIterable, Identifiable {
    case h264 = "H.264", hevc = "HEVC", main10 = "HEVC 10-bit"
    var id: Self { self }
}
struct Settings: Equatable, Sendable {
    var tune = Recipe.theatre.tuning
    var frame = Frame()
    var codec = Codec.main10
    var upscale = false
    var includeSound = true
    var aiDetail = 0.0
    var aiFast = true
    var reference: ReferenceLook?
    var useReference = true
    var reconstruction = ReconstructionLevels()
    var referenceStrength:Double {
        get { reconstruction.color }
        set { reconstruction.color = newValue }
    }
    var extendReference = false
    func outputSize(_ input: Size) -> Size {
        let ratio = frame.aspect.value(input)
        let scale = upscale ? 2.0 : 1.0
        let w = min(Double(input.w), Double(input.h)*ratio)*scale
        func even(_ x: Double) -> Int { max(2, Int((x/2).rounded())*2) }
        return Size(w: even(w), h: even(w/ratio))
    }
}

struct Movie: Sendable {
    let original: URL
    let url: URL
    let size: Size
    // The viewer and Auto use the picture timeline. An audio tail is retained
    // separately so a full export can include it without seeking past the film.
    let seconds: Double
    let audioEnd: Double
    let fps: Double
    let orientation: simd_float3x3
    let audio: Bool
    let hdr: Bool
    var temporary: Bool { original != url }
    func asset() -> AVURLAsset { Self.localAsset(url) }
    static func localAsset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }
    // Fragmented MP4s can overstate both asset and track duration. Cursor
    // timestamps are in media time, so apply the edit mapping before comparing.
    // Treat unsupported cursors and ambiguous edits as missing evidence.
    private static func mediaEnd(_ track: AVAssetTrack, assetEnd: Double) async throws -> Double {
        let range = try await track.load(.timeRange)
        let reported = range.end.seconds
        let limit = reported.isFinite && reported > 0 ? min(assetEnd,reported) : assetEnd
        guard let segments = try? await track.load(.segments) else { return limit }
        let edits = segments.filter { !$0.isEmpty }
        guard edits.count == 1, let mapping = edits.first?.timeMapping,
              mapping.source.duration.isNumeric, mapping.source.duration.seconds > 0,
              mapping.target.duration.isNumeric, mapping.target.duration.seconds > 0,
              let cursor = track.makeSampleCursorAtLastSampleInDecodeOrder() else { return limit }
        // The last decoded sample need not be the last displayed sample (B frames).
        let bound: Int64 = 1024
        guard cursor.stepInPresentationOrder(byCount:bound) < bound else { return limit }
        let pts = cursor.presentationTimeStamp, duration = cursor.currentSampleDuration
        guard pts.isNumeric, duration.isNumeric, duration.seconds > 0,
              pts >= mapping.source.start, pts < mapping.source.end else { return limit }
        let end = CMTimeMapTimeFromRangeToRange(pts+duration,fromRange:mapping.source,toRange:mapping.target).seconds
        // Leave sub-frame rounding, valid edit trims and normal padding alone.
        guard end.isFinite, end > 0, end < limit - max(0.05, duration.seconds*2) else { return limit }
        return end
    }

    @concurrent static func inspect(_ url: URL, original: URL? = nil) async throws -> Movie {
        guard url.isFileURL else { throw Problem("Choose a local video file.") }
        let a = localAsset(url)
        guard let track = try await a.loadTracks(withMediaType: .video).first else {
            throw Problem("No readable video track.")
        }
        let (natural, tx, rate, descriptions) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
        let duration = try await a.load(.duration).seconds
        let rect = CGRect(origin: .zero, size: natural).applying(tx).standardized
        guard duration.isFinite, duration > 0, rect.width >= 16, rect.height >= 16,
              rect.width <= 8192, rect.height <= 8192 else { throw Problem("This clip has invalid dimensions or duration.") }
        func encoded(_ x: Double, _ y: Double) -> SIMD3<Float> {
            let p = CGPoint(x: rect.minX+x*rect.width, y: rect.minY+y*rect.height).applying(tx.inverted())
            return .init(Float(p.x/natural.width), Float(p.y/natural.height), 1)
        }
        let corner = encoded(0,0)
        let orientation = simd_float3x3(columns: (encoded(1,0)-corner, encoded(0,1)-corner, corner))
        let pictureEnd = try await mediaEnd(track,assetEnd:duration)
        var fps = rate.isFinite && rate > 0 ? Double(rate) : 30
        // Some readers derive nominal FPS using the overstated track length.
        // Correct it only when the independent frame interval confirms the ratio.
        if pictureEnd < duration, let range = try? await track.load(.timeRange),
           range.start == .zero, range.duration.seconds > pictureEnd + 0.05,
           let tick = try? await track.load(.minFrameDuration), tick.isNumeric, tick.seconds > 0 {
            let corrected = fps * range.duration.seconds / pictureEnd
            if abs(corrected * tick.seconds - 1) < 0.001 { fps = 1 / tick.seconds }
        }
        let audio = try await a.loadTracks(withMediaType: .audio).first
        var audioEnd = 0.0
        if let audio {
            audioEnd = (try? await mediaEnd(audio,assetEnd:duration)) ?? duration
        }
        try Task.checkCancellation()
        let hdr = descriptions.contains {
            let tr = CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            return tr == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String || tr == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
        }
        return Movie(original: original ?? url, url: url, size: .init(w: Int(rect.width.rounded()),h: Int(rect.height.rounded())),
                     seconds: pictureEnd, audioEnd: audioEnd, fps: fps, orientation: orientation, audio: audio != nil, hdr: hdr)
    }
}
func clockString(_ t: Double) -> String {
    guard t.isFinite, t>=0, t<Double(Int.max) else {return "00:00:00"}
    let n = Int(t)
    return String(format:"%02d:%02d:%02d",n/3600,n/60%60,n%60)
}
