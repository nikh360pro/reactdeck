import Foundation

/// Writes the FCP7 XML that Premiere Pro opens with File > Import.
/// Element order and attributes follow what Premiere itself exports.
struct PremiereXML {
    struct Media {
        enum Kind { case video(VideoInfo), audio(channels: Int, bits: Int) }
        var url: URL
        var frames: Int
        var kind: Kind
    }

    /// Where a clip sits: scale in percent, position as pixels away from the frame's centre.
    struct Placement {
        var scale: Double
        var x = 0.0
        var y = 0.0
    }

    struct Clip {
        var media: Media
        var start: Int
        var end: Int
        var sourceIn: Int
        var placement: Placement?
        var channel = 1
        var markers: [Moment] = []
    }

    static let width = 1920.0
    static let height = 1080.0

    var name: String
    var fps: Int
    var videoTracks: [[Clip]]
    var audioTracks: [[Clip]]

    private var fileIDs: [URL: Int] = [:]
    private var clipCount = 0

    init(name: String, fps: Int, videoTracks: [[Clip]], audioTracks: [[Clip]]) {
        self.name = name
        self.fps = fps
        self.videoTracks = videoTracks
        self.audioTracks = audioTracks
    }

    private var rate: String { "<rate><timebase>\(fps)</timebase><ntsc>FALSE</ntsc></rate>" }

