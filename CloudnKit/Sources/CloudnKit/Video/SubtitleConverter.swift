// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) subtitle handling (bilibili json2srt, srt_subtitles_timecode).
import Foundation

/// Convert each platform's subtitles to SRT: WebVTT, Bilibili subtitle JSON, YouTube json3; SRT is returned as-is
public enum SubtitleConverter {
    /// One subtitle cue (milliseconds)
    struct Cue: Equatable {
        var start: Int
        var end: Int
        var text: String
    }

    /// Returns nil when conversion fails or there are no subtitle cues
    public static func toSRT(_ data: Data, format: SubtitleTrack.Format) -> Data? {
        let cues: [Cue]
        switch format {
        case .srt:
            return data.isEmpty ? nil : data
        case .vtt:
            guard let text = decodeText(data) else { return nil }
            cues = vttCues(text)
        case .biliJSON:
            guard let json = JSON(data: data) else { return nil }
            cues = biliCues(json)
        case .youtubeJSON3:
            guard let json = JSON(data: data) else { return nil }
            cues = json3Cues(json)
        }
        guard !cues.isEmpty else { return nil }
        return Data(srt(cues).utf8)
    }

    // MARK: SRT output

    static func srt(_ cues: [Cue]) -> String {
        var out = ""
        for (i, cue) in cues.enumerated() {
            out += "\(i + 1)\n\(timecode(cue.start)) --> \(timecode(cue.end))\n\(cue.text)\n\n"
        }
        return out
    }

    /// Milliseconds → `HH:MM:SS,mmm`
    static func timecode(_ ms: Int) -> String {
        let v = max(0, ms)
        let h = v / 3_600_000
        let m = (v / 60_000) % 60
        let s = (v / 1000) % 60
        let f = v % 1000
        return pad(h, 2) + ":" + pad(m, 2) + ":" + pad(s, 2) + "," + pad(f, 3)
    }

