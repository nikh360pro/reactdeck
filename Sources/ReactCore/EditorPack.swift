import AVFoundation

public struct EditorPackResult: Sendable {
    public var manifest: SessionManifest
    public var analysis: Analysis
    public var shorts: [URL]
    public var roughCutLength: Double
}

/// Everything made after the recording stops: timelines, report and Shorts.
public enum EditorPack {
    public static func build(_ folder: SessionFolder, makeShorts: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> EditorPackResult {
        let manifest = try folder.load()
        let frames = manifest.durationFrames
        progress("Finding your best moments")
        let analysis = try Analysis.run(mic: manifest.hasMic ? folder.mic : nil, desktop: manifest.hasDesktop ? folder.desktop : nil,
                                        duration: manifest.duration, marks: manifest.marks)

        progress("Building the Premiere timelines")
        let cuts = RoughCut.build(analysis, fps: manifest.fps, frames: frames)
        try timeline("Full Sync", folder, manifest, cuts: [Cut(start: 0, end: frames, layout: .screenWithFace)], analysis.moments)
            .write(to: folder.fullSync, atomically: true, encoding: .utf8)
        try timeline("Rough Cut", folder, manifest, cuts: cuts, analysis.moments)
            .write(to: folder.roughCut, atomically: true, encoding: .utf8)

        let cutLength = Double(cuts.reduce(0) { $0 + $1.end - $1.start }) / Double(manifest.fps)
        try report(manifest, analysis, cutLength: cutLength).write(to: folder.report, atomically: true, encoding: .utf8)

        var shorts: [URL] = []
        if makeShorts, manifest.camera != nil, manifest.screen != nil {
            try? FileManager.default.removeItem(at: folder.shorts)
            for (index, moment) in analysis.moments.enumerated() {
                progress("Making Short \(index + 1) of \(analysis.moments.count)")
                try FileManager.default.createDirectory(at: folder.shorts, withIntermediateDirectories: true)
                let output = folder.shorts.appendingPathComponent(
                    "Short \(index + 1) at \(Timecode.clock(moment.time).replacingOccurrences(of: ":", with: "-")).mp4")
                let range = shortRange(moment, duration: manifest.duration)
                try await ShortsExporter.export(folder, manifest: manifest, from: range.lowerBound, to: range.upperBound, output: output)
                shorts.append(output)
            }
        }
        return EditorPackResult(manifest: manifest, analysis: analysis, shorts: shorts, roughCutLength: cutLength)
    }

    /// People press the key after the funny part, so a hand mark looks further back.
    static func shortRange(_ moment: Moment, duration: Double) -> ClosedRange<Double> {
        let start = max(0, moment.time - (moment.markedByHand ? 22 : 15))
        return start...min(duration, moment.time + (moment.markedByHand ? 6 : 10))
    }

    /// Makes a crashed recording usable again.
    public static func recover(_ folder: SessionFolder) async throws {
        var manifest = try folder.load()
        var lengths: [Double] = []
        for url in [folder.camera, folder.screen] where FileManager.default.fileExists(atPath: url.path) {
            let asset = AVURLAsset(url: url)
            let track = try? await asset.loadTracks(withMediaType: .video).first
            let length = (try? await asset.load(.duration).seconds) ?? 0
            if track != nil, length > 0 {
                lengths.append(length)
            } else if url == folder.camera {
                manifest.camera = nil
            } else {
                manifest.screen = nil
            }
        }
        for url in [folder.mic, folder.desktop] where FileManager.default.fileExists(atPath: url.path) {
            try WAV.repair(url)
            lengths.append(Double(try WAV.format(of: url).frames) / Double(AudioTrackWriter.sampleRate))
        }
        guard let shortest = lengths.min(), shortest > 0 else { throw CocoaError(.fileReadCorruptFile) }
        manifest.durationFrames = Int(shortest * Double(manifest.fps))
        manifest.state = .recorded
        manifest.log.append(LogEntry(time: shortest, message: "Recovered after an interruption"))
        try folder.save(manifest)
    }

    static func timeline(_ name: String, _ folder: SessionFolder, _ manifest: SessionManifest, cuts: [Cut], _ moments: [Moment]) -> String {
        typealias XML = PremiereXML
        let frames = manifest.durationFrames
        var bottom: [XML.Clip] = [], top: [XML.Clip] = [], mic: [XML.Clip] = [], left: [XML.Clip] = [], right: [XML.Clip] = []
        let camera = manifest.camera.map { XML.Media(url: folder.camera, frames: frames, kind: .video($0)) }
        let screen = manifest.screen.map { XML.Media(url: folder.screen, frames: frames, kind: .video($0)) }
        let voice = XML.Media(url: folder.mic, frames: frames, kind: .audio(channels: 1, bits: 24))
        let desktop = XML.Media(url: folder.desktop, frames: frames, kind: .audio(channels: 2, bits: 16))

        func scale(_ info: VideoInfo, fill: Bool) -> Double {
            let x = XML.width / Double(info.width), y = XML.height / Double(info.height)
            return (fill ? max(x, y) : min(x, y)) * 100
        }

        var position = 0
        for cut in cuts {
            let end = position + cut.end - cut.start
            func clip(_ media: XML.Media, _ placement: XML.Placement? = nil, channel: Int = 1, markers: [Moment] = []) -> XML.Clip {
                XML.Clip(media: media, start: position, end: end, sourceIn: cut.start, placement: placement, channel: channel, markers: markers)
            }
            let showScreen = cut.layout == .screenWithFace || camera == nil
            if showScreen, let screen, let info = manifest.screen {
                bottom.append(clip(screen, .init(scale: scale(info, fill: false)), markers: camera == nil ? moments : []))
            }
            if let camera, let info = manifest.camera {
                if showScreen, screen != nil {
                    let width = 480.0, margin = 40.0
                    let height = width * Double(info.height) / Double(info.width)
                    top.append(clip(camera, .init(scale: width / Double(info.width) * 100,
                                                  x: (XML.width - width) / 2 - margin, y: (XML.height - height) / 2 - margin), markers: moments))
                } else {
                    bottom.append(clip(camera, .init(scale: scale(info, fill: true)), markers: moments))
                }
            }
            if manifest.hasMic { mic.append(clip(voice)) }
            if manifest.hasDesktop {
                left.append(clip(desktop, channel: 1))
                right.append(clip(desktop, channel: 2))
            }
            position = end
        }
        var xml = PremiereXML(name: name, fps: manifest.fps, videoTracks: [bottom, top], audioTracks: [mic, left, right].filter { !$0.isEmpty })
        return xml.render()
    }

    static func report(_ manifest: SessionManifest, _ analysis: Analysis, cutLength: Double) -> String {
        let clock = Timecode.clock
        func percent(_ value: Double) -> Int { Int((100 * value / max(1, analysis.duration)).rounded()) }
        let watching = analysis.total { $0 == .watching }
        let voice = analysis.total { $0 == .talking || $0 == .talkingOver }
        let quiet = analysis.total { $0 == .quiet }
        var lines = [
            "RECORDING REPORT",
            "",
            "Length: \(clock(analysis.duration))   Rough cut: \(clock(cutLength))",
            "Your voice: \(clock(voice)) (\(percent(voice))%)",
            "Video playing without your voice: \(clock(watching)) (\(percent(watching))%)",
            "Nothing happening: \(clock(quiet)) (\(percent(quiet))%)",
            "",
            "FILES",
            "All files start on the same frame and have the same length.",
            "Drop them at 00:00, or import \"1 Full Sync.xml\" / \"2 Rough Cut.xml\" in Premiere (File > Import).",
            "If Premiere asks where the media is, point it at camera.mov; it finds the rest.",
            "",
            "BEST MOMENTS",
        ]
        lines += analysis.moments.isEmpty ? ["None found."] : analysis.moments.map {
            "\(clock($0.time))  \($0.markedByHand ? "marked by you" : "big reaction")"
        }
        lines += ["", "LONGEST PARTS WITHOUT YOUR VOICE",
                  "Talking over or trimming these helps show your video adds commentary. No length is guaranteed safe."]
        let stretches = analysis.untouchedStretches().prefix(8)
        lines += stretches.isEmpty ? ["None longer than 20 seconds."] : stretches.map {
            "\(clock($0.start)) to \(clock($0.end))  (\(clock($0.length)))"
        }
        if !manifest.log.isEmpty {
            lines += ["", "WARNINGS DURING RECORDING"] + manifest.log.map { "\(clock($0.time))  \($0.message)" }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
