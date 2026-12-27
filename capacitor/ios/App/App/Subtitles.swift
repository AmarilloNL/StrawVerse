import Foundation

/// One subtitle cue: its times in seconds and its text in runs, tags removed; a run inside <i> is italic.
struct SubtitleCue: Equatable {
    struct Run: Equatable {
        let text: String
        let italic: Bool
    }

    let start: Double
    let end: Double
    let runs: [Run]

    var text: String { runs.map(\.text).joined() }
}

/// WebVTT, as the backend's subs.vtt serves every downloaded subtitle. Not written yet.
enum WebVTT {
    static func parse(_ text: String) -> [SubtitleCue] { [] }
    static func timestamp(_ text: String) -> Double? { nil }
    static func cues(_ cues: [SubtitleCue], at seconds: Double) -> [SubtitleCue] { [] }
}

/// Language names for subtitle labels. Not written yet.
enum SubtitleLanguage {
    static func name(_ label: String) -> String { label }
}

/// A downloaded episode's own subtitle file. Not read yet.
struct SidecarSubtitle: Equatable {
    let language: String
    let url: URL

    static func tracks(_ watch: [String: Any]) -> [SidecarSubtitle] { [] }
    static func preferred(in tracks: [SidecarSubtitle], languages: [String]) -> Int? { nil }
}
