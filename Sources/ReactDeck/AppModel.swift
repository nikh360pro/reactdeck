import AVFoundation
import CoreAudio
import Observation
import ReactCore
import SwiftUI

struct Check: Identifiable, Equatable {
    enum Level { case good, warning, problem }
    var id: String
    var level: Level
    var text: String
}

@MainActor @Observable
final class AppModel {
    enum Phase: Equatable { case setup, recording, working(String), done }

    var phase = Phase.setup
    var checks: [Check] = []
    var errorMessage: String?
    var result: EditorPackResult?
    var resultFolder: SessionFolder?
    var interrupted: [SessionFolder] = []
    var syncResult: String?

    // Live readings
    var elapsed = 0.0
    var micLevel: Float = -120
    var desktopLevel: Float = -120
    var markCount = 0
    /// Seconds the source video has played with no comment from the creator.
    var untouched = 0.0
    var warning: String?

    // Choices
    var cameras: [AVCaptureDevice] = []
    var mics: [AVCaptureDevice] = []
    var screens: [ScreenTarget] = []
    var cameraID = UserDefaults.standard.string(forKey: "camera") { didSet { save(cameraID, "camera"); recorder.camera.start(deviceID: cameraID) } }
    var micID = UserDefaults.standard.string(forKey: "mic") { didSet { save(micID, "mic"); recorder.mic.start(deviceID: micID) } }
    var screenTarget: ScreenTarget.Kind? { didSet { Task { await startScreen() } } }
    var fps = UserDefaults.standard.object(forKey: "fps") as? Int ?? 30 { didSet { save(fps, "fps"); Task { await startScreen() } } }
    var showsCursor = UserDefaults.standard.object(forKey: "cursor") as? Bool ?? true { didSet { save(showsCursor, "cursor"); Task { await startScreen() } } }
    var makesShorts = UserDefaults.standard.object(forKey: "shorts") as? Bool ?? true { didSet { save(makesShorts, "shorts") } }
    /// 0 means no reminder.
    var reminderSeconds = UserDefaults.standard.object(forKey: "reminder") as? Int ?? 30 { didSet { save(reminderSeconds, "reminder") } }
    var saveFolder = UserDefaults.standard.url(forKey: "folder")
        ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("ReactDeck") {
        didSet { UserDefaults.standard.set(saveFolder, forKey: "folder") }
    }

    let recorder = Recorder()
    private let hud = HUD()
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var noiseFloor: Float = -60
    private var lastVoice = 0.0
    private var lastSource = 0.0
    private var lastDiskCheck = 0.0
    private var freeBytes: Int64 = .max
    private var restarting: Set<String> = []
    private var loggedWarnings: Set<String> = []

