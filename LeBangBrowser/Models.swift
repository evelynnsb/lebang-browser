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
    /// @match 与 @include 语义不同（前者 Chrome 匹配模式，后者整串 glob），分开取
    var matchPatterns: [String] { Self.metaValues(code, key: "match") }
    var includePatterns: [String] { Self.metaValues(code, key: "include") }
    var excludeMatchPatterns: [String] { Self.metaValues(code, key: "exclude-match") }
    var excludePatterns: [String] { Self.metaValues(code, key: "exclude") }
    var excludes: [String] { excludePatterns + excludeMatchPatterns }
    var requires: [String] { Self.metaValues(code, key: "require") }
    var grants: [String] { Self.metaValues(code, key: "grant") }
    var version: String { Self.metaValues(code, key: "version").first ?? "" }
    var scriptDescription: String { Self.metaValues(code, key: "description").first ?? "" }
    var author: String { Self.metaValues(code, key: "author").first ?? "" }
    var namespace: String { Self.metaValues(code, key: "namespace").first ?? "" }
    var runAt: String {
        let v = (Self.metaValues(code, key: "run-at").first ?? "document-end").lowercased()
        if v.contains("document-start") { return "document-start" }
        if v.contains("document-idle") { return "document-idle" }
        if v.contains("document-body") { return "document-body" }
        return "document-end"
    }
    var runAtDocumentStart: Bool { runAt == "document-start" }
    var noFrames: Bool { !Self.metaValues(code, key: "noframes").isEmpty
        || code.contains("@noframes") && Self.metaBlock(code).contains("@noframes") }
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
            // 宽容解析：//@match、//  @match、// @match\t 都认；
            // // @name:zh-CN 本地化键不认（键后必须是空白或行尾）
            var t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("//") else { return nil }
            t = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("@\(key)") else { return nil }
            let rest = t.dropFirst(1 + key.count)
            guard rest.isEmpty || rest.first!.isWhitespace else { return nil }
            let value = rest.trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
    }
    /// 脚本是否作用于某 URL（Swift 侧判定，与注入 JS 的正则保持同一语义）
    func applies(to urlString: String) -> Bool {
        guard urlString.hasPrefix("http") else { return false }
        if excludeMatchPatterns.contains(where: { matchPattern($0, matches: urlString) }) { return false }
        if excludePatterns.contains(where: { globMatch($0, urlString) }) { return false }
        if matchPatterns.isEmpty && includePatterns.isEmpty { return true }
        if matchPatterns.contains(where: { matchPattern($0, matches: urlString) }) { return true }
        if includePatterns.contains(where: { globMatch($0, urlString) }) { return true }
        return false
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

/// glob 转正则字符串（@include/@exclude 整串匹配用）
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

func globMatch(_ glob: String, _ s: String) -> Bool {
    s.range(of: globToRegex(glob), options: .regularExpression) != nil
}

/// Chrome @match 模式转正则：*://*.example.com/*
/// 旧实现直接 glob 转正则，*.example.com 不匹配主域名 example.com，
/// * 只匹配 http/https 也不处理——很多脚本因此永远不注入。
/// 这里按 Chrome 规范：scheme 的 * = http|https；host 的 *.domain
/// 同时匹配 domain 本身和任意子域名；path 部分 glob。
func matchPatternToRegex(_ pattern: String) -> String {
    var rest = pattern.trimmingCharacters(in: .whitespaces)
    if rest == "<all_urls>" { return "^https?://.*" }
    var scheme = "*"
    if let r = rest.range(of: "://") {
        scheme = String(rest[..<r.lowerBound]).lowercased()
        rest = String(rest[r.upperBound...])
    }
    var host = rest
    var path = "/*"
    if let slash = rest.firstIndex(of: "/") {
        host = String(rest[..<slash])
        path = String(rest[slash...])
    }
    host = host.lowercased()
    if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") {
        host = String(host[..<colon])
    }
    let schemeRe = scheme == "*" ? "https?" : NSRegularExpression.escapedPattern(for: scheme)
    let hostRe: String
    if host == "*" || host.isEmpty {
        hostRe = "[^/]+"
    } else if host.hasPrefix("*.") {
        let domain = NSRegularExpression.escapedPattern(for: String(host.dropFirst(2)))
        hostRe = "(?:[^/]+\\.)?\(domain)"
    } else if host.contains("*") {
        hostRe = host.map { $0 == "*" ? "[^/]*" : NSRegularExpression.escapedPattern(for: String($0)) }.joined()
    } else {
        hostRe = NSRegularExpression.escapedPattern(for: host)
    }
    let pathRe = path.map { $0 == "*" ? ".*" : NSRegularExpression.escapedPattern(for: String($0)) }.joined()
    return "^\(schemeRe)://\(hostRe)(?::[0-9]+)?\(pathRe)$"
}

