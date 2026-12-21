// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Vision
import Observation
import simd

enum Mode: String, Identifiable, CaseIterable {
    case original = "Original", split = "Compare", result = "Restored", ai = "AI split", corners = "Frame"
    var id: Self { self }
}
struct Playback: Identifiable {
    let url: URL
    let offURL: URL?
    let strength: Int
    let fast: Bool
    var exported = false
    let id = UUID()
}

@MainActor @Observable
final class Studio {
    var frame: Opened?
    var stills: Stills?
    var settings = Settings() {
        didSet {
            guard settings != oldValue else { return }
            // A saved file describes its exact render settings. A seek or a
            // comparison-mode change never goes through this observer.
            if saved != nil {
                saved = nil
                if message == "Export complete" { message = "" }
            }
            if !guided && work != .opening && work != .analysis && movie != nil {
                hasManualEdits = true
                choosingReference = false
            }
        }
    }
    private var hasManualEdits = false
    var canKeepSettings: Bool { hasManualEdits || analysis != nil || matched != nil }
    var displayedTime: Double { frame?.time ?? time }
    var time = 0.0
    var mode = Mode.split
    var wipe = 0.49
    enum Work { case opening, analysis, preview, export, framing }
    var guided = true
    var choosingReference = true
    private(set) var work: Work?
    private(set) var canceling = false
    private(set) var outputURL: URL?
    var exporting: Bool { work == .export }
    var viewerLocked: Bool { busy && !exporting }
    var wizardProgress: Bool { guided && (work == .opening || work == .analysis || exporting) }
    var canRender: Bool { movie != nil && !busy && playback == nil && (!guided || !choosingReference) }
    var job: Task<Void,Never>?
    var progress = -1.0
    var status = ""
    var action = ""
    var error: String?
    var message = ""
    var saved: URL?
    var playback: Playback?
    var guide = false
    var matched: MatchReport?
    var showMatches = false
    var excluded = Set<UUID>()
    private var matcher = ReferenceMatcher()
    var referenceCount: Int { max(0,(matched?.matches.count ?? 0)-excluded.count) }
    var referenceReady: Bool { matched != nil && settings.reference != nil }

    var analysis: AutoResult?
    var reviewing = false
    private struct AutoSnapshot {
        let settings: Settings
        let report: MatchReport?
        let excluded: Set<UUID>
        let analysis: AutoResult?
        let mode: Mode
        let wipe: Double
    }
    private var beforeAuto: AutoSnapshot?
    var canUndoAuto: Bool { beforeAuto != nil }
    private func snapshot() -> AutoSnapshot {
        AutoSnapshot(settings:settings,report:matched,excluded:excluded,analysis:analysis,mode:mode,wipe:wipe)
    }
    var autoApplied: Bool {
        guard let analysis else { return false }
        let levels = settings.reference?.profile.levels(temporal:analysis.temporalRecovery) ?? .init(temporal:analysis.temporalRecovery)
        return settings.tune == analysis.tune && settings.frame == analysis.frame && settings.aiDetail == analysis.aiDetail && settings.reconstruction == levels
    }
    var drawing = false
    var seeking = false
    var drag = false
    private var previewURLs: [URL] = []
    private var jobID = UUID()
    private var monitor = Monitor()
    private var session = UUID()
    private var seekingTask: Task<Void,Never>?
    private var drawingTask: Task<Void,Never>?
    var busy: Bool { job != nil }
    var movie: Movie? { frame?.movie }
    var suggestedName: String {
        let stem = movie?.original.deletingPathExtension().lastPathComponent ?? "Movie"
        return stem+" - Restored.mp4"
    }
    var previewLength: Double { min(movie?.seconds ?? 0,settings.aiDetail>0 ? 2:6) }
    var previewStart: Double { min(time,max(0,(movie?.seconds ?? 0)-previewLength)) }
    func panel() {
        guard !busy, playback == nil else { return }
        let p = NSOpenPanel()
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.message = "Choose a local video to restore."
        p.allowedContentTypes = [.movie,.video]+["mkv","webm","avi","wmv","m2ts","mts","ts","mpg","vob","flv","mxf","ogv","dv","mpeg"].compactMap { UTType(filenameExtension:$0) }
        if p.runModal() == .OK,let url = p.url { open(url) }
    }
    func savePanel() {
        guard canRender, let movie else { return }
        let p = NSSavePanel()
        p.nameFieldStringValue = suggestedName
        p.allowedContentTypes = [.mpeg4Movie]
        p.canCreateDirectories = true
        p.message = "Choose a new filename. ReelMend keeps existing files intact."
        if !movie.original.path.hasPrefix(Bundle.main.bundlePath) { p.directoryURL = movie.original.deletingLastPathComponent() }
        if p.runModal() == .OK, let url = p.url { export(to:url) }
    }
    func cancel() {
        guard let job, !canceling else {return}
        canceling = true
        status = "Canceling…"
        job.cancel()
    }

