// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

private enum Step: Int, CaseIterable {
    case movie, reference, auto, export
    var title: String {
        switch self {
        case .movie: "Original movie"
        case .reference: "Color reference"
        case .auto: "Auto"
        case .export: "Export"
        }
    }
}

struct Wizard: View {
    let studio: Studio
    private var step: Step {
        if studio.movie == nil || studio.work == .opening { return .movie }
        if studio.work == .analysis { return .auto }
        if studio.choosingReference { return .reference }
        return .export
    }
    var body: some View {
        VStack(spacing:0) {
            StepIndicator(current:step, skipped:studio.matched == nil && (step == .export || (step == .auto && studio.action == "Analyzing footage")), complete:studio.saved != nil && !studio.busy && step == .export)
            Divider()
            if let movie = studio.movie, step == .export {
                HStack(spacing:0) {
                    Viewer(studio:studio,movie:movie).disabled(studio.viewerLocked)
                    Divider()
                    ExportSummary(studio:studio,movie:movie)
                }
            } else {
                WizardInputs(studio:studio, step:step)
            }
        }
    }
}

private struct StepIndicator: View {
    let current: Step
    let skipped: Bool
    let complete: Bool
    var body: some View {
        HStack(spacing:16) {
            ForEach(Step.allCases,id:\.self) { step in
                let done = complete || step.rawValue < current.rawValue
                let active = !complete && step == current
                let bypass = skipped && step == .reference
                if step != .movie {
                    Rectangle().fill(done || active ? Color.aqua.opacity(0.50) : .white.opacity(0.13))
                        .frame(height:1)
                }
                HStack(spacing:9) {
                    ZStack {
                        Circle().fill(active ? Color.aqua : (done ? Color.aqua.opacity(0.13):Color.white.opacity(0.07)))
                        if done {
                            Image(systemName:bypass ? "minus":"checkmark").foregroundStyle(bypass ? Color.studioText : Color.aqua)
                        } else {
                            Text("\(step.rawValue + 1)").foregroundStyle(active ? Color.ink : Color.studioText)
                        }
                    }.frame(width:24,height:24).font(.system(size:12,weight:.bold))
                    Text(step.title).fontWeight(active ? .semibold:.medium)
                        .foregroundStyle(active ? .white : (done ? Color.aqua : .studioText))
                }.fixedSize().accessibilityElement(children:.ignore)
                    .accessibilityLabel("\(step.title), \(bypass ? "skipped":done ? "complete":active ? "current":"upcoming")")
            }
        }.frame(maxWidth:840).padding(.horizontal,36).frame(height:68)
    }
}

