// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AVKit
import Metal

@main
struct ReelMend: App {
    @State private var studio = Studio()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        Window("ReelMend 2.0",id:"reelmend") {
            Workspace(studio:studio)
                .onAppear {
                    delegate.studio = studio
                    NSApp.activate(ignoringOtherApps:true)
                }
                .task { await studio.openArguments(CommandLine.arguments) }
                .onOpenURL { studio.open($0) }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in studio.removeTemporary() }
        }.defaultSize(width:1200,height:810).windowResizability(.contentMinSize)
            .commands {
                CommandGroup(replacing:.newItem) {
                    Button("New Restoration") { studio.startOver() }.keyboardShortcut("n").disabled(studio.busy || studio.playback != nil)
                    Button("Open Video…") { studio.panel() }.keyboardShortcut("o").disabled(studio.busy)
                    Divider()
                    Button("Auto") { studio.analyze() }.keyboardShortcut("a",modifiers:[.command,.shift])
                        .disabled(studio.busy || studio.movie == nil)
                    Button("Add Reference…") { studio.referencePanel() }.keyboardShortcut("r",modifiers:[.command,.shift])
                        .disabled(studio.busy || studio.movie == nil)
                    Button("Render Preview") { studio.export() }.keyboardShortcut("p").disabled(!studio.canRender)
                    Button("Export Video…") { studio.savePanel() }.keyboardShortcut("e").disabled(!studio.canRender)
                }
                CommandGroup(replacing:.help) {
                    Button("ReelMend Guide") { studio.guide = true }
                    Button("Show ReelMend License…") {
                        if let license = Bundle.main.url(forResource:"LICENSE",withExtension:nil) {
                            NSWorkspace.shared.activateFileViewerSelecting([license])
                        }
                    }
                    Button("Show FFmpeg Source and Licenses…") {
                        if let folder = Bundle.main.resourceURL?.appendingPathComponent("FFmpeg") {
                            NSWorkspace.shared.open(folder)
                        }
                    }
                }
            }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var studio: Studio?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let job = studio?.job else { return .terminateNow }
        if studio?.exporting == true {
            let alert = NSAlert()
            alert.messageText = "A movie is still exporting"
            alert.informativeText = "Keep ReelMend open to finish saving the movie. Quitting will cancel the export."
            alert.addButton(withTitle:"Keep exporting")
            alert.addButton(withTitle:"Cancel export and quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        job.cancel()
        Task {
            await job.value
            sender.reply(toApplicationShouldTerminate:true)
        }
        return .terminateLater
    }
}

struct Primary: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:13,weight:.semibold))
            .foregroundStyle(Color.ink).padding(.horizontal,16).frame(height:32)
            .background(Color.aqua.opacity(configuration.isPressed ? 0.72:1),in:.rect(cornerRadius:8))
            .contentShape(.rect)
    }
}

struct Workspace: View {
    @Bindable var studio: Studio
    var body: some View {
        VStack(spacing:0) {
            WorkspaceHeader(studio:studio)
            Divider()
            if studio.guided {
                Wizard(studio:studio)
            } else if let movie = studio.movie {
                HStack(spacing:0) {
                    Viewer(studio:studio,movie:movie).disabled(studio.viewerLocked)
                    Divider()
                    Inspector(studio:studio,movie:movie).disabled(studio.busy)
                }
            } else {
                Welcome(studio:studio).disabled(studio.busy)
            }
            Divider()
            StatusBar(studio:studio)
        }
        .frame(minWidth:950,minHeight:650)
        .background(Color.ink).preferredColorScheme(.dark).tint(Color.aqua)
        .overlay {
            if studio.drag { RoundedRectangle(cornerRadius:10).strokeBorder(Color.aqua,lineWidth:3).allowsHitTesting(false) }
        }
        .dropDestination(for:URL.self) { items, _ in
            studio.acceptDrop(items)
        } isTargeted: { studio.drag = $0 }
        .onChange(of:studio.settings) { studio.checkFraming(); studio.redraw() }
        .sheet(isPresented:$studio.showMatches) {
            if let matches=studio.matched { MatchReview(studio:studio,report:matches) }
        }
        .sheet(item:$studio.playback,onDismiss:{ studio.clearPreview() }) { item in
            PlayerView(item:item)
        }
        .sheet(isPresented:$studio.guide) { Guide() }
        .sheet(isPresented:$studio.reviewing) {
            if let result = studio.analysis { AnalysisDetails(result:result,look:studio.settings.reference) }
        }
        .alert("ReelMend",isPresented:Binding(get:{studio.error != nil},set:{if !$0 {studio.error = nil}})) {
            Button("OK",role:.cancel) {}
        } message: { Text(studio.error ?? "") }
    }
}