    func showExport(play: Bool) {
        guard !busy, playback == nil, let saved else {return}
        guard FileManager.default.isReadableFile(atPath:saved.path) else {
            self.saved = nil
            message = ""
            error = "The exported movie was moved or is no longer readable."
            return
        }
        if play {
            playback = Playback(url:saved,offURL:nil,strength:0,fast:false,exported:true)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([saved])
        }
    }
    func startOver() {
        guard !busy, playback == nil else {return}
        removeTemporary()
        matcher = ReferenceMatcher()
        frame = nil
        stills = nil
        time = 0
        guide = false
        reviewing = false
        saved = nil
        error = nil
        hasManualEdits = false
        choosingReference = true
        guided = true
        reset()
    }
    func switchWorkspace() {
        guard !viewerLocked, playback == nil else {return}
        if !guided {
            if movie == nil { choosingReference = true }
            else if canKeepSettings || saved != nil || exporting { choosingReference = false }
            if mode == .corners { mode = .result }
        }
        guided.toggle()
    }
    func acceptDrop(_ urls:[URL]) -> Bool {
        guard !busy, playback == nil, let first=urls.first, urls.allSatisfy({$0.isFileURL}) else {return false}
        if guided, movie != nil, choosingReference {
            matchReference(urls,fromWizard:true)
        } else { open(first) }
        return true
    }
    private func run(_ kind: Work, _ label: String, destination: URL? = nil, _ body: @escaping @MainActor (@escaping Report) async throws -> Void) {
        guard !busy else { return }
        let id = UUID()
        jobID = id
        work = kind
        outputURL = destination
        canceling = false
        action = label
        progress = -1
        status = "Preparing…"
        message = ""
        error = nil
        let report: Report = { [weak self] value, detail in
            Task { @MainActor in
                guard let self, self.jobID == id, self.busy, !self.canceling else { return }
                self.progress = value.isFinite && value >= 0 ? min(1,value) : -1
                self.status = detail
            }
        }
        job = Task {
            defer {
                // Invalidate queued progress before publishing an idle workspace.
                self.jobID = UUID()
                self.outputURL = nil
                self.work = nil
                self.canceling = false
                self.job = nil
            }
            do { try await body(report) }
            catch {
                if Task.isCancelled || error is CancellationError { self.message = "Canceled" }
                else { self.error = error.localizedDescription }
            }
        }
    }
    // Optional local launch workflow for repeatable comparisons on a Mac.
    private var handledLaunch = false
    func openArguments(_ args:[String]) async {
        guard !handledLaunch, !busy, movie == nil, args.count == 5,
              args[1] == "--source", args[3] == "--reference",
              args[2].hasPrefix("/"), args[4].hasPrefix("/") else { return }
        handledLaunch = true
        let source = URL(fileURLWithPath:args[2])
        open(source)
        await job?.value
        guard movie?.original == source, error == nil, !Task.isCancelled else { return }
        matchReference([URL(fileURLWithPath:args[4])],fromWizard:true)
    }
    func open(_ url: URL) {
        guard !busy,playback == nil else { return }
        run(.opening,"Opening video") { report in
            let new = try await Media.open(url,report:report)
            if Task.isCancelled {
                if new.movie.temporary { try? FileManager.default.removeItem(at:new.movie.url) }
                throw CancellationError()
            }
            self.removeTemporary()
            self.matcher=ReferenceMatcher()
            self.matched=nil
            self.excluded=[]
            self.showMatches=false
            self.analysis = nil
            self.beforeAuto = nil
            self.reviewing = false
            self.saved = nil
            self.hasManualEdits = false
            self.choosingReference = true
            self.frame = new
            self.settings = Settings()
            self.mode = .split
            self.wipe = 0.49
            self.time = new.time
            self.stills = nil
            self.seeking = false
            self.redraw()
        }
    }
    func referencePanel() {
        guard !busy,movie != nil,playback == nil else {return}
        let panel=NSOpenPanel()
        panel.title="Match color reference"
        panel.message="Choose a local trailer, clip, or stills. ReelMend will find corresponding frames automatically. A new selection replaces the current set only if a match passes verification."
        panel.allowsMultipleSelection=true
        panel.canChooseDirectories=false
        panel.allowedContentTypes=[.movie,.video,.image]+["webm","mkv","avi","ts","m2ts","wmv"].compactMap {UTType(filenameExtension:$0)}
        panel.prompt="Match automatically"
        if panel.runModal() == .OK { matchReference(panel.urls,fromWizard:guided) }
    }

