// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import Metal

extension Color {
    static let aqua = Color(red:0.34,green:0.89,blue:0.78)
    static let ink = Color(red:0.061,green:0.068,blue:0.082)
    static let panel = Color(red:0.111,green:0.119,blue:0.138)
    static let studioText = Color(red:0.71,green:0.74,blue:0.79)
}

struct Corner: Identifiable {
    let id: Int
    let name: String
    static let all = [Corner(id:0,name:"Top left"),Corner(id:1,name:"Top right"),Corner(id:2,name:"Bottom right"),Corner(id:3,name:"Bottom left")]
}

struct CornerOverlay: View {
    @Binding var frame: Frame
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let pts = frame.corners.map { CGPoint(x:$0.x*size.width,y:$0.y*size.height) }
            let outline = Path { path in path.addLines(pts); path.closeSubpath() }
            Path { path in path.addRect(CGRect(origin:.zero,size:size)); path.addPath(outline) }
                .fill(.black.opacity(0.68),style:FillStyle(eoFill:true))
            outline.stroke(Color.aqua,lineWidth:1.75)
            ForEach(Corner.all) { corner in
                let id = corner.id
                Circle().fill(.white).frame(width:14,height:14)
                    .overlay(Circle().stroke(Color.aqua,lineWidth:3))
                    .shadow(color:.black.opacity(0.8),radius:3)
                    .frame(width:36,height:36).contentShape(Circle())
                    .position(pts[id])
                    .gesture(DragGesture(minimumDistance:0,coordinateSpace:.named("corners")).onChanged { e in
                        guard size.width>0,size.height>0 else {return}
                        var next = frame
                        next.corners[id] = Point(max(0,min(1,e.location.x/size.width)),max(0,min(1,e.location.y/size.height)))
                        if next.valid { frame = next }
                    })
                    .accessibilityLabel(corner.name+" screen corner")
            }
        }.coordinateSpace(name:"corners")
    }
}

struct Comparison: View {
    @Bindable var studio: Studio
    let images: Stills
    let zoom: Double
    @State private var focus = CGPoint(x:0.5,y:0.5)
    @GestureState private var movement = CGSize.zero
    private var comparing: Bool { studio.mode == .split || studio.mode == .ai }
    private var modelOnly: Bool { studio.mode == .ai }
    var body: some View {
        GeometryReader { geo in
            let w = max(1,geo.size.width), h = max(1,geo.size.height)
            let split = studio.wipe*w
            let scale = studio.mode == .corners ? 1:zoom
            let dx = (scale-1)*w, dy = (scale-1)*h
            let shift = CGSize(width:max(-dx/2,min(dx/2,(0.5-focus.x)*dx+movement.width)),
                               height:max(-dy/2,min(dy/2,(0.5-focus.y)*dy+movement.height)))
            ZStack {
                ZStack {
                    if studio.mode == .result || comparing {
                        picture(images.output,w,h,scale,shift)
                    }
                    if studio.mode != .result {
                        picture(modelOnly ? images.withoutAI:images.input,w,h,scale,shift)
                            .mask(alignment:.leading) { Rectangle().frame(width:comparing ? split:w) }
                    }
                }.frame(width:w,height:h).clipped()
                if studio.mode == .corners {
                    CornerOverlay(frame:$studio.settings.frame)
                } else {
                    if scale>1 {
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .gesture(DragGesture().updating($movement) { value, state, _ in
                                state = value.translation
                            }.onEnded { value in
                                guard dx>0,dy>0 else {return}
                                focus = CGPoint(x:min(1,max(0,focus.x-value.translation.width/dx)),
                                                y:min(1,max(0,focus.y-value.translation.height/dy)))
                            })
                    }
                    if comparing {
                        HStack {
                            if split>85 { badge(modelOnly ? "AI OFF" : "ORIGINAL") }
                            Spacer()
                            if w-split>110 { badge(modelOnly ? "AI \(images.strength) · \(images.fast ? "FAST":"FULL")" : "RESTORED") }
                        }.padding(14).frame(maxHeight:.infinity,alignment:.top).allowsHitTesting(false)
                        Rectangle().fill(.white.opacity(0.95)).frame(width:1.5).shadow(radius:2)
                            .position(x:split,y:h/2)
                        Image(systemName:"arrow.left.and.right").font(.system(size:12,weight:.bold))
                            .frame(width:32,height:32).foregroundStyle(Color.ink).background(.white,in:Circle())
                            .shadow(color:.black.opacity(0.36),radius:4,y:1).position(x:split,y:h/2)
                        Rectangle().fill(.clear).frame(width:scale>1 ? 42:w,height:h)
                            .contentShape(Rectangle()).position(x:scale>1 ? split:w/2,y:h/2)
                            .gesture(DragGesture(minimumDistance:0,coordinateSpace:.named("picture")).onChanged { value in
                                studio.wipe = min(0.99,max(0.01,value.location.x/w))
                            })
                            .accessibilityLabel("Comparison divider")
                            .accessibilityAdjustableAction { change in
                                studio.wipe = min(0.99,max(0.01,studio.wipe+(change == .increment ? 0.05 : -0.05)))
                            }
                    }
                }
            }.coordinateSpace(name:"picture")
        }
        .onChange(of:zoom) { if zoom==1 { focus = CGPoint(x:0.5,y:0.5) } }
    }
    private func picture(_ image: CGImage, _ w: Double, _ h: Double, _ scale: Double, _ shift: CGSize) -> some View {
        Image(decorative:image,scale:1).resizable().interpolation(.high).scaledToFit()
            .frame(width:w,height:h).background(.black)
            .scaleEffect(scale).offset(shift)
    }
    private func badge(_ text: String) -> some View {
        Text(text).font(.system(size:10,weight:.bold)).tracking(1.1)
            .padding(.horizontal,9).padding(.vertical,5).background(.black.opacity(0.65),in:.rect(cornerRadius:5))
    }
}

