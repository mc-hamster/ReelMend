// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import VideoToolbox
import CoreImage

typealias Samples = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
typealias Report = @Sendable (Double,String) -> Void

struct Opened: Sendable {
    let movie: Movie
    let pixel: CVReadOnlyPixelBuffer
    let time: Double
}

private struct HelperLaunchError: LocalizedError {
    let reason: String
    var errorDescription: String? {
        "ReelMend couldn’t start its built-in video converter. \(reason)"
    }
}

enum Media {
    static func videoProvider(_ reader: AVAssetReader, _ track: AVAssetTrack) throws -> Samples {
        let out = AVAssetReaderTrackOutput(track:track,outputSettings:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String:true,
            kCVPixelBufferIOSurfacePropertiesKey as String:[:] as [String:Any]])
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { throw Problem("This video cannot be decoded.") }
        return reader.outputProvider(for:out)
    }
    static func frame(_ movie: Movie, at time: Double) async throws -> Opened {
        let asset = movie.asset()
        guard let video = try await asset.loadTracks(withMediaType:.video).first else { throw Problem("No video track.") }
        let reader = try AVAssetReader(asset:asset)
        let frames = try videoProvider(reader,video)
        guard time.isFinite else { throw Problem("Choose a time inside the recording.") }
        let start = max(0,min(time,movie.seconds))
        // Start just before the requested time so the final frame remains accessible.
        reader.timeRange = .init(start:.init(seconds:max(0,start-max(0.12,2/movie.fps)),preferredTimescale:60000),duration:.positiveInfinity)
        try reader.start()
        defer { reader.cancelReading() }
        var last: Opened?
        while let sm = try await frames.next() {
            try Task.checkCancellation()
            if case .pixelBuffer(let pixel) = sm.content {
                let pts = sm.presentationTimeStamp.seconds
                guard pts.isFinite, pts >= 0, pts < movie.seconds else {continue}
                last = Opened(movie:movie,pixel:pixel,time:pts)
                if pts+0.5/movie.fps>=start { break }
            }
        }
        if let error = reader.error {throw error}
        guard let last else { throw Problem("No frame at this position. Try an earlier point.") }
        return last
    }

    // Obtain independent adjacent source frames for a still comparison.
    // The video path uses a streaming, one-frame lookahead instead.
    @concurrent static func context(_ current:Opened, settings:Settings) async throws -> FrameContext {
        var context=FrameContext()
        context.guide=try await ReferenceFeed().guide(settings,at:current.time)
        guard settings.reconstruction.temporal>0 else {return context}
        let movie=current.movie, delta=1/movie.fps
        if current.time>delta*0.65, let prior=try? await frame(movie,at:current.time-delta),
           prior.time<current.time, current.time-prior.time<2.1*delta {
            context.before=prior.pixel
        }
        try Task.checkCancellation()
        if current.time+delta<movie.seconds,let following=try? await frame(movie,at:current.time+delta),
           following.time>current.time,following.time-current.time<2.1*delta {
            context.after=following.pixel
        }
        try Task.checkCancellation()
        return context
    }

    @concurrent static func open(_ url: URL, report: Report) async throws -> Opened {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath:url.path),
              ["mp4","mov","m4v","avi","mkv","webm","mts","m2ts","ts","mpg","mpeg","wmv","3gp","flv","vob","mxf","dv","qt","ogv"].contains(url.pathExtension.lowercased())
        else { throw Problem("Choose a local movie such as MP4, MOV, MKV or AVI.") }
        func load(_ source: URL) async throws -> Opened {
            let movie = try await Movie.inspect(source,original:url)
            return try await frame(movie,at:min(10,movie.seconds*0.25))
        }
        do { return try await load(url) } catch {
            try Task.checkCancellation()
            // A signed nested executable. Never resolve a converter from PATH,
            // a package manager, or the current working directory.
            let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ffmpeg")
            guard FileManager.default.isExecutableFile(atPath:tool.path) else {
                throw Problem("The bundled video converter is missing. Extract a fresh copy of ReelMend from the release ZIP.")
            }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("ReelMend-\(UUID()).mp4")
            for attempt in 0..<3 {
                let copy = attempt < 2
                report(-1,copy ? "Rewrapping with built-in FFmpeg…" : "Converting an unsupported format locally…")
                do {
                    let process = Process()
                    process.executableURL = tool
                    process.environment = ["PATH":"/usr/bin:/bin","LC_ALL":"C","TMPDIR":dest.deletingLastPathComponent().path]
                    let codec = copy ? (attempt == 1 ? ["-c:v","copy","-tag:v","hvc1"] : ["-c:v","copy"]) : ["-vf","pad=ceil(iw/2)*2:ceil(ih/2)*2","-c:v","h264_videotoolbox","-allow_sw","1","-b:v","24M","-pix_fmt","yuv420p"]
                    process.arguments = ["-nostdin","-loglevel","error","-protocol_whitelist","file","-format_whitelist","matroska,webm,avi,mov,mp4,m4a,3gp,3g2,mj2,mpeg,mpegts,asf,flv,mxf,dv,ogg","-i",url.path,
                                         "-map","0:V:0","-map","0:a:0?"]+codec+["-c:a","aac","-b:a","192k","-ac","2","-n",dest.path]
                    process.standardError = FileHandle.nullDevice
                    process.standardOutput = FileHandle.nullDevice
                    do {
                        try process.run()
                    } catch {
                        throw HelperLaunchError(reason:error.localizedDescription)
                    }
                    while process.isRunning {
                        if Task.isCancelled {
                            process.terminate()
                            process.waitUntilExit()
                            throw CancellationError()
                        }
                        try? await Task.sleep(for:.milliseconds(100))
                    }
                    guard process.terminationStatus==0 else { throw Problem("Conversion failed.") }
                    return try await load(dest)
                } catch {
                    try? FileManager.default.removeItem(at:dest)
                    try Task.checkCancellation()
                    if let failure = error as? HelperLaunchError { throw failure }
                }
            }
            throw Problem("Neither macOS nor the built-in converter could open this video. Check the file and free disk space.")
        }
    }
}

