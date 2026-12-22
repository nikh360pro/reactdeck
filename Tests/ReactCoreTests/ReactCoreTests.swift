import AVFoundation
import XCTest
@testable import ReactCore

final class ReactCoreTests: XCTestCase {
    private var folder: URL!
    private let start = CMTime(seconds: 1000, preferredTimescale: 1_000_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func at(_ seconds: Double) -> CMTime { start + CMTime(seconds: seconds, preferredTimescale: 1_000_000_000) }

    private func beep(_ t: Double, every period: Double) -> Float {
        t.truncatingRemainder(dividingBy: period) < 0.1 && t > 0.5 ? Float(sin(t * 2 * .pi * 1000)) * 0.5 : 0
    }

    // MARK: Audio sync

    /// A mic clock 200 ppm fast would be 24 ms out after two minutes (0.7 s an hour).
    func testDriftingMicStaysLocked() throws {
        for ppm in [200.0, -200.0] {
            let url = folder.appendingPathComponent("mic\(ppm).wav")
            let writer = try AudioTrackWriter(url: url, channels: 1, bits: 24)
            writer.arm(start: start)
            let rate = 48_000 * (1 + ppm / 1_000_000)
            var sample = -300
            while Double(sample) / rate < 120 {
                let chunk = (0..<480).map { beep(Double(sample + $0) / rate, every: 10) }
                writer.append([chunk], at: at(Double(sample) / rate + Double.random(in: -0.0002...0.0002)))
                sample += 480
            }
            try writer.finish(frames: 120 * 48_000)
            // The beep due exactly at the end may land inside the last few milliseconds.
            let found = try SyncAnalyzer.beeps(in: url)
            for time in found.dropFirst(11) { XCTAssertEqual(time, 120, accuracy: 0.003) }
            let beeps = found.prefix(11)
            XCTAssertEqual(beeps.count, 11)
            for (i, time) in beeps.enumerated() { XCTAssertEqual(time, Double(i + 1) * 10, accuracy: 0.003) }
            XCTAssertEqual(writer.gaps, 0)
            XCTAssertEqual(try WAV.format(of: url).frames, 120 * 48_000)
        }
    }

    func testUnpluggedMicLeavesSilenceNotAShift() throws {
        let url = folder.appendingPathComponent("mic.wav")
        let writer = try AudioTrackWriter(url: url, channels: 1, bits: 24)
        writer.arm(start: start)
        for i in 0..<3000 where !(1200..<1750).contains(i) {
            let t = Double(i) / 100
            writer.append([(0..<480).map { beep(t + Double($0) / 48_000, every: 5) }], at: at(t))
        }
        try writer.finish(frames: 30 * 48_000)
        // 15 s falls inside the unplugged part.
        let beeps = try SyncAnalyzer.beeps(in: url)
        XCTAssertEqual(beeps.map { ($0).rounded() }, [5, 10, 20, 25])
        for time in beeps { XCTAssertEqual(time, time.rounded(), accuracy: 0.003) }
        XCTAssertEqual(writer.gaps, 1)
    }

    // MARK: Video sync

    private func picture(_ luma: Int32, width: Int = 640, height: Int = 360) -> CVPixelBuffer {
        var buffer: CVPixelBuffer!
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), luma, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * height)
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func videoWriter(_ name: String, codec: AVVideoCodecType = VideoTrackWriter.bestCodec) throws -> VideoTrackWriter {
        let writer = try VideoTrackWriter(url: folder.appendingPathComponent(name), info: VideoInfo(width: 640, height: 360), fps: 30, bitrate: 2_000_000, codec: codec)
        writer.arm(start: start)
        return writer
    }

    /// Tests push frames faster than real time, so wait for the encoder to take each one.
    private func push(_ writer: VideoTrackWriter, _ buffer: CVPixelBuffer, _ t: Double) {
        writer.append(buffer, at: at(t))
        let deadline = Date().addingTimeInterval(5)
        while writer.framesWritten < Int((t * 30).rounded(.down)), Date() < deadline {
            usleep(1000)
            writer.advance(to: at(t))
        }
    }

    /// A screen only sends a picture when something changes. The file must still be constant rate.
    func testStillScreenKeepsExactLengthAndTiming() async throws {
        let writer = try videoWriter("screen.mov")
        let dark = picture(40), bright = picture(230)
        push(writer, dark, -0.2)
        for second in [2.0, 5.0, 9.0] {
            push(writer, bright, second)
            push(writer, dark, second + 0.2)
        }
        try await writer.finish(frames: 300)
        XCTAssertEqual(writer.framesWritten, 300)

        let url = folder.appendingPathComponent("screen.mov")
        let flashes = try await SyncAnalyzer.flashes(in: url)
        XCTAssertEqual(flashes.count, 3)
        for (found, expected) in zip(flashes, [2.0, 5.0, 9.0]) { XCTAssertEqual(found, expected, accuracy: 0.034) }
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
        let (rate, range) = try await track.load(.nominalFrameRate, .timeRange)
        XCTAssertEqual(rate, 30, accuracy: 0.01)
        XCTAssertEqual(range.duration.seconds, 10, accuracy: 0.001)
    }