    private var mainWindow: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true } }

    private func save(_ value: Any?, _ key: String) { UserDefaults.standard.set(value, forKey: key) }

    // MARK: Setup

    func launch() async {
        guard timer == nil else { return }
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        interrupted = SessionFolder.interrupted(in: saveFolder)
        Hotkeys.install(toggle: { [weak self] in Task { await self?.toggle() } }, mark: { [weak self] in self?.mark() })
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        _ = await AVCaptureDevice.requestAccess(for: .video)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        await refreshDevices()
        recorder.camera.start(deviceID: cameraID)
        recorder.mic.start(deviceID: micID)
        await startScreen()
        await startDesktopAudio()
    }

    func refreshDevices() async {
        cameras = CameraSource.devices
        mics = MicSource.devices
        screens = await ScreenKit.targets()
    }

    private func startScreen() async {
        guard phase == .setup else { return }
        do { try await recorder.screen.start(target: screenTarget, fps: fps, showsCursor: showsCursor) } catch { recorder.screen.monitor.markStopped() }
    }

    private func startDesktopAudio() async {
        guard phase == .setup || phase == .recording else { return }
        do { try await recorder.desktop.start() } catch { recorder.desktop.monitor.markStopped() }
    }

    // MARK: Recording

    func toggle() async {
        switch phase {
        case .setup, .done: await record()
        case .recording: await stop()
        case .working: break
        }
    }

    func record() async {
        errorMessage = nil
        phase = .setup
        do {
            try recorder.begin(in: saveFolder, fps: fps)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        elapsed = 0
        markCount = 0
        untouched = 0
        warning = nil
        loggedWarnings = []
        lastVoice = CACurrentMediaTime()
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Recording")
        phase = .recording
        hud.show(self)
        mainWindow?.miniaturize(nil)
    }

    func mark() {
        guard phase == .recording else { return }
        recorder.mark()
        markCount += 1
    }

    func stop() async {
        guard phase == .recording else { return }
        phase = .working("Saving your recording")
        hud.hide()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        mainWindow?.deminiaturize(nil)
        NSApp.activate()
        do {
            await open(try await recorder.finish())
        } catch {
            errorMessage = error.localizedDescription
            phase = .setup
        }
    }

    /// Builds (or rebuilds) everything for a finished recording and shows it.
    func open(_ folder: SessionFolder) async {
        phase = .working("Finding your best moments")
        let shorts = makesShorts
        do {
            result = try await Task.detached {
                try await EditorPack.build(folder, makeShorts: shorts) { step in
                    Task { @MainActor in if case .working = self.phase { self.phase = .working(step) } }
                }
            }.value
            resultFolder = folder
            phase = .done
        } catch {
            // The recording itself is already safe on disk at this point.
            errorMessage = "Your recording is saved, but the extras failed: \(error.localizedDescription)"
            NSWorkspace.shared.activateFileViewerSelecting([folder.url])
            phase = .setup
        }
    }

    func recoverInterrupted() async {
        guard let folder = interrupted.first else { return }
        interrupted.removeFirst()
        phase = .working("Recovering your recording")
        do {
            try await EditorPack.recover(folder)
            await open(folder)
        } catch {
            errorMessage = "That recording could not be recovered: \(error.localizedDescription)"
            phase = .setup
        }
    }

    func startOver() {
        result = nil
        phase = .setup
        Task { await refreshDevices(); await startScreen() }
    }

    // MARK: Watching over the recording

    private func tick() {
        let now = CACurrentMediaTime()
        let mic = recorder.mic.monitor.snapshot, desktop = recorder.desktop.monitor.snapshot
        micLevel = mic.idle < 1 ? mic.level : -120
        desktopLevel = desktop.idle < 1 ? desktop.level : -120
        if micLevel > -90 { noiseFloor = min(noiseFloor + 0.02, micLevel) }
        if micLevel > min(max(noiseFloor + 14, -50), -28) { lastVoice = now }
        if desktopLevel > -55 { lastSource = now }
        if now - lastDiskCheck > 5 {
            lastDiskCheck = now
            let values = try? saveFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            freeBytes = values?.volumeAvailableCapacityForImportantUsage ?? .max
        }
        keepAlive(mic: mic, desktop: desktop)
        checks = currentChecks(mic: mic, desktop: desktop)

        guard phase == .recording else { return }
        recorder.tick()
        elapsed = recorder.elapsed
        if now - lastVoice < 0.6 { untouched = 0 } else if now - lastSource < 1.5 { untouched += 0.1 }

        let problem = checks.first { $0.level == .problem } ?? checks.first { $0.level == .warning && $0.id == "mic" }
        warning = problem?.text
        if let problem, loggedWarnings.insert(problem.text).inserted { recorder.log(problem.text) }
        if recorder.writeFailure != nil || freeBytes < 2_000_000_000 {
            errorMessage = "Recording stopped because the disk is full. Everything up to now is saved."
            Task { await stop() }
        }
    }

    /// Restarts a source that went quiet. The shared clock puts it back in the right place.
    private func keepAlive(mic: Snapshot, desktop: Snapshot) {
        guard CGPreflightScreenCaptureAccess() else { return }
        if desktop.stopped || desktop.idle > 5 { restart("desktop") { await self.startDesktopAudio() } }
        // Also when it never started, so the screen does not wait for the camera question at launch.
        if recorder.screen.monitor.snapshot.stopped || recorder.screen.monitor.snapshot.size == nil {
            restart("screen") {
                try? await self.recorder.screen.start(target: self.screenTarget, fps: self.fps, showsCursor: self.showsCursor)
            }
        }
        if mic.idle > 3 { restart("mic") { self.recorder.mic.start(deviceID: self.micID) } }
        if recorder.camera.monitor.snapshot.idle > 3 { restart("camera") { self.recorder.camera.start(deviceID: self.cameraID) } }
    }

    private func restart(_ name: String, _ body: @escaping @MainActor () async -> Void) {
        guard phase == .setup || phase == .recording, restarting.insert(name).inserted else { return }
        Task {
            await body()
            try? await Task.sleep(for: .seconds(5))
            restarting.remove(name)
        }
    }

    typealias Snapshot = (idle: Double, level: Float, peak: Float, size: VideoInfo?, stopped: Bool)

    private func currentChecks(mic: Snapshot, desktop: Snapshot) -> [Check] {
        var list: [Check] = []
        func add(_ id: String, _ level: Check.Level, _ text: String) { list.append(Check(id: id, level: level, text: text)) }

        let camera = recorder.camera.monitor.snapshot
        if camera.idle > 2 { add("camera", .problem, "Camera is not sending a picture") } else { add("camera", .good, "Camera") }

        if !CGPreflightScreenCaptureAccess() {
            add("screen", .problem, "Allow screen recording in System Settings, then reopen the app")
        } else if recorder.screen.monitor.snapshot.stopped || recorder.screen.monitor.snapshot.size == nil {
            add("screen", .problem, "Screen is not being captured")
        } else {
            add("screen", .good, "Screen")
        }

        let micDevice = micID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio)
        if mic.idle > 2 {
            add("mic", .problem, "Mic is not connected")
        } else if mic.level < -85 {
            add("mic", .problem, "Mic is silent. Check its mute button")
        } else if mic.peak > -0.3 {
            add("mic", .warning, "Mic is too loud and distorting. Turn the gain down")
        } else if let type = micDevice?.transportType, UInt32(bitPattern: type) == kAudioDeviceTransportTypeBluetooth {
            add("mic", .warning, "Bluetooth mics sound like a phone call. Use a wired mic")
        } else {
            add("mic", .good, "Mic")
        }

        if desktop.stopped || desktop.idle > 3 { add("desktop", .problem, "Desktop audio is not being captured") } else { add("desktop", .good, "Desktop audio") }

        if AudioOutput.isBuiltInSpeaker {
            add("headphones", .warning, "Plug in headphones, or the video's sound leaks into your mic")
        } else {
            add("headphones", .good, "Headphones")
        }

        let bytesPerHour: Double = 20_000_000_000
        let hours = Double(freeBytes) / bytesPerHour
        if hours < 0.5 {
            add("disk", .problem, "Only about \(Int(hours * 60)) minutes of disk space left")
        } else {
            add("disk", hours < 2 ? .warning : .good, hours > 24 ? "Disk space" : String(format: "About %.0f h of disk space", hours.rounded(.down)))
        }
        return list
    }
}

enum AudioOutput {
    /// True when sound plays from the Mac's own speakers instead of headphones.
    static var isBuiltInSpeaker: Bool {
        var device = AudioDeviceID(0)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, &device) else { return false }
        var transport = UInt32(0), source = UInt32(0)
        guard read(device, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &transport), transport == kAudioDeviceTransportTypeBuiltIn else { return false }
        return read(device, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, &source) && source == 0x6973_706B // 'ispk'
    }

    private static func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: inout UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
    }
}