private struct WizardInputs: View {
    let studio: Studio
    let step: Step
    private var title: String {
        if studio.work == .opening { return "Opening your movie" }
        if step == .auto { return "Analyzing footage" }
        return step == .movie ? "Restore a movie" : "Add a color reference"
    }
    private var detail: String {
        if studio.work == .opening { return "ReelMend is preparing the recording on this Mac. Your original file stays intact." }
        if step == .auto {
            return studio.action == "Matching reference"
                ? "Auto checks motion, matches scenes and measures color, blur and missing light and dark detail."
                : "Auto is checking the light, flicker, framing and detail in your recording."
        }
        if step == .movie { return "Start with the original movie you want to fix and a clean color reference, such as a trailer for the same film." }
        return "Choose a local trailer, clip or stills with scenes from this movie. ReelMend finds matching frames and applies Auto for you."
    }
    var body: some View {
        HStack(spacing:48) {
            VStack(alignment:.leading,spacing:20) {
                VStack(alignment:.leading,spacing:12) {
                    Text(title).font(.system(size:29,weight:.semibold)).tracking(-0.6)
                    Text(detail).font(.system(size:15)).lineSpacing(4)
                        .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
                }
                if let movie=studio.movie, studio.work != .opening {
                    HStack(spacing:10) {
                        Image(systemName:"checkmark.circle.fill").foregroundStyle(Color.aqua)
                        VStack(alignment:.leading,spacing:4) {
                            Text(movie.original.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                .help(movie.original.path)
                            Text("\(movie.size.label)   ·   \(clockString(movie.seconds))")
                                .font(.caption).foregroundStyle(Color.studioText)
                        }
                        Spacer()
                        if !studio.busy {
                            Button("Change…") { studio.panel() }.buttonStyle(.plain).foregroundStyle(Color.aqua)
                        }
                    }.padding(13).background(Color.panel,in:.rect(cornerRadius:9))
                }
                if studio.busy {
                    JobProgress(studio:studio)
                } else if step == .movie {
                    Button { studio.panel() } label: {
                        Label("Choose original movie…",systemImage:"film")
                    }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
                    Text("MP4, MOV, MKV, WebM and more")
                        .font(.callout).foregroundStyle(Color.studioText)
                } else {
                    Button { studio.referencePanel() } label: {
                        Label("Choose color reference…",systemImage:"photo.on.rectangle.angled")
                    }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
                    HStack(spacing:18) {
                        if studio.canKeepSettings {
                            Button("Keep current settings") { studio.choosingReference=false }
                        }
                        Button("Run Auto without a reference") { studio.analyze(withoutReference:true) }
                    }.font(.callout).buttonStyle(.plain).foregroundStyle(Color.studioText)
                }
            }.frame(minWidth:355,maxWidth:426,alignment:.leading)
            InputPreview(studio:studio)
        }.padding(.horizontal,52).frame(maxWidth:1120,maxHeight:.infinity)
            .frame(maxWidth:.infinity)
            .background(LinearGradient(colors:[.ink,Color(red:0.076,green:0.10,blue:0.12)],startPoint:.leading,endPoint:.trailing))
    }
}

struct MovieDropTarget: View {
    let studio: Studio
    var body: some View {
        Button { studio.panel() } label: {
            ZStack {
                RoundedRectangle(cornerRadius:16)
                    .fill(LinearGradient(colors:[Color.aqua.opacity(0.10),Color.panel],
                                         startPoint:.topLeading,endPoint:.bottomTrailing))
                RoundedRectangle(cornerRadius:16)
                    .strokeBorder(Color.aqua.opacity(0.45),style:StrokeStyle(lineWidth:1.2,dash:[6,5]))
                VStack(spacing:14) {
                    Image(systemName:"film.stack").font(.system(size:42,weight:.light))
                        .foregroundStyle(Color.aqua)
                    Text("Drop a movie here").font(.title3.weight(.medium))
                    Text("or click to browse").font(.callout).foregroundStyle(Color.studioText)
                }
            }.aspectRatio(16.0/9,contentMode:.fit)
        }.buttonStyle(.plain).disabled(studio.busy)
    }
}

private struct InputPreview: View {
    let studio: Studio
    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            if studio.movie == nil && !studio.busy {
                MovieDropTarget(studio:studio)
            } else {
                ZStack {
                    Rectangle().fill(.black)
                    if let image=studio.stills?.input, studio.work != .opening {
                        Image(decorative:image,scale:1).resizable().scaledToFit()
                    } else { ProgressView() }
                }.aspectRatio(16.0/9,contentMode:.fit)
                    .clipShape(.rect(cornerRadius:12))
                    .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(.white.opacity(0.13)))
                HStack {
                    Label("Original movie",systemImage:"film")
                    Spacer()
                    if studio.work != .opening {
                        Text(clockString(studio.displayedTime)).monospacedDigit()
                    }
                }.font(.callout).foregroundStyle(Color.studioText)
            }
        }.frame(minWidth:320,maxWidth:495)
    }
}

private struct JobProgress: View {
    let studio: Studio
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            if studio.progress < 0 {
                ProgressView().controlSize(.small)
            } else {
                HStack {
                    ProgressView(value:studio.progress)
                    Text(studio.progress,format:.percent.precision(.fractionLength(0))).monospacedDigit()
                }
            }
            Text(studio.status).font(.callout).monospacedDigit()
                .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
        }
    }
}

