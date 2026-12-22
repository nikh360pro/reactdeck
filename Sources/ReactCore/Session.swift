import CoreMedia
import Foundation

/// The one clock every source is stamped with. Sharing it is what makes the files line up.
public enum HostClock {
    public static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
}

public struct VideoInfo: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct LogEntry: Codable, Sendable {
    public var time: Double
    public var message: String
    public init(time: Double, message: String) {
        self.time = time
        self.message = message
    }
}

/// Everything we know about a recording, saved as session.json next to the files.
public struct SessionManifest: Codable, Sendable {
    public enum State: String, Codable, Sendable { case recording, recorded }

    public var state: State = .recording
    public var createdAt = Date()
    public var fps: Int
    public var durationFrames = 0
    public var camera: VideoInfo?
    public var screen: VideoInfo?
    public var hasMic = false
    public var hasDesktop = false
    /// Seconds from the start where the creator pressed "mark moment".
    public var marks: [Double] = []
    public var log: [LogEntry] = []

    public var duration: Double { Double(durationFrames) / Double(fps) }

    public init(fps: Int) { self.fps = fps }
}

public struct SessionFolder: Equatable, Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public var camera: URL { url.appendingPathComponent("camera.mov") }
    public var screen: URL { url.appendingPathComponent("screen.mov") }
    public var mic: URL { url.appendingPathComponent("mic.wav") }
    public var desktop: URL { url.appendingPathComponent("desktop.wav") }
    public var fullSync: URL { url.appendingPathComponent("1 Full Sync.xml") }
    public var roughCut: URL { url.appendingPathComponent("2 Rough Cut.xml") }
    public var report: URL { url.appendingPathComponent("Report.txt") }
    public var shorts: URL { url.appendingPathComponent("Shorts", isDirectory: true) }
    var manifestURL: URL { url.appendingPathComponent("session.json") }

    public static func create(in parent: URL, date: Date = Date()) throws -> SessionFolder {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let url = parent.appendingPathComponent("Reaction " + formatter.string(from: date), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return SessionFolder(url: url)
    }

    public func load() throws -> SessionManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionManifest.self, from: Data(contentsOf: manifestURL))
    }

    public func save(_ manifest: SessionManifest) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    /// Sessions that never reached a clean stop (crash, power loss).
    public static func interrupted(in parent: URL) -> [SessionFolder] {
        let items = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        return items.map(SessionFolder.init(url:)).filter { (try? $0.load())?.state == .recording }
    }
}
