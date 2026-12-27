import Foundation
import WebKit
import AVFoundation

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
    @Published var sniffedVideos: [String] = []

    private var webViews: [UUID: WKWebView] = [:]
    private var observations: [UUID: [NSKeyValueObservation]] = [:]

    override init() {
        super.init()
        load()
        if tabs.isEmpty { tabs = [BrowserTab()] }
        activeTabID = tabs.first?.id
    }

    var activeTab: BrowserTab? { tabs.first { $0.id == activeTabID } }

    // MARK: - Tabs
    func newTab(urlString: String = "https://www.google.com") {
        let t = BrowserTab(urlString: urlString)
        tabs.append(t); activeTabID = t.id; save()
    }
    func closeTab(_ id: UUID) {
        webViews[id]?.stopLoading(); webViews[id] = nil; observations[id] = nil
        tabs.removeAll { $0.id == id }
        if tabs.isEmpty { tabs = [BrowserTab()] }
        if activeTabID == id { activeTabID = tabs.last?.id }
        save()
    }
    func selectTab(_ id: UUID) { activeTabID = id; refreshNavState() }

    // MARK: - WebView
    func webView(for tab: BrowserTab) -> WKWebView {
        if let w = webViews[tab.id] { return w }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true
        let ucc = WKUserContentController()
        ucc.add(WeakScriptHandler(delegate: self), name: "lebang")
        config.userContentController = ucc
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = self
        w.allowsBackForwardNavigationGestures = true
        webViews[tab.id] = w
        installScripts(into: w)
        observations[tab.id] = [
            w.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshNavState() } },
            w.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshNavState() } },
            w.observe(\.isLoading, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.isLoading = v.isLoading } },
            w.observe(\.estimatedProgress, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.progress = v.estimatedProgress } },
            w.observe(\.title, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.syncTab(from: v) } },
            w.observe(\.url, options: [.new]) { [weak self] v, _ in Task { @MainActor in self?.syncTab(from: v) } }
        ]
        if let url = URL(string: tab.urlString) { w.load(URLRequest(url: url)) }
        return w
    }

    private func syncTab(from w: WKWebView) {
        guard let id = webViews.first(where: { $0.value === w })?.key,
              let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        if let u = w.url?.absoluteString { tabs[i].urlString = u }
        if let t = w.title, !t.isEmpty { tabs[i].title = t }
        refreshNavState()
    }
    func refreshNavState() {
        guard let id = activeTabID, let w = webViews[id] else { canGoBack = false; canGoForward = false; return }
        canGoBack = w.canGoBack; canGoForward = w.canGoForward
    }
    var activeWebView: WKWebView? { activeTabID.flatMap { webViews[$0] } }

    func navigate(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let w = activeWebView else { return }
        let url: URL?
        if text.contains("://") { url = URL(string: text) }
        else if text.contains("."), !text.contains(" ") { url = URL(string: "https://\(text)") }
        else {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            url = URL(string: "https://www.google.com/search?q=\(q)")
        }
        if let url { w.load(URLRequest(url: url)) }
    }
    func goBack() { activeWebView?.goBack() }
    func goForward() { activeWebView?.goForward() }
    func reload() { activeWebView?.reload() }

    // MARK: - Scripts
    func installScripts(into w: WKWebView) {
        let ucc = w.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: Self.gmShim + Self.snifferJS,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false))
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

    static let snifferJS = """
    (function(){
      if (window.__lebangSniffer) return; window.__lebangSniffer = true;
      function report(v){
        var src = v.currentSrc || v.src || '';
        if (!src) { var s = v.querySelector('source'); if (s) src = s.src || ''; }
        if (src && src.indexOf('blob:') !== 0) {
          try { window.webkit.messageHandlers.lebang.postMessage({type:'video', src:src, title:document.title}); } catch(e){}
        }
      }
      document.addEventListener('play', function(e){ if (e.target && e.target.tagName==='VIDEO') report(e.target); }, true);
      window.__lebangCollectVideos = function(){
        var out = [];
        document.querySelectorAll('video').forEach(function(v){
          var src = v.currentSrc || v.src || '';
          if (!src) { var s=v.querySelector('source'); if(s) src=s.src||''; }
          if (src && src.indexOf('blob:')!==0) out.push(src);
        });
        try { window.webkit.messageHandlers.lebang.postMessage({type:'videos', list:out, title:document.title}); } catch(e){}
        return out.length;
      };
    })();
    """

    func collectVideos(completion: @escaping () -> Void) {
        sniffedVideos = []
        activeWebView?.evaluateJavaScript("window.__lebangCollectVideos && window.__lebangCollectVideos()") { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { completion() }
        }
    }

    // MARK: - Floating windows
    func openFloating(urlString: String, title: String) {
        guard let url = URL(string: urlString) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        floatingWindows.append(FloatingWindow(url: url, title: title.isEmpty ? (url.host ?? "视频") : title,
                                              index: floatingWindows.count))
    }
    func closeFloating(_ id: UUID) {
        floatingWindows.first { $0.id == id }?.close()
        floatingWindows.removeAll { $0.id == id }
    }
    func bringToFront(_ id: UUID) {
        guard let i = floatingWindows.firstIndex(where: { $0.id == id }) else { return }
        let w = floatingWindows.remove(at: i); floatingWindows.append(w)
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
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncTab(from: webView)
            if let u = webView.url?.absoluteString, u.hasPrefix("http") {
                self.history.removeAll { $0.urlString == u }
                self.history.insert(HistoryItem(title: webView.title ?? u, urlString: u), at: 0)
                self.save()
            }
        }
    }
}

extension BrowserStore: WKScriptMessageHandler {
    nonisolated func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        Task { @MainActor in
            if type == "video", let src = body["src"] as? String, !self.sniffedVideos.contains(src) {
                self.sniffedVideos.append(src)
            } else if type == "videos", let list = body["list"] as? [String] {
                for s in list where !self.sniffedVideos.contains(s) { self.sniffedVideos.append(s) }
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