private struct ExportSummary: View {
    let studio: Studio
    let movie: Movie
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:19) {
                if studio.exporting {
                    Label("Exporting movie",systemImage:"arrow.up.circle")
                        .font(.title2.weight(.semibold))
                    if let url=studio.outputURL { FileLabel(url:url) }
                    JobProgress(studio:studio)
                    Text("You can scrub, zoom and compare frames while the movie is saved. Settings stay fixed until export finishes.")
                        .foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
                } else if let saved=studio.saved {
                    Label("Export complete",systemImage:"checkmark.circle.fill")
                        .font(.title2.weight(.semibold)).foregroundStyle(Color.aqua)
                    FileLabel(url:saved)
                    Button("Play movie",systemImage:"play.fill") { studio.showExport(play:true) }.buttonStyle(Primary())
                    Button("Show in Finder",systemImage:"folder") { studio.showExport(play:false) }
                    Divider()
                    Button("Restore another movie…") { studio.startOver() }
                    Button("Back to settings") { studio.saved=nil; studio.message="" }
                } else {
                    Text("Ready to export").font(.title2.weight(.semibold))
                    VStack(alignment:.leading,spacing:9) {
                        HStack {
                            Label(studio.autoApplied ? "Auto applied" : "Picture settings",systemImage:"wand.and.stars")
                                .fontWeight(.semibold)
                            Spacer()
                            if studio.analysis != nil {
                                Button("Details") { studio.reviewing=true }.buttonStyle(.plain).foregroundStyle(Color.aqua)
                            }
                        }
                        if let analysis=studio.analysis, studio.autoApplied {
                            Text(analysis.summary).foregroundStyle(Color.studioText).fixedSize(horizontal:false,vertical:true)
                        }
                        HStack {
                            Text("AI detail \(Int(studio.settings.aiDetail))")
                            Spacer()
                            Text("Local tone \(Int(studio.settings.tune.localTone))")
                        }.font(.callout).monospacedDigit()
                    }
                    Divider()
                    VStack(alignment:.leading,spacing:8) {
                        Label("Color reference",systemImage:"photo.on.rectangle.angled").fontWeight(.semibold)
                        if let report=studio.matched {
                            Text(report.names.joined(separator:", ")).foregroundStyle(Color.studioText)
                                .lineLimit(2).truncationMode(.middle)
                            Text(studio.settings.useReference && studio.referenceReady ? (studio.referenceCount == 1 ? "1 pair enabled" : "\(studio.referenceCount) pairs enabled") : "Reference off")
                            if studio.settings.useReference && studio.referenceReady {
                                Text(studio.settings.reconstruction.summary).font(.callout)
                                    .fixedSize(horizontal:false,vertical:true).monospacedDigit()
                                CoverageLabel(studio:studio)
                            }
                            Button("Review matches") {studio.showMatches=true}
                        } else {
                            Text("Recording only · Temporal recovery \(Int(studio.settings.reconstruction.temporal))")
                                .foregroundStyle(Color.studioText)
                        }
                        Button(studio.matched == nil ? "Add a reference…" : "Change reference…") { studio.choosingReference=true }
                            .buttonStyle(.plain).foregroundStyle(Color.aqua)
                    }
                    Divider()
                    Text("\(studio.settings.outputSize(movie.size).label)  ·  \(studio.settings.codec.rawValue)  ·  MP4")
                        .font(.callout).foregroundStyle(Color.studioText)
                    Button {studio.savePanel()} label: {
                        Label("Export movie…",systemImage:"square.and.arrow.up").frame(maxWidth:.infinity)
                    }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
                    Button("Preview \(Int(ceil(studio.previewLength)))s",systemImage:"play.fill") { studio.export() }
                        .controlSize(.large)
                }
            }.disabled(studio.viewerLocked)
                .frame(maxWidth:.infinity,alignment:.leading).padding(22)
        }.frame(width:318).background(Color.panel)
    }
}

private struct FileLabel: View {
    let url: URL
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(url.lastPathComponent).fontWeight(.medium).lineLimit(3).truncationMode(.middle)
            Text(url.deletingLastPathComponent().path).lineLimit(2).truncationMode(.middle)
                .font(.callout).foregroundStyle(Color.studioText)
        }.help(url.path)
    }
}