    static func pad(_ n: Int, _ width: Int) -> String {
        let s = String(n)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    /// Time cap (about 100 years): times in subtitle files / APIs aren't trustworthy, so huge values, negatives and inf / nan are clamped to 0...cap,
    /// so later arithmetic and comparisons (start + duration, difference between adjacent cues) don't overflow and crash
    static let maxMilliseconds = 100 * 365 * 24 * 3600 * 1000

    static func clampMilliseconds(_ ms: Int) -> Int { min(max(0, ms), maxMilliseconds) }

    static func milliseconds(_ seconds: Double) -> Int {
        clampMilliseconds(Int(saturating: (seconds * 1000).rounded()))
    }

    static func decodeText(_ data: Data) -> String? {
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    // MARK: WebVTT

    /// `hh:mm:ss.ttt` or `mm:ss.ttt` (tolerating a comma as decimal point) → milliseconds
    static func vttTime(_ raw: String) -> Int? {
        let s = raw.trimmed.replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var total = 0.0
        for (i, p) in parts.enumerated() {
            guard let v = Double(p), v >= 0 else { return nil }
            if i < parts.count - 1 && p.contains(".") { return nil }
            total = total * 60 + v
        }
        return milliseconds(total)
    }

    private static let vttTagRx = Rx(#"<[^>]*>"#)

    /// Strip tags from cue text (`<c>`, `<00:00:01.000>`, `<v name>`, `<b>`, etc.) and restore entities
    static func cleanVTTText(_ line: String) -> String {
        var s = vttTagRx.replacing(in: line, with: "")
        let entities: [(String, String)] = [("&nbsp;", " "), ("&lrm;", ""), ("&rlm;", ""), ("&lt;", "<"), ("&gt;", ">"),
                                            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&")]
        for (k, v) in entities { s = s.replacingOccurrences(of: k, with: v) }
        return s.trimmed
    }

    /// Timing line `00:00:01.000 --> 00:00:04.000 align:start position:0%` → (start, end)
    static func vttTiming(_ line: String) -> (Int, Int)? {
        let halves = line.components(separatedBy: "-->")
        guard halves.count == 2 else { return nil }
        let endToken = halves[1].trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map { String($0) } ?? ""
        guard let start = vttTime(halves[0]), let end = vttTime(endToken) else { return nil }
        return (start, end)
    }

    /// Scan line by line: a timing line opens a cue, a strictly empty line ends it (YouTube auto-subtitle cues contain whitespace-only lines, which must not count as separators);
    /// lines outside a cue (file header, cue identifiers, NOTE / STYLE / REGION blocks) are ignored
    static func vttCues(_ text: String) -> [Cue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [Cue] = []
        var timing: (Int, Int)?
        var body: [String] = []

        func finish() {
            if let t = timing {
                let lines = body.map { SubtitleConverter.cleanVTTText($0) }.filter { !$0.isEmpty }
                if !lines.isEmpty { SubtitleConverter.append(Cue(start: t.0, end: t.1, text: lines.joined(separator: "\n")), to: &cues) }
            }
            timing = nil
            body = []
        }

        for line in normalized.components(separatedBy: "\n") {
            if line.contains("-->"), let t = vttTiming(line) {
                finish()
                timing = t
            } else if line.isEmpty {
                finish()
            } else if timing != nil {
                body.append(line)
            }
        }
        finish()
        return cues
    }

    /// YouTube auto-subtitle VTT "rolls": each cue carries the previous cue's last line, with 10 ms duplicate cues in between.
    /// When times are adjacent (gap ≤100ms): text identical to the previous cue → merge into it (extend the end time);
    /// first line equal to the previous cue's last line and more than one line → drop that line
    static func append(_ cue: Cue, to cues: inout [Cue]) {
        guard var last = cues.last, cue.start - last.end <= 100, cue.start >= last.start else {
            cues.append(cue)
            return
        }
        if cue.text == last.text {
            last.end = max(last.end, cue.end)
            cues[cues.count - 1] = last
            return
        }
        var lines = cue.text.components(separatedBy: "\n")
        let lastLine = last.text.components(separatedBy: "\n").last ?? ""
        if lines.count > 1 && lines[0] == lastLine {
            lines.removeFirst()
            cues.append(Cue(start: cue.start, end: cue.end, text: lines.joined(separator: "\n")))
            return
        }
        cues.append(cue)
    }

    // MARK: Bilibili subtitle JSON

    /// `{"body":[{"from":1.2,"to":3.4,"content":"…"}]}` (seconds)
    static func biliCues(_ json: JSON) -> [Cue] {
        var cues: [Cue] = []
        for line in json["body"].array {
            let text = line["content"].string.trimmed
            guard !text.isEmpty else { continue }
            let start = milliseconds(line["from"].double)
            let end = milliseconds(line["to"].double)
            cues.append(Cue(start: start, end: max(start, end), text: text))
        }
        return cues
    }

    // MARK: YouTube json3

    /// `{"events":[{"tStartMs":0,"dDurationMs":1000,"segs":[{"utf8":"…"}]}]}`;
    /// entries without segs are window definitions, and newline-only ones are auto-subtitle append events; both are skipped
    static func json3Cues(_ json: JSON) -> [Cue] {
        let events = json["events"].array
        var cues: [Cue] = []
        for (i, e) in events.enumerated() {
            let segs = e["segs"].array
            guard !segs.isEmpty else { continue }
            let raw = segs.map { $0["utf8"].string }.joined()
            let lines = raw.components(separatedBy: "\n").map { $0.trimmed }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            let start = clampMilliseconds(e["tStartMs"].int)
            var end = start + clampMilliseconds(e["dDurationMs"].int)
            if !e.has("dDurationMs") {
                let next = i + 1 < events.count ? clampMilliseconds(events[i + 1]["tStartMs"].int) : 0
                end = next > start ? next : start + 2000
            }
            cues.append(Cue(start: start, end: end, text: lines.joined(separator: "\n")))
        }
        return cues
    }
}
