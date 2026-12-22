import AVFoundation
import ReactCore
import SwiftUI

struct MainView: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            Theme.ground.ignoresSafeArea()
            switch model.phase {
            case .setup, .recording: SetupView(model: model)
            case .working(let step): WorkingView(step: step)
            case .done: if let result = model.result { ResultView(model: model, result: result) }
            }
        }
        .foregroundStyle(.white)
        .frame(minWidth: 1040, minHeight: 700)
        .preferredColorScheme(.dark)
        .alert("Sync check", isPresented: .init(get: { model.syncResult != nil }, set: { if !$0 { model.syncResult = nil } })) {
            Button("Done") {}
        } message: { Text(model.syncResult ?? "") }
        .task { await model.launch() }
    }
}

// MARK: Setup

private struct SetupView: View {
    @Bindable var model: AppModel
    @State private var showsSettings = false

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Text("ReactDeck").font(.system(size: 17, weight: .bold))
                Spacer()
                Button { showsSettings.toggle() } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                    .buttonStyle(SoftButton())
                    .popover(isPresented: $showsSettings, arrowEdge: .bottom) { SettingsView(model: model) }
            }
            if let folder = model.interrupted.first {
                Banner(text: "Your last recording was interrupted. It can be saved.", color: Theme.voice, button: "Recover it") {
                    Task { await model.recoverInterrupted() }
                }
                .id(folder.url)
            }
            if let message = model.errorMessage {
                Banner(text: message, color: Theme.record, button: "Dismiss") { model.errorMessage = nil }
            }
            stage
            HStack(spacing: 14) {
                SoundCard(title: "Your mic", color: Theme.voice, level: model.micLevel) {
                    Picker("Mic", selection: $model.micID) {
                        Text("Default mic").tag(String?.none)
                        ForEach(model.mics, id: \.uniqueID) { Text($0.localizedName).tag(String?.some($0.uniqueID)) }
                    }
                }
                SoundCard(title: "Desktop audio", color: Theme.source, level: model.desktopLevel) {
                    Text("Everything your Mac plays").foregroundStyle(Theme.quiet)
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(24)
        .disabled(model.phase == .recording)
    }

    /// Face left, screen right: the layout the files are used in.
    private var stage: some View {
        HStack(spacing: 2) {
            StagePane {
                CameraPreview(session: model.recorder.camera.session)
            } picker: {
                Picker("Camera", selection: $model.cameraID) {
                    Text("Default camera").tag(String?.none)
                    ForEach(model.cameras, id: \.uniqueID) { Text($0.localizedName).tag(String?.some($0.uniqueID)) }
                }
            }
            StagePane {
                LayerView(layer: model.recorder.screen.preview)
            } picker: {
                Picker("Screen", selection: $model.screenTarget) {
                    Text("Main screen").tag(ScreenTarget.Kind?.none)
                    ForEach(model.screens) { Text($0.title).tag(ScreenTarget.Kind?.some($0.kind)) }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .onHover { if $0 { Task { await model.refreshDevices() } } }
    }

    private var footer: some View {
        let issues = model.checks.filter { $0.level != .good }
        return HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 7) {
                if issues.isEmpty {
                    Label("Everything is ready", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.good)
                    Text("Camera, screen, mic and desktop audio are all live.").foregroundStyle(Theme.quiet)
                } else {
                    ForEach(issues) { check in
                        Label(check.text, systemImage: check.level == .problem ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(check.level == .problem ? Theme.record : Theme.voice)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("⌃⌥R  start and stop")
                Text("⌃⌥M  mark a moment")
            }
            .font(.system(size: 12)).foregroundStyle(Theme.quiet)
            Button { Task { await model.toggle() } } label: {
                HStack(spacing: 12) {
                    Circle().fill(.white).frame(width: 14, height: 14)
                    Text("Record").font(.system(size: 19, weight: .bold))
                }
                .padding(.horizontal, 34).padding(.vertical, 17)
                .background(Theme.record, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Starts camera, screen, mic and desktop audio together")
        }
        .frame(minHeight: 84)
    }
}

private struct StagePane<Content: View, Choice: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var picker: Choice
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            content
            picker.labelsHidden().pickerStyle(.menu).fixedSize().padding(12)
        }
        .aspectRatio(16 / 10, contentMode: .fit)
    }
}

private struct SoundCard<Detail: View>: View {
    var title: String
    var color: Color
    var level: Float
    @ViewBuilder var detail: Detail
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer()
                detail.labelsHidden().fixedSize()
            }
            .frame(height: 22)
            Meter(level: level, color: color)
        }
        .padding(16)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct Banner: View {
    var text: String
    var color: Color
    var button: String
    var action: () -> Void
    var body: some View {
        HStack {
            Text(text).font(.system(size: 13, weight: .medium))
            Spacer()
            Button(button, action: action).buttonStyle(SoftButton())
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct SettingsView: View {
    @Bindable var model: AppModel
    var body: some View {
        Form {
            Picker("Frame rate", selection: $model.fps) { Text("30 fps").tag(30); Text("60 fps").tag(60) }
            Picker("Remind me to comment after", selection: $model.reminderSeconds) {
                Text("Never").tag(0)
                ForEach([15, 30, 60, 120], id: \.self) { Text("\($0) seconds").tag($0) }
            }
            Toggle("Make vertical Shorts after recording", isOn: $model.makesShorts)
            Toggle("Show the mouse pointer", isOn: $model.showsCursor)
            LabeledContent("Save to") {
                Button(model.saveFolder.lastPathComponent) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { model.saveFolder = url }
                }
            }
            LabeledContent("Sync") { Button("Run sync check") { Task { await model.runSyncCheck() } } }
        }
        .formStyle(.grouped)
        .frame(width: 400)
    }
}

// MARK: After recording

private struct WorkingView: View {
    var step: String
    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(step).font(.system(size: 17, weight: .semibold))
            Text("Your recording is kept in your save folder.").foregroundStyle(Theme.quiet)
        }
    }
}

struct ResultView: View {
    var model: AppModel
    var result: EditorPackResult

    var body: some View {
        let analysis = result.analysis
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Timecode.clock(analysis.duration)) recorded").font(.system(size: 34, weight: .bold)).monospacedDigit()
                        Text("Four files, same first frame, same length. Rough cut: \(Timecode.clock(result.roughCutLength)).")
                            .foregroundStyle(Theme.quiet)
                    }
                    Spacer()
                    Button("New recording") { model.startOver() }.buttonStyle(SoftButton())
                    Button("Open folder") { if let folder = model.resultFolder { NSWorkspace.shared.activateFileViewerSelecting([folder.camera]) } }
                        .buttonStyle(SoftButton(filled: true))
                }
                if !result.manifest.log.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(result.manifest.log.enumerated()), id: \.offset) { _, entry in
                            Label("\(Timecode.clock(entry.time))  \(entry.message)", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 13)).foregroundStyle(Theme.voice)
                        }
                    }
                }
                SessionMap(analysis: analysis)
                HStack(alignment: .top, spacing: 14) {
                    moments
                    stretches
                }
            }
            .padding(30)
        }
    }

    private var moments: some View {
        Panel(title: "Best moments") {
            if result.analysis.moments.isEmpty { Text("None found this time.").foregroundStyle(Theme.quiet) }
            ForEach(Array(result.analysis.moments.enumerated()), id: \.offset) { index, moment in
                HStack {
                    Text(Timecode.clock(moment.time)).monospacedDigit().fontWeight(.semibold).frame(width: 64, alignment: .leading)
                    Text(moment.markedByHand ? "You marked this" : "Big reaction").foregroundStyle(Theme.quiet)
                    Spacer()
                    if index < result.shorts.count { Button("Play Short") { NSWorkspace.shared.open(result.shorts[index]) }.buttonStyle(SoftButton()) }
                }
            }
        }
    }

    private var stretches: some View {
        let list = result.analysis.untouchedStretches().prefix(5)
        return Panel(title: "Longest parts without your voice") {
            if list.isEmpty { Text("Nothing over 20 seconds.").foregroundStyle(Theme.quiet) }
            ForEach(Array(list.enumerated()), id: \.offset) { _, part in
                HStack {
                    Text("\(Timecode.clock(part.start)) – \(Timecode.clock(part.end))").monospacedDigit()
                    Spacer()
                    Text(Timecode.clock(part.length)).monospacedDigit().fontWeight(.semibold)
                }
                .frame(minHeight: 32)
            }
            Text("Trimming or talking over these adds more of you. No length is guaranteed safe from claims.")
                .font(.system(size: 12)).foregroundStyle(Theme.quiet).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Panel<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 15, weight: .semibold))
            content
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(18)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// The whole recording at a glance: voice on top, video below, moments as pins.
private struct SessionMap: View {
    var analysis: Analysis
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Canvas { context, size in
                let scale = size.width / CGFloat(max(1, analysis.duration))
                let lane = (size.height - 26) / 2
                let lanes: [(CGFloat, Color, (Segment.Kind) -> Bool)] = [
                    (18, Theme.voice, { $0 == .talking || $0 == .talkingOver }),
                    (22 + lane, Theme.source, { $0.sourcePlaying }),
                ]
                for (y, color, isOn) in lanes {
                    context.fill(Path(roundedRect: CGRect(x: 0, y: y, width: size.width, height: lane), cornerRadius: 5), with: .color(Theme.panel))
                    for segment in analysis.segments where isOn(segment.kind) {
                        let rect = CGRect(x: CGFloat(segment.start) * scale, y: y, width: max(1, CGFloat(segment.length) * scale), height: lane)
                        context.fill(Path(rect), with: .color(color))
                    }
                }
                for moment in analysis.moments {
                    let x = CGFloat(moment.time) * scale
                    context.fill(Path(ellipseIn: CGRect(x: x - 5, y: 0, width: 10, height: 10)), with: .color(Theme.record))
                    context.fill(Path(CGRect(x: x - 0.75, y: 8, width: 1.5, height: size.height - 8)), with: .color(Theme.record))
                }
            }
            .frame(height: 110)
            .accessibilityLabel("Map of the recording")
            HStack(spacing: 20) {
                legend(Theme.voice, "Your voice")
                legend(Theme.source, "Video playing")
                legend(Theme.record, "Best moments")
                Spacer()
                Text(Timecode.clock(analysis.duration)).monospacedDigit()
            }
            .font(.system(size: 12)).foregroundStyle(Theme.quiet)
        }
    }
    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 6) { Circle().fill(color).frame(width: 8, height: 8); Text(text) }
    }
}

// MARK: Previews

struct CameraPreview: NSViewRepresentable {
    var session: AVCaptureSession
    func makeNSView(context: Context) -> NSView {
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        return HostingLayerView(layer)
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct LayerView: NSViewRepresentable {
    var layer: AVSampleBufferDisplayLayer
    func makeNSView(context: Context) -> NSView {
        layer.videoGravity = .resizeAspect
        return HostingLayerView(layer)
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

private final class HostingLayerView: NSView {
    private let content: CALayer
    init(_ content: CALayer) {
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(content)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = bounds
        CATransaction.commit()
    }
}