private struct WorkspaceHeader: View {
    let studio: Studio
    var body: some View {
        HStack(spacing:14) {
            Image(systemName:"film.stack").font(.system(size:21,weight:.medium)).foregroundStyle(Color.aqua)
            Text("ReelMend").font(.system(size:18,weight:.semibold))
            if let movie=studio.movie {
                Divider().frame(height:23)
                Button("Open…",systemImage:"folder") {studio.panel()}.disabled(studio.busy)
                Text(movie.original.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Color.studioText).help(movie.original.path)
            }
            Spacer()
            Button(studio.guided ? "Advanced editor" : "Back to wizard",
                   systemImage:studio.guided ? "slider.horizontal.3" : "list.number") {
                studio.switchWorkspace()
            }.disabled(studio.viewerLocked).fixedSize()
            Button("Guide",systemImage:"questionmark.circle") { studio.guide = true }
                .buttonStyle(.plain).foregroundStyle(Color.studioText).fixedSize()
            if !studio.guided, studio.movie != nil {
                Button("Preview \(Int(ceil(studio.previewLength)))s",systemImage:"play.fill") { studio.export() }
                    .controlSize(.large).disabled(!studio.canRender).fixedSize()
                Button("Export…",systemImage:"square.and.arrow.up") { studio.savePanel() }
                    .buttonStyle(Primary()).disabled(!studio.canRender).opacity(studio.canRender ? 1:0.45).fixedSize()
            }
        }.padding(.horizontal,22).frame(height:62).background(Color.panel)
    }
}

struct StatusBar: View {
    @Bindable var studio: Studio
    private static let hardware = MTLCreateSystemDefaultDevice()?.name ?? "No GPU"
    var body: some View {
        HStack(spacing:11) {
            if studio.busy {
                Text(studio.action).fontWeight(.semibold)
                if studio.wizardProgress {
                    Label("Processing on this Mac",systemImage:"lock")
                } else {
                    if studio.progress<0 { ProgressView().controlSize(.small) }
                    else {
                        ProgressView(value:studio.progress).frame(maxWidth:240)
                        Text(studio.progress,format:.percent.precision(.fractionLength(0))).monospacedDigit()
                    }
                    Text(studio.status).monospacedDigit().lineLimit(1)
                }
                Spacer()
                Button(studio.canceling ? "Canceling…" : "Cancel",role:.cancel) { studio.cancel() }
                    .disabled(studio.canceling).fixedSize()
            } else {
                if !studio.message.isEmpty && !(studio.guided && studio.saved != nil) {
                    Text(studio.message).lineLimit(1)
                    if studio.saved != nil {
                        Button("Show in Finder") { studio.showExport(play:false) }
                        Button("Play") { studio.showExport(play:true) }
                    }
                    Button("Dismiss",systemImage:"xmark.circle") { studio.message = ""; studio.saved = nil }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                } else if let movie = studio.movie {
                    Text(movie.size.label)
                    Text(String(format:"%.3f fps",movie.fps))
                    if !movie.audio { Text("Silent") }
                    if movie.temporary { Text("Local conversion") }
                    if movie.hdr { Text("HDR → SDR").foregroundStyle(.orange) }
                } else {
                    Label("Processed on this Mac",systemImage:"lock")
                }
                Spacer()
                Circle().fill(Color.aqua).frame(width:6,height:6)
                Text(Self.hardware+"  ·  Metal")
            }
        }.font(.callout).foregroundStyle(Color.studioText)
            .padding(.horizontal,20).frame(height:40).background(Color.panel)
    }
}

