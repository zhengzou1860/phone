import Foundation

/// 文字节奏/情绪标记：把输入的文字拆成「朗读段＋段内样式」和「静音段」。
/// 语法：`字~` 拉长、`*字*` 重读、`(字)` 轻读、`[停 0.8s]` 停顿、`[开心]` 等整句情绪。
/// 未闭合/不认识的标记按普通文字读；`\` 可转义标记字符。
enum SpeechMarkup {
    struct Style: Equatable {
        var rateScale: Double = 1.0
        var pitchSemitones: Double = 0.0
        var volumeScale: Double = 1.0
    }

    struct EmotionPreset {
        let tag: String
        let rate: Double
        let pitch: Double
        let volume: Double
    }

    enum Event: Equatable {
        case speak(String, Style)
        case pause(Double)
    }

    static let emotionPresets: [EmotionPreset] = [
        EmotionPreset(tag: "开心", rate: 1.08, pitch: 2.0, volume: 1.05),
        EmotionPreset(tag: "温柔", rate: 0.90, pitch: -1.0, volume: 0.85),
        EmotionPreset(tag: "悲伤", rate: 0.85, pitch: -2.0, volume: 0.80),
        EmotionPreset(tag: "生气", rate: 1.08, pitch: 1.0, volume: 1.10),
        EmotionPreset(tag: "恐惧", rate: 1.05, pitch: 1.5, volume: 0.90),
        EmotionPreset(tag: "哀求", rate: 0.82, pitch: -0.5, volume: 0.85),
        EmotionPreset(tag: "疼痛", rate: 0.88, pitch: 1.0, volume: 0.95),
        EmotionPreset(tag: "诱惑", rate: 0.85, pitch: -1.5, volume: 0.85),
        EmotionPreset(tag: "平静", rate: 1.0, pitch: 0.0, volume: 1.0),
    ]

    private static let emotionReset: Set<Character> = ["。", "！", "？", "!", "?", ";", "；", "\n", "\r"]
    private static let softBreaks: Set<Character> = ["，", "、", "：", ","]
    private static let softBreakChars = 24
    private static let maxSentenceChars = 60
    private static let maxPauseSecs = 10.0

    static func parse(_ text: String) -> [Event] {
        let chars = Array(text)
        var events: [Event] = []
        parseRange(chars, from: 0, to: chars.count, base: Style(), events: &events)
        return merge(events)
    }

    private static func parseRange(_ c: [Character], from: Int, to: Int,
                                   base: Style, events: inout [Event]) {
        var i = from
        var buf = ""
        var style = base

        func flush() {
            let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                events.append(.speak(t, style))
            }
            buf = ""
        }