struct Viewer: View {
    @State private var zoom = 1.0
    private var hint: String {
        if studio.exporting { return "Inspect any frame while export runs. The saved movie uses the settings you started with." }
        if studio.mode == .corners { return "Drag each handle to the screen edge. Choose its intended aspect ratio." }
        if studio.mode == .ai && studio.settings.aiDetail == 0 { return "AI detail is off. Raise the slider to compare it with the same frame without AI." }
        if zoom>1 { return "Drag the image to pan. Drag the divider to compare. Choose Fit to reset." }
        if studio.mode == .ai { return "Only AI detail changes here. Choose Compare to see black level and contrast changes." }
        return "Render a preview to check flicker, bands, noise and stabilization in motion."
    }
    @Bindable var studio: Studio
    let movie: Movie
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Picker("View",selection:$studio.mode) {
                    ForEach(Mode.allCases.filter { $0 != .corners || (!studio.exporting && !studio.guided) }) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth:418)
                Spacer()
                if studio.seeking || studio.drawing { ProgressView().controlSize(.small) }
                if studio.mode == .corners {
                    Button("Apply frame") { studio.mode = .result }.buttonStyle(.borderedProminent)
                } else {
                    Picker("Zoom",selection:$zoom) {
                        Text("Fit").tag(1.0)
                        Text("2×").tag(2.0)
                        Text("4×").tag(4.0)
                        Text("8×").tag(8.0)
                    }.labelsHidden().fixedSize()
                        .help("Magnify the picture and drag it to inspect a region.")
                    if studio.mode == .result || studio.mode == .split {
                        Text(studio.drawing ? "Updating…" : (studio.stills?.strength ?? 0)>0 ? "AI \(studio.stills?.strength ?? 0)" : "AI off")
                            .font(.callout).foregroundStyle(Color.studioText)
                    }
                }
            }.padding(.horizontal,22).frame(height:54)
            ZStack {
                if let images = studio.stills {
                    let pic = (studio.mode == .result || studio.mode == .ai) ? images.output : images.input
                    Comparison(studio:studio,images:images,zoom:zoom)
                        .aspectRatio(Double(pic.width)/Double(pic.height),contentMode:.fit)
                } else { ProgressView() }
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(Color.black.opacity(0.4))
            if studio.mode == .corners {
                HStack {
                    Button("Find screen",systemImage:"viewfinder") { studio.detect() }
                    Button("Reset") { studio.settings.frame = Frame() }
                    Spacer()
                    Picker("Aspect",selection:$studio.settings.frame.aspect) {
                        ForEach(Aspect.allCases) { Text($0.rawValue).tag($0) }
                    }.fixedSize()
                }.padding(.horizontal,22).frame(height:40)
            }
            HStack(spacing:12) {
                TimeEntry(studio:studio)
                Slider(value:Binding(get:{ studio.time },set:{ studio.seek($0) }),in:0...movie.seconds)
                    .accessibilityLabel("Seek video")
                Text(clockString(movie.seconds)).monospacedDigit().foregroundStyle(Color.studioText)
            }.padding(.horizontal,22).frame(height:46)
            HStack(spacing:9) {
                Image(systemName:studio.mode == .corners ? "crop":"info.circle")
                    .foregroundStyle(Color.aqua)
                Text(hint)
                    .font(.callout)
                Spacer()
            }.foregroundStyle(Color.studioText).padding(.horizontal,22).padding(.bottom,18)
        }
    }
}

