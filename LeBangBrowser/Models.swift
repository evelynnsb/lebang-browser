import Foundation
import AVFoundation
import CoreGraphics

struct BrowserTab: Identifiable, Codable, Equatable {
    var id = UUID()
    var urlString: String = "about:home"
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

struct SniffedVideo: Identifiable, Hashable {
    var id: String { urlString }
    let urlString: String
    let kind: String          // m3u8 / mp4 / video
    let pageURL: String       // 嗅探到时所在页面，播放时作 Referer
    let title: String
    var priority: Int { kind == "m3u8" ? 0 : (kind == "mp4" ? 1 : 2) }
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
    @Published var errorMessage: String?
    @Published var isReady = false
    let player: AVPlayer
    private var statusObservation: NSKeyValueObservation?
    private var failObserver: NSObjectProtocol?

    init(url: URL, title: String, index: Int, headers: [String: String] = [:]) {
        self.url = url
        self.title = title
        self.position = CGPoint(x: 170 + CGFloat(index % 3) * 22, y: 240 + CGFloat(index % 4) * 34)
        // 直播 m3u8 普遍校验 Referer/UA，不带头 AVPlayer 会 403 黑屏
        let asset = AVURLAsset(url: url, options: [AVURLAssetHTTPHeaderFieldsKey: headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 4
        self.player = AVPlayer(playerItem: item)
        player.isMuted = false
        player.automaticallyWaitsToMinimizeStalling = true
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self else { return }
                if item.status == .readyToPlay { self.isReady = true; self.errorMessage = nil }
                if item.status == .failed {
                    self.errorMessage = "播放失败：\(item.error?.localizedDescription ?? "源不可用，可能已过期或防盗链")"
                }
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in self?.errorMessage = "播放中断：\(err?.localizedDescription ?? "网络错误")" }
        }
        player.play()
    }
    func toggleMute() { isMuted.toggle(); player.isMuted = isMuted }
    func togglePlay() {
        isPlaying.toggle()
        if isPlaying { player.play() } else { player.pause() }
    }
    func close() {
        statusObservation?.invalidate(); statusObservation = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        player.pause(); player.replaceCurrentItem(with: nil)
    }
}