struct Stills: Sendable {
    let input: CGImage
    let output: CGImage
    let withoutAI: CGImage
    let referenceMix: Int
    let recoverySupport:SIMD3<Float>
    let strength: Int
    let fast: Bool
}

actor Monitor {
    private var gpu: GPU?
    private var previous: CVReadOnlyPixelBuffer?
    private var original: CGImage?
    private var baseline: (Settings,CGImage,Int,SIMD3<Float>)?
    private var cachedContext:(UUID?,Bool,Bool,FrameContext)?
    func draw(_ frame: Opened, _ settings: Settings) async throws -> Stills {
        try Task.checkCancellation()
        let active=settings.usesRecovery, temporal=settings.reconstruction.temporal>0
        let look=settings.reference?.id
        let context:FrameContext
        if previous === frame.pixel, let cachedContext, cachedContext.0==look,
            cachedContext.1==active && cachedContext.2==temporal {
            context=cachedContext.3
        } else {
            context=try await Media.context(frame,settings:settings)
            try Task.checkCancellation()
            cachedContext=(look,active,temporal,context)
        }
        if gpu == nil { gpu = try GPU() }
        guard let gpu else { throw Problem("No Metal device.") }
        let movie = frame.movie
        func picture(_ settings: Settings, _ context:FrameContext=FrameContext()) throws -> CGImage {
            let size = settings.outputSize(movie.size)
            let pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes:size.attributes)
            return try gpu.still(gpu.render(frame.pixel,movie:movie,settings:settings,pool:pool,temporal:false,time:frame.time,context:context))
        }
        if previous !== frame.pixel {
            original = try picture(.init(tune:Tuning()))
            previous = frame.pixel
            baseline = nil
        }
        guard let original else { throw Problem("No original frame.") }
        // Isolate just the model. The off image has precisely the same crop,
        // level adjustment, denoise and output size as the enabled image.
        var copy = settings
        copy.aiDetail = 0
        copy.aiFast = true
        if baseline?.0 != copy { baseline = (copy,try picture(copy,context),gpu.referenceMix,gpu.recoverySupport) }
        guard let off = baseline?.1 else { throw Problem("Missing AI comparison.") }
        try Task.checkCancellation()
        let on = settings.aiDetail>0 ? try picture(settings,context) : off
        return Stills(input:original,output:on,withoutAI:off,referenceMix:baseline?.2 ?? 0,recoverySupport:baseline?.3 ?? .zero,strength:Int(settings.aiDetail),fast:settings.aiFast)
    }
}