struct Adjustment: View {
    let name: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...100
    var step = 1.0
    var labelWidth = 96.0
    var body: some View {
        HStack(spacing:10) {
            Text(name).lineLimit(1).minimumScaleFactor(0.92).frame(width:labelWidth,alignment:.leading)
            Slider(value:$value,in:range,step:step).controlSize(.small).accessibilityLabel(name)
            Text(value,format:.number.precision(.fractionLength(step<1 ? 2:0))).monospacedDigit()
                .foregroundStyle(value==0 ? Color.studioText:.aqua).frame(width:38,alignment:.trailing)
        }.frame(minHeight:23)
    }
}
struct Heading: View {
    let name: String
    let icon: String
    var body: some View {
        Label(name,systemImage:icon).font(.system(size:13,weight:.semibold))
            .foregroundStyle(.white).padding(.bottom,4)
    }
}
struct Inspector: View {
    @Bindable var studio: Studio
    let movie: Movie
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:15) {
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Text("Restoration").font(.title3.weight(.semibold))
                        Spacer()
                        Button("Reset") { studio.reset() }
                            .buttonStyle(.plain).foregroundStyle(Color.aqua).help("Reset all controls to Theater defaults")
                    }
                    AutoControls(studio:studio)
                    ReferenceControls(studio:studio)
                    HStack(spacing:4) {
                        ForEach(Recipe.allCases) { recipe in
                            let active = !studio.autoApplied && studio.settings.tune == recipe.tuning
                            Button {
                                studio.settings.tune = recipe.tuning
                                if recipe == .neutral { studio.settings.aiDetail = 0 }
                            } label: {
                                Text(recipe.rawValue).font(.system(size:12,weight:.medium))
                                    .lineLimit(1).minimumScaleFactor(0.88).frame(maxWidth:.infinity,minHeight:27)
                                    .foregroundStyle(active ? Color.ink:Color.white)
                                    .background(active ? Color.aqua:Color.white.opacity(0.085),in:.rect(cornerRadius:6))
                            }.buttonStyle(.plain)
                        }
                    }
                    Button {
                        studio.mode = studio.mode == .corners ? .result:.corners
                    } label: {
                        HStack {
                            Image(systemName:"perspective").foregroundStyle(Color.aqua)
                            Text(studio.mode == .corners ? "Apply frame" : "Crop & perspective")
                            Spacer()
                            Text(studio.settings.frame.aspect.rawValue).foregroundStyle(Color.studioText)
                            Image(systemName:"chevron.right").font(.caption)
                        }.padding(9).background(.white.opacity(0.06),in:.rect(cornerRadius:7))
                    }.buttonStyle(.plain)
                }
                Divider()
                VStack(alignment:.leading,spacing:5) {
                    Heading(name:"Motion & light",icon:"waveform.path")
                    Adjustment(name:"Deflicker",value:$studio.settings.tune.flicker)
                        .help("Smooth rapid changes in overall brightness. Reduce if flashes look muted.")
                    Adjustment(name:"Rolling bands",value:$studio.settings.tune.bands)
                        .help("Reduce moving horizontal light bands across the camera sensor.")
                    Picker("Band cycle",selection:Binding(get:{studio.settings.tune.bandPeriod},set:{ period in
                        studio.settings.tune.bandPeriod = period
                        if period>0 && studio.settings.tune.bands==0 { studio.settings.tune.bands=90 }
                    })) {
                        Text("Standard").tag(0)
                        ForEach(3...8,id:\.self) { Text("\($0) frames").tag($0) }
                    }.controlSize(.small)
                        .help("Auto detects moving stripes. Set a cycle manually if needed. The Rolling bands slider controls strength.")

                    Adjustment(name:"Stabilize",value:$studio.settings.tune.steady)
                        .help("Smooth small translations with up to 3.2% crop per edge. Avoid on intentional pans.")
                }
                Divider()
                VStack(alignment:.leading,spacing:5) {
                    Heading(name:"Detail",icon:"circle.lefthalf.filled")
                    Adjustment(name:"AI detail",value:Binding(get:{ studio.settings.aiDetail },set:{ value in
                        studio.settings.aiDetail = value
                        if studio.mode == .original || studio.mode == .corners { studio.mode = .result }
                    }))
                        .help("Auto estimates the strength from the video. Use AI split to inspect its effect. High strengths may invent texture.")
                    if studio.settings.aiDetail>0 {
                        Picker("AI sampling",selection:$studio.settings.aiFast) {
                            Text("Fast").tag(true)
                            Text("Full").tag(false)
                        }.pickerStyle(.segmented).controlSize(.small)
                        Text(studio.settings.aiFast ? "Compare with AI split. Preview switches AI on and off at the same timestamp." : "Native and wider detail. Long exports can take days. Check a 2s preview first.")
                            .font(.caption).foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
                    }
                    Adjustment(name:"Denoise",value:$studio.settings.tune.noise)
                        .help("Blend similar pixels in space and time. Reduce if textures soften.")
                    Adjustment(name:"Sharpen",value:$studio.settings.tune.sharp)
                        .help("Boost local edges. Reduce if you see halos.")
                }
                Divider()
                VStack(alignment:.leading,spacing:5) {
                    HStack {
                        Heading(name:"Tone & color",icon:"slider.horizontal.3")
                        Spacer()
                        Button("Set levels") { studio.setLevels() }
                            .controlSize(.small).help("Set black point and exposure for the whole video using this frame.")
                    }
                    Adjustment(name:"Scene depth",value:$studio.settings.tune.sceneDepth)
                        .help("Adapt shadow color, contrast and bright areas as the lighting changes. Zero keeps the base correction fixed.")
                    Adjustment(name:"Smooth color",value:$studio.settings.tune.smoothColor)
                        .help("Estimate missing gradations from nearby colors and stable previous pixels. Reduce for delicate texture.")
                    Adjustment(name:"Local tone",value:$studio.settings.tune.localTone)
                        .help("Lift lower midtones and enhance nearby contrast while keeping black and white anchored.")
                    Adjustment(name:"Black point",value:$studio.settings.tune.black,range:0...25)
                        .help("Reduce a gray veil with a smooth shadow curve. Lower this if dark detail disappears.")
                    Adjustment(name:"Neutral blacks",value:$studio.settings.tune.neutralBlacks)
                        .help("Reduce colored haze only in the deepest shadows. Set to zero to keep all shadow color.")
                    Adjustment(name:"Exposure",value:$studio.settings.tune.exposure,range:-1.5...1.5,step:0.05)
                    Adjustment(name:"Shadows",value:$studio.settings.tune.shadows)
                    Adjustment(name:"Contrast",value:$studio.settings.tune.contrast,range:-50...50)
                    Adjustment(name:"Saturation",value:$studio.settings.tune.saturation,range:-100...100)
                    Adjustment(name:"Warmth",value:$studio.settings.tune.temperature,range:-80...80)
                    Adjustment(name:"Tint",value:$studio.settings.tune.tint,range:-80...80)
                }
                Divider()
                OutputOptions(studio:studio,movie:movie)
            }.padding(19)
        }.frame(width:324).background(Color.panel)
    }
}
struct OutputOptions: View {
    @Bindable var studio: Studio
    let movie: Movie
    var body: some View {
        let render = Export(movie:movie,settings:studio.settings)
        VStack(alignment:.leading,spacing:9) {
            Heading(name:"MP4 export",icon:"film")
            Picker("Codec",selection:$studio.settings.codec) {
                ForEach(Codec.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu)
            Text(studio.settings.codec == .main10 ? "10-bit SDR · Retains finer color steps" : "8-bit SDR · Standard precision")
                .font(.caption).foregroundStyle(Color.studioText)
            Toggle("2× upscale",isOn:$studio.settings.upscale).help("Bicubic resampling. Does not reconstruct missing detail.")
            if movie.audio { Toggle("Include first audio track",isOn:$studio.settings.includeSound) }
            Text(render.size.label+"   ·   "+String(format:"%.1f Mb/s target",Double(render.bitRate)/1e6))
                .foregroundStyle(Color.studioText).font(.callout)
            if movie.hdr { Text("HDR source. Export converts to SDR and may lose highlight detail.").foregroundStyle(.orange) }
        }
    }
}

struct AutoControls: View {
    let studio: Studio
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Button {
                studio.analyze()
            } label: {
                HStack(spacing:8) {
                    Image(systemName:"wand.and.stars")
                    Text("Auto").fontWeight(.bold)
                    Spacer()
                    Text(studio.analysis == nil ? "Analyze & apply" : "Analyze again")
                        .font(.system(size:12,weight:.medium))
                }
                .frame(maxWidth:.infinity)
            }
            .buttonStyle(Primary())
            .accessibilityLabel("Auto")
            .help("Sample footage, adjust restoration and check the screen boundary (⇧⌘A)")
            if let analysis = studio.analysis {
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Label(studio.autoApplied ? "Auto applied" : "Auto adjusted",
                              systemImage:studio.autoApplied ? "checkmark.circle.fill" : "slider.horizontal.3")
                            .fontWeight(.medium)
                        Spacer()
                        Button("Details") { studio.reviewing = true }.buttonStyle(.plain)
                            .foregroundStyle(Color.aqua)
                        if studio.canUndoAuto {
                            Button("Undo Auto") { studio.undoAuto() }.buttonStyle(.plain)
                                .foregroundStyle(Color.aqua)
                                .help("Restore the picture settings, framing and color reference from before Auto.")
                        }
                    }
                    Text(analysis.summary)
                        .fixedSize(horizontal:false,vertical:true)
                        .foregroundStyle(Color.studioText)
                }
                .font(.system(size:12)).padding(.horizontal,2)
            }
        }
    }
}

