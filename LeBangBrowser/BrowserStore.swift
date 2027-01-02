import Foundation
import WebKit
import AVFoundation
import UIKit
import UserNotifications
import CryptoKit
import zlib

/// 网页当前播放视频信息（嗅探 JS 回报，主框架与跨域 iframe 都报）
struct PlayingVideoInfo {
    var src: String = ""
    var page: String = ""
    var title: String = ""
    var currentTime: Double = 0
    var duration: Double = 0      // 0 = 直播/未知
    var rate: Double = 1
    var volume: Double = 1
    var muted: Bool = false
    var playing: Bool = false
    var area: Double = 0          // 视频显示面积，多个播放时取最大的
    var videoWidth: Double = 0    // 原始分辨率，小窗默认高度按此比例
    var videoHeight: Double = 0
    var isDirect: Bool { src.hasPrefix("http://") || src.hasPrefix("https://") }
}

/// 页面加载进度单独成对象：estimatedProgress 高频变化只重绘进度条本身，
/// 不再连带整个 ContentView（底栏/Menu/WebView 容器）一起重算
@MainActor
final class LoadProgressState: ObservableObject {
    @Published var value: Double = 0
}

@MainActor
final class BrowserStore: NSObject, ObservableObject {
    let loadProgress = LoadProgressState()
    @Published var tabs: [BrowserTab] = [BrowserTab()]
    @Published var activeTabID: UUID?
    @Published var bookmarks: [Bookmark] = []
    @Published var history: [HistoryItem] = []
    @Published var scripts: [UserScript] = []
    @Published var pendingScriptInstall: PendingScriptInstall?
    @Published var scriptInstallError: String?
    @Published var scriptMenuCommands: [ScriptMenuCommand] = []
    /// 当前页实际已运行的脚本名（注入 JS 回报），菜单/管理器里显示，方便确认生效
    @Published var injectedScriptNames: [String] = []
    @Published var lastScriptError: String?
    private var fallbackInjectedURL: [UUID: String] = [:]
    private var downloadingRequires: Set<String> = []
    var gmXHRTasks: [String: URLSessionDataTask] = [:]
    var gmValues: [String: [String: Any]] = [:]
    private var fetchingScriptURLs: Set<String> = []
    @Published var floatingWindows: [FloatingWindow] = []
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var sniffedVideos: [SniffedVideo] = []
    @Published var sniffStatus: String = "还没嗅探"
    @Published var blobDetected = false
    /// 当前页有视频正在播放（嗅探 JS 全框架回报），底栏上方浮动按钮据此出现
    @Published var pageVideoPlaying = false
    /// 弹出小窗失败提示（无直链等），ContentView 弹 alert
    @Published var popoutMessage: String?
    /// 最近一次回报的当前播放视频信息（源/进度/倍速/音量）
    private var lastPlayingInfo: PlayingVideoInfo?
    /// 按钮触发时收集各框架回报的候选，超时后择优
    private var popoutCandidates: [PlayingVideoInfo] = []
    private var popoutCollecting = false
    @Published var loadError: String?
    @Published var barCompact = false {
        didSet {
            // 胶囊沉底后网页底部上抬：缩小覆盖高度变小，底部内边距同步减小，
            // 页面尾部按钮露出来可点；展开恢复。动画跟底栏 spring 同步感
            guard oldValue != barCompact, let sv = activeWebView?.scrollView else { return }
            let target: CGFloat = barCompact ? 16 : 66
            UIView.animate(withDuration: 0.38, delay: 0,
                           options: [.curveEaseOut, .allowUserInteraction]) {
                sv.contentInset.bottom = target
                sv.verticalScrollIndicatorInsets.bottom = target
            }
        }
    }
    static let startPageURL = "about:home"
    // 底栏收缩的滚动跟踪：累积同方向位移再判定，逐帧小增量不会漏触发
    private var lastScrollY: CGFloat = 0
    private var scrollAccum: CGFloat = 0
    private var scrollAnchorY: CGFloat = 0
    /// 底栏收缩/恢复防抖：两次切换至少间隔 0.35s，避免滚动临界处来回抖
    private var lastBarToggle = Date.distantPast
    @Published var failedURLString: String?
    @Published var downloads: [DownloadItem] = []
    @Published var adBlockEnabled = UserDefaults.standard.object(forKey: "adBlock") as? Bool ?? true
    @Published var forceLightEnabled = UserDefaults.standard.object(forKey: "forceLight") as? Bool ?? true
    @Published var webRate: Double = 1.0
    @Published var desktopMode = false
    /// 普通链接点击是否在新标签打开（默认关：当前页；target=_blank/window.open 永远新标签）
    @Published var openLinksInNewTab = UserDefaults.standard.bool(forKey: "openLinksInNewTab")
    // 起始页自定义：背景（default / solid:<id> / gradient:<id> / photo）、收藏/经常访问开关
    @Published var startBackground = UserDefaults.standard.string(forKey: "startBackground") ?? "default"
    @Published var showStartFavorites = UserDefaults.standard.object(forKey: "showStartFavorites") as? Bool ?? true
    @Published var showStartFrequent = UserDefaults.standard.object(forKey: "showStartFrequent") as? Bool ?? true
    /// 背景图版本号：换图后 +1 触发起始页重读沙盒图片
    @Published var startPhotoVersion = 0
    private var startPhotoCache: UIImage?
    @Published var tabSnapshots: [UUID: UIImage] = [:]
    private var lastSnapshotAt: [UUID: Date] = [:]
    private var lastTitleSyncAt: [UUID: Date] = [:]
    private var requireCodeCache: [String: String] = [:]
    private var lastProgressPublish = Date.distantPast
    private var tabUseOrder: [UUID] = []
    private var adRuleList: WKContentRuleList?
    private var downloadIDs: [ObjectIdentifier: UUID] = [:]
    private var downloadObs: [UUID: NSKeyValueObservation] = [:]
    private var crashReloads: [String: Date] = [:]
    private var whiteReloaded: Set<String> = []

    private var webViews: [UUID: WKWebView] = [:]
    private var httpRetried: Set<String> = []
    private static let sharedProcessPool = WKProcessPool()