    mutating func render() -> String {
        let duration = (videoTracks + audioTracks).flatMap { $0 }.map(\.end).max() ?? 0
        let video = videoTracks.map { track in "<track>\n" + track.map { clip($0) }.joined() + "</track>\n" }.joined()
        let audio = audioTracks.map { track -> String in
            guard case .audio(let channels, _)? = track.first?.media.kind else { return "<track/>\n" }
            let type = channels == 1 ? "Mono" : "Stereo"
            let index = (track.first?.channel ?? 1) - 1
            return "<track currentExplodedTrackIndex=\"\(index)\" totalExplodedTrackCount=\"\(channels)\" premiereTrackType=\"\(type)\">\n"
                + track.map { clip($0) }.joined() + "</track>\n"
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE xmeml>
        <xmeml version="4">
        <sequence id="sequence-1">
        <duration>\(duration)</duration>
        \(rate)
        <name>\(Self.escape(name))</name>
        <media>
        <video>
        <format><samplecharacteristics>\(rate)<width>\(Int(Self.width))</width><height>\(Int(Self.height))</height><anamorphic>FALSE</anamorphic><pixelaspectratio>square</pixelaspectratio><fielddominance>none</fielddominance></samplecharacteristics></format>
        \(video)</video>
        <audio>
        <numOutputChannels>2</numOutputChannels>
        <format><samplecharacteristics><depth>16</depth><samplerate>48000</samplerate></samplecharacteristics></format>
        <outputs><group><index>1</index><numchannels>1</numchannels><downmix>0</downmix><channel><index>1</index></channel></group><group><index>2</index><numchannels>1</numchannels><downmix>0</downmix><channel><index>2</index></channel></group></outputs>
        \(audio)</audio>
        </media>
        </sequence>
        </xmeml>

        """
    }

    private mutating func clip(_ clip: Clip) -> String {
        clipCount += 1
        let sourceOut = clip.sourceIn + clip.end - clip.start
        let known = fileIDs[clip.media.url]
        let id = known ?? fileIDs.count + 1
        fileIDs[clip.media.url] = id
        let fileName = Self.escape(clip.media.url.lastPathComponent)
        // Premiere rejects a file described twice, so later uses are references.
        let file = known != nil ? "<file id=\"file-\(id)\"/>" : """
        <file id="file-\(id)"><name>\(fileName)</name><pathurl>\(Self.pathURL(clip.media.url))</pathurl>\(rate)<duration>\(clip.media.frames)</duration><timecode>\(rate)<string>00:00:00:00</string><frame>0</frame><displayformat>NDF</displayformat></timecode><media>\(describe(clip.media.kind))</media></file>
        """
        var attributes = ""
        var picture = ""
        var source = ""
        switch clip.media.kind {
        case .video:
            picture = "<alphatype>none</alphatype><pixelaspectratio>square</pixelaspectratio><anamorphic>FALSE</anamorphic>"
        case .audio(let channels, _):
            attributes = " premiereChannelType=\"\(channels == 1 ? "mono" : "stereo")\""
            source = "<sourcetrack><mediatype>audio</mediatype><trackindex>\(clip.channel)</trackindex></sourcetrack>"
        }
        let ticks = 254_016_000_000 / fps
        let markers = clip.markers.enumerated().compactMap { index, moment -> String? in
            let frame = Int((moment.time * Double(fps)).rounded())
            guard frame >= clip.sourceIn, frame < sourceOut else { return nil }
            let title = moment.markedByHand ? "Marked moment" : "Big reaction"
            return "<marker><name>\(title)</name><comment>\(title) at \(Timecode.clock(moment.time))</comment><in>\(frame)</in><out>-1</out></marker>\n"
        }.joined()
        return """
        <clipitem id="clipitem-\(clipCount)"\(attributes)>
        <masterclipid>masterclip-\(id)</masterclipid>
        <name>\(fileName)</name>
        <enabled>TRUE</enabled>
        <duration>\(clip.media.frames)</duration>
        \(rate)
        <start>\(clip.start)</start><end>\(clip.end)</end><in>\(clip.sourceIn)</in><out>\(sourceOut)</out>
        <pproTicksIn>\(clip.sourceIn * ticks)</pproTicksIn><pproTicksOut>\(sourceOut * ticks)</pproTicksOut>
        \(picture)\(file)
        \(source)\(motion(clip))\(markers)</clipitem>

        """
    }

    private func describe(_ kind: Media.Kind) -> String {
        switch kind {
        case .video(let info):
            return "<video><samplecharacteristics>\(rate)<width>\(info.width)</width><height>\(info.height)</height><anamorphic>FALSE</anamorphic><pixelaspectratio>square</pixelaspectratio><fielddominance>none</fielddominance></samplecharacteristics></video>"
        case .audio(let channels, let bits):
            return "<audio><samplecharacteristics><depth>\(bits)</depth><samplerate>48000</samplerate></samplecharacteristics><channelcount>\(channels)</channelcount></audio>"
        }
    }

    private func motion(_ clip: Clip) -> String {
        guard let placement = clip.placement, case .video(let info) = clip.media.kind else { return "" }
        func parameter(_ id: String, _ name: String, _ value: String, range: String = "") -> String {
            "<parameter authoringApp=\"PremierePro\"><parameterid>\(id)</parameterid><name>\(name)</name>\(range)<value>\(value)</value></parameter>"
        }
        // Premiere measures the centre offset in source-frame widths, not sequence widths.
        let x = placement.x / Double(info.width), y = placement.y / Double(info.height)
        return "<filter><effect><name>Basic Motion</name><effectid>basic</effectid><effectcategory>motion</effectcategory><effecttype>motion</effecttype><mediatype>video</mediatype><pproBypass>false</pproBypass>"
            + parameter("scale", "Scale", String(format: "%.4f", placement.scale), range: "<valuemin>0</valuemin><valuemax>1000</valuemax>")
            + parameter("rotation", "Rotation", "0", range: "<valuemin>-8640</valuemin><valuemax>8640</valuemax>")
            + parameter("center", "Center", String(format: "<horiz>%.6f</horiz><vert>%.6f</vert>", x, y))
            + parameter("centerOffset", "Anchor Point", "<horiz>0</horiz><vert>0</vert>")
            + "</effect></filter>\n"
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Premiere only decodes escaped spaces, percent signs and non-ASCII characters.
    static func pathURL(_ url: URL) -> String {
        let encoded = url.path.precomposedStringWithCanonicalMapping.utf8.map { byte -> String in
            byte <= 32 || byte >= 127 || byte == UInt8(ascii: "%") ? String(format: "%%%02X", byte) : String(UnicodeScalar(byte))
        }.joined()
        return escape("file://localhost" + encoded)
    }
}

public enum Timecode {
    public static func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