struct AnalysisDetails: View {
    @Environment(\.dismiss) private var dismiss
    let result: AutoResult
    let look:ReferenceLook?
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label("Auto analysis",systemImage:"wand.and.stars").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollView {
            VStack(alignment:.leading,spacing:12) {
            Text("\(result.count) frames across \(result.sections) sampled \(result.sections == 1 ? "section" : "sections")")
                .foregroundStyle(Color.studioText)
            Divider()
            Text(result.summary).font(.headline).foregroundStyle(Color.aqua)
            Text(result.framing)
            if let look {
                let levels=look.profile.levels(temporal:result.temporalRecovery)
                Text("Reconstruction · Auto").fontWeight(.semibold)
                Text(levels.summary).foregroundStyle(Color.aqua).fixedSize(horizontal:false,vertical:true)
                Text(String(format:"%d matches cover up to %.1f seconds. Local alignment, blur and usable bright and dark patches set the strengths. Only verified areas receive reference texture.",look.anchors.count,look.eligibleSeconds))
                    .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
            }
            Text("Temporal recovery \(Int(result.temporalRecovery)) · Based on noise, softness and motion across adjacent frames.")
                .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
            if result.tune.sceneDepth>0 || result.tune.smoothColor>0 {
                Text("Scene depth \(Int(result.tune.sceneDepth))   ·   Smooth color \(Int(result.tune.smoothColor))")
                    .fontWeight(.medium).foregroundStyle(Color.aqua)
            }
            VStack(alignment:.leading,spacing:4) {
                Text("AI detail   \(Int(result.aiDetail))").fontWeight(.semibold)
                Text(result.aiReason).foregroundStyle(Color.studioText)
                Text("Black level and contrast").fontWeight(.semibold).padding(.top,5)
                Text(result.blackReason + (result.tune.neutralBlacks>0 ? " Neutral blacks \(Int(result.tune.neutralBlacks))%." : "")).foregroundStyle(Color.studioText)
                Text("Local tone   \(Int(result.tune.localTone))").fontWeight(.semibold).padding(.top,5)
                Text(result.toneReason).foregroundStyle(Color.studioText)
            }.fixedSize(horizontal:false,vertical:true)
            ForEach(result.metrics,id:\.self) { line in
                Text(line).monospacedDigit()
            }
            Divider()
            Text("Scene depth adapts during playback. Compare with Preview before exporting.")
                .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(19).frame(width:555,height:575).preferredColorScheme(.dark)
    }
}

struct TimeEntry: View {
    let studio: Studio
    @State private var editing = false
    @State private var value = ""
    var body: some View {
        Button {
            value = clockString(studio.displayedTime)
            editing = true
        } label: {
            Text(clockString(studio.displayedTime)).monospacedDigit().foregroundStyle(Color.aqua)
        }.buttonStyle(.plain).help("Jump to a time")
            .popover(isPresented:$editing,arrowEdge:.top) {
                HStack {
                    TextField("hh:mm:ss",text:$value)
                        .frame(width:110).monospacedDigit().onSubmit { jump() }
                    Button("Go") { jump() }.keyboardShortcut(.defaultAction)
                }.padding(12)
            }
    }
    private func jump() {
        editing = false
        studio.jump(to:value)
    }
}

struct TemporalControl: View {
    @Bindable var studio:Studio
    var body:some View {
        Adjustment(name:"Temporal recovery",value:$studio.settings.reconstruction.temporal,labelWidth:122)
            .help("Fuse aligned neighboring frames from the recording. Works independently of the reference switch. Reduce if movement leaves trails.")
    }
}

struct CoverageLabel: View {
    let studio:Studio
    var body:some View {
        if let image=studio.stills, !studio.drawing && !studio.seeking {
            let matched=image.recoverySupport.x>0
            let calibrated = !matched && studio.settings.extendReference && studio.settings.reconstruction.detail>0 && (studio.settings.reference?.sharedBlur ?? 0)>0
            let region=matched ? "Aligned reference" : (calibrated ? "Shared blur correction":"No detail transfer")
            let neighbors=(image.recoverySupport.y>0 ? 1:0)+(image.recoverySupport.z>0 ? 1:0)
            VStack(alignment:.leading,spacing:4) {
                Label(region,systemImage:matched ? "scope":"circle.dashed")
                    .foregroundStyle(matched ? Color.aqua:Color.studioText)
                Text("Color up to \(image.referenceMix)% · \(neighbors) adjacent frames")
                    .foregroundStyle(Color.studioText).monospacedDigit()
            }.font(.caption)
        }
    }
}

struct ReferenceControls: View {
    @Bindable var studio:Studio
    var body:some View {
        if let report=studio.matched {
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Toggle("Reconstruction",isOn:$studio.settings.useReference)
                        .toggleStyle(.switch).controlSize(.small).disabled(!studio.referenceReady)
                    Spacer()
                    Button("Review \(studio.referenceCount)") {studio.showMatches=true}
                }
                Text(report.names.joined(separator:", ")).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Color.studioText).font(.callout)
                if studio.referenceReady {
                    VStack(spacing:4) {
                        Adjustment(name:"Reference color",value:$studio.settings.reconstruction.color,labelWidth:122)
                            .help("Blend the measured color and contrast correction.")
                        Adjustment(name:"Reference detail",value:$studio.settings.reconstruction.detail,labelWidth:122)
                            .help("Transfer fine luminance texture from corresponding regions. Reduce if edges look doubled.")
                        Adjustment(name:"Highlight recovery",value:$studio.settings.reconstruction.highlights,labelWidth:122)
                            .help("Use aligned detail in bright regions when a channel approaches clipping.")
                        Adjustment(name:"Shadow recovery",value:$studio.settings.reconstruction.shadows,labelWidth:122)
                            .help("Recover dark surface variations supported by the same region of a reference.")
                    }.disabled(!studio.settings.useReference)
                    TemporalControl(studio:studio)
                    if studio.settings.useReference {
                        CoverageLabel(studio:studio)
                    }
                    if studio.settings.reference?.common != nil {
                        Toggle("Extend to other shots",isOn:$studio.settings.extendReference)
                            .disabled(!studio.settings.useReference)
                            .help("Allow the verified shared color curve and any measured blur correction outside matches. Texture and exposure transfer remain local.")
                    } else {
                        Text("Matched shots only").foregroundStyle(Color.studioText).font(.caption)
                    }
                } else {
                    Text("Select a pair in Review to restore matching.").font(.caption)
                    TemporalControl(studio:studio)
                }
                HStack {
                    if let reference=studio.settings.reference, let analysis=studio.analysis {
                        Button("Auto levels") {
                            studio.settings.reconstruction=reference.profile.levels(temporal:analysis.temporalRecovery)
                            studio.settings.useReference=true
                        }.help("Restore the five measured reconstruction strengths.")
                        Spacer()
                    }
                    Button("Replace…") {studio.referencePanel()}
                    Spacer()
                    Button("Remove") {studio.removeReference()}
                }.buttonStyle(.plain).foregroundStyle(Color.aqua).font(.callout)
            }.padding(10).background(.white.opacity(0.055),in:.rect(cornerRadius:8))
        } else {
            Button {
                studio.referencePanel()
            } label: {
                HStack {
                    Image(systemName:"photo.on.rectangle.angled").foregroundStyle(Color.aqua)
                    Text("Add Reference…").fontWeight(.medium)
                    Spacer()
                    Text("Auto match").font(.caption).foregroundStyle(Color.studioText)
                }.padding(9).background(.white.opacity(0.07),in:.rect(cornerRadius:7))
            }.buttonStyle(.plain).help("Match a local trailer, clip or stills by picture content (⇧⌘R)")
            TemporalControl(studio:studio)
        }
    }
}

