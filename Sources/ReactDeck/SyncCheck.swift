import AppKit
import AVFoundation
import ReactCore

/// Flashes the screen and beeps at the same instant, records it, and measures the result.
@MainActor
enum SyncCheck {
    struct Outcome {
        var folder: SessionFolder
        var flashes: [Double]
        var desktopBeeps: [Double]
        var micBeeps: [Double]

        /// Typical distance between each flash and its beep, in milliseconds.
        static func offset(_ flashes: [Double], _ beeps: [Double]) -> Double? {
            let gaps = flashes.compactMap { flash in beeps.map { $0 - flash }.min { abs($0) < abs($1) } }.filter { abs($0) < 0.4 }.sorted()
            return gaps.isEmpty ? nil : gaps[gaps.count / 2] * 1000
        }

        var summary: String {
            func line(_ name: String, _ beeps: [Double]) -> String {
                guard let offset = Self.offset(flashes, beeps) else { return "\(name): not heard" }
                return String(format: "%@: %+.0f ms", name, offset)
            }
            return flashes.isEmpty ? "The flash was not seen on the recorded screen." :
                "Sound compared with the picture\n\(line("Desktop audio", desktopBeeps))\n\(line("Mic", micBeeps))"
        }
    }

    static func run(_ recorder: Recorder, in parent: URL, fps: Int, flashes: Int = 4) async throws -> Outcome {
        try await recorder.screen.start(target: nil, fps: fps, showsCursor: false, showSelf: true)
        try await recorder.desktop.start(includeSelf: true)

        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.backgroundColor = .black
        window.orderFrontRegardless()
        defer { window.close() }

        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let beep = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 7200)!
        beep.frameLength = 7200
        for channel in 0..<2 { for i in 0..<7200 { beep.floatChannelData![channel][i] = sin(Float(i) * 2 * .pi * 1000 / 48_000) * 0.5 } }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        let canPlay = (try? engine.start()) != nil
        if canPlay { player.play() }

        try await Task.sleep(for: .seconds(1))
        try recorder.begin(in: parent, fps: fps)
        for _ in 0..<flashes {
            try await Task.sleep(for: .milliseconds(1200))
            window.backgroundColor = .white
            window.displayIfNeeded()
            if canPlay { player.scheduleBuffer(beep, completionHandler: nil) }
            try await Task.sleep(for: .milliseconds(250))
            window.backgroundColor = .black
        }
        try await Task.sleep(for: .milliseconds(800))
        let folder = try await recorder.finish()
        let manifest = try folder.load()
        return Outcome(
            folder: folder,
            flashes: manifest.screen == nil ? [] : try await SyncAnalyzer.flashes(in: folder.screen),
            desktopBeeps: try SyncAnalyzer.beeps(in: folder.desktop),
            micBeeps: manifest.hasMic ? try SyncAnalyzer.beeps(in: folder.mic) : [])
    }
}

extension AppModel {
    func runSyncCheck() async {
        guard phase == .setup else { return }
        phase = .working("Checking sync. Your screen will flash and beep")
        do {
            let outcome = try await SyncCheck.run(recorder, in: FileManager.default.temporaryDirectory, fps: fps)
            syncResult = outcome.summary
            try? FileManager.default.removeItem(at: outcome.folder.url)
        } catch {
            errorMessage = error.localizedDescription
        }
        phase = .setup
        try? await recorder.screen.start(target: screenTarget, fps: fps, showsCursor: showsCursor)
        try? await recorder.desktop.start()
    }
}