        while i < to {
            let ch = c[i]

            if ch == "\\" {
                if i + 1 < to {
                    buf.append(c[i + 1])
                    i += 2
                } else {
                    buf.append(ch)
                    i += 1
                }
                continue
            }

            if ch == "~" || ch == "～" {
                var j = i
                while j < to && (c[j] == "~" || c[j] == "～") { j += 1 }
                let count = j - i
                if !buf.isEmpty {
                    let last = buf.removeLast()
                    if last.isWhitespace {
                        buf.append(last)
                        i = j
                        continue
                    }
                    flush()
                    var s = style
                    s.rateScale *= (count >= 2 ? 0.45 : 0.65)
                    events.append(.speak(String(last), s))
                } else if case .speak(let prevText, let prevStyle)? = events.last,
                          let last = prevText.last {
                    // 光标紧跟在 *重读* / (轻读) 后面点时，~ 拉长前一段的最后一个字
                    events.removeLast()
                    let rest = String(prevText.dropLast())
                    if !rest.isEmpty { events.append(.speak(rest, prevStyle)) }
                    var s = prevStyle
                    s.rateScale *= (count >= 2 ? 0.45 : 0.65)
                    events.append(.speak(String(last), s))
                } else {
                    buf.append(String(repeating: "~", count: count))
                }
                i = j
                continue
            }

            if ch == "*" {
                if let close = findClosing(c, from: i + 1, to: to, close: "*", allowNewline: true) {
                    flush()
                    var s = style
                    s.rateScale *= 0.88
                    s.pitchSemitones += 1.5
                    s.volumeScale *= 1.15
                    parseRange(c, from: i + 1, to: close, base: s, events: &events)
                    i = close + 1
                } else {
                    buf.append(ch)
                    i += 1
                }
                continue
            }

            if ch == "(" || ch == "（" {
                let closeCh: Character = ch == "(" ? ")" : "）"
                if let close = findClosing(c, from: i + 1, to: to, close: closeCh, allowNewline: true) {
                    flush()
                    var s = style
                    s.rateScale *= 0.95
                    s.pitchSemitones -= 1.0
                    s.volumeScale *= 0.60
                    parseRange(c, from: i + 1, to: close, base: s, events: &events)
                    i = close + 1
                } else {
                    buf.append(ch)
                    i += 1
                }
                continue
            }

            if ch == "[" || ch == "［" {
                let closeCh: Character = ch == "[" ? "]" : "］"
                if let close = findClosing(c, from: i + 1, to: to, close: closeCh, allowNewline: false) {
                    let inner = String(c[(i + 1)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let pause = parsePause(inner) {
                        flush()
                        if pause > 0 { events.append(.pause(pause)) }
                        i = close + 1
                        continue
                    }
                    if let emo = emotionStyle(inner) {
                        flush()
                        style = Style(rateScale: base.rateScale * emo.rateScale,
                                      pitchSemitones: base.pitchSemitones + emo.pitchSemitones,
                                      volumeScale: base.volumeScale * emo.volumeScale)
                        i = close + 1
                        continue
                    }
                }
                buf.append(ch)
                i += 1
                continue
            }

            if emotionReset.contains(ch) {
                if ch == "\n" || ch == "\r" {
                    flush()
                } else {
                    buf.append(ch)
                    flush()
                }
                style = base
                i += 1
                continue
            }

            if ch == "…" {
                var j = i
                while j < to && c[j] == "…" {
                    buf.append(c[j])
                    j += 1
                }
                flush()
                i = j
                continue
            }

            buf.append(ch)
            if softBreaks.contains(ch) && buf.count >= softBreakChars {
                flush()
            } else if buf.count >= maxSentenceChars {
                flush()
            }
            i += 1
        }
        flush()
    }

    private static func findClosing(_ c: [Character], from: Int, to: Int,
                                    close: Character, allowNewline: Bool) -> Int? {
        var i = from
        while i < to {
            let ch = c[i]
            if ch == "\\" {
                i += 2
                continue
            }
            if !allowNewline && (ch == "\n" || ch == "\r") { return nil }
            if ch == close { return i }
            i += 1
        }
        return nil
    }

    private static func parsePause(_ raw: String) -> Double? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("停") else { return nil }
        s.removeFirst()
        if s.hasPrefix("顿") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return 0.5 }
        var number = ""
        var unit = ""
        for ch in s {
            if unit.isEmpty && (ch.isNumber || ch == "." || ch == "．") {
                number.append(ch == "．" ? "." : ch)
            } else {
                unit.append(ch)
            }
        }
        guard let v = Double(number), v >= 0 else { return nil }
        let u = unit.lowercased().trimmingCharacters(in: .whitespaces)
        var secs: Double
        if u.isEmpty || u == "s" || u == "秒" {
            secs = v
        } else if u == "ms" || u == "毫秒" {
            secs = v / 1000.0
        } else {
            return nil
        }
        return min(max(secs, 0), maxPauseSecs)
    }

    private static func emotionStyle(_ raw: String) -> Style? {
        var s = raw
        for prefix in ["情绪:", "情绪：", "语气:", "语气："] {
            if s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)) }
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "恢复" || s == "默认" { return Style() }
        guard let p = emotionPresets.first(where: { $0.tag == s }) else { return nil }
        return Style(rateScale: p.rate, pitchSemitones: p.pitch, volumeScale: p.volume)
    }

    private static func merge(_ events: [Event]) -> [Event] {
        var out: [Event] = []
        for e in events {
            switch e {
            case .speak(let t, let st):
                guard !t.isEmpty else { continue }
                if case .speak(let prev, let pst)? = out.last, pst == st {
                    out[out.count - 1] = .speak(prev + t, st)
                } else {
                    out.append(e)
                }
            case .pause(let secs):
                guard secs > 0 else { continue }
                if case .pause(let prev)? = out.last {
                    out[out.count - 1] = .pause(min(maxPauseSecs, prev + secs))
                } else {
                    out.append(e)
                }
            }
        }
        return out
    }
}