struct MatchReview:View {
    @Bindable var studio:Studio
    let report:MatchReport
    private func stamp(_ t:Double)->String {
        clockString(t)+String(format:".%03d",Int(((t-floor(t))*1000+0.00001).rounded(.down)))
    }
    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Text("Reference matches").font(.title2.bold())
                Spacer()
                Button("Done") {studio.showMatches=false}.keyboardShortcut(.defaultAction)
            }
            Text("\(studio.referenceCount) of \(report.matches.count) pairs enabled  ·  \(report.sourceCount) recording samples  ·  \(report.referenceCount) reference samples")
                .font(.callout).foregroundStyle(Color.studioText)
            Text(studio.settings.reference?.common != nil
                 ? "A shared correction passed checks on other shots. Use Extend to other shots to control its reach."
                 : "A shared correction hasn’t been established. Only matching shots receive reference color.")
                .fixedSize(horizontal:false,vertical:true)
            Divider()
            ScrollView {
                LazyVStack(spacing:12) {
                    ForEach(report.matches) { pair in
                        HStack(alignment:.center,spacing:14) {
                            Toggle("Use pair",isOn:Binding(get:{!studio.excluded.contains(pair.id)},set:{_ in studio.togglePair(pair)}))
                                .labelsHidden().accessibilityLabel("Use pair at "+stamp(pair.sourceTime))
                            thumbnail(pair.sourceImage,pair.sourceAspect,"Before match",stamp(pair.sourceTime))
                            thumbnail(pair.referenceImage,pair.referenceAspect,"Reference",pair.referenceTime.map(stamp) ?? "Still")
                            VStack(alignment:.leading,spacing:9) {
                                Text(pair.name).font(.caption).lineLimit(2).truncationMode(.middle)
                                Text(String(format:"Similarity %.2f",pair.similarity))
                                    .monospacedDigit().foregroundStyle(Color.studioText).help("Visual similarity score, not a probability.")
                                Text(String(format:"%.1f s matched",pair.anchor.track.end-pair.anchor.track.start))
                                    .font(.caption).foregroundStyle(Color.studioText)
                                Button("View match",systemImage:"play.rectangle") {
                                    studio.showMatches=false
                                    studio.mode = .result
                                    studio.seek(pair.sourceTime)
                                }
                            }.frame(width:145,alignment:.leading)
                        }
                        .padding(9).background(.white.opacity(0.045),in:.rect(cornerRadius:9))
                        .opacity(studio.excluded.contains(pair.id) ? 0.52:1)
                    }
                }
            }
            Text("Check the scene and pose. Remove incorrect pairs to refit reconstruction. View match jumps to the restored frame.")
                .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
        }.padding(22).frame(width:745,height:570).preferredColorScheme(.dark)
    }
    private func thumbnail(_ image:CGImage,_ ratio:CGFloat,_ title:String,_ value:String)->some View {
        VStack(alignment:.leading,spacing:4) {
            Image(decorative:image,scale:1).resizable().aspectRatio(ratio,contentMode:.fit)
                .frame(width:215,height:121).background(.black)
                .clipShape(.rect(cornerRadius:5))
            HStack {Text(title);Spacer();Text(value).monospacedDigit().foregroundStyle(Color.studioText)}
                .font(.caption).frame(width:215)
        }
    }
}