struct Welcome: View {
    let studio: Studio
    var body: some View {
        VStack(spacing:0) {
            Spacer()
            MovieDropTarget(studio:studio).frame(width:320)
            Text("Restore a recording").font(.system(size:30,weight:.semibold)).padding(.top,32)
            Text("Drop a video here, then choose Auto to analyze and correct the recording.")
                .font(.system(size:14)).foregroundStyle(Color.studioText).padding(.top,10)
            Button("Open video…",systemImage:"folder") { studio.panel() }.buttonStyle(Primary())
                .padding(.top,23)
            Text("MP4, MOV, MKV, WebM and more  ·  FFmpeg included").font(.callout)
                .foregroundStyle(Color.studioText).padding(.top,20)
            Spacer()
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

struct PlaybackSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {view.player = player}
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    let item: Playback
    @State private var enabled = true

    private func swap() {
        let wasPlaying = player.rate != 0
        let t = player.currentTime()
        let duration = player.currentItem?.duration.seconds ?? 0
        let restart = !t.isNumeric || (duration.isFinite && t.seconds>=duration-0.08)
        let next = AVPlayerItem(url:enabled ? item.url : (item.offURL ?? item.url))
        player.pause()
        player.replaceCurrentItem(with:next)
        player.seek(to:restart ? .zero:t,toleranceBefore:.zero,toleranceAfter:.zero)
        if wasPlaying || restart { player.play() }
    }
    var body: some View {
        VStack(spacing:14) {
            HStack {
                Text(item.exported ? "Exported movie" : "Restored preview").font(.headline)
                if item.offURL != nil {
                    Picker("AI comparison",selection:$enabled) {
                        Text("AI off").tag(false)
                        Text("AI \(item.strength) · \(item.fast ? "Fast" : "Full")").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .onChange(of:enabled) { swap() }
                } else if !item.exported {
                    Text("AI off").foregroundStyle(Color.studioText)
                }
                Spacer()
                Button("Replay",systemImage:"arrow.counterclockwise") { player.seek(to:.zero); player.play() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            PlaybackSurface(player:player).frame(width:800,height:450)
        }.padding(18).onAppear { player.replaceCurrentItem(with:AVPlayerItem(url:item.url)); player.play() }
            .onDisappear { player.pause(); player.replaceCurrentItem(with:nil) }
    }
}
struct Guide: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack { Text("ReelMend guide").font(.title2.bold()); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            Group {
                Text("1   Choose the original movie and a color reference").font(.headline)
                Text("Choose the movie you want to repair, then a local trailer or stills from the same film. The wizard runs Auto and finds matching frames. If you have no reference, use Auto alone. MKV and WebM may need space for a temporary copy.")
                Text("2   Fine-tune in Advanced editor").font(.headline)
                Text("Auto crops only a consistently detected screen. Check the corners in Frame and adjust them if needed. To set them manually, scrub to a bright shot, try Find screen and choose the intended aspect ratio.")
                Text("3   Check light and detail").font(.headline)
                Text("Compare shows all corrections. AI split isolates AI detail. Smooth color estimates missing shades from nearby pixels and stable frames. Reduce Scene depth for intentional colored light. AI can change faces or lettering.")
                Text("4   Review reference matches").font(.headline)
                Text("Review matches and exclude wrong pairs. Keep the reference available. Auto sets color, detail, highlights, shadows and temporal recovery. Advanced editor adjusts each independently.")
                Text("5   Check motion before exporting").font(.headline)
                Text("Click the time to jump. Preview renders six seconds or two with AI. Switch AI off and on in the player. Stills use adjacent frames for recovery. Preview also checks rolling bands and motion history.")
                Text("6   Save a new copy").font(.headline)
                Text("Choose Export movie and a new MP4 filename. You can scrub, compare, zoom and cancel during export. Afterward, play the saved movie, reveal it in Finder or start another restoration.")
            }.fixedSize(horizontal:false,vertical:true)
        }.padding(24).frame(width:565)
    }
}