    /// Worst case: the camera's frames land halfway between two slots and wobble.
    func testJitteryCameraDoesNotStutter() async throws {
        let writer = try videoWriter("camera.mov")
        let frame = picture(100)
        for i in 0..<300 { push(writer, frame, (Double(i) + 0.5 + Double.random(in: -0.2...0.2)) / 30) }
        try await writer.finish(frames: 300)
        XCTAssertLessThanOrEqual(writer.repeatedFrames, 3)
    }

    /// Two pictures can land in one frame. If the screen then goes still, the newer one must stay.
    func testLastPictureBeforeAStillScreenWins() async throws {
        let writer = try videoWriter("last.mov")
        push(writer, picture(40), 0)
        push(writer, picture(40), 1)
        push(writer, picture(230), 1.003)
        try await writer.finish(frames: 90)
        let flashes = try await SyncAnalyzer.flashes(in: folder.appendingPathComponent("last.mov"))
        XCTAssertEqual(flashes.count, 1)
        XCTAssertEqual(flashes.first ?? 0, 1, accuracy: 0.034)
    }

    func testDifferentSizedPictureIsFitted() async throws {
        let writer = try videoWriter("window.mov", codec: .hevc)
        push(writer, picture(100), 0)
        push(writer, picture(200, width: 400, height: 400), 1)
        try await writer.finish(frames: 60)
        XCTAssertEqual(writer.framesWritten, 60)
        XCTAssertNil(writer.failure)
    }

    // MARK: Analysis

    private func speech(_ ranges: [ClosedRange<Double>], loud: ClosedRange<Double>? = nil, length: Double, channels: Int, bits: Int, to url: URL) throws {
        let writer = try AudioTrackWriter(url: url, channels: channels, bits: bits)
        writer.arm(start: start)
        for i in 0..<Int(length * 100) {
            let t = Double(i) / 100
            let on = ranges.contains { $0.contains(t) }
            let gain: Float = loud?.contains(t) == true ? 0.8 : on ? 0.1 : 0.0005
            let chunk = (0..<480).map { _ in Float.random(in: -1...1) * gain }
            writer.append(Array(repeating: chunk, count: channels), at: at(t))
        }
        try writer.finish(frames: Int(length * 48_000))
    }

    private func analysedSession() throws -> (SessionFolder, SessionManifest) {
        let session = SessionFolder(url: folder)
        // Talk, watch, talk over, pause to talk (with a big laugh at 41), nothing, watch.
        try speech([2...10, 30...50], loud: 40.5...42, length: 80, channels: 1, bits: 24, to: session.mic)
        let desktop = try AudioTrackWriter(url: session.desktop, channels: 2, bits: 16)
        desktop.arm(start: start)
        for i in 0..<8000 {
            let t = Double(i) / 100
            let gain: Float = (10...35).contains(t) || t >= 60 ? 0.2 : 0
            let chunk = (0..<480).map { _ in Float.random(in: -1...1) * gain }
            desktop.append([chunk, chunk], at: at(t))
        }
        try desktop.finish(frames: 80 * 48_000)
        var manifest = SessionManifest(fps: 30)
        manifest.durationFrames = 2400
        manifest.state = .recorded
        manifest.hasMic = true
        manifest.hasDesktop = true
        manifest.camera = VideoInfo(width: 1920, height: 1080)
        manifest.screen = VideoInfo(width: 3024, height: 1964)
        manifest.marks = [70]
        try session.save(manifest)
        return (session, manifest)
    }