func matchPattern(_ pattern: String, matches urlString: String) -> Bool {
    urlString.range(of: matchPatternToRegex(pattern),
                    options: [.regularExpression, .caseInsensitive]) != nil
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
    var priority: Int { ["m3u8":0,"mpd":1,"mp4":2,"webm":3,"flv":4][kind] ?? 5 }
}

@MainActor
final class FloatingWindow: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    @Published var title: String
    @Published var position: CGPoint
    @Published var size: CGSize
    /// 新开默认几何所需：屏幕尺寸与开窗序号（错开用）；用户手动拖/缩放后置位，
    /// 元数据到达也不再自动改尺寸/位置
    private let screenSize: CGSize
    private let openIndex: Int
    var userAdjusted = false
    private var appliedAspect: CGFloat = 0
    @Published var isMuted = false
    @Published var isMinimized = false
    @Published var isPlaying = true
    @Published var errorMessage: String?
    @Published var isReady = false
    @Published var rate: Float = 1.0
    @Published var aspectMode: VideoAspectMode = .fit
    // 进度条状态（小窗/全屏共用，每窗独立）
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0        // 0 = 未知/直播
    @Published var bufferedEnd: Double = 0
    @Published var isLive = false
    var isScrubbing = false                    // 拖动进度条中，定时刷新不覆盖显示
    /// 控制栏是否可见（视图同步进来，非 @Published）：隐藏时不发布 currentTime，
    /// 免得每 0.25 秒整窗重绘一次纯视频画面
    var controlsVisible = true
    static let rates: [Float] = [0.5, 1.0, 1.25, 1.5, 2.0]
    let player: AVPlayer
    private let headers: [String: String]
    private let startTimeValue: Double
    private var retryCount = 0
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var loadedObservation: NSKeyValueObservation?
    private var failObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?

    /// 默认几何：横向最大（屏幕宽减左右各 10pt），纵向按视频原始比例；
    /// 高度封顶屏幕可用高 70%，超了按高度反算宽度居中。size.height 不含标题栏
    /// 占位 38（视图总高 = size.height + 38），故先算总高再扣掉。
    /// aspect = 宽/高，未知传 0 先按 16:9 占位，元数据到达后修正。
    static func defaultGeometry(screen: CGSize, index: Int, aspect: CGFloat)
        -> (size: CGSize, position: CGPoint) {
        let a = aspect > 0.1 && aspect.isFinite ? aspect : 16.0 / 9.0
        let width = max(140, screen.width)
        var totalHeight = width / a
        // 横向永远拉满，竖屏视频只封顶高度（画面在窗内按比例适配），不缩宽度
        totalHeight = min(totalHeight, screen.height * 0.78)
        totalHeight = max(totalHeight, 100)
        let size = CGSize(width: width, height: max(62, totalHeight - 38))
        // 居中偏上；多个小窗逐个下移错开，钳制在屏内且不贴底栏
        let staggerY = CGFloat(index % 4) * 22
        let staggerX = CGFloat(index % 3 - 1) * 8
        let x = min(max(screen.width / 2 + staggerX, width / 2 + 4),
                    max(width / 2 + 4, screen.width - width / 2 - 4))
        let y = min(max(screen.height * 0.42 + staggerY, totalHeight / 2 + 56),
                    max(totalHeight / 2 + 56, screen.height - totalHeight / 2 - 96))
        return (size, CGPoint(x: x, y: y))
    }

    init(url: URL, title: String, index: Int, headers: [String: String] = [:],
         startTime: Double = 0, startRate: Float = 1.0,
         startVolume: Float = 1.0, startMuted: Bool = false,
         screenSize: CGSize = CGSize(width: 393, height: 852),
         aspectHint: CGFloat = 0) {
        self.url = url
        self.title = title
        self.headers = headers
        self.startTimeValue = startTime
        self.screenSize = screenSize
        self.openIndex = index
        let geo = Self.defaultGeometry(screen: screenSize, index: index, aspect: aspectHint)
        self.size = geo.size
        self.position = geo.position
        self.appliedAspect = aspectHint
        // 直播 m3u8 普遍校验 Referer/UA，不带头 AVPlayer 会 403 黑屏
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 4
        self.player = AVPlayer(playerItem: item)
        // 网页弹出小窗时带过来倍速/音量/静音状态
        self.rate = startRate > 0 ? startRate : 1.0
        self.isMuted = startMuted
        player.isMuted = startMuted
        player.volume = min(max(startVolume, 0), 1)
        player.automaticallyWaitsToMinimizeStalling = true
        observe(item: item)
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in self?.errorMessage = "播放中断：\(err?.localizedDescription ?? "网络错误")" }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = false
                if self.duration > 0 { self.currentTime = self.duration }
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            // 队列已是主队列且类是 @MainActor，直接同步处理，少派一个 Task
            MainActor.assumeIsolated { self?.updateTimes() }
        }
        // 从网页当前播放进度继续（直播/未知时长不 seek，避免跳到错误位置）
        if startTime > 1, startTime.isFinite {
            currentTime = startTime
            let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
            player.seek(to: CMTime(seconds: startTime, preferredTimescale: 600),
                        toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isPlaying else { return }
                    self.player.playImmediately(atRate: self.rate)
                }
            }
        } else {
            player.playImmediately(atRate: rate)
        }
    }
    /// 给播放项挂状态/尺寸/缓冲观察；失败自动重试（多窗同站并发易被限流）
    private func observe(item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self else { return }
                if item.status == .readyToPlay { self.isReady = true; self.errorMessage = nil }
                if item.status == .failed { self.handleFailure(item) }
            }
        }
        sizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let ps = item.presentationSize
            guard ps.width > 0, ps.height > 0 else { return }
            Task { @MainActor in self?.applyVideoAspect(ps.width / ps.height) }
        }
        loadedObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateTimes() }
        }
    }
    private func handleFailure(_ item: AVPlayerItem) {
        let ext = url.pathExtension.lowercased()
        if ["mpd", "webm", "flv"].contains(ext) {
            errorMessage = "播放失败：AVPlayer 不支持 \(ext) 格式，换 m3u8/mp4 源"
            return
        }
        if retryCount < 3 {
            retryCount += 1
            errorMessage = "连接中…（重试 \(retryCount)/3）"
            let delay = Double(retryCount) * 1.5
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                let asset = AVURLAsset(url: self.url,
                                       options: ["AVURLAssetHTTPHeaderFieldsKey": self.headers])
                let newItem = AVPlayerItem(asset: asset)
                newItem.preferredForwardBufferDuration = 4
                self.observe(item: newItem)
                self.player.replaceCurrentItem(with: newItem)
                if self.startTimeValue > 1, self.startTimeValue.isFinite {
                    let t = CMTime(seconds: self.startTimeValue, preferredTimescale: 600)
                    self.player.seek(to: t) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, self.isPlaying else { return }
                            self.player.playImmediately(atRate: self.rate)
                        }
                    }
                } else {
                    self.player.playImmediately(atRate: self.rate)
                }
            }
            return
        }
        errorMessage = "播放失败：\(item.error?.localizedDescription ?? "源不可用")（源可能已过期或防盗链）"
    }
    /// 刷新进度/时长/缓冲/直播判定；拖动进度条时不覆盖当前时间显示
    func updateTimes() {
        guard let item = player.currentItem else { return }
        let dur = item.duration
        if dur.isNumeric, dur.seconds.isFinite, dur.seconds > 0 {
            if duration != dur.seconds { duration = dur.seconds }
            if isLive { isLive = false }
        } else if item.status == .readyToPlay {
            // duration indefinite/NaN = 直播流
            if !isLive { isLive = true }
            if duration != 0 { duration = 0 }
        }
        let ranges = item.loadedTimeRanges.map { $0.timeRangeValue }
        let buffered = ranges.map { $0.start.seconds + $0.duration.seconds }
            .filter { $0.isFinite }.max() ?? 0
        let capped = duration > 0 ? min(buffered, duration) : buffered
        if controlsVisible, abs(bufferedEnd - capped) > 0.5 { bufferedEnd = capped }
        if !isScrubbing, controlsVisible || !isPlaying {
            let cur = player.currentTime().seconds
            if cur.isFinite, abs(currentTime - cur) > 0.1 { currentTime = max(0, cur) }
        }
    }
    /// 跳转到指定秒数（点按/拖动进度条松手时调用）
    func seek(to seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        let target = min(max(0, seconds), duration)
        currentTime = target
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying { self.player.playImmediately(atRate: self.rate) }
                self.updateTimes()
            }
        }
    }
    /// 按视频原始比例重算默认尺寸/位置；仅新开未手动调整时生效，比例没变不重复改
    func applyVideoAspect(_ aspect: CGFloat) {
        guard !userAdjusted, !isMinimized, aspect > 0.1, aspect.isFinite else { return }
        guard abs(aspect - appliedAspect) > 0.01 else { return }
        appliedAspect = aspect
        let geo = Self.defaultGeometry(screen: screenSize, index: openIndex, aspect: aspect)
        size = geo.size
        position = geo.position
    }
    func toggleMute() { isMuted.toggle(); player.isMuted = isMuted }
    func togglePlay() {
        isPlaying.toggle()
        if isPlaying {
            if duration > 0, currentTime >= duration - 0.5 { seek(to: 0) }
            player.playImmediately(atRate: rate)
        } else { player.pause() }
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
        sizeObservation?.invalidate(); sizeObservation = nil
        loadedObservation?.invalidate(); loadedObservation = nil
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        player.pause(); player.replaceCurrentItem(with: nil)
    }
}