struct Export: Sendable {
    let movie: Movie
    let settings: Settings
    var start = 0.0
    var length: Double? = nil
    var requireHardware = false

    var size: Size { settings.outputSize(movie.size) }
    var bitRate: Int {
        let base = Double(size.w*size.h)*min(max(movie.fps,24),60)
        return min(140_000_000,max(2_500_000,Int(base*(settings.codec == .h264 ? 0.29:(settings.codec == .main10 ? 0.25:0.19)))))
    }
    // Decoding, Core ML, Metal waits and output finalization all belong to
    // the worker. The main actor supplies a value snapshot and receives progress.
    @concurrent func write(to dest: URL, report: Report) async throws -> Int {
        let fm = FileManager.default
        let real = dest.resolvingSymlinksInPath().standardizedFileURL
        guard dest.isFileURL, real != movie.original.resolvingSymlinksInPath().standardizedFileURL,
              real != movie.url.resolvingSymlinksInPath().standardizedFileURL else {
            throw Problem("Choose a different filename to preserve the source.")
        }
        guard !fm.fileExists(atPath:dest.path) else { throw Problem("Choose an unused filename. Existing files are protected.") }
        guard settings.frame.valid, size.w<=8192, size.h<=8192,
              settings.codec != .h264 || max(size.w,size.h)<=4096 else {
            throw Problem("This output is too large. Use HEVC or turn off 2× scaling.")
        }
        let partial = dest.deletingLastPathComponent().appendingPathComponent(".ReelMend-\(UUID()).mp4")
        defer { try? fm.removeItem(at:partial) }
        let activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],reason:"Restoring local video")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let asset = movie.asset()
        guard let track = try await asset.loadTracks(withMediaType:.video).first else { throw Problem("Video track unavailable.") }
        let audio = settings.includeSound ? try await asset.loadTracks(withMediaType:.audio).first : nil
        let reader = try AVAssetReader(asset:asset)
        let frames = try Media.videoProvider(reader,track)
        let end = length == nil && audio != nil ? max(movie.seconds,movie.audioEnd) : movie.seconds
        let duration = min(length ?? end, end-start)
        guard start.isFinite, start >= 0, duration.isFinite, duration > 0 else {
            throw Problem("Choose a time inside the recording.")
        }
        let begin = CMTime(seconds:start,preferredTimescale:60000)
        let range = CMTimeRange(start:begin,duration:.init(seconds:duration,preferredTimescale:60000))
        reader.timeRange = range
        let writer = try AVAssetWriter(outputURL:partial,fileType:.mp4)
        let spec = requireHardware ? kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder
        var options: [String:Any] = [
            AVVideoCodecKey:settings.codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoWidthKey:size.w,AVVideoHeightKey:size.h,
            AVVideoEncoderSpecificationKey:[spec as String:true],
            AVVideoColorPropertiesKey:[AVVideoColorPrimariesKey:AVVideoColorPrimaries_ITU_R_709_2,
                 AVVideoTransferFunctionKey:AVVideoTransferFunction_ITU_R_709_2,AVVideoYCbCrMatrixKey:AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:bitRate, AVVideoExpectedSourceFrameRateKey:movie.fps,
                    AVVideoMaxKeyFrameIntervalDurationKey:2.0,AVVideoAllowFrameReorderingKey:false]]
        var attributes=size.attributes
        if settings.codec == .main10 {
            var properties=options[AVVideoCompressionPropertiesKey] as? [String:Any] ?? [:]
            properties[AVVideoProfileLevelKey]=kVTProfileLevel_HEVC_Main10_AutoLevel
            options[AVVideoCompressionPropertiesKey]=properties
            attributes.pixelFormatType = .init(rawValue:kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        }
        guard writer.canApply(outputSettings:options,forMediaType:.video) else { throw Problem("Unsupported output size or encoder.") }
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:options)
        input.mediaTimeScale = 60000
        guard writer.canAdd(input) else { throw Problem("Unable to add the video track.") }
        let video = writer.inputPixelBufferReceiver(for:input,pixelBufferAttributes:attributes)
        var sound: Samples?
        var sink: AVAssetWriterInput.SampleBufferReceiver?
        if let audio {
            let source: AVAssetReaderTrackOutput
            let encode: AVAssetWriterInput
            if let format = try await audio.load(.formatDescriptions).first,
               CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC {
                // Avoid another audio generation and keep timing gaps in an existing AAC track.
                source = AVAssetReaderTrackOutput(track:audio,outputSettings:nil)
                encode = AVAssetWriterInput(mediaType:.audio,outputSettings:nil,sourceFormatHint:format)
            } else {
                source = AVAssetReaderTrackOutput(track:audio,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM])
                encode = AVAssetWriterInput(mediaType:.audio,outputSettings:[
                    AVFormatIDKey:kAudioFormatMPEG4AAC,AVNumberOfChannelsKey:2,AVSampleRateKey:48000,AVEncoderBitRateKey:192000])
            }
            guard reader.canAdd(source),writer.canAdd(encode) else { throw Problem("Audio not supported. Try turning off audio.") }
            sound = reader.outputProvider(for:source)
            sink = writer.inputReceiver(for:encode)
        }
        let gpu = try GPU()
        try Task.checkCancellation()
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        try writer.start()
        writer.startSession(atSourceTime:begin)
        do {
            let audioSource = sound, audioSink = sink
            async let audioTask: Void = Self.copyAudio(audioSource,audioSink)
            let count = try await process(frames,video,gpu,range,report)
            try await audioTask
            try Task.checkCancellation()
            if let e = reader.error { throw e }
            guard count > 0 else { throw Problem("No frames in the selected range.") }
            writer.endSession(atSourceTime:range.end)
            report(0.998,"Finishing MP4…")
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? Problem("Encoder could not finish. Check available storage.") }
            try Task.checkCancellation()
            try fm.moveItem(at:partial,to:dest)
            return count
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    private static func copyAudio(_ source: sending Samples?, _ dest: sending AVAssetWriterInput.SampleBufferReceiver?) async throws {
        guard let source,let dest else { return }
        defer { dest.finish() }
        while let sample = try await source.next() {
            try Task.checkCancellation()
            try await dest.append(sample)
        }
    }
    private func process(_ frames: Samples, _ dest: AVAssetWriterInput.PixelBufferReceiver, _ gpu: GPU,
                         _ range: CMTimeRange, _ report: Report) async throws -> Int {
        defer { dest.finish() }
        guard let pool = dest.pixelBufferPool else { throw Problem("Video encoder did not provide a pixel buffer pool.") }
        var count = 0, previous = CMTime.invalid
        let startTime = ProcessInfo.processInfo.systemUptime
        var last = 0.0
        let feed=ReferenceFeed()
        let temporal=settings.reconstruction.temporal>0
        var prior:CVReadOnlyPixelBuffer?
        var pending=try await frames.next()
        while let sample=pending {
            try Task.checkCancellation()
            pending=try await frames.next()
            guard case .pixelBuffer(let pixel) = sample.content else { continue }
            let time = sample.presentationTimeStamp
            guard time.isNumeric, time.seconds.isFinite, !previous.isValid || time>previous else { continue }
            var context=FrameContext()
            if temporal {
                let maxGap=2.1/movie.fps
                if previous.isValid && (time-previous).seconds<maxGap { context.before=prior }
                if let pending,case .pixelBuffer(let p)=pending.content,
                   pending.presentationTimeStamp>time && (pending.presentationTimeStamp-time).seconds<maxGap {
                    context.after=p
                }
                prior=pixel
            }
            context.guide=try await feed.guide(settings,at:time.seconds)
            let restored = try autoreleasepool {
                try gpu.render(pixel,movie:movie,settings:settings,pool:pool,time:time.seconds,context:context)
            }
            try Task.checkCancellation()
            try await dest.append(restored,with:time)
            previous = time
            count += 1
            let elapsed = ProcessInfo.processInfo.systemUptime-startTime
            if elapsed-last>0.25 {
                last = elapsed
                let fraction = min(0.995,max(0,(time-range.start).seconds/range.duration.seconds))
                let eta = fraction>0.0001 ? "   ·   \(clockString(elapsed*(1-fraction)/fraction)) remaining" : ""
                report(fraction,String(format:"%.1f fps   ·   %d frames",Double(count)/elapsed,count)+eta)
            }
        }
        return count
    }
}