    func matchReference(_ urls:[URL],fromWizard:Bool=false) {
        guard let movie,!busy,playback==nil,!urls.isEmpty else { return }
        let previous=snapshot()
        let original=previous.settings
        let shouldAnalyze = (fromWizard && !autoApplied) || (analysis==nil && original.tune==Recipe.theatre.tuning && original.frame==Frame() && original.aiDetail==0)
        run(.analysis,"Matching reference") { report in
            var base=original
            base.reference=nil
            var auto:AutoResult?
            if shouldAnalyze {
                auto=try await AutoAnalyzer.scan(movie,framing:base.frame) { f,txt in report(0.05*f,txt) }
                if let auto { base=auto.applying(to:base) }
            }
            let result=try await self.matcher.match(movie:movie,settings:base,references:urls) { f,txt in
                report(shouldAnalyze ? 0.05+0.95*f:f,txt)
            }
            try Task.checkCancellation()
            guard let look=result.look() else {
                throw Problem("No reliable matching frames were found. The reference may have different scenes, framing, or too little detail. Your previous settings are unchanged.")
            }
            if let auto {
                self.beforeAuto=previous
                self.analysis=auto
            }
            base.reference=look
            base.useReference=true
            let temporal = auto?.temporalRecovery ?? self.analysis?.temporalRecovery ?? original.reconstruction.temporal
            base.reconstruction=look.profile.levels(temporal:temporal)
            base.extendReference=look.common != nil
            self.excluded=[]
            self.matched=result
            self.settings=base
            self.mode = .result
            self.message=String(format:"%d pairs · Up to %.1f s of aligned reference coverage",result.matches.count,look.eligibleSeconds)
            if let pair=result.matches.max(by:{$0.similarity<$1.similarity}) {
                self.seek(pair.sourceTime)
            }
            self.choosingReference = false
            self.saved = nil
            self.showMatches = !fromWizard
        }
    }
    func togglePair(_ pair:MatchedPair) {
        guard let matched else {return}
        if excluded.contains(pair.id) { excluded.remove(pair.id) } else { excluded.insert(pair.id) }
        let automatic = settings.reference?.profile.levels(temporal:settings.reconstruction.temporal)
        let reapply = automatic == nil || settings.reconstruction == automatic
        settings.reference=matched.look(excluding:excluded)
        if let look=settings.reference,reapply {
            settings.reconstruction=look.profile.levels(temporal:settings.reconstruction.temporal)
        }
        if settings.reference?.common==nil {settings.extendReference=false}
        message="\(referenceCount) reference pairs enabled"
    }
    func removeReference() {
        matched=nil
        showMatches=false
        excluded=[]
        settings.reference=nil
        settings.reconstruction = .init(temporal:settings.reconstruction.temporal)
        settings.useReference=true
        settings.extendReference=false
        message="Reference removed"
    }
    func checkFraming() {
        if let matched, matched.framing != settings.frame {
            removeReference()
            message="Frame changed. Match the reference again for this crop."
        }
    }
    func analyze(withoutReference:Bool=false) {
        guard let movie, !busy, playback == nil else { return }
        let previous = snapshot()
        let original = previous.settings
        // A second scan can re-evaluate an automatic crop. Respect manual framing edits.
        let existingFrame = analysis?.frame == settings.frame ? beforeAuto?.settings.frame ?? settings.frame : settings.frame
        run(.analysis,"Analyzing footage") { report in
            let result = try await AutoAnalyzer.scan(movie,framing:existingFrame,report:report)
            try Task.checkCancellation()
            if !self.autoApplied || (withoutReference && self.matched != nil) {
                self.beforeAuto = previous
            }
            self.analysis = result
            self.settings = result.applying(to:original)
            if withoutReference { self.removeReference() }
            self.choosingReference = false
            self.saved = nil
            // Auto should show all of its changes. AI split isolates texture only.
            self.mode = result.frame == Frame() ? .split : .result
            self.wipe = 0.5
            self.message = "Auto · Scene depth \(Int(result.tune.sceneDepth)) · Smooth color \(Int(result.tune.smoothColor)) · AI detail \(Int(result.aiDetail))"
        }
    }
    func undoAuto() {
        guard !busy, let previous = beforeAuto else { return }
        // The report, selection and fitted look form one reversible change.
        // Keep independently chosen encoding and model sampling preferences.
        var restored = previous.settings
        restored.codec = settings.codec
        restored.upscale = settings.upscale
        restored.includeSound = settings.includeSound
        restored.aiFast = settings.aiFast
        matched = previous.report
        excluded = previous.excluded
        showMatches = false
        settings = restored
        mode = previous.mode
        wipe = previous.wipe
        beforeAuto = nil
        analysis = previous.analysis
        message = "Restored your settings from before Auto."
    }
    func reset() {
        removeReference()
        settings = Settings()
        beforeAuto = nil
        analysis = nil
        message = ""
    }
    func redraw() {
        // An in-flight seek renders its own frame with the newest settings.
        guard let frame, !seeking else { return }
        drawingTask?.cancel()
        drawing = true
        let options = settings, token = session, monitor = self.monitor
        drawingTask = Task {
            defer { if !Task.isCancelled { drawing = false } }
            do {
                try await Task.sleep(for:.milliseconds(45))
                let images = try await monitor.draw(frame,options)
                try Task.checkCancellation()
                guard session == token else { return }
                stills = images
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
    func jump(to text: String) {
        let fields = text.trimmingCharacters(in:.whitespacesAndNewlines).split(separator:":",omittingEmptySubsequences:false)
        let values = fields.compactMap { Int($0) }
        guard let movie, !fields.isEmpty, fields.count<=3, fields.count==values.count,
              values.allSatisfy({ (0..<10000000).contains($0) }),values.dropFirst().allSatisfy({ $0<60 }) else {
            error = "Enter a time as hours, minutes and seconds, for example 01:42:22."
            return
        }
        let time = values.reduce(0.0) { $0*60+Double($1) }
        guard time<movie.seconds else { error = "Choose a time inside the video."; return }
        seek(time)
    }
    func seek(_ at: Double) {
        guard let movie else { return }
        guard at.isFinite else {return}
        let at = max(0,min(movie.seconds,at))
        let token = session, monitor = self.monitor
        time = at  // pending slider position, separate from the displayed timecode
        seekingTask?.cancel()
        drawingTask?.cancel()
        drawing = false
        seeking = true
        seekingTask = Task {
            do {
                try await Task.sleep(for:.milliseconds(80))
                let next = try await Media.frame(movie,at:at)
                while true {
                    try Task.checkCancellation()
                    let options = settings
                    let images = try await monitor.draw(next,options)
                    try Task.checkCancellation()
                    guard session == token else { return }
                    guard settings == options else { continue }
                    // Commit the image, decoded frame and timestamp together.
                    frame = next
                    stills = images
                    time = next.time
                    seeking = false
                    return
                }
            } catch {
                guard !Task.isCancelled, session == token else { return }
                time = displayedTime
                seeking = false
                self.error = error.localizedDescription
                redraw()
            }
        }
    }
    // One fixed calibration for the entire movie prevents frame-by-frame exposure pumping.
    func setLevels() {
        guard let image = stills?.input else { return }
        let w = 256, h = 144
        guard let color = CGColorSpace(name:CGColorSpace.coreMedia709),
              let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
                                  space:color,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return }
        ctx.interpolationQuality = .high
        ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        let ptr = data.assumingMemoryBound(to:UInt8.self)
        let transform = settings.frame.transform(orientation:matrix_identity_float3x3)
        var samples = [Double]()
        for y in 6..<h-6 {
            for x in 8..<w-8 {
                let v = transform*SIMD3(Float(x)/Float(w),Float(y)/Float(h),1)
                let i = max(0,min(w-1,Int(v.x/v.z*Float(w))))
                let j = max(0,min(h-1,Int(v.y/v.z*Float(h))))
                let k = 4*(j*w+i)
                let luma = (0.2126*Double(ptr[k])+0.7152*Double(ptr[k+1])+0.0722*Double(ptr[k+2]))/255
                if luma > 0.015 { samples.append(luma) }
            }
        }
        samples.sort()
        guard samples.count>3000 else { message = "Choose a brighter frame for setting levels."; return }
        let low = samples[samples.count/100], high = samples[samples.count*995/1000]
        guard high-low>0.22 else { message = "Choose a frame with more light and dark detail."; return }
        let black = min(0.21,max(0,low*0.88-0.012))
        let white = (high-black)/(1-black)
        settings.tune.black = (black*100).rounded()
        settings.tune.exposure = (20*min(0.55,max(-0.05,log2(0.95/white)))).rounded()/20
        if mode == .original || mode == .corners { mode = .result }
        message = "Levels set from this frame. Check shadows and highlights in other shots."
    }
    func detect() {
        guard let input = stills?.input else { return }
        mode = .corners
        run(.framing,"Finding the screen") { _ in
            let chosen = try await ScreenFinder.find(input, aspect:self.settings.frame.aspect)
            if let chosen { self.settings.frame = chosen; self.message = "Check all four corners before applying." }
            else { self.message = "No clear screen found. Drag the four handles to set it manually." }
        }
    }
    func export(to url: URL? = nil) {
        guard let movie, !busy, playback == nil else { return }
        let sample = url == nil
        let destination = url ?? FileManager.default.temporaryDirectory.appendingPathComponent("ReelMend-\(UUID()).mp4")
        let snapshot = settings
        let renderer = Export(movie:movie,settings:snapshot,start:sample ? previewStart:0,length:sample ? previewLength:nil)
        if mode == .corners { mode = .result }
        if !sample {saved=nil}
        run(sample ? .preview : .export, sample ? "Rendering preview":"Exporting", destination:url) { report in
            if sample {
                let compare = snapshot.aiDetail>0
                var offURL: URL?
                do {
                    _ = try await renderer.write(to:destination) { f,text in
                        report(compare ? f*0.94:f,text)
                    }
                    if compare {
                        try Task.checkCancellation()
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReelMend-\(UUID()).mp4")
                        offURL = url
                        var off = snapshot
                        off.aiDetail = 0
                        let reference = Export(movie:movie,settings:off,start:renderer.start,length:renderer.length)
                        report(0.94,"Preparing AI comparison…")
                        _ = try await reference.write(to:url) { f,_ in
                            report(0.94+0.06*f,"Preparing AI comparison…")
                        }
                    }
                    try Task.checkCancellation()
                    self.previewURLs = [destination,offURL].compactMap { $0 }
                    self.playback = Playback(url:destination,offURL:offURL,strength:Int(snapshot.aiDetail),fast:snapshot.aiFast)
                } catch {
                    try? FileManager.default.removeItem(at:destination)
                    if let offURL { try? FileManager.default.removeItem(at:offURL) }
                    throw error
                }
            } else {
                _ = try await renderer.write(to:destination,report:report)
                // The writer has completed and moved the finished file. Never
                // discard a completed export if Cancel arrived during the move.
                self.choosingReference = false
                if self.settings == snapshot {
                    self.message = "Export complete"
                    self.saved = destination
                } else {
                    self.message = "Saved the earlier settings to " + destination.lastPathComponent
                }
            }
        }
    }
    func clearPreview() {
        for previewURL in previewURLs { try? FileManager.default.removeItem(at:previewURL) }
        previewURLs = []
    }
    func removeTemporary() {
        session = UUID()
        drawingTask?.cancel()
        seekingTask?.cancel()
        drawingTask = nil
        seekingTask = nil
        drawing = false
        seeking = false
        monitor = Monitor()
        clearPreview()
        if let movie,movie.temporary { try? FileManager.default.removeItem(at:movie.url) }
    }
}
