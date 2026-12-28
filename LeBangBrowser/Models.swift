import Foundation
import AVFoundation
import AVKit
import CoreGraphics

/// 小窗/全屏画面比例：原始（黑边）/ 填充（裁切铺满）/ 拉伸（自由变形铺满）
enum VideoAspectMode: String, CaseIterable {
    case fit = "原始"
    case fill = "填充"
    case stretch = "拉伸"
    var gravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .stretch: return .resize
        }
    }
    var next: VideoAspectMode {
        let all = Self.allCases
        return all[((all.firstIndex(of: self) ?? 0) + 1) % all.count]
    }
}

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
    /// 自动安装时的来源 URL（GreasyFork 等），用于更新时识别同一脚本
    var sourceURLString: String? = nil

    var matches: [String] { Self.metaValues(code, key: "match") + Self.metaValues(code, key: "include") }
    var excludes: [String] { Self.metaValues(code, key: "exclude") + Self.metaValues(code, key: "exclude-match") }
    var grants: [String] { Self.metaValues(code, key: "grant") }
    var version: String { Self.metaValues(code, key: "version").first ?? "" }
    var scriptDescription: String { Self.metaValues(code, key: "description").first ?? "" }
    var author: String { Self.metaValues(code, key: "author").first ?? "" }
    var namespace: String { Self.metaValues(code, key: "namespace").first ?? "" }
    var runAtDocumentStart: Bool {
        (Self.metaValues(code, key: "run-at").first ?? "").contains("document-start")
    }
    /// 只解析 ==UserScript== 头部块，避免正文里 // @name 之类误判
    static func metaBlock(_ code: String) -> String {
        guard let start = code.range(of: "==UserScript=="),
              let end = code.range(of: "==/UserScript==", range: start.upperBound..<code.endIndex) else {
            return String(code.prefix(8000))
        }
        return String(code[start.upperBound..<end.lowerBound])
    }
    static func metaValues(_ code: String, key: String) -> [String] {
        metaBlock(code).components(separatedBy: .newlines).compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            // 兼容 // @name:zh-CN 这种本地化键：只取无后缀的
            guard t.hasPrefix("// @\(key) ") || t.hasPrefix("// @\(key)\t") || t == "// @\(key)" else { return nil }
            return String(t.dropFirst(4 + key.count)).trimmingCharacters(in: .whitespaces)
        }
    }
    static func parsedName(_ code: String) -> String? { metaValues(code, key: "name").first }
    static func isUserScriptCode(_ code: String) -> Bool {
        code.contains("==UserScript==") && code.contains("==/UserScript==")
    }
}

/// 点 .user.js 链接后下载解析、待用户确认安装的脚本
struct PendingScriptInstall: Identifiable, Equatable {
    var id = UUID()
    var code: String
    var sourceURLString: String
    var existingScriptID: UUID? = nil   // 已装过同名/同源脚本时为更新
    var name: String { UserScript.parsedName(code) ?? "未命名脚本" }
    var version: String { UserScript.metaValues(code, key: "version").first ?? "" }
    var scriptDescription: String { UserScript.metaValues(code, key: "description").first ?? "" }
    var author: String { UserScript.metaValues(code, key: "author").first ?? "" }
    var matches: [String] {
        UserScript.metaValues(code, key: "match") + UserScript.metaValues(code, key: "include")
    }
    var grants: [String] { UserScript.metaValues(code, key: "grant") }
}

/// GM_registerMenuCommand 注册的菜单项（显示在页面菜单里）
struct ScriptMenuCommand: Identifiable, Equatable {
    var id: String          // JS 侧回调 id
    var title: String
    var scriptName: String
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

struct DownloadItem: Identifiable, Equatable {
    enum State: String { case downloading, finished, failed }
    var id = UUID()
    var filename: String
    var sourceURL: String = ""
    var state: State = .downloading
    var progress: Double = 0          // 0~1，-1 表示未知总量
    var filePath: String? = nil
    var errorMessage: String? = nil
    var date: Date = Date()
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
    @Published var rate: Float = 1.0
    @Published var aspectMode: VideoAspectMode = .fit
    static let rates: [Float] = [0.5, 1.0, 1.25, 1.5, 2.0]
    let player: AVPlayer
    private var statusObservation: NSKeyValueObservation?
    private var failObserver: NSObjectProtocol?

    init(url: URL, title: String, index: Int, headers: [String: String] = [:]) {
        self.url = url
        self.title = title
        self.position = CGPoint(x: 170 + CGFloat(index % 3) * 22, y: 240 + CGFloat(index % 4) * 34)
        // 直播 m3u8 普遍校验 Referer/UA，不带头 AVPlayer 会 403 黑屏
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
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
        if isPlaying { player.playImmediately(atRate: rate) } else { player.pause() }
    }
    /// 循环切换倍速：0.5 → 1 → 1.25 → 1.5 → 2
    func cycleRate() {
        let i = Self.rates.firstIndex(of: rate) ?? 1
        rate = Self.rates[(i + 1) % Self.rates.count]
        if isPlaying { player.rate = rate }
    }
    var rateLabel: String {
        rate == 1 ? "1x" : String(format: "%gx", rate)
    }
    func close() {
        statusObservation?.invalidate(); statusObservation = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        player.pause(); player.replaceCurrentItem(with: nil)
    }
}
