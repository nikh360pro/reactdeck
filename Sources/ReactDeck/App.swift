import ReactCore
import SwiftUI

@main
struct ReactDeckApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("ReactDeck", id: "main") { MainView(model: delegate.model) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1160, height: 780)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        // Used by the automated build to test real screen capture.
        if let index = arguments.firstIndex(of: "--synccheck"), index + 1 < arguments.count {
            Task { await SelfTest.run(model, output: URL(fileURLWithPath: arguments[index + 1])) }
        } else if let index = arguments.firstIndex(of: "--open"), index + 1 < arguments.count {
            Task { await model.open(SessionFolder(url: URL(fileURLWithPath: arguments[index + 1]))) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { model.phase != .recording }

    /// Quitting mid-recording saves first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.phase == .recording else { return .terminateNow }
        Task {
            _ = try? await model.recorder.finish()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@MainActor
enum SelfTest {
    static func run(_ model: AppModel, output: URL) async {
        do {
            try await Task.sleep(for: .seconds(4))
            // A normal recording first, exactly as the Record button makes it.
            model.saveFolder = output
            await model.record()
            try await Task.sleep(for: .seconds(2))
            model.mark()
            try await Task.sleep(for: .seconds(2))
            await model.stop()
            let normal = model.result?.manifest
            print("SYNCCHECK normal recording: frames=\(normal?.durationFrames ?? 0) screen=\(normal?.screen.map { "\($0.width)x\($0.height)" } ?? "none") mic=\(normal?.hasMic ?? false) marks=\(normal?.marks ?? []) error=\(model.errorMessage ?? "none") log=\(normal?.log.map(\.message) ?? [])")

            // Stops the normal start-up from swapping streams underneath the check.
            model.phase = .working("Checking sync")
            let outcome = try await SyncCheck.run(model.recorder, in: output, fps: 30, flashes: 12)
            let manifest = try outcome.folder.load()
            print("SYNCCHECK codec=\(VideoTrackWriter.bestCodec.rawValue) frames=\(manifest.durationFrames) camera=\(manifest.camera != nil) screen=\(manifest.screen.map { "\($0.width)x\($0.height)" } ?? "none") mic=\(manifest.hasMic)")
            print("SYNCCHECK flashes=\(outcome.flashes) desktop=\(outcome.desktopBeeps) mic=\(outcome.micBeeps)")
            print("SYNCCHECK " + outcome.summary.replacingOccurrences(of: "\n", with: " | "))
            _ = try await EditorPack.build(outcome.folder, makeShorts: true) { print("SYNCCHECK step: \($0)") }
            print("SYNCCHECK done")
            exit(0)
        } catch {
            print("SYNCCHECK failed: \(error)")
            exit(1)
        }
    }
}
