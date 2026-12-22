import AVFoundation
import ReactCore

/// Starts and stops all four files on the same frame.
@MainActor
final class Recorder {
    let camera = CameraSource()
    let mic = MicSource()
    let screen = ScreenSource()
    let desktop = DesktopAudioSource()

    private(set) var folder: SessionFolder?
    private(set) var manifest: SessionManifest?
    private var start = CMTime.zero
    private var cameraWriter: VideoTrackWriter?
    private var screenWriter: VideoTrackWriter?
    private var micWriter: AudioTrackWriter?
    private var desktopWriter: AudioTrackWriter?
    private var pump: Task<Void, Never>?

    var elapsed: Double { manifest == nil ? 0 : max(0, (HostClock.now - start).seconds) }

    func begin(in parent: URL, fps: Int) throws {
        let folder = try SessionFolder.create(in: parent)
        var manifest = SessionManifest(fps: fps)
        let cameraNow = camera.monitor.snapshot, screenNow = screen.monitor.snapshot
        manifest.camera = cameraNow.idle < 2 ? cameraNow.size : nil
        // A still screen sends nothing new, so only a stopped one counts as missing.
        manifest.screen = screenNow.stopped ? nil : screenNow.size
        manifest.hasMic = mic.monitor.snapshot.idle < 2
        manifest.hasDesktop = true
        guard manifest.camera != nil || manifest.screen != nil else { throw RecorderError.nothingToRecord }

        // Opening encoders is slow, so do it all first; the start time is picked once they are ready.
        if let info = manifest.camera {
            cameraWriter = try VideoTrackWriter(url: folder.camera, info: info, fps: fps, bitrate: bitrate(info, fps: 30, bitsPerPixel: 0.26))
        }
        if let info = manifest.screen {
            screenWriter = try VideoTrackWriter(url: folder.screen, info: info, fps: fps, bitrate: bitrate(info, fps: fps, bitsPerPixel: 0.12))
        }
        if manifest.hasMic { micWriter = try AudioTrackWriter(url: folder.mic, channels: 1, bits: 24) }
        desktopWriter = try AudioTrackWriter(url: folder.desktop, channels: 2, bits: 16)
        try folder.save(manifest)

        start = HostClock.now + CMTime(value: 1, timescale: 5)
        cameraWriter?.arm(start: start)
        screenWriter?.arm(start: start)
        micWriter?.arm(start: start)
        desktopWriter?.arm(start: start)
        camera.setWriter(cameraWriter)
        screen.setWriter(screenWriter)
        mic.setWriter(micWriter)
        desktop.setWriter(desktopWriter)
        // Keeps still pictures flowing to disk. The encoder takes only a few frames at a time, so
        // without this a screen that was still falls behind and loses the next changes. It runs
        // apart from the interface, which may be busy.
        pump = Task.detached { [camera, screen] in
            while !Task.isCancelled {
                camera.advance()
                screen.advance()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        self.folder = folder
        self.manifest = manifest
    }

    private func bitrate(_ info: VideoInfo, fps: Int, bitsPerPixel: Double) -> Int {
        Int(Double(info.width * info.height * fps) * bitsPerPixel)
    }

    // `elapsed` reads the manifest, so it must be worked out before the manifest is changed.
    // Swift stops the app if both happen in one step.
    func mark() {
        let time = elapsed
        manifest?.marks.append(time)
        save()
    }

    func log(_ message: String) {
        let time = elapsed
        manifest?.log.append(LogEntry(time: time, message: message))
        save()
    }

    private func save() { if let folder, let manifest { try? folder.save(manifest) } }

    func finish() async throws -> SessionFolder {
        guard let folder, var manifest else { throw RecorderError.nothingToRecord }
        // End just ahead of now: nothing on disk is that new yet, so every file can stop on this frame.
        let length = (HostClock.now - start).seconds + 0.1
        let frames = max(1, Int((length * Double(manifest.fps)).rounded(.up)))
        let samples = frames * AudioTrackWriter.sampleRate / manifest.fps
        camera.setLimit(frames: frames)
        screen.setLimit(frames: frames)
        mic.setLimit(frames: samples)
        desktop.setLimit(frames: samples)
        // Let sound and pictures still travelling through the system arrive before closing.
        try await Task.sleep(for: .milliseconds(700))
        pump?.cancel()
        camera.setWriter(nil)
        screen.setWriter(nil)
        mic.setWriter(nil)
        desktop.setWriter(nil)
        self.manifest = nil
        self.folder = nil

        var problems: [String] = []
        func close(_ name: String, _ body: () async throws -> Void) async {
            do { try await body() } catch { problems.append("\(name) stopped early: \(error.localizedDescription)") }
        }
        await close("Mic file") { try micWriter?.finish(frames: samples) }
        await close("Desktop audio file") { try desktopWriter?.finish(frames: samples) }
        await close("Camera file") { try await cameraWriter?.finish(frames: frames) }
        await close("Screen file") { try await screenWriter?.finish(frames: frames) }
        (cameraWriter, screenWriter, micWriter, desktopWriter) = (nil, nil, nil, nil)

        manifest.durationFrames = frames
        manifest.log += problems.map { LogEntry(time: Double(frames) / Double(manifest.fps), message: $0) }
        manifest.state = problems.isEmpty ? .recorded : .recording
        try folder.save(manifest)
        // A full disk can cut files short; the same repair used after a crash evens them out.
        if !problems.isEmpty { try await EditorPack.recover(folder) }
        return folder
    }

    var writeFailure: Error? {
        cameraWriter?.failure ?? screenWriter?.failure ?? micWriter?.failure ?? desktopWriter?.failure
    }
}

enum RecorderError: LocalizedError {
    case nothingToRecord
    var errorDescription: String? { "No camera or screen is available to record." }
}
