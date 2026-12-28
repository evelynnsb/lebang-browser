import Foundation
import WebKit
import AVFoundation
import UIKit

@MainActor
final class BrowserStore: NSObject, ObservableObject {
    @Published var tabs: [BrowserTab] = [BrowserTab()]
    @Published var activeTabID: UUID?
    @Published var bookmarks: [Bookmark] = []
    @Published var history: [HistoryItem] = []
    @Published var scripts: [UserScript] = []
    @Published var floatingWindows: [FloatingWindow] = []
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var sniffedVideos: [SniffedVideo] = []
    @Published var sniffStatus: String = "还没嗅探"
    @Published var blobDetected = false
    @Published var loadError: String?
    @Published var barCompact = false
    static let startPageURL = "about:home"
    // 底栏收缩的滚动跟踪：累积同方向位移再判定，逐帧小增量不会漏触发
    private var lastScrollY: CGFloat = 0
    private var scrollAccum: CGFloat = 0
    private var scrollAnchorY: CGFloat = 0
    @Published var failedURLString: String?
    @Published var downloads: [DownloadItem] = []
    @Published var adBlockEnabled = UserDefaults.standard.object(forKey: "adBlock") as? Bool ?? true
    @Published var darkWebEnabled = UserDefaults.standard.object(forKey: "darkWeb") as? Bool ?? true
    @Published var webRate: Double = 1.0
    @Published var desktopMode = false
    @Published var tabSnapshots: [UUID: UIImage] = [:]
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
        if tabs.isEmpty { tabs = [BrowserTab()] }
        activeTabID = tabs.first?.id
        compileAdRules()
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.evictInactiveWebViews(keep: 1) }
        }
    }

    var activeTab: BrowserTab? { tabs.first { $0.id == activeTabID } }

    // MARK: - Tabs
    func newTab(urlString: String = BrowserStore.startPageURL) {
        let t = BrowserTab(urlString: urlString)
        tabs.append(t); activeTabID = t.id; expandBar(); save()
    }
    func closeTab(_ id: UUID) {
        webViews[id]?.stopLoading(); webViews[id] = nil; observations[id] = nil
        tabs.removeAll { $0.id == id }
        if tabs.isEmpty { tabs = [BrowserTab()] }
        if activeTabID == id { activeTabID = tabs.last?.id }
        save()
    }
    func selectTab(_ id: UUID) {
        captureSnapshot()
        activeTabID = id; expandBar(); refreshNavState()
        touchTab(id)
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
    private func evictInactiveWebViews(keep: Int = 5) {
        var keepIDs = Set(tabUseOrder.suffix(keep))
        if let a = activeTabID { keepIDs.insert(a) }
        for id in Array(webViews.keys) where !keepIDs.contains(id) {
            webViews[id]?.stopLoading(); webViews[id] = nil; observations[id] = nil
        }
    }
    func captureSnapshot() {
        guard let id = activeTabID, let w = webViews[id],
              tabs.first(where: { $0.id == id })?.urlString != Self.startPageURL else { return }
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = 360
        w.takeSnapshot(with: cfg) { [weak self] img, _ in
            Task { @MainActor in if let img { self?.tabSnapshots[id] = img } }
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
        ucc.add(WeakScriptHandler(delegate: self), name: "lebang")
        config.userContentController = ucc
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.customUserAgent = desktopMode ? Self.desktopUserAgent : Self.safariUserAgent
        if adBlockEnabled, let list = adRuleList { ucc.add(list) }
        w.allowsBackForwardNavigationGestures = true
        w.allowsLinkPreview = true
        webViews[tab.id] = w
        installScripts(into: w)
        observations[tab.id] = [
            w.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshNavState() } },
            w.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshNavState() } },
            w.observe(\.isLoading, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.isLoading = v.isLoading } },
            w.observe(\.estimatedProgress, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in
                    guard let self, v === self.activeWebView else { return }
                    if abs(self.progress - v.estimatedProgress) > 0.02 || v.estimatedProgress >= 1 {
                        self.progress = v.estimatedProgress
                    }
                }
            },
            w.observe(\.title, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.syncTab(from: v) } },
            w.observe(\.url, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.syncTab(from: v) } }
        ]
        // 起始页不加载网页，由 SwiftUI StartPageView 显示
        w.scrollView.keyboardDismissMode = .onDrag
        // 底栏悬浮覆盖网页：给滚动内容留底部内边距，页面尾部不被胶囊挡住
        w.scrollView.contentInset.bottom = 78
        w.scrollView.verticalScrollIndicatorInsets.bottom = 78
        observations[tab.id, default: []].append(
            w.scrollView.observe(\.contentOffset, options: [.new]) { [weak self, weak w] sv, _ in
                // 在 KVO 回调里直接读手势状态（主线程），再切回 MainActor 改状态
                let y = sv.contentOffset.y
                let topInset = sv.adjustedContentInset.top
                let dragging = sv.isDragging || sv.isDecelerating
                let velocityY = sv.panGestureRecognizer.velocity(in: sv).y
                Task { @MainActor in
                    guard let self, let w, w === self.activeWebView else { return }
                    self.handleScroll(y: y, topInset: topInset,
                                      dragging: dragging, velocityY: velocityY)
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
        if let u = w.url?.absoluteString, tabs[i].urlString != u { tabs[i].urlString = u }
        if let t = w.title, !t.isEmpty, tabs[i].title != t { tabs[i].title = t }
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
        if barCompact { barCompact = false }
        scrollAccum = 0
        if let y = activeWebView?.scrollView.contentOffset.y {
            lastScrollY = y; scrollAnchorY = y
        }
    }

    /// 仿 Safari：向下滚动收成小胶囊，向上滚动/回顶部恢复。
    /// 旧实现要求单帧位移 >8pt，滚动事件逐帧只有几 pt，永远不触发——
    /// 这里累积同方向位移（防抖阈值），并结合 pan 速度判断方向。
    private func handleScroll(y: CGFloat, topInset: CGFloat, dragging: Bool, velocityY: CGFloat) {
        let topY = -topInset
        let delta = y - lastScrollY
        lastScrollY = y
        // 回到顶部附近：立即恢复完整底栏
        if y <= topY + 24 {
            scrollAccum = 0; scrollAnchorY = y
            if barCompact { barCompact = false }
            return
        }
        // 程序化跳转（锚点/恢复位置/页面重排）的大位移不算用户滚动
        guard dragging, abs(delta) < 120 else {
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
            let threshold: CGFloat = velocityY < -700 ? 32 : 56
            if scrollAccum > threshold && y > topY + 90 {
                barCompact = true
                scrollAccum = 0; scrollAnchorY = y
            }
        } else {
            // 向上滚累积 >36pt → 恢复；快速上甩更灵敏
            let threshold: CGFloat = velocityY > 700 ? -20 : -36
            if scrollAccum < threshold {
                barCompact = false
                scrollAccum = 0; scrollAnchorY = y
            }
        }
    }

    func navigate(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let tab = activeTab else { return }
        let w = webView(for: tab)
        expandBar()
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
        if let url { w.load(URLRequest(url: url)) }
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
    func goBack() { activeWebView?.goBack() }
    func goForward() { activeWebView?.goForward() }
    func reload() { activeWebView?.reload() }
    func stopLoading() { activeWebView?.stopLoading() }

    // MARK: - Scripts
    func installScripts(into w: WKWebView) {
        let ucc = w.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: Self.gmShim + Self.snifferJS,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: Self.darkAndRateJS(enabled: darkWebEnabled, rate: webRate),
                                       injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        for s in scripts where s.enabled {
            let patterns = s.matches.isEmpty ? ["*://*/*"] : s.matches
            let regexes = patterns.map { globToRegex($0) }
            let json = (try? JSONSerialization.data(withJSONObject: regexes))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let wrapped = """
            (function(){ try {
              var pats = \(json);
              var ok = pats.some(function(p){ return new RegExp(p).test(location.href); });
              if (!ok) return;
              \(s.code)
            } catch(e){ console.log('[LeBang script error]', e); } })();
            """
            ucc.addUserScript(WKUserScript(source: wrapped,
                                           injectionTime: s.runAtDocumentStart ? .atDocumentStart : .atDocumentEnd,
                                           forMainFrameOnly: false))
        }
    }
    func reinstallAllScripts() {
        webViews.values.forEach { installScripts(into: $0) }
        save()
    }
    func upsertScript(_ s: UserScript) {
        var s = s
        if let n = UserScript.parsedName(s.code), !n.isEmpty { s.name = n }
        if let i = scripts.firstIndex(where: { $0.id == s.id }) { scripts[i] = s } else { scripts.append(s) }
        reinstallAllScripts()
    }
    func deleteScript(_ id: UUID) { scripts.removeAll { $0.id == id }; reinstallAllScripts() }

    static let gmShim = """
    window.unsafeWindow = window;
    window.GM_addStyle = function(css){ var s=document.createElement('style'); s.textContent=css; (document.head||document.documentElement).appendChild(s); return s; };
    window.GM_setValue = function(k,v){ try{ localStorage.setItem('__gm_'+k, JSON.stringify(v)); }catch(e){} };
    window.GM_getValue = function(k,d){ try{ var v=localStorage.getItem('__gm_'+k); return v===null?d:JSON.parse(v); }catch(e){ return d; } };
    window.GM_deleteValue = function(k){ try{ localStorage.removeItem('__gm_'+k); }catch(e){} };
    window.GM_log = function(){ console.log.apply(console, arguments); };
    """

    /// MSE/blob 直播（如 JRKAN）的 video.src 是 blob:，拿不到直链；
    /// 必须在 documentStart 拦截 fetch/XHR，记录页面请求的 .m3u8/.mp4 直链上报。
    static let snifferJS = #"""
    (function(){
      if (window.__lebangSniffer) return; window.__lebangSniffer = true;
      var seen = {};
      function kindOf(u){
        var x = u.split('?')[0].split('#')[0].toLowerCase();
        if (/\.m3u8$/.test(x)) return 'm3u8';
        if (/\.(mp4|m4v|mov)$/.test(x)) return 'mp4';
        return null;
      }
      function report(raw){
        try {
          if (!raw || typeof raw !== 'string') return;
          if (raw.indexOf('blob:') === 0) {
            window.webkit.messageHandlers.lebang.postMessage({type:'blob', page:location.href});
            return;
          }
          var abs = new URL(raw, location.href).href;
          var kind = kindOf(abs);
          if (!kind || seen[abs]) return;
          seen[abs] = 1;
          window.webkit.messageHandlers.lebang.postMessage(
            {type:'video', src:abs, kind:kind, page:location.href, title:document.title || ''});
        } catch(e){}
      }
      // 1) fetch 拦截
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function(input, init){
          try { report(typeof input === 'string' ? input : (input && input.url)); } catch(e){}
          return origFetch.apply(this, arguments);
        };
      }
      // 2) XMLHttpRequest 拦截（hls.js / flv.js 大多走 XHR 拉 m3u8）
      var origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url){
        try { report(url); } catch(e){}
        return origOpen.apply(this, arguments);
      };
      // 3) video/source 的 src 赋值
      try {
        var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (desc && desc.set) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            get: desc.get,
            set: function(v){ report(v); return desc.set.call(this, v); },
            configurable: true, enumerable: desc.enumerable
          });
        }
      } catch(e){}
      // 4) MediaSource 出现 = MSE blob 流，提示已进入拦截模式
      try {
        var OrigMS = window.MediaSource;
        if (OrigMS) {
          window.MediaSource = function(){
            try { window.webkit.messageHandlers.lebang.postMessage({type:'blob', page:location.href}); } catch(e){}
            return new OrigMS();
          };
          window.MediaSource.isTypeSupported = OrigMS.isTypeSupported;
          window.MediaSource.prototype = OrigMS.prototype;
        }
      } catch(e){}
      // 5) Performance 资源记录兜底（拦截漏掉的、注入前已请求的）
      function scanPerformance(){
        try {
          performance.getEntriesByType('resource').forEach(function(e){ report(e.name); });
        } catch(e){}
      }
      try {
        var po = new PerformanceObserver(function(list){
          list.getEntries().forEach(function(e){ report(e.name); });
        });
        po.observe({type:'resource', buffered:true});
      } catch(e){}
      // 6) video 元素本身（直链型站点）
      function reportVideo(v){
        report(v.currentSrc || v.src || '');
        var s = v.querySelector && v.querySelector('source');
        if (s) report(s.src || '');
      }
      document.addEventListener('play', function(e){
        if (e.target && e.target.tagName === 'VIDEO') { reportVideo(e.target); scanPerformance(); }
      }, true);
      document.addEventListener('loadedmetadata', function(e){
        if (e.target && e.target.tagName === 'VIDEO') reportVideo(e.target);
      }, true);
      window.__lebangCollectVideos = function(){
        document.querySelectorAll('video').forEach(reportVideo);
        scanPerformance();
        return Object.keys(seen).length;
      };
    })();
    """#


    func collectVideos(completion: @escaping () -> Void) {
        sniffStatus = "嗅探中…"
        guard let w = activeWebView else { sniffStatus = "当前没有网页"; completion(); return }
        w.evaluateJavaScript("window.__lebangCollectVideos && window.__lebangCollectVideos()") { [weak self] _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let self else { completion(); return }
                let n = self.sniffedVideos.count
                self.sniffStatus = n > 0 ? "嗅探到 \(n) 个视频" :
                    (self.blobDetected ? "检测到 blob 直播流，但还没拦截到 m3u8，先点播放等几秒再试"
                                       : "没嗅探到视频，先点页面里的播放按钮，等画面出来再点小窗")
                completion()
            }
        }
    }

    func addSniffed(_ v: SniffedVideo) {
        guard !sniffedVideos.contains(where: { $0.urlString == v.urlString }) else { return }
        sniffedVideos.append(v)
        sniffedVideos.sort { $0.priority < $1.priority }
        sniffStatus = "嗅探到 \(sniffedVideos.count) 个视频"
    }

    // MARK: - Floating windows
    func openFloating(_ video: SniffedVideo) {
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
        floatingWindows.append(FloatingWindow(url: url, title: title,
                                              index: floatingWindows.count, headers: headers))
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
    func setDarkWeb(_ on: Bool) {
        darkWebEnabled = on
        UserDefaults.standard.set(on, forKey: "darkWeb")
        reinstallAllScripts()
        activeWebView?.evaluateJavaScript("window.__lebangDark && window.__lebangDark(\(on))")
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
    static func darkAndRateJS(enabled: Bool, rate: Double) -> String {
        """
        (function(){
          window.__lebangRate = \(rate);
          document.addEventListener('play', function(e){
            if (e.target && e.target.tagName === 'VIDEO') e.target.playbackRate = window.__lebangRate;
          }, true);
          document.querySelectorAll('video').forEach(function(v){ v.playbackRate = window.__lebangRate; });
          var styleId = '__lebang_dark';
          window.__lebangDark = function(on){
            var old = document.getElementById(styleId);
            if (!on || !window.matchMedia('(prefers-color-scheme: dark)').matches) {
              if (old) old.remove(); return;
            }
            try {
              var bg = getComputedStyle(document.body).backgroundColor;
              var m = bg.match(/\\d+/g);
              if (m && m.length >= 3) {
                var lum = (0.299*m[0] + 0.587*m[1] + 0.114*m[2]);
                if (lum < 128) { if (old) old.remove(); return; }
              }
            } catch(e){}
            if (old) return;
            var s = document.createElement('style'); s.id = styleId;
            s.textContent = 'html{filter:invert(1) hue-rotate(180deg);background:#111}'
              + 'img,video,canvas,iframe,picture{filter:invert(1) hue-rotate(180deg)}';
            (document.head || document.documentElement).appendChild(s);
          };
          window.__lebangDark(\(enabled));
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
    private func save() {
        let d = UserDefaults.standard
        d.set(try? JSONEncoder().encode(tabs), forKey: "tabs")
        d.set(try? JSONEncoder().encode(bookmarks), forKey: "bookmarks")
        d.set(try? JSONEncoder().encode(Array(history.prefix(300))), forKey: "history")
        d.set(try? JSONEncoder().encode(scripts), forKey: "scripts")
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
        if ["http", "https", "about", "blob", "data", "file"].contains(scheme) {
            // target=_blank：WKWebView 默认不处理，点击没反应，改为当前标签打开
            if navigationAction.targetFrame == nil, scheme.hasPrefix("http") {
                decisionHandler(.cancel)
                Task { @MainActor in webView.load(URLRequest(url: url)) }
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
                self.expandBar()
                self.loadError = nil; self.failedURLString = nil
                self.sniffedVideos = []; self.blobDetected = false; self.sniffStatus = "还没嗅探"
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncTab(from: webView)
            if let u = webView.url?.absoluteString, u.hasPrefix("http") {
                self.history.removeAll { $0.urlString == u }
                self.history.insert(HistoryItem(title: webView.title ?? u, urlString: u), at: 0)
                self.save()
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
                    self.downloads[i].progress = prog.totalUnitCount > 0 ? prog.fractionCompleted : -1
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
    /// window.open：默认不实现就完全没反应，改为当前标签打开
    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") {
            Task { @MainActor in webView.load(URLRequest(url: url)) }
        }
        return nil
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
        Task { @MainActor in
            if type == "video", let src = body["src"] as? String {
                self.addSniffed(SniffedVideo(
                    urlString: src,
                    kind: body["kind"] as? String ?? "video",
                    pageURL: body["page"] as? String ?? "",
                    title: body["title"] as? String ?? ""))
            } else if type == "blob" {
                self.blobDetected = true
            }
        }
    }
}

final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(ucc, didReceive: message)
    }
}