    func testFindsWhatHappened() throws {
        let (session, manifest) = try analysedSession()
        let analysis = try Analysis.run(mic: session.mic, desktop: session.desktop, duration: 80, marks: manifest.marks)
        XCTAssertEqual(analysis.segments.map(\.kind), [.quiet, .talking, .watching, .talkingOver, .talking, .quiet, .watching])
        for (segment, end) in zip(analysis.segments, [2.0, 10, 30, 35, 50, 60, 80]) { XCTAssertEqual(segment.end, end, accuracy: 0.11) }
        XCTAssertEqual(analysis.moments.count, 2)
        XCTAssertEqual(analysis.moments[0].time, 41.2, accuracy: 0.6)
        XCTAssertFalse(analysis.moments[0].markedByHand)
        XCTAssertTrue(analysis.moments[1].markedByHand)

        let cuts = RoughCut.build(analysis, fps: 30, frames: 2400)
        XCTAssertEqual(cuts.map(\.layout), [.face, .screenWithFace, .face, .screenWithFace])
        let length = Double(cuts.reduce(0) { $0 + $1.end - $1.start }) / 30
        XCTAssertEqual(length, 68.75, accuracy: 0.4)
        for (a, b) in zip(cuts, cuts.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
    }

    func testPremiereFilesAreWellFormed() async throws {
        let (session, _) = try analysedSession()
        let result = try await EditorPack.build(session, makeShorts: false) { _ in }
        XCTAssertEqual(result.roughCutLength, 68.75, accuracy: 0.4)
        for url in [session.fullSync, session.roughCut] {
            let xml = try XMLDocument(contentsOf: url)
            let defined = try xml.nodes(forXPath: "//file[pathurl]/@id").compactMap(\.stringValue)
            XCTAssertEqual(defined.count, 4)
            XCTAssertEqual(Set(defined).count, 4)
            for track in try xml.nodes(forXPath: "//track") {
                var position = 0
                for clip in try track.nodes(forXPath: "clipitem") {
                    func number(_ name: String) throws -> Int { Int(try clip.nodes(forXPath: name)[0].stringValue!)! }
                    XCTAssertGreaterThanOrEqual(try number("start"), position)
                    XCTAssertEqual(try number("end") - number("start"), try number("out") - number("in"))
                    XCTAssertLessThanOrEqual(try number("out"), 2400)
                    position = try number("end")
                }
            }
            XCTAssertEqual(try xml.nodes(forXPath: "//marker").count, 2)
        }
        // The laugh lasts from 40.5 to 42, and the noise is random, so its loudest second varies.
        let report = try String(contentsOf: session.report, encoding: .utf8)
        XCTAssertNotNil(report.range(of: "0:4[01]  big reaction", options: .regularExpression))
    }

    func testPathsPremiereCanRead() {
        XCTAssertEqual(PremiereXML.pathURL(URL(fileURLWithPath: "/Users/zoé/My & Vids/a.mov")),
                       "file://localhost/Users/zo%C3%A9/My%20&amp;%20Vids/a.mov")
    }

    // MARK: Shorts

    func testShortIsAFinishedVerticalVideo() async throws {
        let session = SessionFolder(url: folder)
        for name in ["camera.mov", "screen.mov"] {
            let writer = try videoWriter(name)
            for second in 0..<12 { push(writer, picture(Int32(60 + second * 10)), Double(second)) }
            try await writer.finish(frames: 360)
        }
        try speech([2...10], length: 12, channels: 1, bits: 24, to: session.mic)
        try speech([4...8], length: 12, channels: 2, bits: 16, to: session.desktop)
        var manifest = SessionManifest(fps: 30)
        manifest.durationFrames = 360
        manifest.state = .recorded
        manifest.camera = VideoInfo(width: 640, height: 360)
        manifest.screen = VideoInfo(width: 640, height: 360)
        manifest.hasMic = true
        manifest.hasDesktop = true
        manifest.marks = [8]
        try session.save(manifest)

        let result = try await EditorPack.build(session, makeShorts: true) { _ in }
        let short = AVURLAsset(url: try XCTUnwrap(result.shorts.first))
        let video = try await short.loadTracks(withMediaType: .video), audio = try await short.loadTracks(withMediaType: .audio)
        let size = try await XCTUnwrap(video.first).load(.naturalSize), length = try await short.load(.duration).seconds
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(audio.count, 1)
        XCTAssertEqual(length, 12, accuracy: 0.1)
    }

    // MARK: Safety

    func testCrashedRecordingIsRecovered() async throws {
        let session = SessionFolder(url: folder)
        var manifest = SessionManifest(fps: 30)
        manifest.camera = VideoInfo(width: 640, height: 360)
        manifest.hasMic = true
        try session.save(manifest)
        let video = try videoWriter("camera.mov")
        let audio = try AudioTrackWriter(url: session.mic, channels: 1, bits: 24)
        audio.arm(start: start)
        for i in 0..<600 { push(video, picture(Int32(40 + i % 150)), Double(i) / 30) }
        for i in 0..<2000 { audio.append([[Float](repeating: 0.1, count: 480)], at: at(Double(i) / 100)) }
        try await Task.sleep(for: .seconds(1))

        // Neither writer is ever finished, exactly like a crash.
        XCTAssertEqual(SessionFolder.interrupted(in: folder.deletingLastPathComponent()).filter { $0.url.lastPathComponent == folder.lastPathComponent }.count, 1)
        try await EditorPack.recover(session)
        let recovered = try session.load()
        XCTAssertEqual(recovered.state, .recorded)
        XCTAssertNotNil(recovered.camera)
        XCTAssertGreaterThanOrEqual(recovered.duration, 10)
        withExtendedLifetime((video, audio)) {}
    }
}