    /// 仿 iPhone Safari 的 UA，避免站点拦截默认 WKWebView UA
    static var safariUserAgent: String {
        let v = UIDevice.current.systemVersion
        let osVer = v.replacingOccurrences(of: ".", with: "_")
        let major = v.split(separator: ".").first.map(String.init) ?? "17"
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osVer) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 Mobile/15E148 Safari/604.1"
    }
    private var observations: [UUID: [NSKeyValueObservation]] = [:]
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    override init() {
        super.init()
        load()
        loadGMValues()
        if tabs.isEmpty { tabs = [BrowserTab()] }
        if let raw = UserDefaults.standard.string(forKey: "activeTabID"),
           let saved = UUID(uuidString: raw), tabs.contains(where: { $0.id == saved }) {
            activeTabID = saved
        } else { activeTabID = tabs.first?.id }
        // 切后台/被杀前落盘，重启恢复上次页面
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.save() }
            }
        }
        compileAdRules()
        // 重启后生效：脚本已从 UserDefaults 读回，@require 缓存缺失的补下载
        scripts.filter(\.enabled).forEach { ensureRequires(for: $0) }
        if !UserDefaults.standard.bool(forKey: "selfCheckSeeded") {
            UserDefaults.standard.set(true, forKey: "selfCheckSeeded")
            ensureSelfCheckScript()
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.evictInactiveWebViews(keep: 1) }
        }
    }

    var activeTab: BrowserTab? { tabs.first { $0.id == activeTabID } }

    // MARK: - Tabs
    func newTab(urlString: String = BrowserStore.startPageURL) {
        let t = BrowserTab(urlString: urlString)
        tabs.append(t); activeTabID = t.id; expandBar()
        sniffedVideos = []; blobDetected = false; sniffStatus = "还没嗅探"
        pageVideoPlaying = false; lastPlayingInfo = nil
        loadError = nil; failedURLString = nil
        touchTab(t.id); save()
    }
    /// App 内新标签打开链接（长按菜单/target=_blank/window.open 共用，绝不跳 Safari）
    func openInNewTab(_ url: URL) {
        if Self.isUserScriptURL(url) {
            fetchScriptInstall(url: url, referer: activeTab?.urlString)
            return
        }
        captureSnapshot()
        newTab(urlString: url.absoluteString)
    }
    /// 后台新标签打开：建标签但不切换当前页（长按菜单用）
    func openInBackgroundTab(_ url: URL) {
        if Self.isUserScriptURL(url) {
            fetchScriptInstall(url: url, referer: activeTab?.urlString)
            return
        }
        let t = BrowserTab(urlString: url.absoluteString)
        tabs.append(t)
        save()
    }
    func setOpenLinksInNewTab(_ on: Bool) {
        openLinksInNewTab = on
        UserDefaults.standard.set(on, forKey: "openLinksInNewTab")
    }
    func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = activeTabID == id
        // 释放该标签的 WebView 与全部关联状态，避免快照/注入记录残留
        if let w = webViews[id] {
            w.stopLoading()
            w.navigationDelegate = nil
            w.uiDelegate = nil
        }
        webViews[id] = nil
        observations[id] = nil
        tabSnapshots[id] = nil
        tabUseOrder.removeAll { $0 == id }
        fallbackInjectedURL[id] = nil
        tabs.remove(at: idx)
        if tabs.isEmpty {
            // 关闭最后一个：回到起始页（新建空标签），不白屏
            let t = BrowserTab()
            tabs = [t]
            activeTabID = t.id
        } else if wasActive {
            // 关闭当前标签：切到相邻标签（优先右侧，关的是最后一个则左侧）
            activeTabID = tabs[min(idx, tabs.count - 1)].id
        } else if activeTab == nil {
            // 防御：选中 ID 失效时回落到第一个，避免无选中标签白屏
            activeTabID = tabs.first?.id
        }
        // 关闭非当前标签时当前页完全不变；关闭当前才重置页面相关状态
        if wasActive {
            expandBar()
            refreshNavState()
            sniffedVideos = []
            blobDetected = false
            sniffStatus = "还没嗅探"
            pageVideoPlaying = false; lastPlayingInfo = nil
            loadError = nil
            failedURLString = nil
            injectedScriptNames = []
            scriptMenuCommands = []
            if let a = activeTabID { touchTab(a) }
        }
        save()
    }
    func selectTab(_ id: UUID) {
        captureSnapshot()
        if id != activeTabID {
            sniffedVideos = []; blobDetected = false; sniffStatus = "还没嗅探"
            pageVideoPlaying = false; lastPlayingInfo = nil
        }
        activeTabID = id; expandBar(); refreshNavState()
        touchTab(id); save()
    }
    /// 地址栏左右滑动切换标签（仿 Safari）
    func switchTab(offset: Int) {
        guard let cur = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let next = cur + offset
        guard tabs.indices.contains(next) else { return }
        selectTab(tabs[next].id)
    }
    private func touchTab(_ id: UUID) {
        tabUseOrder.removeAll { $0 == id }; tabUseOrder.append(id)
    }
    /// 懒加载/内存：只保留最近用的几个 WKWebView，其余释放（标签 URL 还在，点回去自动重载）
    private func evictInactiveWebViews(keep: Int = 3) {
        var keepIDs = Set(tabUseOrder.suffix(keep))
        if let a = activeTabID { keepIDs.insert(a) }
        for id in Array(webViews.keys) where !keepIDs.contains(id) {
            webViews[id]?.stopLoading(); webViews[id] = nil; observations[id] = nil
        }
    }
    func captureSnapshot(force: Bool = false) {
        guard let id = activeTabID, let w = webViews[id],
              tabs.first(where: { $0.id == id })?.urlString != Self.startPageURL else { return }
        // takeSnapshot 是 GPU 回读，didFinish/切标签/开网格都调会连环触发；
        // 同一标签 4 秒内只截一次（开网格时 force 保证最新），宽度降到 240 够网格显示
        if !force, let last = lastSnapshotAt[id], Date().timeIntervalSince(last) < 4 { return }
        lastSnapshotAt[id] = Date()
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = 240
        w.takeSnapshot(with: cfg) { [weak self] img, _ in
            Task { @MainActor in
                guard let self, let img else { return }
                self.tabSnapshots[id] = img
                // 快照缓存上限：只留最近用的 12 个标签，防内存涨
                if self.tabSnapshots.count > 12 {
                    let keep = Set(self.tabUseOrder.suffix(12)).union([id])
                    self.tabSnapshots = self.tabSnapshots.filter { keep.contains($0.key) }
                }
            }
        }
    }

    // MARK: - WebView
    func webView(for tab: BrowserTab) -> WKWebView {
        touchTab(tab.id)
        if let w = webViews[tab.id] { return w }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.processPool = Self.sharedProcessPool
        config.websiteDataStore = .default()
        // 不要把 http 站点强制升级 https，很多直播站只有 http 或证书有问题
        config.upgradeKnownHostsToHTTPS = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"
        let ucc = WKUserContentController()
        ucc.add(WeakScriptHandler(delegate: self), contentWorld: .page, name: "lebang")
        config.userContentController = ucc
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = self
        w.uiDelegate = self
        // 强制浅色：让网页的 prefers-color-scheme 判定为 light
        w.overrideUserInterfaceStyle = forceLightEnabled ? .light : .unspecified
        w.customUserAgent = desktopMode ? Self.desktopUserAgent : Self.safariUserAgent
        if adBlockEnabled, let list = adRuleList { ucc.add(list) }
        w.allowsBackForwardNavigationGestures = true
        w.allowsLinkPreview = true
        webViews[tab.id] = w
        installScripts(into: w)
        observations[tab.id] = [
            w.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshNavState() } },
            w.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshNavState() } },
            w.observe(\.isLoading, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in
                    guard let self, v === self.activeWebView, self.isLoading != v.isLoading else { return }
                    self.isLoading = v.isLoading
                }
            },
            w.observe(\.estimatedProgress, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in
                    guard let self, v === self.activeWebView else { return }
                    // 节流：变化够大且距上次发布 >80ms 才发（进度条肉眼无差）
                    let now = Date()
                    if (abs(self.loadProgress.value - v.estimatedProgress) > 0.04
                        && now.timeIntervalSince(self.lastProgressPublish) > 0.08)
                        || v.estimatedProgress >= 1 {
                        self.lastProgressPublish = now
                        self.loadProgress.value = v.estimatedProgress
                    }
                }
            },
            w.observe(\.title, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.syncTab(from: v) } },
            w.observe(\.url, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.syncTab(from: v) } }
        ]
        // 起始页不加载网页，由 SwiftUI StartPageView 显示
        w.scrollView.keyboardDismissMode = .onDrag
        // 底栏悬浮覆盖网页：给滚动内容留底部内边距，页面尾部不被胶囊挡住
        w.scrollView.contentInset.bottom = 66
        w.scrollView.verticalScrollIndicatorInsets.bottom = 66
        observations[tab.id, default: []].append(
            w.scrollView.observe(\.contentOffset, options: [.new]) { [weak self, weak w] sv, _ in
                // 在 KVO 回调里直接读手势状态（主线程），再切回 MainActor 改状态
                let y = sv.contentOffset.y
                let topInset = sv.adjustedContentInset.top
                let dragging = sv.isDragging || sv.isDecelerating
                let velocityY = sv.panGestureRecognizer.velocity(in: sv).y
                let maxY = sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom
                // contentOffset KVO 在主线程触发：同步处理，不要每帧派一个 Task
                // （滚动时上百个 Task 排队，累积位移判定会被延迟/打乱，底栏不缩小）
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self, let w, w === self.activeWebView else { return }
                        self.handleScroll(y: y, topInset: topInset,
                                          dragging: dragging, velocityY: velocityY, maxY: maxY)
                    }
                } else {
                    Task { @MainActor in
                        guard let self, let w, w === self.activeWebView else { return }
                        self.handleScroll(y: y, topInset: topInset,
                                          dragging: dragging, velocityY: velocityY, maxY: maxY)
                    }
                }
            })
        if tab.urlString != Self.startPageURL, let url = URL(string: tab.urlString) {
            w.load(URLRequest(url: url))
        }
        evictInactiveWebViews()
        return w
    }

    private func syncTab(from w: WKWebView) {
        guard let id = webViews.first(where: { $0.value === w })?.key,
              let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        if let u = w.url?.absoluteString, tabs[i].urlString != u {
            tabs[i].urlString = u
            save()
            // SPA pushState 换 URL 不触发 didFinish，脚本要按新 URL 重新判定注入
            if u.hasPrefix("http"), fallbackInjectedURL[id] != u, !w.isLoading {
                fallbackInjectedURL[id] = u
                if id == activeTabID { injectedScriptNames = [] }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak w] in
                    guard let self, let w, w.url?.absoluteString == u else { return }
                    self.injectScriptsFallback(into: w)
                }
            }
        }
        if let t = w.title, !t.isEmpty, tabs[i].title != t {
            // 有些站点标题每秒变（倒计时/未读数），写 tabs 数组会整页重绘，节流到 1 秒
            let now = Date()
            if now.timeIntervalSince(lastTitleSyncAt[id] ?? .distantPast) > 1 {
                lastTitleSyncAt[id] = now
                tabs[i].title = t
            }
        }
        refreshNavState()
    }
    func refreshNavState() {
        guard let id = activeTabID, let w = webViews[id] else { canGoBack = false; canGoForward = false; return }
        if canGoBack != w.canGoBack { canGoBack = w.canGoBack }
        if canGoForward != w.canGoForward { canGoForward = w.canGoForward }
    }
    var activeWebView: WKWebView? { activeTabID.flatMap { webViews[$0] } }

    /// 点小胶囊 / 切标签 / 新页面时恢复完整底栏
    func expandBar() {
        if barCompact { barCompact = false; lastBarToggle = Date() }
        scrollAccum = 0
        if let y = activeWebView?.scrollView.contentOffset.y {
            lastScrollY = y; scrollAnchorY = y
        }
    }

    /// 仿 Safari：向下滚动收成小胶囊，向上滚动/回顶部恢复。
    /// 旧实现要求单帧位移 >8pt，滚动事件逐帧只有几 pt，永远不触发——
    /// 这里累积同方向位移（防抖阈值），并结合 pan 速度判断方向。
    private func handleScroll(y: CGFloat, topInset: CGFloat, dragging: Bool, velocityY: CGFloat, maxY: CGFloat) {
        let topY = -topInset
        let delta = y - lastScrollY
        lastScrollY = y
        // 回到顶部附近：立即恢复完整底栏
        if y <= topY + 24 {
            scrollAccum = 0; scrollAnchorY = y
            if barCompact { barCompact = false; lastBarToggle = Date() }
            return
        }
        // 防抖：刚切换过底栏状态 0.35s 内不再反向切换，只累积位移
        let cooledDown = Date().timeIntervalSince(lastBarToggle) > 0.15
        // 程序化跳转（锚点/恢复位置/页面重排）的大位移不算用户滚动；
        // 不再硬性要求 dragging：惯性滚动/手势状态读不到时 dragging 可能为 false，
        // 之前会把累积清零导致永远不缩小。靠大位移过滤 + 累积阈值防误触。
        _ = dragging
        guard abs(delta) < 120 else {
            scrollAccum = 0; scrollAnchorY = y
            return
        }
        // 方向反转就清零重新累积，避免来回抖动误触发
        if (delta > 0 && scrollAccum < 0) || (delta < 0 && scrollAccum > 0) {
            scrollAccum = 0; scrollAnchorY = y - delta
        }
        scrollAccum += delta
        if !barCompact {
            // 向下滚累积 >56pt（且已离开顶部一段距离）→ 收缩；
            // 快速下甩（pan 速度向上为负）阈值放宽到 32pt，跟手
            let threshold: CGFloat = velocityY < -700 ? 24 : 40
            if cooledDown, scrollAccum > threshold && y > topY + 60 {
                barCompact = true
                lastBarToggle = Date()
                scrollAccum = 0; scrollAnchorY = y
            }
        } else {
            // 页面已到底部（含松手回弹）：回弹的负位移不是用户下滑，
            // 不展开——之前松手就弹回完整栏挡按钮就是这个
            if y >= maxY - 2 { scrollAccum = 0; scrollAnchorY = y; return }
            // 向下滚（内容上移方向反转）累积 >64pt 才恢复，松手保持缩小；
            // 快速下甩阈值 40pt；且距上次切换至少 0.6s
            let threshold: CGFloat = velocityY > 700 ? -40 : -64
            if Date().timeIntervalSince(lastBarToggle) > 0.6, scrollAccum < threshold {
                barCompact = false
                lastBarToggle = Date()
                scrollAccum = 0; scrollAnchorY = y
            }
        }
    }

    func navigate(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let tab = activeTab else { return }
        let w = webView(for: tab)
        expandBar()
        sniffedVideos = []; blobDetected = false; sniffStatus = "还没嗅探"
            pageVideoPlaying = false; lastPlayingInfo = nil
        loadError = nil; failedURLString = nil
        let url: URL?
        if text.contains("://") || text.hasPrefix("about:") || text.hasPrefix("data:") {
            url = Self.makeURL(text)
        } else if !text.contains(" "),
                  text.contains(".") || text.contains(":") || text.lowercased().hasPrefix("localhost") {
            url = Self.makeURL("https://\(text)")
        } else {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            url = URL(string: "https://www.google.com/search?q=\(q)")
        }
        if let url {
            if Self.isUserScriptURL(url) {
                fetchScriptInstall(url: url, referer: activeTab?.urlString)
            } else {
                w.load(URLRequest(url: url))
            }
        }
    }

    /// URL(string:) 对中文/空格等非法字符返回 nil，先百分号编码再试
    static func makeURL(_ s: String) -> URL? {
        if let u = URL(string: s) { return u }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: ":/@#%")
        guard let enc = s.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: enc)
    }

    func retryFailed(useHTTP: Bool = false) {
        guard let s = failedURLString, let w = activeWebView else { return }
        var target = s
        if useHTTP, target.hasPrefix("https://") {
            target = "http://" + target.dropFirst("https://".count)
        }
        loadError = nil; failedURLString = nil
        if let url = Self.makeURL(target) { w.load(URLRequest(url: url)) }
    }
    func dismissLoadError() { loadError = nil; failedURLString = nil }

    // MARK: - 起始页自定义
    func setStartBackground(_ value: String) {
        startBackground = value
        UserDefaults.standard.set(value, forKey: "startBackground")
    }
    func setShowStartFavorites(_ on: Bool) {
        showStartFavorites = on
        UserDefaults.standard.set(on, forKey: "showStartFavorites")
    }
    func setShowStartFrequent(_ on: Bool) {
        showStartFrequent = on
        UserDefaults.standard.set(on, forKey: "showStartFrequent")
    }
    private var startPhotoURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("start-background.jpg")
    }
    /// 相册选图存沙盒（压缩+限尺寸），重启保留；成功后切到 photo 背景立即生效
    func saveStartPhoto(_ data: Data) {
        guard let image = UIImage(data: data) else { return }
        let maxSide: CGFloat = 1200
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return }
        try? jpeg.write(to: startPhotoURL, options: .atomic)
        startPhotoCache = resized
        startPhotoVersion += 1
        setStartBackground("photo")
    }
    func startPhotoImage() -> UIImage? {
        if let startPhotoCache { return startPhotoCache }
        guard let data = try? Data(contentsOf: startPhotoURL),
              let image = UIImage(data: data) else { return nil }
        startPhotoCache = image
        return image
    }
    func goBack() { activeWebView?.goBack() }
    func goForward() { activeWebView?.goForward() }
    func reload() { activeWebView?.reload() }
    func stopLoading() { activeWebView?.stopLoading() }

    // MARK: - Scripts
    /// 生成单个脚本的注入代码（WKUserScript 与 didFinish 兜底注入共用）。
    /// 关键点：
    /// - @match 用 Chrome 规范正则，@include/@exclude 用 glob 正则，分开判定
    /// - 运行前打标记防重复（兜底注入与 WKUserScript 只跑一次），并回报原生层
    /// - GM shim 万一没注入成功（CSP/时序），用最小兜底 API，不让脚本静默死掉
    /// - @require 的库代码前置在同一作用域（很多脚本依赖 jQuery 等，不加必挂）
    /// - 报错回报原生层，管理器里能看到，不再无声无息
    func wrappedScript(_ s: UserScript) -> String {
        let matchJSON = Self.jsonString(s.matchPatterns.map { matchPatternToRegex($0) })
        let includeJSON = Self.jsonString(s.includePatterns.map { globToRegex($0) })
        let excludeMatchJSON = Self.jsonString(s.excludeMatchPatterns.map { matchPatternToRegex($0) })
        let excludeJSON = Self.jsonString(s.excludePatterns.map { globToRegex($0) })
        let info: [String: Any] = [
            "name": s.name, "version": s.version, "description": s.scriptDescription,
            "author": s.author, "namespace": s.namespace,
            "matches": s.matches, "includes": s.matches,
            "excludes": s.excludes, "grant": s.grants,
            "runAt": s.runAt
        ]
        let infoJSON = Self.jsonString(info)
        let valuesJSON = Self.jsonString(gmValues[s.id.uuidString] ?? [:])
        let nameJSON = Self.jsonString([s.name])
        let requiresCode = s.requires.compactMap { requireCode(for: $0) }
            .map { "try {\n\($0)\n} catch(e){ console.log('[LeBang @require error]', e); }" }
            .joined(separator: "\n")
        return """
        (function __lebangMain(){
          var __href = location.href;
          if ("\(s.runAt)" === 'document-idle' && document.readyState !== 'complete') {
            window.addEventListener('load', function(){ setTimeout(__lebangMain, 50); }, {once: true});
            return;
          }
          if (!/^https?:/i.test(__href)) return;
          if (\(s.noFrames) && window.top !== window) return;
          var __match = \(matchJSON), __inc = \(includeJSON);
          var __exMatch = \(excludeMatchJSON), __ex = \(excludeJSON);
          function __any(list){ return list.some(function(p){
            try { return new RegExp(p, 'i').test(__href); } catch(e){ return false; } }); }
          if (__any(__exMatch) || __any(__ex)) return;
          if (__match.length || __inc.length) {
            if (!__any(__match) && !__any(__inc)) return;
          }
          window.__lebangRan = window.__lebangRan || {};
          var __key = "\(s.id.uuidString)|" + __href;
          if (window.__lebangRan[__key]) {
            try { window.webkit.messageHandlers.lebang.postMessage(
              {type:'script_ran', id:"\(s.id.uuidString)", name:\(nameJSON)[0], href:__href}); } catch(e){}
            return;
          }
          window.__lebangRan[__key] = 1;
          function __report(type, extra){
            try {
              var msg = {type: type, id: "\(s.id.uuidString)", name: \(nameJSON)[0], href: __href};
              if (extra) msg.error = String(extra && extra.message || extra);
              window.webkit.messageHandlers.lebang.postMessage(msg);
            } catch(e){}
          }
          var __api;
          if (window.__lebangGM && window.__lebangGM.make) {
            __api = window.__lebangGM.make("\(s.id.uuidString)", \(infoJSON), \(valuesJSON));
          } else {
            // GM shim 缺失时的最小兜底：至少 GM_addStyle/存储/日志能用
            var __vals = \(valuesJSON);
            __api = {
              GM_info: {script: \(infoJSON), scriptHandler: 'LeBangBrowser', version: '1.0'},
              GM_addStyle: function(css){ var st = document.createElement('style');
                st.textContent = css; (document.head || document.documentElement).appendChild(st); return st; },
              GM_setValue: function(k, v){ __vals[k] = v; },
              GM_getValue: function(k, d){ return k in __vals ? __vals[k] : d; },
              GM_deleteValue: function(k){ delete __vals[k]; },
              GM_listValues: function(){ return Object.keys(__vals); },
              GM_log: function(){ console.log.apply(console, arguments); },
              GM_xmlhttpRequest: function(d){ return fetch(d.url, {method: d.method || 'GET', headers: d.headers, body: d.data})
                .then(function(r){ return r.text().then(function(t){
                  if (d.onload) d.onload({status: r.status, responseText: t, response: t, finalUrl: r.url}); }); })
                .catch(function(e){ if (d.onerror) d.onerror(e); }); },
              GM_notification: function(){}, GM_registerMenuCommand: function(){ return 0; },
              GM_unregisterMenuCommand: function(){}, GM_openInTab: function(u){ location.href = u; },
              GM_setClipboard: function(t){ try{ navigator.clipboard.writeText(String(t)); }catch(e){} },
              GM_download: function(){}, GM: {}
            };
            __api.GM = {info: __api.GM_info, addStyle: __api.GM_addStyle,
              setValue: function(k,v){ __api.GM_setValue(k,v); return Promise.resolve(); },
              getValue: function(k,d){ return Promise.resolve(__api.GM_getValue(k,d)); },
              deleteValue: function(k){ __api.GM_deleteValue(k); return Promise.resolve(); },
              listValues: function(){ return Promise.resolve(__api.GM_listValues()); },
              log: __api.GM_log, xmlHttpRequest: __api.GM_xmlhttpRequest};
          }
          window.GM_info = __api.GM_info; window.GM = __api.GM;
          window.GM_addStyle = __api.GM_addStyle || window.GM_addStyle;
          window.GM_xmlhttpRequest = __api.GM_xmlhttpRequest || window.GM_xmlhttpRequest;
          window.GM_setValue = __api.GM_setValue || window.GM_setValue; window.GM_getValue = __api.GM_getValue || window.GM_getValue;
          window.unsafeWindow = window;
          var GM_info = __api.GM_info, GM_addStyle = __api.GM_addStyle,
              GM_setValue = __api.GM_setValue, GM_getValue = __api.GM_getValue,
              GM_deleteValue = __api.GM_deleteValue, GM_listValues = __api.GM_listValues,
              GM_log = __api.GM_log, GM_xmlhttpRequest = __api.GM_xmlhttpRequest,
              GM_notification = __api.GM_notification,
              GM_registerMenuCommand = __api.GM_registerMenuCommand,
              GM_unregisterMenuCommand = __api.GM_unregisterMenuCommand,
              GM_openInTab = __api.GM_openInTab, GM_setClipboard = __api.GM_setClipboard,
              GM_download = __api.GM_download, GM = __api.GM, unsafeWindow = window;
          __report('script_ran');
          try {
        \(requiresCode)
        \(s.code)
          } catch(e){
            delete window.__lebangRan[__key];
            console.log('[LeBang script error]', e);
            __report('script_error', e);
          }
        })();
        """
    }

    func installScripts(into w: WKWebView) {
        let ucc = w.configuration.userContentController
        ucc.removeAllUserScripts()
        // 显式 .page 世界：脚本要访问页面 window/DOM，隔离世界会挡住；
        // shim/嗅探/浅色/用户脚本分开注入，一个报错不拖死另一个
        ucc.addUserScript(WKUserScript(source: Self.snifferJS,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false,
                                       in: .page))
        ucc.addUserScript(WKUserScript(source: Self.gmShim,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false,
                                       in: .page))
        ucc.addUserScript(WKUserScript(source: Self.lightAndRateJS(enabled: forceLightEnabled, rate: webRate),
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false,
                                       in: .page))
        for s in scripts where s.enabled {
            ucc.addUserScript(WKUserScript(source: wrappedScript(s),
                                           injectionTime: s.runAtDocumentStart ? .atDocumentStart : .atDocumentEnd,
                                           forMainFrameOnly: s.noFrames,
                                           in: .page))
        }
    }

    /// 兜底注入：WKUserScript 对已打开页面不生效（改脚本/装脚本后），
    /// didFinish / SPA 换 URL 时用 evaluateJavaScript 再注入一遍，
    /// 包装器里的 __lebangRan 标记保证同一页面只跑一次。
    func injectScriptsFallback(into w: WKWebView) {
        guard let url = w.url?.absoluteString, url.hasPrefix("http") else { return }
        // GM shim 若不在（页面早于 shim 创建等），先补
        w.evaluateJavaScript("!!window.__lebangGM") { [weak self] result, _ in
            guard let self else { return }
            if (result as? Bool) != true {
                w.evaluateJavaScript(Self.gmShim)
            }
            for s in self.scripts where s.enabled && s.applies(to: url) {
                w.evaluateJavaScript(self.wrappedScript(s)) { [weak self] _, error in
                    if let error {
                        Task { @MainActor in
                            self?.lastScriptError = "\(s.name)：\(error.localizedDescription)"
                        }
                    }
                }
            }
        }
    }

    // MARK: - @require 缓存
    private func requireCacheURL(for urlString: String) -> URL {
        let hash = SHA256.hash(data: Data(urlString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ScriptRequires", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(hash + ".js")
    }
    private func requireCode(for urlString: String) -> String? {
        // @require 库可能几百 KB，每次装脚本/建 WebView 都读盘太贵，内存缓存一份
        if let hit = requireCodeCache[urlString] { return hit }
        guard let code = try? String(contentsOf: requireCacheURL(for: urlString), encoding: .utf8)
        else { return nil }
        requireCodeCache[urlString] = code
        return code
    }
    /// @require 没缓存就下载，下载完重新注入并刷新当前页立即生效
    func ensureRequires(for s: UserScript) {
        for urlString in s.requires where requireCode(for: urlString) == nil {
            guard let url = URL(string: urlString),
                  !downloadingRequires.contains(urlString) else { continue }
            downloadingRequires.insert(urlString)
            var req = URLRequest(url: url)
            req.setValue(Self.safariUserAgent, forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.downloadingRequires.remove(urlString)
                    guard let data, !data.isEmpty else { return }
                    try? data.write(to: self.requireCacheURL(for: urlString))
                    self.reinstallAllScripts(reloadActive: true)
                }
            }.resume()
        }
    }

    // MARK: - 脚本状态（调试显示）
    var currentPageURLString: String { activeTab?.urlString ?? "" }
    var scriptsMatchingCurrentPage: [UserScript] {
        scripts.filter { $0.enabled && $0.applies(to: currentPageURLString) }
    }
    func scriptStatusText(_ s: UserScript) -> String {
        if !s.enabled { return "已停用" }
        if injectedScriptNames.contains(s.name) { return "已注入当前页" }
        if s.applies(to: currentPageURLString) { return "匹配当前页（刷新后注入）" }
        return "不匹配当前页"
    }

    static func jsonString(_ obj: Any) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str.replacingOccurrences(of: "</", with: "<\\/")
    }
    static let selfCheckID = UUID(uuidString: "1EBA0000-0000-4000-8000-000000000001") ?? UUID()
    static let selfCheckCode = """
    // ==UserScript==
    // @name        脚本自检（乐邦）
    // @match       *://*/*
    // @run-at      document-end
    // @grant       GM_addStyle
    // @grant       GM_setValue
    // @grant       GM_getValue
    // ==/UserScript==
    (function(){
      GM_setValue('selfcheck', Date.now());
      var show = function(){
        if (document.getElementById('__lebang_selfcheck')) return;
        var d = document.createElement('div');
        d.id = '__lebang_selfcheck';
        d.textContent = '乐邦脚本自检 ✓ 已注入';
        d.style.cssText = 'position:fixed;right:10px;bottom:96px;z-index:2147483647;'
          + 'background:#07c160;color:#fff;font-size:13px;padding:6px 10px;'
          + 'border-radius:999px;box-shadow:0 2px 8px rgba(0,0,0,.3);pointer-events:none';
        (document.body || document.documentElement).appendChild(d);
        setTimeout(function(){ d.remove(); }, 6000);
      };
      if (document.body) show();
      else document.addEventListener('DOMContentLoaded', show);
    })();
    """
    var selfCheckScript: UserScript? { scripts.first { $0.id == Self.selfCheckID } }
    func ensureSelfCheckScript() {
        if selfCheckScript == nil {
            var sc = UserScript(code: Self.selfCheckCode)
            sc.id = Self.selfCheckID; sc.name = "脚本自检（乐邦）"; sc.enabled = false
            scripts.append(sc); saveScripts()
        }
    }
    func setSelfCheck(_ on: Bool) {
        ensureSelfCheckScript()
        guard var sc = selfCheckScript else { return }
        sc.enabled = on; sc.code = Self.selfCheckCode
        upsertScript(sc)
    }
    func reinstallAllScripts(reloadActive: Bool = false) {
        // 已创建的 webView 必须 removeAllUserScripts 后重加（installScripts 内已做），
        // 且只对后续导航生效，所以改完脚本要刷新当前页才立即生效
        webViews.values.forEach { installScripts(into: $0) }
        saveScripts()
        if reloadActive, let w = activeWebView, w.url?.absoluteString.hasPrefix("http") == true {
            w.reload()
        }
    }
    func upsertScript(_ s: UserScript) {
        var s = s
        if let n = UserScript.parsedName(s.code), !n.isEmpty { s.name = n }
        if let i = scripts.firstIndex(where: { $0.id == s.id }) { scripts[i] = s } else { scripts.append(s) }
        ensureRequires(for: s)
        reinstallAllScripts(reloadActive: true)
    }

    // MARK: - 脚本文件导入（.user.js / .js / Chrome 插件 .zip/.crx）
    /// 从文件导入：油猴脚本直接装；Chrome 插件解析 manifest 的 content_scripts 转成油猴脚本注入
    /// （只支持 content script 型插件，background/popup/chrome.* API 不支持）
    func importScriptFile(_ url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return "读不到文件" }
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".js") || name.hasSuffix(".txt") {
            guard let code = String(data: data, encoding: .utf8), !code.isEmpty else { return "不是文本脚本" }
            var script = UserScript(code: code)
            if UserScript.parsedName(code) == nil {
                script.name = url.deletingPathExtension().lastPathComponent
                script.code = "// ==UserScript==\n// @name \(script.name)\n// @match *://*/*\n// ==/UserScript==\n" + code
            }
            upsertScript(script)
            return "已导入脚本「\(script.name)」"
        }
        if name.hasSuffix(".zip") || name.hasSuffix(".crx") {
            guard let files = Self.unzip(data) else { return "压缩包解不开" }
            // manifest 可能在根目录或子文件夹
            guard let mKey = files.keys.first(where: { $0.hasSuffix("manifest.json") }),
                  let manifest = try? JSONSerialization.jsonObject(with: files[mKey]!) as? [String: Any]
            else { return "包里没有 manifest.json，不是 Chrome 插件" }
            let base = String(mKey.dropLast("manifest.json".count))
            let extName = (manifest["name"] as? String) ?? url.deletingPathExtension().lastPathComponent
            guard let contents = manifest["content_scripts"] as? [[String: Any]], !contents.isEmpty
            else { return "「\(extName)」没有 content script，这类插件暂不支持" }
            var installed = 0
            for (idx, cs) in contents.enumerated() {
                let matches = (cs["matches"] as? [String]) ?? ["*://*/*"]
                let runAt = (cs["run_at"] as? String) ?? "document_idle"
                let jsFiles = (cs["js"] as? [String]) ?? []
                let cssFiles = (cs["css"] as? [String]) ?? []
                var body = ""
                for f in cssFiles {
                    if let d = files[base + f] ?? files[f], let css = String(data: d, encoding: .utf8) {
                        body += "GM_addStyle(\(Self.jsString(css)));\n"
                    }
                }
                for f in jsFiles {
                    if let d = files[base + f] ?? files[f], let js = String(data: d, encoding: .utf8) {
                        body += js + "\n;\n"
                    }
                }
                if body.isEmpty { continue }
                let header = "// ==UserScript==\n// @name \(extName)\(contents.count > 1 ? " (\(idx + 1))" : "")\n"
                    + matches.map { "// @match \($0)\n" }.joined()
                    + "// @run-at \(runAt.replacingOccurrences(of: "_", with: "-"))\n// ==/UserScript==\n"
                upsertScript(UserScript(code: header + body))
                installed += 1
            }
            return installed > 0 ? "已导入插件「\(extName)」（\(installed) 个 content script）"
                                 : "插件里没找到可注入的 JS/CSS"
        }
        return "只支持 .user.js / .js / .zip / .crx"
    }
    private static func jsString(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data()
        let arr = String(data: d, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }
    /// 最小 zip 解包（stored + deflate），.crx 先跳过文件头找 PK
    private static func unzip(_ data: Data) -> [String: Data]? {
        var bytes = [UInt8](data)
        if bytes.count > 4, !(bytes[0] == 0x50 && bytes[1] == 0x4B) {
            guard let i = (0..<min(bytes.count - 4, 4096)).first(where: {
                bytes[$0] == 0x50 && bytes[$0 + 1] == 0x4B && bytes[$0 + 2] == 0x03 && bytes[$0 + 3] == 0x04
            }) else { return nil }
            bytes = Array(bytes[i...])
        }
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var out: [String: Data] = [:]
        var o = 0
        while o + 30 <= bytes.count, bytes[o] == 0x50, bytes[o + 1] == 0x4B,
              bytes[o + 2] == 0x03, bytes[o + 3] == 0x04 {
            let method = u16(o + 8)
            let compSize = u32(o + 18)
            let nameLen = u16(o + 26), extraLen = u16(o + 28)
            let nameStart = o + 30
            guard nameStart + nameLen + extraLen + compSize <= bytes.count else { break }
            let fname = String(bytes: bytes[nameStart..<nameStart + nameLen], encoding: .utf8) ?? ""
            let dataStart = nameStart + nameLen + extraLen
            let comp = Array(bytes[dataStart..<dataStart + compSize])
            if !fname.hasSuffix("/") {
                if method == 0 { out[fname] = Data(comp) }
                else if method == 8, let raw = inflateRaw(comp) { out[fname] = raw }
            }
            o = dataStart + compSize
        }
        return out.isEmpty ? nil : out
    }
    private static func inflateRaw(_ comp: [UInt8]) -> Data? {
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        return comp.withUnsafeBufferPointer { src in
            stream.next_in = UnsafeMutablePointer(mutating: src.baseAddress)
            stream.avail_in = uInt(comp.count)
            while true {
                let r = chunk.withUnsafeMutableBufferPointer { dst -> Int32 in
                    stream.next_out = dst.baseAddress
                    stream.avail_out = uInt(dst.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                out.append(contentsOf: chunk[..<produced])
                if r == Z_STREAM_END { return out }
                if r != Z_OK || produced == 0 { return nil }
            }
        }
    }
    func deleteScript(_ id: UUID) {
        scripts.removeAll { $0.id == id }
        reinstallAllScripts(reloadActive: true)
    }

    // MARK: - 油猴脚本自动安装（.user.js 拦截）
    /// GreasyFork「安装此脚本」等链接最终指向 .user.js 源码，
    /// 普通浏览器只会把代码显示出来，这里拦截下来走安装确认。
    nonisolated static func isUserScriptURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.hasSuffix(".user.js") { return true }
        let host = (url.host ?? "").lowercased()
        if ["update.greasyfork.org", "update.sleazyfork.org"].contains(host),
           path.hasSuffix(".js") { return true }
        if ["greasyfork.org", "sleazyfork.org", "www.greasyfork.org", "www.sleazyfork.org"].contains(host),
           path.contains("/code/"), path.hasSuffix(".js") { return true }
        if host == "openuserjs.org", path.hasPrefix("/install/") { return true }
        return false
    }

    func fetchScriptInstall(url: URL, referer: String?) {
        let key = url.absoluteString
        guard !fetchingScriptURLs.contains(key) else { return }
        fetchingScriptURLs.insert(key)
        var req = URLRequest(url: url)
        req.setValue(Self.safariUserAgent, forHTTPHeaderField: "User-Agent")
        if let referer, referer.hasPrefix("http") {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self else { return }
                self.fetchingScriptURLs.remove(key)
                if let error {
                    self.scriptInstallError = "脚本下载失败：\(error.localizedDescription)"
                    return
                }
                guard let data, !data.isEmpty,
                      let code = String(data: data, encoding: .utf8)
                        ?? String(data: data, encoding: .isoLatin1) else {
                    self.scriptInstallError = "脚本下载失败：内容为空或编码无法识别"
                    return
                }
                guard UserScript.isUserScriptCode(code) else {
                    self.scriptInstallError = "这个链接不是油猴脚本（没有 ==UserScript== 头），已取消安装"
                    return
                }
                let finalURL = response?.url?.absoluteString ?? key
                let name = UserScript.parsedName(code) ?? ""
                let ns = UserScript.metaValues(code, key: "namespace").first ?? ""
                let existing = self.scripts.first {
                    $0.sourceURLString == finalURL || $0.sourceURLString == key
                        || (!name.isEmpty && $0.name == name && $0.namespace == ns)
                }
                self.pendingScriptInstall = PendingScriptInstall(
                    code: code, sourceURLString: finalURL, existingScriptID: existing?.id)
            }
        }.resume()
    }

    func installPendingScript() {
        guard let pending = pendingScriptInstall else { return }
        var script = UserScript(code: pending.code)
        if let existingID = pending.existingScriptID { script.id = existingID }
        script.name = pending.name
        script.enabled = true
        script.sourceURLString = pending.sourceURLString
        pendingScriptInstall = nil
        upsertScript(script)   // 内部已重注入 + 刷新当前页，安装后立即生效
    }
    func dismissPendingScript() { pendingScriptInstall = nil }

    // MARK: - GM API 原生桥接
    private func loadGMValues() {
        guard let data = UserDefaults.standard.data(forKey: "gmValues"),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: [String: Any]] else { return }
        gmValues = dict
    }
    private func saveGMValues() {
        if let data = try? JSONSerialization.data(withJSONObject: gmValues) {
            UserDefaults.standard.set(data, forKey: "gmValues")
        }
    }
    func handleGMMessage(_ body: [String: Any], type: String, webView: WKWebView?) {
        switch type {
        case "gm_set":
            guard let sid = body["script"] as? String, let k = body["key"] as? String else { return }
            var dict = gmValues[sid] ?? [:]
            if let v = body["value"], !(v is NSNull) { dict[k] = v } else { dict.removeValue(forKey: k) }
            gmValues[sid] = dict; saveGMValues()
        case "gm_delete":
            guard let sid = body["script"] as? String, let k = body["key"] as? String else { return }
            gmValues[sid]?.removeValue(forKey: k); saveGMValues()
        case "gm_xhr":
            handleGMXHR(body, webView: webView)
        case "gm_xhr_abort":
            if let id = body["id"] as? String { gmXHRTasks[id]?.cancel(); gmXHRTasks[id] = nil }
        case "gm_notification":
            let title = body["title"] as? String ?? "乐邦浏览器"
            let text = body["text"] as? String ?? ""
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                let content = UNMutableNotificationContent()
                content.title = title; content.body = text; content.sound = .default
                center.add(UNNotificationRequest(identifier: UUID().uuidString,
                                                 content: content, trigger: nil))
            }
        case "gm_menu":
            guard let id = body["id"] as? String, let title = body["title"] as? String else { return }
            let cmd = ScriptMenuCommand(id: id, title: title,
                                        scriptName: body["scriptName"] as? String ?? "")
            scriptMenuCommands.removeAll { $0.id == id }
            scriptMenuCommands.append(cmd)
        case "gm_menu_remove":
            if let id = body["id"] as? String { scriptMenuCommands.removeAll { $0.id == id } }
        case "gm_download":
            if let s = body["url"] as? String, let url = URL(string: s) {
                downloadFile(url: url, filename: body["name"] as? String)
            }
        case "gm_open_tab":
            if let s = body["url"] as? String { newTab(urlString: s) }
        default:
            break
        }
    }
    func runScriptMenuCommand(_ cmd: ScriptMenuCommand) {
        let idJSON = Self.jsonString([cmd.id])
        activeWebView?.evaluateJavaScript("window.__lebangRunMenuCommand && window.__lebangRunMenuCommand(\(idJSON)[0])")
    }
    private func downloadFile(url: URL, filename: String?) {
        var req = URLRequest(url: url)
        req.setValue(Self.safariUserAgent, forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self else { return }
                let name = filename ?? response?.suggestedFilename ?? url.lastPathComponent
                var item = DownloadItem(filename: name, sourceURL: url.absoluteString)
                if let error {
                    item.state = .failed; item.errorMessage = error.localizedDescription
                } else if let data {
                    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                    let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let dest = dir.appendingPathComponent(name.isEmpty ? "download" : name)
                    try? data.write(to: dest)
                    item.state = .finished; item.progress = 1; item.filePath = dest.path
                }
                self.downloads.insert(item, at: 0)
            }
        }.resume()
    }
    /// GM_xmlhttpRequest：走原生 URLSession，天然跨域（不受页面 CORS 限制）
    private func handleGMXHR(_ body: [String: Any], webView: WKWebView?) {
        guard let id = body["id"] as? String,
              let urlString = body["url"] as? String,
              let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = (body["method"] as? String ?? "GET").uppercased()
        if let timeout = body["timeout"] as? Double, timeout > 0 {
            req.timeoutInterval = timeout / 1000
        }
        req.setValue(Self.safariUserAgent, forHTTPHeaderField: "User-Agent")
        if let headers = body["headers"] as? [String: Any] {
            for (k, v) in headers { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        if let data = body["data"] as? String, !data.isEmpty {
            req.httpBody = data.data(using: .utf8)
        }
        let responseType = body["responseType"] as? String ?? ""
        let task = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self else { return }
                self.gmXHRTasks[id] = nil
                var payload: [String: Any] = [:]
                if let error {
                    let ns = error as NSError
                    payload = ["error": ns.localizedDescription, "errorCode": ns.code,
                               "status": 0, "statusText": "", "responseText": "",
                               "responseHeaders": "", "finalUrl": urlString, "readyState": 4]
                } else {
                    let http = response as? HTTPURLResponse
                    let headerText = (http?.allHeaderFields ?? [:])
                        .map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
                    payload = [
                        "status": http?.statusCode ?? 200,
                        "statusText": http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? "OK",
                        "responseText": data.flatMap { String(data: $0, encoding: .utf8) } ?? "",
                        "responseHeaders": headerText,
                        "finalUrl": response?.url?.absoluteString ?? urlString,
                        "readyState": 4
                    ]
                    if ["arraybuffer", "blob"].contains(responseType), let data {
                        payload["responseBase64"] = data.base64EncodedString()
                    }
                }
                let js = "window.__lebangGMCallback && window.__lebangGMCallback(\(Self.jsonString([id]))[0], \(Self.jsonString(payload)))"
                (webView ?? self.activeWebView)?.evaluateJavaScript(js)
            }
        }
        gmXHRTasks[id] = task
        task.resume()
    }

    static let gmShim = #"""
    (function(){
      if (window.__lebangGM) return;
      var seq = 0;
      var callbacks = {};
      var menuCallbacks = {};
      function post(msg){ try{ window.webkit.messageHandlers.lebang.postMessage(msg); }catch(e){} }
      function nextId(p){ return p + '_' + (++seq) + '_' + Date.now(); }
      window.__lebangGMCallback = function(id, payload){
    var cb = callbacks[id]; if (!cb) return; delete callbacks[id]; cb(payload);
      };
      window.__lebangRunMenuCommand = function(id){
    var fn = menuCallbacks[id]; if (fn) { try{ fn(); }catch(e){ console.log(e); } }
      };
      function b64ToBuffer(b64){
    var bin = atob(b64 || ''); var bytes = new Uint8Array(bin.length);
    for (var i=0;i<bin.length;i++) bytes[i] = bin.charCodeAt(i);
    return bytes.buffer;
      }
      function make(scriptId, info, initialValues){
    info = info || {};
    var values = initialValues || {};
    var api = {};
    var grantNone = info.grant && info.grant.length === 1 && info.grant[0] === 'none';
    api.GM_info = {
      script: {
        name: info.name || 'LeBangBrowser', version: info.version || '1.0',
        description: info.description || '', author: info.author || '',
        namespace: info.namespace || '', matches: info.matches || [],
        includes: info.includes || info.matches || [],
        excludes: info.excludes || [], grant: info.grant || [],
        'run-at': info.runAt || 'document-end'
      },
      scriptHandler: 'LeBangBrowser', version: '1.0',
      platform: { browserName: 'LeBangBrowser', os: 'ios' }
    };
    api.GM_addStyle = function(css){
      var s = document.createElement('style'); s.textContent = css;
      (document.head || document.documentElement).appendChild(s); return s;
    };
    api.GM_setValue = function(k, v){
      if (v === undefined) { delete values[k]; }
      else { try{ values[k] = JSON.parse(JSON.stringify(v)); }catch(e){ values[k] = v; } }
      post({type:'gm_set', script:scriptId, key:String(k), value:(v===undefined?null:values[k])});
    };
    api.GM_getValue = function(k, d){
      return Object.prototype.hasOwnProperty.call(values, k) ? values[k] : d;
    };
    api.GM_deleteValue = function(k){
      delete values[k];
      post({type:'gm_delete', script:scriptId, key:String(k)});
    };
    api.GM_listValues = function(){ return Object.keys(values); };
    api.GM_log = function(){ console.log.apply(console, arguments); };
    api.GM_openInTab = function(url, opts){
      post({type:'gm_open_tab', url:String(url)});
      return { close: function(){}, closed: false };
    };
    api.GM_setClipboard = function(text){
      try{ navigator.clipboard.writeText(String(text)); }catch(e){
        var ta = document.createElement('textarea'); ta.value = String(text);
        document.body.appendChild(ta); ta.select();
        try{ document.execCommand('copy'); }catch(e2){} ta.remove();
      }
    };
    api.GM_notification = function(a, b, c, d){
      var title = '乐邦浏览器', text = '', onclick = null;
      if (a && typeof a === 'object') {
        title = a.title || title; text = a.text || '';
        onclick = a.onclick || a.ondone || null;
      } else {
        text = a || ''; if (typeof b === 'string') title = b;
        onclick = (typeof b === 'function') ? b : (typeof d === 'function' ? d : null);
      }
      post({type:'gm_notification', title:String(title), text:String(text)});
    };
    api.GM_registerMenuCommand = function(name, fn){
      var id = nextId('menu');
      menuCallbacks[id] = fn;
      post({type:'gm_menu', id:id, title:String(name), scriptName:api.GM_info.script.name});
      return id;
    };
    api.GM_unregisterMenuCommand = function(id){
      delete menuCallbacks[id];
      post({type:'gm_menu_remove', id:String(id)});
    };
    api.GM_download = function(a, b){
      var url = (a && typeof a === 'object') ? a.url : a;
      var name = (a && typeof a === 'object') ? a.name : b;
      post({type:'gm_download', url:String(url), name:name ? String(name) : null});
    };
    api.GM_xmlhttpRequest = function(details){
      details = details || {};
      var id = nextId('xhr');
      var data = null;
      if (details.data != null) {
        if (typeof details.data === 'string') data = details.data;
        else if (typeof URLSearchParams !== 'undefined' && details.data instanceof URLSearchParams) data = details.data.toString();
        else if (typeof FormData !== 'undefined' && details.data instanceof FormData) {
          var parts = [];
          details.data.forEach(function(v, k){
            if (typeof v === 'string') parts.push(encodeURIComponent(k)+'='+encodeURIComponent(v));
          });
          data = parts.join('&');
        } else { try{ data = String(details.data); }catch(e){} }
      }
      callbacks[id] = function(p){
        p = p || {};
        var resp = {
          readyState: 4, status: p.status || 0, statusText: p.statusText || '',
          responseText: p.responseText || '', responseHeaders: p.responseHeaders || '',
          finalUrl: p.finalUrl || details.url, context: details.context
        };
        resp.response = resp.responseText;
        if (details.responseType === 'json') {
          try{ resp.response = JSON.parse(resp.responseText); }catch(e){ resp.response = null; }
        } else if (details.responseType === 'arraybuffer') {
          resp.response = b64ToBuffer(p.responseBase64);
        } else if (details.responseType === 'blob') {
          resp.response = new Blob([b64ToBuffer(p.responseBase64)]);
        } else if (details.responseType === 'document') {
          try{ resp.response = new DOMParser().parseFromString(resp.responseText, 'text/html'); }catch(e){}
        }
        try{ if (details.onreadystatechange) details.onreadystatechange(resp); }catch(e){}
        if (p.error) {
          var isTimeout = (p.errorCode === -1001);
          try{
            if (isTimeout && details.ontimeout) details.ontimeout(resp);
            else if (details.onerror) details.onerror(resp);
          }catch(e){}
        } else {
          try{ if (details.onload) details.onload(resp); }catch(e){}
          try{ if (details.onloadend) details.onloadend(resp); }catch(e){}
        }
      };
      post({type:'gm_xhr', id:id, method:details.method || 'GET',
            url:String(details.url || ''), headers:details.headers || {},
            data:data, timeout:details.timeout || 0,
            responseType:details.responseType || ''});
      return { abort: function(){
        delete callbacks[id];
        post({type:'gm_xhr_abort', id:id});
        try{ if (details.onabort) details.onabort({readyState:4, status:0}); }catch(e){}
      }};
    };
    api.GM_addElement = function(tag, attrs){
      var el = document.createElement(tag);
      if (attrs) for (var k in attrs) { try{ el[k] = attrs[k]; }catch(e){ el.setAttribute(k, attrs[k]); } }
      (document.head || document.documentElement).appendChild(el); return el;
    };
    api.GM_addValueChangeListener = function(){ return 0; };
    api.GM_removeValueChangeListener = function(){};
    api.GM_getResourceText = function(){ return ''; };
    api.GM_getResourceURL = function(){ return ''; };
    api.GM_cookie = function(){};
    api.GM_webRequest = function(){};
    api.GM_focusTab = function(){};
    api.GM_saveTab = function(){}; api.GM_getTab = function(cb){ if (cb) cb({}); };
    api.GM_getTabs = function(cb){ if (cb) cb({}); };
    api.GM = {
      info: api.GM_info,
      addStyle: api.GM_addStyle,
      setValue: function(k,v){ api.GM_setValue(k,v); return Promise.resolve(); },
      getValue: function(k,d){ return Promise.resolve(api.GM_getValue(k,d)); },
      deleteValue: function(k){ api.GM_deleteValue(k); return Promise.resolve(); },
      listValues: function(){ return Promise.resolve(api.GM_listValues()); },
      log: api.GM_log,
      xmlHttpRequest: api.GM_xmlhttpRequest,
      notification: api.GM_notification,
      registerMenuCommand: api.GM_registerMenuCommand,
      unregisterMenuCommand: api.GM_unregisterMenuCommand,
      openInTab: api.GM_openInTab,
      setClipboard: api.GM_setClipboard,
      download: api.GM_download
    };
    if (grantNone) {
      var keep = { GM_info: api.GM_info, GM: { info: api.GM_info } };
      return keep;
    }
    return api;
      }
      window.__lebangGM = { make: make };
      // 全局默认 GM（页面脚本/GreasyFork 探测用）
      var def = make('__global', {name:'LeBangBrowser', version:'1.0'}, {});
      window.GM_info = def.GM_info;
      window.GM_addStyle = def.GM_addStyle;
      window.GM_setValue = def.GM_setValue;
      window.GM_getValue = def.GM_getValue;
      window.GM_deleteValue = def.GM_deleteValue;
      window.GM_listValues = def.GM_listValues;
      window.GM_log = def.GM_log;
      window.GM_xmlhttpRequest = def.GM_xmlhttpRequest;
      window.GM_notification = def.GM_notification;
      window.GM_registerMenuCommand = def.GM_registerMenuCommand;
      window.GM_unregisterMenuCommand = def.GM_unregisterMenuCommand;
      window.GM_openInTab = def.GM_openInTab;
      window.GM_setClipboard = def.GM_setClipboard;
      window.GM_download = def.GM_download;
      window.GM = def.GM;
      window.unsafeWindow = window;
      // 让 GreasyFork 等站点识别已装脚本管理器，不再弹「如何安装」引导
      try{
    var ext = {};
    try{ ext = window.external || {}; }catch(e){}
    ext.Tampermonkey = { version: '5.0', isInstalled: true };
    ext.Violentmonkey = { version: '2.0', isInstalled: true };
    try{ window.external = ext; }catch(e){
      try{ Object.defineProperty(window, 'external', {value: ext, configurable: true}); }catch(e2){}
    }
      }catch(e){}
      try{ window.tampermonkey = { version: '5.0' }; }catch(e){}
      try{ document.documentElement.setAttribute('data-userscript-manager', 'LeBangBrowser'); }catch(e){}
      try{
        var fireUrl = function(){ try{ if (window.onurlchange) window.onurlchange({url: location.href}); }catch(e){} };
        ['pushState','replaceState'].forEach(function(fn){
          var orig = history[fn];
          history[fn] = function(){ var r = orig.apply(this, arguments); setTimeout(fireUrl, 0); return r; };
        });
        window.addEventListener('popstate', function(){ setTimeout(fireUrl, 0); });
      }catch(e){}
    })();
    """#

    /// 视频嗅探：documentStart 全框架注入，只嗅探正在/已播放的内容。
    /// fetch/XHR/src 赋值只进候选池，真正 play 时才回报当前播放源
    /// （blob 则晋升候选池里对应的直链，一集一条）。不再全量扫描页面。
    static let snifferJS = #"""
    (function(){
      if (window.__lebangSniffer) return; window.__lebangSniffer = true;
      // 只嗅探正在/已播放的内容：fetch/XHR/src 赋值先只进候选池不回报，
      // 真正 play 时才把当前播放源（或 blob 对应的直链候选）报给原生。
      // 不再全量扫描页面 HTML/脚本/Performance/DOM 变化，列表通常只剩当前播放 1 条。
      var played = {};        // 已回报的已播放源 url -> kind
      var playedOrder = [];   // 按播放顺序
      var candidates = [];    // {url,kind,batch,idx} 未播放候选，不回报
      var batchSeq = 0;
      var promotedFor = {};   // blob currentSrc -> 已晋升的直链（一集只晋升一条）
      var EXT = /\.(m3u8|mpd|mp4|m4v|mov|webm|flv)$/i;
      function kindOf(u){
        var x = String(u).split('?')[0].split('#')[0];
        var m = x.match(EXT);
        if (!m) return null;
        var e = m[1].toLowerCase();
        return (e === 'm4v' || e === 'mov') ? 'mp4' : e;
      }
      function kindOfContentType(ct){
        if (!ct) return null;
        ct = String(ct).toLowerCase();
        if (ct.indexOf('mpegurl') !== -1 || ct.indexOf('x-mpegurl') !== -1) return 'm3u8';
        if (ct.indexOf('dash+xml') !== -1) return 'mpd';
        if (ct.indexOf('video/mp4') !== -1) return 'mp4';
        if (ct.indexOf('video/webm') !== -1) return 'webm';
        if (ct.indexOf('video/') === 0) return 'mp4';
        return null;
      }
      function kindRank(k){
        return k === 'm3u8' ? 0 : k === 'mp4' ? 1 : k === 'mpd' ? 2 : k === 'webm' ? 3 : 4;
      }
      function postNative(msg){
        try { window.webkit.messageHandlers.lebang.postMessage(msg); } catch(e){}
      }
      function normalize(raw){
        if (!raw || typeof raw !== 'string') return null;
        var s = raw.trim();
        if (!s || s.indexOf('data:') === 0 || s.indexOf('javascript:') === 0) return null;
        s = s.replace(/\\\//g, '/')
             .replace(/\\u0026/gi, '&').replace(/\\u003d/gi, '=')
             .replace(/\\u003f/gi, '?').replace(/&amp;/g, '&')
             .replace(/&quot;/g, '"').replace(/&#0?39;/g, "'");
        if (/^https?%3a%2f%2f/i.test(s)) { try { s = decodeURIComponent(s); } catch(e){} }
        if (s.indexOf('//') === 0) s = location.protocol + s;
        try { return new URL(s, location.href).href; } catch(e){ return null; }
      }
      // 回报已播放源（唯一回报入口）
      function reportPlayed(raw, forceKind, force){
        try {
          if (!raw || typeof raw !== 'string') return;
          if (raw.indexOf('blob:') === 0) {
            postNative({type:'blob', page:location.href});
            return;
          }
          var abs = normalize(raw);
          if (!abs || !/^https?:/i.test(abs)) return;
          var kind = forceKind || kindOf(abs);
          if (!kind) return;
          if (played[abs] && !force) return;
          if (!played[abs]) playedOrder.push(abs);
          played[abs] = kind;
          postNative({type:'video', src:abs, kind:kind, page:location.href, title:document.title || ''});
        } catch(e){}
      }
      // 候选池：只记录不回报，等真正播放时晋升
      function bufferCandidate(raw, forceKind, batch, idx){
        try {
          if (!raw || typeof raw !== 'string' || raw.indexOf('blob:') === 0) return;
          var abs = normalize(raw);
          if (!abs || !/^https?:/i.test(abs) || played[abs]) return;
          var kind = forceKind || kindOf(abs);
          if (!kind) return;
          for (var i = 0; i < candidates.length; i++) {
            if (candidates[i].url === abs) {
              candidates[i].batch = batch; candidates[i].idx = idx;
              return;
            }
          }
          candidates.push({url:abs, kind:kind, batch:batch, idx:idx});
          if (candidates.length > 60) candidates.splice(0, candidates.length - 60);
        } catch(e){}
      }
      function scanTextCandidates(text){
        if (!text || typeof text !== 'string') return;
        // 先快速嗅关键词，没有视频扩展名直接跳过（绝大多数接口响应走这条）
        if (text.indexOf('.m3u8') === -1 && text.indexOf('.mp4') === -1 &&
            text.indexOf('.mpd') === -1 && text.indexOf('.webm') === -1 &&
            text.indexOf('.flv') === -1 && text.indexOf('m3u8') === -1) return;
        var t = text;
        if (t.length > 512000) t = t.slice(0, 512000);
        t = t.replace(/\\\//g, '/')
             .replace(/\\u0026/gi, '&').replace(/\\u003d/gi, '=')
             .replace(/\\u003f/gi, '?').replace(/&amp;/g, '&');
        var batch = ++batchSeq, idx = 0, m;
        var re = /(?:https?:)?\/\/[^\s"'<>\\]+?\.(?:m3u8|mpd|mp4|m4v|mov|webm|flv)(?:\?[^\s"'<>\\]*)?/gi;
        while ((m = re.exec(t)) !== null && idx < 40) { bufferCandidate(m[0], null, batch, idx++); }
        var re2 = /["'](\/[^\s"'<>\\]+?\.(?:m3u8|mpd|mp4|m4v|mov|webm|flv)(?:\?[^\s"'<>\\]*)?)["']/gi;
        while ((m = re2.exec(t)) !== null && idx < 40) { bufferCandidate(m[1], null, batch, idx++); }
      }
      function playingVideos(){
        var out = [];
        try {
          document.querySelectorAll('video').forEach(function(v){
            if (!v.paused && !v.ended) out.push(v);
          });
        } catch(e){}
        return out;
      }
      // blob 播放时从候选池晋升一条直链：最新一批优先，批内 m3u8 优先、靠前优先
      function sweepPerformance(){
        try {
          performance.getEntriesByType('resource').forEach(function(e){
            if (/\.(m3u8|mp4)(\?|$)/i.test(e.name)) bufferCandidate(e.name, null, ++batchSeq, 0);
          });
        } catch(e){}
      }
      function maybePromote(v){
        try {
          sweepPerformance();
          var src = v.currentSrc || v.src || '';
          if (src.indexOf('blob:') !== 0 || promotedFor[src]) return;
          var best = null;
          candidates.forEach(function(c){
            if (played[c.url]) return;
            if (!best || c.batch > best.batch ||
                (c.batch === best.batch && kindRank(c.kind) < kindRank(best.kind)) ||
                (c.batch === best.batch && kindRank(c.kind) === kindRank(best.kind) && c.idx < best.idx)) {
              best = c;
            }
          });
          if (best) {
            promotedFor[src] = best.url;
            reportPlayed(best.url, best.kind);
          }
        } catch(e){}
      }
      function onVideoPlaying(v){
        var src = v.currentSrc || v.src || '';
        if (!src) return;
        if (src.indexOf('blob:') === 0) {
          postNative({type:'blob', page:location.href});
          maybePromote(v);
          // 播放接口响应可能在 play 事件之后才到，稍后再试两次
          setTimeout(function(){ maybePromote(v); }, 600);
          setTimeout(function(){ maybePromote(v); }, 1600);
        } else {
          reportPlayed(src);
        }
      }
      ['play','playing'].forEach(function(ev){
        document.addEventListener(ev, function(e){
          if (e.target && e.target.tagName === 'VIDEO') onVideoPlaying(e.target);
        }, true);
      });
      // fetch：请求/响应只进候选池；响应落地时若已有 blob 在播，顺手晋升
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function(input, init){
          var url = '';
          try {
            url = typeof input === 'string' ? input : (input && input.url) || '';
            bufferCandidate(url, null, ++batchSeq, 0);
          } catch(e){}
          var p = origFetch.apply(this, arguments);
          try {
            p.then(function(resp){
              try {
                var ct = resp.headers && resp.headers.get ? (resp.headers.get('content-type') || '') : '';
                var k = kindOfContentType(ct);
                if (k) bufferCandidate(resp.url || url, k, ++batchSeq, 0);
                // 只扫可能藏播放地址的响应：接口 JSON / 播放列表。
                // HTML/JS/CSS 响应 clone+读全文是纯浪费（每页几十个请求）
                if (/json|mpegurl|dash|text|octet/i.test(ct)) {
                  resp.clone().text().then(function(t){
                    if (t && t.indexOf('#EXTM3U') !== -1) bufferCandidate(resp.url || url, 'm3u8', ++batchSeq, 0);
                    if (t && t.length < 512000) scanTextCandidates(t);
                    playingVideos().forEach(maybePromote);
                  }).catch(function(){});
                } else {
                  playingVideos().forEach(maybePromote);
                }
              } catch(e){}
            }).catch(function(){});
          } catch(e){}
          return p;
        };
      }
      // XHR：同上（hls.js 和播放接口大多走 XHR）
      var origOpen = XMLHttpRequest.prototype.open;
      var origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(method, url){
        try { this.__lebangURL = url; bufferCandidate(url, null, ++batchSeq, 0); } catch(e){}
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function(){
        var xhr = this;
        try {
          xhr.addEventListener('load', function(){
            try {
              var ct = '';
              try { ct = xhr.getResponseHeader('content-type') || ''; } catch(e){}
              var k = kindOfContentType(ct);
              if (k) bufferCandidate(xhr.responseURL || xhr.__lebangURL, k, ++batchSeq, 0);
              if (!xhr.responseType || xhr.responseType === 'text') {
                if (xhr.responseText && xhr.responseText.indexOf('#EXTM3U') !== -1)
                  bufferCandidate(xhr.responseURL || xhr.__lebangURL, 'm3u8', ++batchSeq, 0);
                if (xhr.responseText && xhr.responseText.length < 512000 &&
                    /json|mpegurl|dash|text|octet/i.test(ct)) scanTextCandidates(xhr.responseText);
              } else if (xhr.responseType === 'json' && xhr.response) {
                scanTextCandidates(JSON.stringify(xhr.response));
              }
              playingVideos().forEach(maybePromote);
            } catch(e){}
          });
        } catch(e){}
        return origSend.apply(this, arguments);
      };
      // src 赋值只进候选池（赋值不等于播放，预加载/广告位不算）
      function hookSrc(proto){
        try {
          var desc = Object.getOwnPropertyDescriptor(proto, 'src');
          if (desc && desc.set && desc.configurable) {
            Object.defineProperty(proto, 'src', {
              get: desc.get,
              set: function(v){ bufferCandidate(v, null, ++batchSeq, 0); return desc.set.call(this, v); },
              configurable: true, enumerable: desc.enumerable
            });
          }
        } catch(e){}
      }
      hookSrc(HTMLMediaElement.prototype);
      if (window.HTMLSourceElement) hookSrc(HTMLSourceElement.prototype);
      // blob/MSE：只观察 createObjectURL，不替换 MediaSource 构造器（替换会弄坏播放器）
      try {
        var origCreate = URL.createObjectURL;
        URL.createObjectURL = function(obj){
          var u = origCreate.apply(this, arguments);
          try {
            if (window.MediaSource && obj instanceof window.MediaSource) {
              postNative({type:'blob', page:location.href});
            }
          } catch(e){}
          return u;
        };
      } catch(e){}
      // ---- 当前播放状态回报 + 长按弹出小窗（全框架）----
      function videoInfo(v){
        var r = {left:0, top:0, width:0, height:0};
        try { r = v.getBoundingClientRect(); } catch(e){}
        var rawSrc = v.currentSrc || v.src || '';
        // blob 播放：src 换成这个 video 晋升的直链，原生开的正是正在播的这个
        var src = (rawSrc.indexOf('blob:') === 0 && promotedFor[rawSrc]) ? promotedFor[rawSrc] : rawSrc;
        return {
          src: src,
          page: location.href, title: document.title || '',
          currentTime: isFinite(v.currentTime) ? v.currentTime : 0,
          duration: isFinite(v.duration) ? v.duration : 0,
          rate: v.playbackRate || 1, volume: v.volume,
          muted: !!v.muted, playing: !v.paused && !v.ended,
          area: Math.round((r.width || 0) * (r.height || 0)),
          videoWidth: v.videoWidth || 0, videoHeight: v.videoHeight || 0
        };
      }
      function bestVideo(onlyPlaying){
        var best = null, bestArea = -1;
        document.querySelectorAll('video').forEach(function(v){
          if (onlyPlaying && (v.paused || v.ended)) return;
          if (!onlyPlaying && v.readyState === 0 && !v.currentSrc && !v.src) return;
          var info = videoInfo(v);
          if (info.area > bestArea) { bestArea = info.area; best = v; }
        });
        return best;
      }
      var lastPlayingKey = '';
      function reportPlaying(){
        var v = bestVideo(true);
        if (!v) {
          if (lastPlayingKey !== 'none') {
            lastPlayingKey = 'none';
            postNative({type:'playing', playing:false, page:location.href});
          }
          return;
        }
        // 正在播放的直链顺手回报，保证小窗按钮出现（去重，不刷屏）
        onVideoPlaying(v);
        var info = videoInfo(v);
        // key 不带 currentTime：播放中状态不变就不重复 postMessage 吵醒原生层
        // （弹出小窗时走 __lebangPopoutCurrent 现场取最新进度，不靠这里）
        var key = info.src + '|' + info.rate + '|' + info.muted;
        if (key === lastPlayingKey) return;
        lastPlayingKey = key;
        info.type = 'playing';
        postNative(info);
      }
      ['play','playing','pause','ended','volumechange','ratechange'].forEach(function(ev){
        document.addEventListener(ev, function(e){
          if (e.target && e.target.tagName === 'VIDEO') {
            lastPlayingKey = '';
            setTimeout(reportPlaying, 60);
          }
        }, true);
      });
      setInterval(reportPlaying, 4000);
      // 长按视频（约 500ms 未移动）弹出小窗；播放器控制层盖住 video 时按坐标找
      var lpTimer = null, lpStart = null, lpVideo = null, suppressClickUntil = 0;
      function videoAtPoint(x, y, target){
        if (target && target.tagName === 'VIDEO') return target;
        if (target && target.closest) {
          var c = target.closest('video');
          if (c) return c;
        }
        try {
          var els = document.elementsFromPoint(x, y) || [];
          for (var i = 0; i < els.length; i++) {
            if (els[i].tagName === 'VIDEO') return els[i];
          }
        } catch(e){}
        var found = null, foundArea = -1;
        document.querySelectorAll('video').forEach(function(v){
          var r = v.getBoundingClientRect();
          if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom && r.width * r.height > foundArea) {
            foundArea = r.width * r.height; found = v;
          }
        });
        return found;
      }
      function cancelLongPress(){
        if (lpTimer) { clearTimeout(lpTimer); lpTimer = null; }
        lpStart = null; lpVideo = null;
      }
      document.addEventListener('touchstart', function(e){
        try {
          if (!e.touches || e.touches.length !== 1) { cancelLongPress(); return; }
          // 页面没视频就别做坐标查找/强制布局（普通页面每次触摸都省掉）
          if (!document.querySelector('video')) return;
          var t = e.touches[0];
          var v = videoAtPoint(t.clientX, t.clientY, e.target);
          if (!v || (v.readyState === 0 && !v.currentSrc && !v.src)) return;
          var r = v.getBoundingClientRect();
          if (r.width < 80 || r.height < 50) return;
          lpStart = {x: t.clientX, y: t.clientY};
          lpVideo = v;
          if (lpTimer) clearTimeout(lpTimer);
          lpTimer = setTimeout(function(){
            lpTimer = null;
            if (!lpVideo) return;
            var info = videoInfo(lpVideo);
            info.type = 'popout';
            suppressClickUntil = Date.now() + 900;
            postNative(info);
            lpStart = null; lpVideo = null;
          }, 500);
        } catch(err){}
      }, true);
      document.addEventListener('touchmove', function(e){
        if (!lpStart || !e.touches || !e.touches.length) return;
        var t = e.touches[0];
        if (Math.abs(t.clientX - lpStart.x) > 12 || Math.abs(t.clientY - lpStart.y) > 12) {
          cancelLongPress();
        }
      }, true);
      document.addEventListener('touchend', cancelLongPress, true);
      document.addEventListener('touchcancel', cancelLongPress, true);
      document.addEventListener('click', function(e){
        if (Date.now() < suppressClickUntil) {
          e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
          suppressClickUntil = 0;
        }
      }, true);
      document.addEventListener('contextmenu', function(e){
        if (Date.now() < suppressClickUntil) {
          e.preventDefault(); e.stopPropagation();
        }
      }, true);
      window.__lebangPausePlaying = function(){
        document.querySelectorAll('video').forEach(function(v){
          try { if (!v.paused) v.pause(); } catch(e){}
        });
        lastPlayingKey = '';
        setTimeout(reportPlaying, 80);
        try {
          document.querySelectorAll('iframe').forEach(function(f){
            try { f.contentWindow.postMessage({__lebangPause:1}, '*'); } catch(e){}
          });
        } catch(e){}
      };
      window.__lebangPopoutCurrent = function(){
        var v = bestVideo(true) || bestVideo(false);
        if (v) {
          onVideoPlaying(v);
          var info = videoInfo(v);
          info.type = 'popout';
          postNative(info);
        }
        try {
          document.querySelectorAll('iframe').forEach(function(f){
            try { f.contentWindow.postMessage({__lebangPopoutQuery:1}, '*'); } catch(e){}
          });
        } catch(e){}
      };
      // 手动重新嗅探：只重报已播放源 + 当前正在播放的，不再全量扫描
      function collectPlayed(){
        playedOrder.forEach(function(u){ reportPlayed(u, played[u], true); });
        playingVideos().forEach(onVideoPlaying);
        return playedOrder.length;
      }
      window.addEventListener('message', function(e){
        try {
          if (e.data && e.data.__lebangPause) {
            window.__lebangPausePlaying();
          } else if (e.data && e.data.__lebangPopoutQuery) {
            var v = bestVideo(true);
            if (v) {
              onVideoPlaying(v);
              var info = videoInfo(v);
              info.type = 'popout';
              postNative(info);
            }
            document.querySelectorAll('iframe').forEach(function(f){
              try { f.contentWindow.postMessage({__lebangPopoutQuery:1}, '*'); } catch(err){}
            });
          } else if (e.data && e.data.__lebangCollect) {
            collectPlayed();
          }
        } catch(err){}
      });
      window.__lebangCollectVideos = function(){
        var n = collectPlayed();
        try {
          document.querySelectorAll('iframe').forEach(function(f){
            try { f.contentWindow.postMessage({__lebangCollect:1}, '*'); } catch(e){}
          });
        } catch(e){}
        return n;
      };
    })();
    """#

    func collectVideos(completion: @escaping () -> Void) {
        sniffStatus = "嗅探中…"
        guard let w = activeWebView else { sniffStatus = "当前没有网页"; completion(); return }
        // 只重报已播放源 + 当前正在播放的，广播给所有 iframe；
        // 页面上没有嗅探器（恢复的标签/BFCache/WKUserScript 没跑到）先补注入
        w.evaluateJavaScript("typeof window.__lebangCollectVideos === 'function'",
                             in: nil, in: .page) { [weak self, weak w] result in
            guard let self, let w else { completion(); return }
            let hasSniffer = (try? result.get() as? Bool) == true
            if !hasSniffer {
                w.evaluateJavaScript(Self.snifferJS, in: nil, in: .page) { _ in }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (hasSniffer ? 0 : 0.4)) {
                w.evaluateJavaScript("window.__lebangCollectVideos && window.__lebangCollectVideos()",
                                     in: nil, in: .page) { _ in }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (hasSniffer ? 0.9 : 1.6)) {
                let n = self.sniffedVideos.count
                self.sniffStatus = n > 0 ? "已播放 \(n) 个视频" :
                    (self.blobDetected ? "检测到 blob 流，但还没拦截到直链：等画面出来再重新嗅探"
                                       : "还没有播放过的视频：先点页面播放，等画面出来再重新嗅探")
                completion()
            }
        }
    }

    func addSniffed(_ v: SniffedVideo) {
        guard !sniffedVideos.contains(where: { $0.urlString == v.urlString }) else { return }
        // 按播放顺序保留（先后播多个就依次排），不再按格式排序打乱
        sniffedVideos.append(v)
        sniffStatus = "已播放 \(sniffedVideos.count) 个视频"
    }

    // MARK: - Floating windows
    func openFloating(_ video: SniffedVideo, startTime: Double = 0,
                      rate: Double = 1, volume: Double = 1, muted: Bool = false,
                      aspectHint: CGFloat = 0) {
        guard let url = URL(string: video.urlString) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        var headers = ["User-Agent": Self.safariUserAgent]
        let referer = video.pageURL.isEmpty ? (activeTab?.urlString ?? "") : video.pageURL
        if referer.hasPrefix("http") {
            headers["Referer"] = referer
            if let u = URL(string: referer), let scheme = u.scheme, let host = u.host {
                headers["Origin"] = "\(scheme)://\(host)"
            }
        }
        let title = video.title.isEmpty ? (activeTab?.title ?? url.host ?? "视频") : video.title
        // 带上对应域名 Cookie，避免嗅到却因登录态/防盗链播不了
        let store = (activeWebView?.configuration.websiteDataStore ?? .default()).httpCookieStore
        store.getAllCookies { [weak self] cookies in
            Task { @MainActor in
                guard let self else { return }
                var h = headers
                let hosts = [url.host ?? "", URL(string: referer)?.host ?? ""]
                let matched = cookies.filter { c in
                    let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                    return hosts.contains { $0 == d || $0.hasSuffix("." + d) }
                }
                if !matched.isEmpty {
                    h["Cookie"] = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                }
                self.floatingWindows.append(FloatingWindow(
                    url: url, title: title,
                    index: self.floatingWindows.count, headers: h,
                    startTime: startTime, startRate: Float(rate),
                    startVolume: Float(volume), startMuted: muted,
                    screenSize: Self.keyWindowSize(), aspectHint: aspectHint))
            }
        }
    }
    /// 当前窗口尺寸（横竖屏都准），小窗默认横向最大/居中位置按它算
    static func keyWindowSize() -> CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
            if let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
                return win.bounds.size
            }
            return scene.screen.bounds.size
        }
        return UIScreen.main.bounds.size
    }
    func closeFloating(_ id: UUID) {
        floatingWindows.first { $0.id == id }?.close()
        floatingWindows.removeAll { $0.id == id }
    }
    func bringToFront(_ id: UUID) {
        // 已在最前就不动数组，避免无谓触发 ForEach 重排/重绘
        guard let i = floatingWindows.firstIndex(where: { $0.id == id }),
              i != floatingWindows.count - 1 else { return }
        let w = floatingWindows.remove(at: i); floatingWindows.append(w)
    }

    /// 按钮触发：询问主框架+所有 iframe 当前播放源，收集约 0.65s 后择优弹出；
    /// 无回报则用最近播放信息/嗅探列表兜底，实在没有直链就提示，不假装成功
    func popoutCurrentVideo() {
        guard let w = activeWebView else {
            popoutMessage = "当前没有网页"
            return
        }
        popoutCandidates = []
        popoutCollecting = true
        w.evaluateJavaScript("typeof window.__lebangPopoutCurrent === 'function'",
                             in: nil, in: .page) { [weak self, weak w] result in
            guard let self, let w else { return }
            let hasSniffer = (try? result.get() as? Bool) == true
            if !hasSniffer {
                w.evaluateJavaScript(Self.snifferJS, in: nil, in: .page) { _ in }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (hasSniffer ? 0 : 0.4)) {
                w.evaluateJavaScript("window.__lebangPopoutCurrent && window.__lebangPopoutCurrent()",
                                     in: nil, in: .page) { _ in }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
            guard let self, self.popoutCollecting else { return }
            self.popoutCollecting = false
            let best = self.popoutCandidates.max { a, b in
                if a.playing != b.playing { return !a.playing }
                if a.isDirect != b.isDirect { return !a.isDirect }
                return a.area < b.area
            }
            self.resolvePopout(best ?? self.lastPlayingInfo, allowRetry: true)
        }
    }

    /// 长按回报/按钮收集到的候选统一走这里取源弹出
    func handlePopoutRequest(_ info: PlayingVideoInfo) {
        if popoutCollecting {
            popoutCandidates.append(info)
        } else {
            resolvePopout(info, allowRetry: true)
        }
    }

    private func resolvePopout(_ info: PlayingVideoInfo?, allowRetry: Bool) {
        // 1) 当前播放 video 的直链 currentSrc 优先
        if let info, info.isDirect {
            let kind = Self.kindOfURLString(info.src)
            let video = SniffedVideo(urlString: info.src, kind: kind,
                                     pageURL: info.page, title: info.title)
            popout(video, info: info)
            return
        }
        // 2) blob/无直链：用嗅探列表，优先同站、可播格式（m3u8/mp4）、排序最优
        let playable = sniffedVideos.filter { ["m3u8", "mp4"].contains($0.kind) }
        let pool = playable.isEmpty ? sniffedVideos : playable
        let infoHost = info.flatMap { URL(string: $0.page)?.host }
        let sameHost = pool.filter { URL(string: $0.pageURL)?.host == infoHost && infoHost != nil }
        if let video = (sameHost.last ?? pool.last) {
            popout(video, info: info)
            return
        }
        // 3) 还没有直链：先重报已播放源再试一次，仍没有就明说
        if allowRetry {
            collectVideos { [weak self] in
                self?.resolvePopout(info, allowRetry: false)
            }
            return
        }
        popoutMessage = "未嗅探到直链，先播放等画面出来再试"
    }

    private func popout(_ video: SniffedVideo, info: PlayingVideoInfo?) {
        // 同一源已开着小窗：置顶即可，不重复开
        if let existing = floatingWindows.first(where: { $0.url.absoluteString == video.urlString }) {
            bringToFront(existing.id)
            pausePageVideos()
            return
        }
        // 续播进度：点播且未接近结尾才 seek，直播不 seek
        var start: Double = 0
        if let info, info.duration > 0, info.currentTime > 1,
           info.currentTime < info.duration - 2 {
            start = info.currentTime
        }
        let aspect: CGFloat = (info?.videoWidth ?? 0) > 0 && (info?.videoHeight ?? 0) > 0
            ? CGFloat(info!.videoWidth / info!.videoHeight) : 0
        openFloating(video, startTime: start,
                     rate: info?.rate ?? 1, volume: info?.volume ?? 1,
                     muted: info?.muted ?? false, aspectHint: aspect)
        // 网页原视频暂停，避免双声；关小窗不自动恢复，用户自己点播放
        pausePageVideos()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func pausePageVideos() {
        guard let w = activeWebView else { return }
        w.evaluateJavaScript("typeof window.__lebangPausePlaying === 'function'",
                             in: nil, in: .page) { [weak w] result in
            guard let w else { return }
            let hasSniffer = (try? result.get() as? Bool) == true
            if !hasSniffer {
                w.evaluateJavaScript(Self.snifferJS, in: nil, in: .page) { _ in }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (hasSniffer ? 0 : 0.35)) {
                w.evaluateJavaScript("window.__lebangPausePlaying && window.__lebangPausePlaying()",
                                     in: nil, in: .page) { _ in }
            }
        }
        pageVideoPlaying = false
    }

    private static func kindOfURLString(_ s: String) -> String {
        let path = s.split(separator: "?").first.map(String.init) ?? s
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "m3u8": return "m3u8"
        case "mpd": return "mpd"
        case "webm": return "webm"
        case "flv": return "flv"
        default: return "mp4"
        }
    }

    // MARK: - 广告拦截 / 深色 / 倍速 / 桌面模式
    private func compileAdRules() {
        let domains = ["doubleclick.net", "googlesyndication.com", "googleadservices.com", "adnxs.com",
                       "criteo.com", "taboola.com", "outbrain.com", "popads.net", "popcash.net",
                       "adsterra.com", "exoclick.com", "juicyads.com", "propellerads.com",
                       "amazon-adsystem.com", "scorecardresearch.com", "quantserve.com",
                       "moatads.com", "adsrvr.org", "smartadserver.com", "rubiconproject.com",
                       "pubmatic.com", "openx.net", "casalemedia.com"]
        let escaped = domains.map { $0.replacingOccurrences(of: ".", with: "\\.") }.joined(separator: "|")
        let pattern = "^https?://([^/]*\\.)?(" + escaped + ")/"
        let rules: [[String: Any]] = [
            ["trigger": ["url-filter": pattern,
                         "resource-type": ["script", "image", "style-sheet", "raw", "media", "font", "popup"],
                         "load-type": ["third-party"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": ".*", "resource-type": ["popup"]],
             "action": ["type": "block"]]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "lebang-adblock-v1", encodedContentRuleList: json) { [weak self] list, _ in
            Task { @MainActor in
                guard let self, let list else { return }
                self.adRuleList = list
                if self.adBlockEnabled {
                    self.webViews.values.forEach { $0.configuration.userContentController.add(list) }
                }
            }
        }
    }
    func setAdBlock(_ on: Bool) {
        adBlockEnabled = on
        UserDefaults.standard.set(on, forKey: "adBlock")
        guard let list = adRuleList else { return }
        webViews.values.forEach { w in
            if on { w.configuration.userContentController.add(list) }
            else { w.configuration.userContentController.remove(list) }
        }
        activeWebView?.reload()
    }
    func setForceLight(_ on: Bool) {
        forceLightEnabled = on
        UserDefaults.standard.set(on, forKey: "forceLight")
        webViews.values.forEach { $0.overrideUserInterfaceStyle = on ? .light : .unspecified }
        reinstallAllScripts()
        activeWebView?.evaluateJavaScript("window.__lebangForceLight && window.__lebangForceLight(\(on))")
        activeWebView?.reload()   // 让 @media (prefers-color-scheme) 重新判定
    }
    func setWebRate(_ rate: Double) {
        webRate = rate
        activeWebView?.evaluateJavaScript(
            "window.__lebangRate=\(rate);document.querySelectorAll('video').forEach(function(v){v.playbackRate=\(rate)});")
    }
    func setDesktopMode(_ on: Bool) {
        desktopMode = on
        webViews.values.forEach { $0.customUserAgent = on ? Self.desktopUserAgent : Self.safariUserAgent }
        activeWebView?.reload()
    }
    /// 强制浅色（替代旧深色反色适配）：color-scheme: light only +
    /// meta color-scheme + matchMedia 劫持；配合 WKWebView.overrideUserInterfaceStyle=.light，
    /// 页面 @media (prefers-color-scheme: dark) 不再命中。
    static func lightAndRateJS(enabled: Bool, rate: Double) -> String {
        """
        (function(){
          window.__lebangRate = \(rate);
          document.addEventListener('play', function(e){
            if (e.target && e.target.tagName === 'VIDEO') e.target.playbackRate = window.__lebangRate;
          }, true);
          var styleId = '__lebang_force_light';
          var origMatchMedia = window.__lebangOrigMatchMedia || window.matchMedia.bind(window);
          window.__lebangOrigMatchMedia = origMatchMedia;
          window.__lebangForceLight = function(on){
            var old = document.getElementById(styleId);
            if (!on) {
              if (old) old.remove();
              window.matchMedia = origMatchMedia;
              return;
            }
            // matchMedia：dark 永远不命中、light 永远命中
            window.matchMedia = function(query){
              var q = String(query).toLowerCase();
              if (q.indexOf('prefers-color-scheme') !== -1) {
                var isDarkQuery = q.indexOf('dark') !== -1;
                return {
                  matches: !isDarkQuery, media: query, onchange: null,
                  addListener: function(){}, removeListener: function(){},
                  addEventListener: function(){}, removeEventListener: function(){},
                  dispatchEvent: function(){ return false; }
                };
              }
              return origMatchMedia(query);
            };
            if (!old) {
              var s = document.createElement('style'); s.id = styleId;
              s.textContent = ':root{color-scheme:light only !important}'
                + 'html{color-scheme:light only !important}';
              (document.head || document.documentElement).appendChild(s);
            }
            try {
              var meta = document.querySelector('meta[name="color-scheme"]');
              if (!meta) {
                meta = document.createElement('meta');
                meta.setAttribute('name', 'color-scheme');
                (document.head || document.documentElement).appendChild(meta);
              }
              meta.setAttribute('content', 'light');
            } catch(e){}
          };
          window.__lebangForceLight(\(enabled));
          document.addEventListener('DOMContentLoaded', function(){
            window.__lebangForceLight(\(enabled));
            document.querySelectorAll('video').forEach(function(v){ v.playbackRate = window.__lebangRate; });
          });
        })();
        """
    }

    // MARK: - Bookmarks / History
    func toggleBookmark() {
        guard let t = activeTab else { return }
        if let i = bookmarks.firstIndex(where: { $0.urlString == t.urlString }) { bookmarks.remove(at: i) }
        else { bookmarks.insert(Bookmark(title: t.title, urlString: t.urlString), at: 0) }
        save()
    }
    var isBookmarked: Bool { activeTab.map { t in bookmarks.contains { $0.urlString == t.urlString } } ?? false }

    // MARK: - Persistence
    /// 轻量保存（标签/书签/历史）：每次页面加载完成都会调，
    /// 不能连脚本一起编码——脚本代码可能几百 KB，JSON 编码是主线程实打实的卡顿
    private func save() {
        let d = UserDefaults.standard
        d.set(try? JSONEncoder().encode(tabs), forKey: "tabs")
        d.set(try? JSONEncoder().encode(bookmarks), forKey: "bookmarks")
        d.set(try? JSONEncoder().encode(Array(history.prefix(300))), forKey: "history")
        d.set(activeTabID?.uuidString, forKey: "activeTabID")
        d.synchronize()
    }
    private func saveScripts() {
        UserDefaults.standard.set(try? JSONEncoder().encode(scripts), forKey: "scripts")
    }
    private func load() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "tabs"), let v = try? JSONDecoder().decode([BrowserTab].self, from: data) { tabs = v }
        if let data = d.data(forKey: "bookmarks"), let v = try? JSONDecoder().decode([Bookmark].self, from: data) { bookmarks = v }
        if let data = d.data(forKey: "history"), let v = try? JSONDecoder().decode([HistoryItem].self, from: data) { history = v }
        if let data = d.data(forKey: "scripts"), let v = try? JSONDecoder().decode([UserScript].self, from: data) { scripts = v }
    }
}

extension BrowserStore: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                             decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        let scheme = (url.scheme ?? "").lowercased()
        // .user.js 链接（GreasyFork 安装按钮等）：拦截，不显示源码，走安装确认
        if scheme.hasPrefix("http"), Self.isUserScriptURL(url),
           navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true {
            decisionHandler(.cancel)
            Task { @MainActor in
                self.fetchScriptInstall(url: url, referer: webView.url?.absoluteString)
            }
            return
        }
        if ["http", "https", "about", "blob", "data", "file"].contains(scheme) {
            // target=_blank：App 内新标签打开，不覆盖当前页、更不跳 Safari
            if navigationAction.targetFrame == nil, scheme.hasPrefix("http") {
                decisionHandler(.cancel)
                Task { @MainActor in self.openInNewTab(url) }
                return
            }
            // 偏好开启时，普通链接点击也在新标签打开（只限主框架的真实点击，
            // 不影响重定向/脚本跳转/iframe 内导航）
            if scheme.hasPrefix("http"),
               navigationAction.navigationType == .linkActivated,
               navigationAction.targetFrame?.isMainFrame == true,
               UserDefaults.standard.bool(forKey: "openLinksInNewTab") {
                decisionHandler(.cancel)
                Task { @MainActor in self.openInNewTab(url) }
                return
            }
            decisionHandler(.allow)
            return
        }
        // tel/mailto/第三方 App scheme：交给系统打开，不让页面白屏或崩
        decisionHandler(.cancel)
        Task { @MainActor in
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                             decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // 下载类响应（附件/无法显示的 MIME）：转 WKDownload，避免白屏
        if navigationResponse.isForMainFrame,
           let url = navigationResponse.response.url, Self.isUserScriptURL(url) {
            decisionHandler(.cancel)
            Task { @MainActor in self.fetchScriptInstall(url: url, referer: webView.url?.absoluteString) }
            return
        }
        let isAttachment = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.contains("attachment") ?? false
        if navigationResponse.canShowMIMEType && !isAttachment {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        Task { @MainActor in download.delegate = self }
    }
    nonisolated func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        Task { @MainActor in download.delegate = self }
    }

    /// SSL 证书过期/自签的站点也放行（直播站常见），否则直接打不开
    nonisolated func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                             completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            if webView === self.activeWebView {
                if !self.scriptMenuCommands.isEmpty { self.scriptMenuCommands = [] }
                if !self.injectedScriptNames.isEmpty { self.injectedScriptNames = [] }
                self.expandBar()
                if self.loadError != nil { self.loadError = nil }
                if self.failedURLString != nil { self.failedURLString = nil }
                // 不要在这里清嗅探结果：重定向/站内跳转/播放器触发的导航会把
                // 刚嗅到的视频清掉，小窗按钮永远不出现。清理由 navigate/selectTab 做。
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncTab(from: webView)
            // 兜底注入：WKUserScript 没跑到的（装脚本前打开的页等）在这里补上
            self.injectScriptsFallback(into: webView)
            // 嗅探器兜底：页面上没有就补注入（恢复标签/BFCache 常见），播放时自会回报
            if webView === self.activeWebView {
                webView.evaluateJavaScript("typeof window.__lebangCollectVideos === 'function'",
                                           in: nil, in: .page) { [weak self, weak webView] result in
                    guard let self, let webView,
                          (try? result.get() as? Bool) != true else { return }
                    webView.evaluateJavaScript(Self.snifferJS, in: nil, in: .page) { _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            webView.evaluateJavaScript(
                                "window.__lebangCollectVideos && window.__lebangCollectVideos()",
                                in: nil, in: .page) { _ in }
                        }
                    }
                    _ = self
                }
            }
            if let u = webView.url?.absoluteString, u.hasPrefix("http") {
                // 同一页重复 didFinish（重定向/SPA）不重复写历史+存盘
                if self.history.first?.urlString != u {
                    self.history.removeAll { $0.urlString == u }
                    self.history.insert(HistoryItem(title: webView.title ?? u, urlString: u), at: 0)
                    if self.history.count > 300 { self.history.removeLast(self.history.count - 300) }
                    self.save()
                }
                self.captureSnapshot()
                self.checkWhiteScreen(webView)
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(webView, error: error)
    }
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(webView, error: error)
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // 网页进程崩溃（白屏常见原因）：自动重载，60 秒内只救一次防死循环
        Task { @MainActor in
            let key = webView.url?.absoluteString ?? "?"
            if let last = self.crashReloads[key], Date().timeIntervalSince(last) < 60 {
                if webView === self.activeWebView {
                    self.failedURLString = webView.url?.absoluteString
                    self.loadError = "页面进程崩溃，已自动恢复过一次仍失败"
                }
                return
            }
            self.crashReloads[key] = Date()
            webView.reload()
        }
    }

    @MainActor private func checkWhiteScreen(_ webView: WKWebView) {
        guard let url = webView.url?.absoluteString, url.hasPrefix("http"),
              !whiteReloaded.contains(url) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self, weak webView] in
            guard let self, let webView, webView.url?.absoluteString == url, !webView.isLoading else { return }
            webView.evaluateJavaScript(
                "(document.body ? document.body.children.length : 0) + '|' + (document.body ? document.body.innerText.trim().length : 0)"
            ) { result, _ in
                Task { @MainActor in
                    guard let text = result as? String else { return }
                    let parts = text.split(separator: "|").compactMap { Int($0) }
                    if parts.count == 2, parts[0] == 0, parts[1] == 0 {
                        self.whiteReloaded.insert(url)
                        webView.reload()
                    }
                }
            }
        }
    }

    nonisolated private func handleLoadFailure(_ webView: WKWebView, error: Error) {
        let nsError = error as NSError
        // -999 是主动取消（跳转/新窗口接管），不算失败
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        let failing = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
        Task { @MainActor in
            // https 打不开先自动降级 http 重试一次
            if let f = failing, f.hasPrefix("https://"), !self.httpRetried.contains(f) {
                self.httpRetried.insert(f)
                let httpURL = "http://" + f.dropFirst("https://".count)
                if let url = Self.makeURL(httpURL) {
                    webView.load(URLRequest(url: url))
                    return
                }
            }
            if webView === self.activeWebView {
                self.failedURLString = failing ?? webView.url?.absoluteString
                self.loadError = "页面加载失败：\(nsError.localizedDescription)"
            }
        }
    }
}

extension BrowserStore: WKDownloadDelegate {
    nonisolated func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                              suggestedFilename: String,
                              completionHandler: @escaping (URL?) -> Void) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var dest = dir.appendingPathComponent(suggestedFilename)
        let base = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        let item = DownloadItem(filename: dest.lastPathComponent,
                                sourceURL: response.url?.absoluteString ?? "",
                                filePath: dest.path)
        Task { @MainActor in
            self.downloads.insert(item, at: 0)
            self.downloadIDs[ObjectIdentifier(download)] = item.id
            self.downloadObs[item.id] = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] prog, _ in
                Task { @MainActor in
                    guard let self, let i = self.downloads.firstIndex(where: { $0.id == item.id }) else { return }
                    // 进度变化 <2% 不发布，避免下载时整页跟着重绘
                    let p = prog.totalUnitCount > 0 ? prog.fractionCompleted : -1
                    if abs(self.downloads[i].progress - p) > 0.02 || p >= 1 {
                        self.downloads[i].progress = p
                    }
                }
            }
        }
        completionHandler(dest)
    }
    nonisolated func downloadDidFinish(_ download: WKDownload) {
        Task { @MainActor in self.finishDownload(download, error: nil) }
    }
    nonisolated func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        Task { @MainActor in self.finishDownload(download, error: error) }
    }
    @MainActor private func finishDownload(_ download: WKDownload, error: Error?) {
        guard let id = downloadIDs.removeValue(forKey: ObjectIdentifier(download)),
              let i = downloads.firstIndex(where: { $0.id == id }) else { return }
        downloadObs[id]?.invalidate(); downloadObs[id] = nil
        if let error {
            downloads[i].state = .failed
            downloads[i].errorMessage = error.localizedDescription
        } else {
            downloads[i].state = .finished
            downloads[i].progress = 1
        }
    }
    func deleteDownload(_ item: DownloadItem) {
        if let path = item.filePath { try? FileManager.default.removeItem(atPath: path) }
        downloads.removeAll { $0.id == item.id }
    }
}

extension BrowserStore: WKUIDelegate {
    /// window.open：App 内新标签打开（不覆盖当前页、不跳 Safari）
    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") {
            Task { @MainActor in
                if Self.isUserScriptURL(url) {
                    self.fetchScriptInstall(url: url, referer: webView.url?.absoluteString)
                } else {
                    self.openInNewTab(url)
                }
            }
        }
        return nil
    }

    /// 链接长按菜单：自定义 App 内菜单，取代系统菜单（系统「在新标签页打开」会跳 Safari）。
    /// 打开 / 在新标签页打开 / 复制链接 / 分享，全部在 App 内处理。
    nonisolated func webView(_ webView: WKWebView,
                             contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                             completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let url = elementInfo.linkURL,
              let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") else {
            // 非链接元素不弹系统菜单（避免任何跳 Safari 的入口）
            completionHandler(nil)
            return
        }
        let config = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            let open = UIAction(title: "打开", image: UIImage(systemName: "arrow.up.forward.app")) { [weak self, weak webView] _ in
                guard let self, let webView else { return }
                Task { @MainActor in
                    if Self.isUserScriptURL(url) {
                        self.fetchScriptInstall(url: url, referer: webView.url?.absoluteString)
                    } else {
                        webView.load(URLRequest(url: url))
                    }
                }
            }
            let openNew = UIAction(title: "在新标签页打开",
                                   image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.openInNewTab(url) }
            }
            let openBackground = UIAction(title: "在后台新标签页打开",
                                          image: UIImage(systemName: "square.stack.3d.down.right")) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.openInBackgroundTab(url) }
            }
            let copy = UIAction(title: "复制链接", image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.url = url
            }
            let share = UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                Task { @MainActor in
                    guard let vc = Self.topViewController() else { return }
                    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                    sheet.popoverPresentationController?.sourceView = vc.view
                    sheet.popoverPresentationController?.sourceRect =
                        CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 1, height: 1)
                    vc.present(sheet, animated: true)
                }
            }
            return UIMenu(title: url.absoluteString, children: [open, openNew, openBackground, copy, share])
        }
        completionHandler(config)
    }

    nonisolated func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                             initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            self.presentJSAlert(title: nil, message: message, confirmTitle: "好") { _ in completionHandler() }
        }
    }
    nonisolated func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                             initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            self.presentJSAlert(title: nil, message: message, confirmTitle: "确定", cancelTitle: "取消") { completionHandler($0) }
        }
    }
    nonisolated func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                             defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                             completionHandler: @escaping (String?) -> Void) {
        Task { @MainActor in
            guard let vc = Self.topViewController() else { completionHandler(nil); return }
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text)
            })
            vc.present(alert, animated: true)
        }
    }

    @MainActor private func presentJSAlert(title: String?, message: String, confirmTitle: String,
                                           cancelTitle: String? = nil, completion: @escaping (Bool) -> Void) {
        guard let vc = Self.topViewController() else { completion(false); return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let cancelTitle {
            alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel) { _ in completion(false) })
        }
        alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { _ in completion(true) })
        vc.present(alert, animated: true)
    }

    @MainActor static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        var vc = scene?.keyWindow?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}

extension BrowserStore: WKScriptMessageHandler {
    nonisolated func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        let webView = message.webView
        Task { @MainActor in
            let fromActive = webView == nil || self.activeWebView == nil || webView === self.activeWebView
            if type == "script_ran" {
                guard fromActive else { return }
                if let name = body["name"] as? String,
                   !self.injectedScriptNames.contains(name) {
                    self.injectedScriptNames.append(name)
                }
            } else if type == "script_error" {
                let name = body["name"] as? String ?? "脚本"
                self.lastScriptError = "\(name)：\(body["error"] as? String ?? "未知错误")"
            } else if type.hasPrefix("gm_") {
                self.handleGMMessage(body, type: type, webView: webView)
            } else if type == "video", let src = body["src"] as? String {
                guard fromActive else { return }
                self.addSniffed(SniffedVideo(
                    urlString: src,
                    kind: body["kind"] as? String ?? "video",
                    pageURL: body["page"] as? String ?? "",
                    title: body["title"] as? String ?? ""))
            } else if type == "blob" {
                if fromActive, !self.blobDetected { self.blobDetected = true }
            } else if type == "playing" {
                guard fromActive else { return }
                if (body["playing"] as? Bool) == true {
                    let info = Self.playingInfo(from: body)
                    self.lastPlayingInfo = info
                    if !self.pageVideoPlaying { self.pageVideoPlaying = true }
                } else if self.lastPlayingInfo?.page == (body["page"] as? String) {
                    // 该框架已无播放视频；主框架/其他 iframe 若还在播会再回报置 true
                    self.pageVideoPlaying = false
                }
            } else if type == "popout" {
                guard fromActive else { return }
                self.handlePopoutRequest(Self.playingInfo(from: body))
            }
        }
    }
}

extension BrowserStore {
    static func playingInfo(from body: [String: Any]) -> PlayingVideoInfo {
        func num(_ key: String) -> Double {
            (body[key] as? NSNumber)?.doubleValue ?? 0
        }
        var info = PlayingVideoInfo()
        info.src = body["src"] as? String ?? ""
        info.page = body["page"] as? String ?? ""
        info.title = body["title"] as? String ?? ""
        info.currentTime = num("currentTime")
        info.duration = num("duration")
        info.rate = num("rate") > 0 ? num("rate") : 1
        info.volume = body["volume"] == nil ? 1 : num("volume")
        info.muted = (body["muted"] as? Bool) ?? false
        info.playing = (body["playing"] as? Bool) ?? false
        info.area = num("area")
        info.videoWidth = num("videoWidth")
        info.videoHeight = num("videoHeight")
        return info
    }
}

final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(ucc, didReceive: message)
    }
}
