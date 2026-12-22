import Foundation

public struct Segment: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case watching      // the video plays, the creator is quiet
        case talkingOver   // both at once
        case talking       // the video is paused, the creator talks
        case quiet         // nothing happens
        public var sourcePlaying: Bool { self == .watching || self == .talkingOver }
    }
    public var kind: Kind
    public var start: Double
    public var end: Double
    public var length: Double { end - start }
}

public struct Moment: Codable, Equatable, Sendable {
    public var time: Double
    public var markedByHand: Bool
}

/// What happened in a recording, worked out from the two separate audio files.
public struct Analysis: Codable, Sendable {
    public var duration: Double
    public var segments: [Segment]
    public var moments: [Moment]

    static let window = 0.05

    public static func run(mic: URL?, desktop: URL?, duration: Double, marks: [Double]) throws -> Analysis {
        let count = Int((duration / window).rounded(.up))
        func levels(_ url: URL?) throws -> [Float] {
            guard let url else { return Array(repeating: -120, count: count) }
            let read = try WAV.envelope(of: url, window: window)
            return (0..<count).map { $0 < read.count ? read[$0] : -120 }
        }
        let voice = try levels(mic)
        let source = try levels(desktop)
        let speaking = active(voice, above: voiceThreshold(voice), closeGaps: 0.6, dropBursts: 0.15)
        let playing = active(source, above: -60, closeGaps: 1.5, dropBursts: 0.2)
        return Analysis(
            duration: duration,
            segments: segments(speaking: speaking, playing: playing, duration: duration),
            moments: moments(voice: voice, speaking: speaking, marks: marks))
    }

    /// Rooms and mics differ, so the cut-off follows this recording's own noise floor.
    static func voiceThreshold(_ levels: [Float]) -> Float {
        let heard = levels.filter { $0 > -90 }.sorted()
        guard !heard.isEmpty else { return -50 }
        return min(max(heard[heard.count / 10] + 12, -55), -28)
    }

    static func active(_ levels: [Float], above threshold: Float, closeGaps: Double, dropBursts: Double) -> [Bool] {
        var on = levels.map { $0 > threshold }
        fill(&on, runsOf: false, shorterThan: Int(closeGaps / window), keepEdges: true)
        fill(&on, runsOf: true, shorterThan: Int(dropBursts / window), keepEdges: false)
        return on
    }

    private static func fill(_ values: inout [Bool], runsOf target: Bool, shorterThan limit: Int, keepEdges: Bool) {
        var i = 0
        while i < values.count {
            guard values[i] == target else { i += 1; continue }
            var j = i
            while j < values.count, values[j] == target { j += 1 }
            let atEdge = i == 0 || j == values.count
            if j - i < limit, !(atEdge && keepEdges) { for k in i..<j { values[k] = !target } }
            i = j
        }
    }

    static func segments(speaking: [Bool], playing: [Bool], duration: Double) -> [Segment] {
        var result: [Segment] = []
        for i in speaking.indices {
            let kind: Segment.Kind = playing[i] ? (speaking[i] ? .talkingOver : .watching) : (speaking[i] ? .talking : .quiet)
            let start = Double(i) * window
            let end = min(duration, start + window)
            if result.last?.kind == kind { result[result.count - 1].end = end } else { result.append(Segment(kind: kind, start: start, end: end)) }
        }
        // Slivers appear where one sound stops as another starts. They belong to what came before.
        return result.reduce(into: []) { merged, segment in
            if let last = merged.last, last.kind == segment.kind || segment.length < 0.3 {
                merged[merged.count - 1].end = segment.end
            } else {
                merged.append(segment)
            }
        }
    }

    /// Hand-marked moments plus the loudest reactions, at least 20 seconds apart.
    static func moments(voice: [Float], speaking: [Bool], marks: [Double]) -> [Moment] {
        var picked = marks.map { Moment(time: $0, markedByHand: true) }
        let spoken = zip(voice, speaking).filter { $0.1 }.map { $0.0 }.sorted()
        if !spoken.isEmpty {
            let normal = spoken[spoken.count / 2]
            let width = Int(1 / window)
            var running: Float = 0
            var loudness: [(time: Double, level: Float)] = []
            for i in voice.indices {
                running += max(voice[i], -60)
                if i >= width { running -= max(voice[i - width], -60) }
                if i >= width - 1 { loudness.append((Double(i - width / 2) * window, running / Float(width))) }
            }
            for candidate in loudness.sorted(by: { $0.level > $1.level }) {
                guard candidate.level > normal + 5, picked.count < marks.count + 6 else { break }
                if picked.allSatisfy({ abs($0.time - candidate.time) >= 20 }) {
                    picked.append(Moment(time: candidate.time, markedByHand: false))
                }
            }
        }
        return picked.sorted { $0.time < $1.time }
    }

    public func total(where matches: (Segment.Kind) -> Bool) -> Double {
        segments.filter { matches($0.kind) }.reduce(0) { $0 + $1.length }
    }

    /// Longest stretches of the source video with no voice over them: the parts most worth
    /// pausing, trimming or talking over.
    public func untouchedStretches(longerThan minimum: Double = 20) -> [Segment] {
        segments.filter { $0.kind == .watching && $0.length >= minimum }.sorted { $0.length > $1.length }
    }
}

/// One piece of the automatic rough cut, in source frames.
public struct Cut: Equatable {
    public enum Layout { case screenWithFace, face }
    public var start: Int
    public var end: Int
    public var layout: Layout
}

public enum RoughCut {
    /// Removes dead air and picks a layout: the video with a small face while it plays, the full
    /// face when it is paused and the creator is talking.
    public static func build(_ analysis: Analysis, fps: Int, frames: Int) -> [Cut] {
        let handle = 0.25
        var pieces: [(start: Double, end: Double, layout: Cut.Layout)] = []
        for (i, segment) in analysis.segments.enumerated() {
            let layout: Cut.Layout = segment.kind.sourcePlaying ? .screenWithFace : .face
            if segment.kind == .quiet {
                let previous = pieces.last?.layout ?? .face
                if segment.length < 1 {
                    pieces.append((segment.start, segment.end, previous))
                } else {
                    // Leave a breath on both sides so cuts do not clip words.
                    if i > 0 { pieces.append((segment.start, segment.start + handle, previous)) }
                    if i < analysis.segments.count - 1 {
                        let next = analysis.segments[i + 1].kind.sourcePlaying ? Cut.Layout.screenWithFace : .face
                        pieces.append((segment.end - handle, segment.end, next))
                    }
                }
            } else {
                pieces.append((segment.start, segment.end, layout))
            }
        }
        var cuts: [Cut] = []
        for piece in pieces {
            let start = min(frames, Int((piece.start * Double(fps)).rounded()))
            let end = min(frames, Int((piece.end * Double(fps)).rounded()))
            guard end > start else { continue }
            if let last = cuts.last, last.end == start, last.layout == piece.layout || end - start < fps {
                cuts[cuts.count - 1].end = end
            } else {
                cuts.append(Cut(start: start, end: end, layout: piece.layout))
            }
        }
        return cuts
    }
}
