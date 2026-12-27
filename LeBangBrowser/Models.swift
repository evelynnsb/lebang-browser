import Foundation
import AVFoundation
import CoreGraphics

struct BrowserTab: Identifiable, Codable, Equatable {
    var id = UUID()
    var urlString: String = "https://www.google.com"
    var title: String = "新标签页"
}

struct Bookmark: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
}

struct HistoryItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
    var date: Date = Date()
}

struct UserScript: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String = "未命名脚本"
    var code: String = ""
    var enabled: Bool = true

    var matches: [String] { Self.metaValues(code, key: "match") + Self.metaValues(code, key: "include") }
    var runAtDocumentStart: Bool {
        (Self.metaValues(code, key: "run-at").first ?? "").contains("document-start")
    }
    static func metaValues(_ code: String, key: String) -> [String] {
        code.components(separatedBy: .newlines).compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("// @\(key)") else { return nil }
            return String(t.dropFirst(4 + key.count)).trimmingCharacters(in: .whitespaces)
        }
    }
    static func parsedName(_ code: String) -> String? { metaValues(code, key: "name").first }
}

/// glob (*://*.example.com/*) 转正则字符串
func globToRegex(_ glob: String) -> String {
    var out = "^"
    for ch in glob {
        switch ch {
        case "*": out += ".*"
        case ".", "+", "?", "(", ")", "[", "]", "{", "}", "^", "$", "|", "\\": out += "\\\(ch)"
        default: out.append(ch)
        }
    }
    return out + "$"
}

@MainActor
final class FloatingWindow: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    @Published var title: String
    @Published var position: CGPoint
    @Published var size: CGSize = CGSize(width: 280, height: 180)
    @Published var isMuted = false
    @Published var isMinimized = false
    @Published var isPlaying = true
    let player: AVPlayer

    init(url: URL, title: String, index: Int) {
        self.url = url
        self.title = title
        self.position = CGPoint(x: 160 + CGFloat(index % 3) * 24, y: 220 + CGFloat(index % 4) * 36)
        let item = AVPlayerItem(url: url)
        self.player = AVPlayer(playerItem: item)
        player.isMuted = false
        player.play()
    }
    func toggleMute() { isMuted.toggle(); player.isMuted = isMuted }
    func togglePlay() {
        isPlaying.toggle()
        if isPlaying { player.play() } else { player.pause() }
    }
    func close() { player.pause(); player.replaceCurrentItem(with: nil) }
}
