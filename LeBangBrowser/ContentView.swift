import SwiftUI
import UIKit
import PhotosUI

// MARK: - 主界面（仿 iOS Safari：底部胶囊地址栏 + 底部工具栏）
struct ContentView: View {
    @EnvironmentObject var store: BrowserStore
    @State private var addressText = ""
    @State private var editingAddress = false
    @State private var showTabs = false
    @State private var showLibrary = false
    @State private var showScripts = false
    @State private var showShare = false
    @State private var showVideos = false
    @State private var showDownloads = false
    @State private var showStartSettings = false
    @State private var barDragX: CGFloat = 0
    @State private var barDragY: CGFloat = 0
    // 0 未判定 / 1 横向切标签 / 2 纵向上滑进标签网格（方向锁定，防误触）
    @State private var barDragAxis = 0
    /// 上滑进度 0~1：页面随手指缩小上移，松手回弹或进网格
    private var tabDragProgress: CGFloat { min(1, max(0, -barDragY / 72)) }
    @FocusState private var addressFocused: Bool

    private var isStartPage: Bool { store.activeTab?.urlString == BrowserStore.startPageURL }
    private var compact: Bool { store.barCompact && !editingAddress }

    /// 状态栏高度（顶部安全区）：横屏为 0，旋转后随布局重算
    private var topSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }
            .first ?? 0
    }

    /// 状态栏区域毛玻璃背景（仿 Safari）：网页从状态栏下方开始，
    /// 状态栏底下是毛玻璃条而不是网页内容，时间/信号始终清晰。
    /// 起始页（自有背景）与标签网格（渐变已延伸到顶部）不加；
    /// 全屏视频是独立 fullScreenCover 且隐藏状态栏，不受影响。
    @ViewBuilder
    private var statusBarBackdrop: some View {
        if !isStartPage && !showTabs && topSafeInset > 0 {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 0.5)
                }
                .frame(height: topSafeInset)
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack(alignment: .top) {
                    if isStartPage {
                        StartPageView(open: { url in store.navigate(url) },
                                      onEdit: { showStartSettings = true })
                            .environmentObject(store)
                    } else if let tab = store.activeTab {
                        WebViewContainer(tab: tab).id(tab.id)
                            // 根视图忽略安全区后，网页顶部显式留出状态栏高度，
                            // 否则网页顶栏会钻到状态栏时间/信号下面重叠（B站实测）
                            .padding(.top, topSafeInset)
                    }
                    if store.isLoading && !isStartPage {
                        ProgressView(value: store.progress)
                            .padding(.top, topSafeInset)
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                            .allowsHitTesting(false)
                    }
                    if let err = store.loadError {
                        loadErrorView(err)
                    }
                }
            .background(isStartPage ? Color(.systemGroupedBackground) : Color(.systemBackground))
            .scaleEffect(1 - 0.07 * tabDragProgress)
            .offset(x: barDragX * 0.22, y: -16 * tabDragProgress)
            .opacity(1 - 0.12 * tabDragProgress)
            // 底栏悬浮在网页之上（仿 Safari），收缩时网页不重新布局
            VStack(spacing: 0) {
                if (!store.sniffedVideos.isEmpty || store.pageVideoPlaying) && !isStartPage {
                    HStack {
                        Spacer()
                        // 播放中点按直接把当前播放内容弹出小窗（续播进度）；
                        // 未播放时打开嗅探列表选源。只有一个按钮，不重复出现
                        Button {
                            if store.pageVideoPlaying {
                                store.popoutCurrentVideo()
                            } else {
                                store.collectVideos { showVideos = true }
                            }
                        } label: {
                            Label(store.pageVideoPlaying ? "小窗播放" : "小窗播放 (\(store.sniffedVideos.count))",
                                  systemImage: "play.rectangle.on.rectangle.fill")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14).padding(.vertical, 9)
                                .background(Color.accentColor, in: Capsule())
                                .foregroundStyle(.white)
                                .shadow(radius: 6, y: 2)
                        }
                    }
                    .padding(.trailing, 14).padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                bottomBar
            }
            .offset(y: barDragY)
            .scaleEffect(1 + 0.03 * tabDragProgress, anchor: .bottom)
            .zIndex(150)
            // 根视图已忽略安全区，底栏靠自身 padding.bottom 12 距物理底边，
            // 完整显示不裁切（旧版此处再 ignoresSafeArea 会把底栏顶出屏幕下沿）
            .animation(.spring(response: 0.36, dampingFraction: 0.88), value: store.sniffedVideos.count)
            .animation(.spring(response: 0.36, dampingFraction: 0.88), value: store.pageVideoPlaying)
            .animation(.spring(response: 0.36, dampingFraction: 0.88), value: compact)
            ForEach(store.floatingWindows) { w in
                FloatingPlayerView(window: w).zIndex(100)
            }
            if showTabs {
                TabsGridView(onClose: { closeTabs() }).environmentObject(store)
                    .transition(.scale(scale: 0.84, anchor: .bottom)
                        .combined(with: .opacity))
                    .allowsHitTesting(showTabs)
                    .zIndex(200)
            }
        }
        .overlay(alignment: .top) { statusBarBackdrop }
        // 统一忽略容器安全区，顶部/底部间距全部显式控制：
        // 网页/齿轮/搜索栏留 topSafeInset，底栏距物理底边 12pt 完整显示。
        // 键盘安全区不受影响，编辑地址时底栏仍随键盘上移。
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .sheet(isPresented: $showLibrary) { LibraryView().environmentObject(store) }
        .sheet(isPresented: $showScripts) { ScriptManagerView().environmentObject(store) }
        .sheet(item: Binding(get: { store.pendingScriptInstall },
                             set: { if $0 == nil { store.dismissPendingScript() } })) { pending in
            ScriptInstallView(pending: pending).environmentObject(store)
        }
        .alert("油猴脚本", isPresented: Binding(get: { store.scriptInstallError != nil },
                                              set: { if !$0 { store.scriptInstallError = nil } })) {
            Button("好", role: .cancel) { store.scriptInstallError = nil }
        } message: {
            Text(store.scriptInstallError ?? "")
        }
        .alert("小窗播放", isPresented: Binding(get: { store.popoutMessage != nil },
                                              set: { if !$0 { store.popoutMessage = nil } })) {
            Button("好", role: .cancel) { store.popoutMessage = nil }
        } message: {
            Text(store.popoutMessage ?? "")
        }
        .sheet(isPresented: $showShare) {
            if let u = URL(string: store.activeTab?.urlString ?? ""), !isStartPage {
                ShareSheet(items: [u])
            }
        }
        .sheet(isPresented: $showVideos) {
            VideoSniffSheet().environmentObject(store)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showDownloads) {
            DownloadsView().environmentObject(store)
        }
        .sheet(isPresented: $showStartSettings) {
            StartPageSettingsView().environmentObject(store)
                .presentationDetents([.medium, .large])
        }
        // 注意：不要在根视图挂 simultaneousGesture（捏合进网格曾在此）——
        // 它覆盖全屏，会与底栏按钮/上滑手势及小窗捏合互相干扰，底栏三件套一起失效。
        // 进标签网格只走：最右标签按钮、地址栏上滑。
    }

    private func loadErrorView(_ err: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle).foregroundStyle(.secondary)
            Text(err).font(.subheadline)
                .multilineTextAlignment(.center)
            if let f = store.failedURLString {
                Text(f).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                if store.failedURLString != nil {
                    Button("重试") { store.retryFailed() }
                        .buttonStyle(.borderedProminent)
                    if store.failedURLString?.hasPrefix("https://") == true {
                        Button("用 http 重试") { store.retryFailed(useHTTP: true) }
                            .buttonStyle(.bordered)
                    }
                }
                Button("关闭") { store.dismissLoadError() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    // MARK: 底部栏（照抄 iOS 26 Safari：左圆形后退 + 中间胶囊地址栏 + 右圆形标签，悬浮毛玻璃）
    @ViewBuilder
    private var bottomBar: some View {
        if compact && !isStartPage {
            compactCapsule
                .transition(.scale(scale: 0.72, anchor: .bottom).combined(with: .opacity))
        } else {
            fullBottomBar
                .transition(.scale(scale: 0.92, anchor: .bottom).combined(with: .opacity))
        }
    }

    /// 向下滚动后的小胶囊（仿 Safari）：只显域名，居中悬浮，半透明毛玻璃，点按恢复
    private var compactCapsule: some View {
        HStack(spacing: 5) {
            if !isSecure {
                Image(systemName: "lock.slash").font(.system(size: 10, weight: .semibold))
            }
            Text(displayHost)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .frame(height: 36)
        .frame(maxWidth: 230)
        .contentShape(Capsule())
        .glassCapsule()
        .opacity(0.92)
        .offset(x: barDragX)
        .padding(.bottom, 12)
        .accessibilityLabel("展开地址栏，当前网站 \(displayHost)")
        .accessibilityAddTraits(.isButton)
        // 点按恢复完整底栏；上滑进标签网格、左右滑切标签（统一跟手手势，见 barDragGesture）
        .onTapGesture {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) { store.expandBar() }
        }
        .simultaneousGesture(barDragGesture)
    }

    private var fullBottomBar: some View {
        HStack(spacing: 10) {
            if !editingAddress {
                circleButton(icon: "chevron.left", disabled: !store.canGoBack) {
                    store.goBack()
                }
            }
            addressCapsule
                .offset(x: barDragX)
                // 仿 Safari：地址栏左右滑切换标签，上滑进标签网格（跟手+方向锁定）
                .simultaneousGesture(barDragGesture)
                .contextMenu {
                    if !isStartPage {
                        Button { UIPasteboard.general.string = store.activeTab?.urlString } label: {
                            Label("拷贝网址", systemImage: "doc.on.doc")
                        }
                        Button { showShare = true } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button { store.toggleBookmark() } label: {
                            Label(store.isBookmarked ? "取消收藏" : "添加书签", systemImage: "bookmark")
                        }
                        Button { store.reload() } label: {
                            Label("重新载入", systemImage: "arrow.clockwise")
                        }
                        Divider()
                    }
                    Button { store.newTab() } label: {
                        Label("新建标签页", systemImage: "plus.square.on.square")
                    }
                    Button(role: .destructive) {
                        if let id = store.activeTabID { store.closeTab(id) }
                    } label: {
                        Label("关闭标签页", systemImage: "xmark.square")
                    }
                }
            if editingAddress {
                Button("取消") { endEditing() }
                    .font(.system(size: 17))
                    .fixedSize()
            } else {
                circleButton(icon: "square.on.square", disabled: false) {
                    openTabs()
                }
                .accessibilityLabel("标签页")
                .zIndex(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .animation(.spring(response: 0.36, dampingFraction: 0.88), value: editingAddress)
    }

    // MARK: 底栏跟手手势（上滑进标签网格 / 左右滑切标签）
    // minimumDistance 8 响应跟手；先方向锁定（纵向明显大于横向才判上滑，反之判横滑），
    // 判定前不位移、不吞点按（点按编辑/长按菜单/菜单按钮照常）；
    // 上滑位移 0.72 跟手、封顶 84pt，页面同步缩小上移；横滑 0.38 阻尼封顶 76pt。
    // 松手判定：上滑 >48pt 或快速上甩（预测位移 <-120 且实移 >22）进网格；
    // 横滑 >56pt 或快速横甩（预测 >130 且实移 >28）切标签；其余 spring 回弹。
    private var barDragGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { v in
                guard !editingAddress else { return }
                let w = v.translation.width, h = v.translation.height
                if barDragAxis == 0 {
                    guard max(abs(w), abs(h)) > 6 else { return }
                    if abs(h) > abs(w) * 1.1 { barDragAxis = 2 }
                    else if abs(w) > abs(h) * 1.1 { barDragAxis = 1 }
                    else { return }
                }
                if barDragAxis == 2 {
                    barDragY = max(-84, min(0, h * 0.72))
                    barDragX = 0
                } else {
                    barDragX = max(-76, min(76, w * 0.38))
                    barDragY = 0
                }
            }
            .onEnded { v in
                let axis = barDragAxis
                barDragAxis = 0
                guard !editingAddress else { resetBarDrag(); return }
                let w = v.translation.width, h = v.translation.height
                let pw = v.predictedEndTranslation.width
                let ph = v.predictedEndTranslation.height
                // 兜底判定：方向锁定没成功（斜上滑等）也按位移判定，不依赖 axis
                if (axis == 2 || axis == 0), h < -36 || (h < -18 && ph < -100) {
                    resetBarDrag()
                    openTabs()
                } else if (axis == 1 || axis == 0),
                          abs(w) > 48 || (abs(w) > 24 && abs(pw) > 110) {
                    resetBarDrag()
                    store.switchTab(offset: w < 0 ? 1 : -1)
                } else {
                    resetBarDrag()
                }
            }
    }

    private func resetBarDrag() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            barDragX = 0
            barDragY = 0
        }
    }

    /// 打开标签网格：快照异步生成（takeSnapshot 本身异步，不挡动画），
    /// 网格以 spring 从底部缩放展开，近似 Safari 当前页缩成卡片的效果
    private func openTabs() {
        barDragAxis = 0; barDragX = 0; barDragY = 0
        store.captureSnapshot()
        withAnimation(.spring(response: 0.44, dampingFraction: 0.86)) {
            showTabs = true
        }
    }
    private func closeTabs() {
        barDragAxis = 0; barDragX = 0; barDragY = 0
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            showTabs = false
        }
    }

    /// iOS 26 Safari 两侧圆形玻璃按钮（直径 50；滚动收缩时整栏换成域名小胶囊）
    private func circleButton(icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(disabled ? Color.primary.opacity(0.45) : Color.primary)
                .frame(width: 50, height: 50)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .glassCircle()
    }

    private var addressCapsule: some View {
        HStack(spacing: 8) {
            if editingAddress {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.leading, 6)
                TextField("搜索或输入网站名称", text: $addressText)
                    .font(.system(size: 17))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit { submitAddress() }
                if !addressText.isEmpty {
                    Button { addressText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                }
            } else {
                // 左侧蓝色圆形页面菜单（iOS 26 Safari 同款位置）：油猴 / 小窗 / 分享 / 书签等收这里
                Menu {
                    Button { store.goForward() } label: {
                        Label("前进", systemImage: "chevron.right")
                    }.disabled(!store.canGoForward)
                    Button { showShare = true } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }.disabled(isStartPage)
                    Button { store.toggleBookmark() } label: {
                        Label(store.isBookmarked ? "取消收藏" : "添加书签",
                              systemImage: store.isBookmarked ? "bookmark.fill" : "bookmark")
                    }.disabled(isStartPage)
                    Button { showLibrary = true } label: {
                        Label("书签与历史", systemImage: "book")
                    }
                    Divider()
                    Button { store.popoutCurrentVideo() } label: {
                        Label("弹出小窗播放", systemImage: "play.rectangle.on.rectangle.fill")
                    }.disabled(isStartPage)
                    Button { store.collectVideos { showVideos = true } } label: {
                        Label(store.sniffedVideos.isEmpty ? "小窗播放列表" : "小窗播放列表 (\(store.sniffedVideos.count))", systemImage: "play.rectangle.on.rectangle")
                    }
                    Button { showScripts = true } label: {
                        Label(store.injectedScriptNames.isEmpty
                                ? "油猴脚本（本页未注入）"
                                : "油猴脚本（本页已注入 \(store.injectedScriptNames.count) 个）",
                              systemImage: "puzzlepiece.extension")
                    }
                    if !store.scriptMenuCommands.isEmpty {
                        Menu {
                            ForEach(store.scriptMenuCommands) { cmd in
                                Button { store.runScriptMenuCommand(cmd) } label: {
                                    Text(cmd.title)
                                }
                            }
                        } label: {
                            Label("脚本菜单", systemImage: "list.bullet")
                        }
                    }
                    Menu {
                        ForEach([0.5, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                            Button { store.setWebRate(r) } label: {
                                Label(r == 1 ? "1x（正常）" : "\(String(format: "%g", r))x",
                                      systemImage: store.webRate == r ? "checkmark" : "gauge.with.dots.needle.50percent")
                            }
                        }
                    } label: {
                        Label("网页视频倍速", systemImage: "gauge.with.dots.needle.50percent")
                    }
                    Divider()
                    Button { store.setAdBlock(!store.adBlockEnabled) } label: {
                        Label(store.adBlockEnabled ? "广告拦截：开" : "广告拦截：关",
                              systemImage: store.adBlockEnabled ? "shield.fill" : "shield.slash")
                    }
                    Button { store.setForceLight(!store.forceLightEnabled) } label: {
                        Label(store.forceLightEnabled ? "强制浅色模式：开" : "强制浅色模式：关",
                              systemImage: store.forceLightEnabled ? "sun.max.fill" : "sun.max")
                    }
                    Button { store.setDesktopMode(!store.desktopMode) } label: {
                        Label(store.desktopMode ? "请求移动网站" : "请求桌面网站",
                              systemImage: store.desktopMode ? "iphone" : "desktopcomputer")
                    }
                    Button { showStartSettings = true } label: {
                        Label("起始页设置", systemImage: "photo.on.rectangle.angled")
                    }
                    Button { showDownloads = true } label: {
                        Label(store.downloads.isEmpty ? "下载管理" : "下载管理 (\(store.downloads.count))",
                              systemImage: "arrow.down.circle")
                    }
                } label: {
                    Image(systemName: "doc.plaintext")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(Color.accentColor, in: Circle())
                }

                // 居中域名（点按编辑）：用 onTapGesture 而不是 Button，
                // Button 的手势会和胶囊的 simultaneous DragGesture 抢夺，上滑进网格失效
                HStack(spacing: 4) {
                        if !isStartPage && !isSecure {
                            Image(systemName: "lock.slash")
                                .font(.system(size: 11))
                        }
                        Text(displayHost)
                            .font(.system(size: 17, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(isStartPage ? Color.secondary : Color.primary)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { beginEditing() }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("地址栏，点按编辑")

                // 右侧刷新 / 停止
                if !isStartPage {
                    Button {
                        if store.isLoading { store.stopLoading() } else { store.reload() }
                    } label: {
                        Image(systemName: store.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear.frame(width: 32, height: 32)
                }
            }
        }
        .padding(.leading, editingAddress ? 12 : 6)
        .padding(.trailing, 8)
        .frame(height: 50)
        .glassCapsule()
    }

    private var isSecure: Bool {
        (store.activeTab?.urlString ?? "").lowercased().hasPrefix("https://")
    }
    private var displayHost: String {
        guard !isStartPage, let s = store.activeTab?.urlString,
              let u = URL(string: s), let host = u.host else { return "搜索或输入网站名称" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func beginEditing() {
        store.expandBar()
        addressText = isStartPage ? "" : (store.activeTab?.urlString ?? "")
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            editingAddress = true
        }
        addressFocused = true
        // 全选已有网址，和 Safari 一样直接打字覆盖
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
        }
    }
    private func endEditing() {
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            editingAddress = false
        }
        addressFocused = false
    }
    private func submitAddress() {
        let text = addressText
        endEditing()
        store.navigate(text)
    }
}

// MARK: - 网站图标（仿 Safari：favicon，失败才首字）

/// favicon 内存缓存，按域名存；底层走 URLCache 磁盘缓存，重启后也不用每次重下。
enum FaviconCache {
    static let images = NSCache<NSString, UIImage>()
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 32 << 20)
        cfg.timeoutIntervalForRequest = 6
        return URLSession(configuration: cfg)
    }()

    /// 依次尝试：apple-touch-icon（高清，Safari 同款来源）→ /favicon.ico → Google favicon 服务。
    static func load(host: String) async -> UIImage? {
        if let hit = images.object(forKey: host as NSString) { return hit }
        let candidates = [
            "https://\(host)/apple-touch-icon.png",
            "https://\(host)/favicon.ico",
            "https://www.google.com/s2/favicons?domain=\(host)&sz=128",
            "https://icons.duckduckgo.com/ip3/\(host).ico",
        ]
        for s in candidates {
            guard let url = URL(string: s) else { continue }
            var req = URLRequest(url: url)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await session.data(for: req),
                  (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
                  let img = UIImage(data: data), img.size.width >= 16
            else { continue }
            images.setObject(img, forKey: host as NSString)
            return img
        }
        return nil
    }
}

struct FaviconView: View {
    let title: String
    let urlString: String
    var size: CGFloat = 60
    @State private var image: UIImage?

    private var host: String { URL(string: urlString)?.host ?? "" }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: min(14, size * 0.30), style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
                .frame(width: size, height: size)
                .shadow(color: .black.opacity(0.06), radius: size > 40 ? 4 : 1.5, y: 1)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.8, height: size * 0.8)
                    .clipShape(RoundedRectangle(cornerRadius: min(10, size * 0.24), style: .continuous))
            } else {
                Text(String(title.prefix(1)).uppercased())
                    .font(.system(size: size * 0.43, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: host) {
            guard !host.isEmpty else { return }
            image = FaviconCache.images.object(forKey: host as NSString)
            if image == nil { image = await FaviconCache.load(host: host) }
        }
    }
}

// MARK: - 起始页（仿 Safari 收藏夹 + 经常访问）
struct StartPageView: View {
    @EnvironmentObject var store: BrowserStore
    let open: (String) -> Void
    var onEdit: () -> Void = {}

    private let defaults: [(String, String)] = [
        ("Google", "https://www.google.com"),
        ("百度", "https://www.baidu.com"),
        ("哔哩哔哩", "https://m.bilibili.com"),
        ("YouTube", "https://m.youtube.com"),
        ("X", "https://x.com"),
        ("GitHub", "https://github.com"),
        ("知乎", "https://www.zhihu.com"),
        ("微博", "https://m.weibo.cn"),
    ]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 20), count: 4)

    /// 深色背景（深色纯色/渐变/照片）上文字改白+阴影，保证可读
    private var darkBackground: Bool {
        StartBackgrounds.isDark(store.startBackground)
    }
    private var titleColor: Color { darkBackground ? .white : .primary }
    /// 状态栏高度：齿轮与内容必须在安全区下方（背景图铺满全屏会把 ZStack 撑到物理边缘）
    private var topSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }
            .first ?? 0
    }
    private var itemColor: Color { darkBackground ? .white : .primary }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            StartBackgroundView(value: store.startBackground,
                                photoVersion: store.startPhotoVersion)
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if store.showStartFavorites {
                        section(title: "收藏夹",
                                items: store.bookmarks.isEmpty
                                    ? defaults.map { ($0.0, $0.1) }
                                    : store.bookmarks.prefix(8).map { ($0.title.isEmpty ? host(of: $0.urlString) : $0.title, $0.urlString) })
                    }
                    if store.showStartFrequent && !store.history.isEmpty {
                        section(title: "经常访问",
                                items: store.history.prefix(8).map {
                                    ($0.title.isEmpty ? host(of: $0.urlString) : $0.title, $0.urlString)
                                })
                    }
                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 24)
                .padding(.top, topSafeInset + 32)
                .padding(.bottom, 76)
            }
            Button { onEdit() } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(darkBackground ? Color.white : Color.secondary)
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
                    .shadow(color: .black.opacity(darkBackground ? 0.25 : 0.08), radius: 4, y: 1)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 16)
            .padding(.top, topSafeInset + 8)
            .accessibilityLabel("起始页设置")
        }
    }

    private func section(title: String, items: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(titleColor)
                .shadow(color: .black.opacity(darkBackground ? 0.35 : 0), radius: 3, y: 1)
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button { open(item.1) } label: {
                        VStack(spacing: 6) {
                            FaviconView(title: item.0, urlString: item.1, size: 64)
                            Text(item.0)
                                .font(.caption)
                                .foregroundStyle(itemColor)
                                .shadow(color: .black.opacity(darkBackground ? 0.45 : 0), radius: 2, y: 1)
                                .lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func host(of s: String) -> String { URL(string: s)?.host ?? s }
}

// MARK: - 起始页背景预设与设置
enum StartBackgrounds {
    struct Preset: Identifiable {
        let id: String          // solid:<id> / gradient:<id>
        let name: String
        let colors: [Color]
        let dark: Bool
    }
    static let solids: [Preset] = [
        Preset(id: "solid:white", name: "白色", colors: [.white], dark: false),
        Preset(id: "solid:gray", name: "浅灰", colors: [Color(red: 0.93, green: 0.94, blue: 0.96)], dark: false),
        Preset(id: "solid:blue", name: "浅蓝", colors: [Color(red: 0.85, green: 0.92, blue: 1.0)], dark: false),
        Preset(id: "solid:pink", name: "浅粉", colors: [Color(red: 1.0, green: 0.89, blue: 0.93)], dark: false),
        Preset(id: "solid:dark", name: "深灰", colors: [Color(red: 0.13, green: 0.13, blue: 0.15)], dark: true),
        Preset(id: "solid:navy", name: "深蓝", colors: [Color(red: 0.05, green: 0.12, blue: 0.28)], dark: true),
    ]
    static let gradients: [Preset] = [
        Preset(id: "gradient:bluePurple", name: "蓝紫",
               colors: [Color(red: 0.25, green: 0.45, blue: 0.95), Color(red: 0.55, green: 0.30, blue: 0.90)], dark: true),
        Preset(id: "gradient:sunset", name: "日落",
               colors: [Color(red: 0.98, green: 0.55, blue: 0.30), Color(red: 0.92, green: 0.30, blue: 0.55)], dark: true),
        Preset(id: "gradient:teal", name: "青绿",
               colors: [Color(red: 0.10, green: 0.75, blue: 0.65), Color(red: 0.10, green: 0.45, blue: 0.75)], dark: true),
        Preset(id: "gradient:space", name: "深空",
               colors: [Color(red: 0.04, green: 0.06, blue: 0.16), Color(red: 0.16, green: 0.10, blue: 0.32)], dark: true),
        Preset(id: "gradient:peach", name: "蜜桃",
               colors: [Color(red: 1.0, green: 0.85, blue: 0.75), Color(red: 1.0, green: 0.70, blue: 0.85)], dark: false),
    ]
    static func preset(_ value: String) -> Preset? {
        (solids + gradients).first { $0.id == value }
    }
    static func isDark(_ value: String) -> Bool {
        if value == "photo" { return true }
        return preset(value)?.dark ?? false
    }
}

struct StartBackgroundView: View {
    @EnvironmentObject var store: BrowserStore
    let value: String
    var photoVersion: Int = 0

    var body: some View {
        Group {
            if value == "photo", let image = store.startPhotoImage() {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .overlay(Color.black.opacity(0.22))
            } else if let preset = StartBackgrounds.preset(value) {
                if preset.colors.count > 1 {
                    LinearGradient(colors: preset.colors,
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                } else {
                    preset.colors[0]
                }
            } else {
                Color(.systemGroupedBackground)
            }
        }
        .id("\(value)-\(photoVersion)")
    }
}

struct StartPageSettingsView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State private var photoItem: PhotosPickerItem?

    private let swatchColumns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 4)

    var body: some View {
        NavigationStack {
            Form {
                Section("显示") {
                    Toggle("收藏", isOn: Binding(
                        get: { store.showStartFavorites },
                        set: { store.setShowStartFavorites($0) }))
                    Toggle("经常访问", isOn: Binding(
                        get: { store.showStartFrequent },
                        set: { store.setShowStartFrequent($0) }))
                }
                Section("背景") {
                    LazyVGrid(columns: swatchColumns, spacing: 14) {
                        swatch(value: "default", name: "默认") {
                            Color(.systemGroupedBackground)
                        }
                        ForEach(StartBackgrounds.solids) { preset in
                            swatch(value: preset.id, name: preset.name) { preset.colors[0] }
                        }
                        ForEach(StartBackgrounds.gradients) { preset in
                            swatch(value: preset.id, name: preset.name) {
                                LinearGradient(colors: preset.colors,
                                               startPoint: .topLeading, endPoint: .bottomTrailing)
                            }
                        }
                        if store.startBackground == "photo" || store.startPhotoImage() != nil {
                            swatch(value: "photo", name: "照片") {
                                if let image = store.startPhotoImage() {
                                    Image(uiImage: image).resizable().scaledToFill()
                                } else {
                                    Color.gray
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("从相册选图", systemImage: "photo.on.rectangle")
                    }
                    if store.startBackground != "default" {
                        Button("恢复默认背景", role: .destructive) {
                            store.setStartBackground("default")
                        }
                    }
                }
            }
            .navigationTitle("起始页设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        store.saveStartPhoto(data)
                    }
                    photoItem = nil
                }
            }
        }
    }

    private func swatch<Content: View>(value: String, name: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        Button { store.setStartBackground(value) } label: {
            VStack(spacing: 5) {
                content()
                    .frame(height: 52)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(store.startBackground == value ? Color.accentColor : Color.primary.opacity(0.12),
                                    lineWidth: store.startBackground == value ? 2.5 : 1))
                Text(name)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 分享
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 标签页网格（原生 Safari 样式：浅灰蓝渐变 + 快照卡 + 卡下标题 + 悬浮底栏）
struct TabsGridView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    /// 自定义覆盖层模式下的关闭回调（带缩放过渡）；nil 时回退 sheet dismiss
    var onClose: (() -> Void)? = nil
    private func closeGrid() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var query = ""
    @State private var showPrivateAlert = false
    @FocusState private var searchFocused: Bool
    private var topSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }
            .first ?? 0
    }

    private var filteredTabs: [BrowserTab] {
        guard !query.isEmpty else { return store.tabs }
        return store.tabs.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.urlString.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        ZStack {
            // 浅灰蓝渐变背景（上浅下略深），照参考图
            LinearGradient(
                colors: [Color(red: 0.94, green: 0.96, blue: 0.98),
                         Color(red: 0.88, green: 0.91, blue: 0.95),
                         Color(red: 0.80, green: 0.85, blue: 0.91)],
                startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                searchBar
                ScrollView {
                    if filteredTabs.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.title2).foregroundStyle(.secondary)
                            Text("未找到标签页")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 90)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 16),
                                            GridItem(.flexible(), spacing: 16)], spacing: 22) {
                            ForEach(filteredTabs) { tab in
                                tabCard(tab)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 88)
                    }
                }
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .environment(\.colorScheme, .light)
        // 底栏悬浮贴最下边：根视图已忽略安全区，距物理底边 12pt 完整显示
        .overlay(alignment: .bottom) { tabsBottomBar }
        .alert("无痕浏览", isPresented: $showPrivateAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("暂未支持无痕浏览，当前仍为普通浏览。")
        }
    }

    /// 顶部搜索：Safari 风格毛玻璃胶囊
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.black.opacity(0.45))
            TextField("搜索标签页", text: $query)
                .font(.system(size: 16))
                .foregroundStyle(.black)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.black.opacity(0.30))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.55), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
        .padding(.horizontal, 16)
        .padding(.top, topSafeInset + 12)
        .padding(.bottom, 6)
    }

    /// 底部悬浮栏（照参考图）：左圆形玻璃 + / 中间胶囊分段（无痕浏览 · n个标签页选中白底）/ 右蓝色圆形勾
    private var tabsBottomBar: some View {
        HStack(spacing: 12) {
            Button { store.newTab(); closeGrid() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.black)
                    .frame(width: 56, height: 56)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassCircle()
            .accessibilityLabel("新建标签页")

            HStack(spacing: 0) {
                // 无真实无痕功能：点按明确提示暂未支持，不假装进入无痕
                Button { showPrivateAlert = true } label: {
                    Text("无痕浏览")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.black.opacity(0.42))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Text("\(store.tabs.count)个标签页")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Color.white.opacity(0.94), in: Capsule())
                    .shadow(color: .black.opacity(0.10), radius: 5, y: 1)
            }
            .padding(4)
            .frame(height: 56)
            .glassCapsule()

            Button { closeGrid() } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(Color.accentColor, in: Circle())
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 9, y: 3)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("完成")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func tabCard(_ tab: BrowserTab) -> some View {
        let isActive = tab.id == store.activeTabID
        let isStart = tab.urlString == BrowserStore.startPageURL
        let displayTitle = isStart ? "起始页"
            : (tab.title.isEmpty ? host(of: tab.urlString) : tab.title)
        // 注意：选卡与关闭必须是两个独立 Button。
        // 旧版整卡 .onTapGesture 包住关闭按钮，点击被整卡手势吞掉（点 × 变成选中标签），关不掉。
        return VStack(alignment: .leading, spacing: 9) {
            ZStack(alignment: .topTrailing) {
                Button {
                    store.selectTab(tab.id); closeGrid()
                } label: {
                    snapshotCard(tab, isStart: isStart, isActive: isActive)
                }
                .buttonStyle(.plain)

                // 关闭钮：卡片右上角内侧，浅灰半透明圆底 + 灰 ×，点按区域 44x44，
                // 关闭不退出网格，可连续关多个（照参考图）
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { store.closeTab(tab.id) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.45))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.78), in: Circle())
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .padding(.trailing, 4)
                .accessibilityLabel("关闭标签页")
            }

            // 卡片下方：favicon + 标题粗体单行省略，左对齐（照参考图）
            HStack(spacing: 7) {
                FaviconView(title: displayTitle, urlString: isStart ? "" : tab.urlString, size: 22)
                Text(displayTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .frame(height: 24)
        }
        .contextMenu {
            Button {
                store.selectTab(tab.id); closeGrid()
            } label: {
                Label("打开标签页", systemImage: "square.on.square")
            }
            Button(role: .destructive) {
                withAnimation(.easeInOut(duration: 0.2)) { store.closeTab(tab.id) }
            } label: {
                Label("关闭标签页", systemImage: "xmark.square")
            }
        }
    }

    /// 快照卡：页面快照铺满整卡（无卡内标题栏），大圆角，宽高比约 0.62，轻微阴影；
    /// 没有快照时 favicon + 域名占位，不留空白卡。当前标签只加深一点阴影/描边，不花哨。
    private func snapshotCard(_ tab: BrowserTab, isStart: Bool, isActive: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        return Color.clear
            .aspectRatio(0.62, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    ZStack(alignment: .top) {
                        Color.white
                            .frame(width: geo.size.width, height: geo.size.height)
                        if let snap = store.tabSnapshots[tab.id] {
                            // 按卡宽等比放大、顶部对齐，裁掉底部（照 Safari 显示页面顶部，不居中裁切）
                            let imgH = geo.size.width * snap.size.height / max(snap.size.width, 1)
                            Image(uiImage: snap)
                                .resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: max(imgH, geo.size.height))
                        } else if isStart {
                            VStack(spacing: 10) {
                                Image(systemName: "house.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(Color.black.opacity(0.25))
                                Text("起始页")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                        } else {
                            VStack(spacing: 10) {
                                FaviconView(title: tab.title.isEmpty ? host(of: tab.urlString) : tab.title,
                                            urlString: tab.urlString, size: 54)
                                Text(host(of: tab.urlString))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                                    .padding(.horizontal, 10)
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                    .clipped()
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.black.opacity(isActive ? 0.14 : 0.05),
                                       lineWidth: isActive ? 1 : 0.5))
            .shadow(color: .black.opacity(isActive ? 0.16 : 0.10),
                    radius: isActive ? 10 : 7, y: 3)
            .contentShape(shape)
    }

    private func host(of s: String) -> String { URL(string: s)?.host ?? s }
}

// MARK: - 书签 / 历史
struct LibraryView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State private var section = 0
    @State private var query = ""
    var body: some View {
        NavigationStack {
            VStack {
                Picker("", selection: $section) {
                    Text("书签").tag(0); Text("历史").tag(1)
                }.pickerStyle(.segmented).padding(.horizontal)
                List {
                    if section == 0 {
                        ForEach(store.bookmarks.filter {
                            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                                || $0.urlString.localizedCaseInsensitiveContains(query)
                        }) { b in
                            row(title: b.title, url: b.urlString)
                        }.onDelete { idx in
                            store.bookmarks.remove(atOffsets: idx)
                        }
                    } else {
                        ForEach(store.history.filter {
                            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                                || $0.urlString.localizedCaseInsensitiveContains(query)
                        }) { h in
                            row(title: h.title, url: h.urlString)
                        }.onDelete { idx in
                            store.history.remove(atOffsets: idx)
                        }
                    }
                }
                .searchable(text: $query, prompt: section == 0 ? "搜索书签" : "搜索历史记录")
            }
            .navigationTitle("资料库")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.isBookmarked ? "取消收藏" : "收藏当前页") { store.toggleBookmark() }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
    private func row(title: String, url: String) -> some View {
        Button {
            store.navigate(url); dismiss()
        } label: {
            HStack(spacing: 12) {
                FaviconView(title: title.isEmpty ? url : title, urlString: url, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title.isEmpty ? url : title).foregroundStyle(.primary).lineLimit(1)
                    Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

// MARK: - 嗅探到的视频列表
struct VideoSniffSheet: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if store.sniffedVideos.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "play.rectangle.on.rectangle")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text(store.sniffStatus)
                            .font(.subheadline).multilineTextAlignment(.center)
                        Text("直播站是 blob 流也没关系：先点页面播放，等画面出来，本页会自动拦截到 m3u8 直链。")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重新嗅探") { store.collectVideos {} }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                } else {
                    List {
                        Section {
                            ForEach(store.sniffedVideos) { v in
                                Button {
                                    store.openFloating(v)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(v.kind.uppercased())
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6).padding(.vertical, 3)
                                            .background(v.kind == "m3u8" ? Color.red : Color.blue,
                                                        in: RoundedRectangle(cornerRadius: 5))
                                            .foregroundStyle(.white)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(URL(string: v.urlString)?.host ?? v.urlString)
                                                .font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                                            Text(v.urlString)
                                                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                        Spacer()
                                        Image(systemName: "play.rectangle.on.rectangle")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text(store.sniffStatus)
                                Spacer()
                                Button("重新嗅探") { store.collectVideos {} }
                            }
                        } footer: {
                            Text("点一个弹出小窗；再点底部「小窗播放」可继续开，多个小窗同时播放。")
                        }
                    }
                }
            }
            .navigationTitle("小窗播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

// MARK: - 下载管理
struct DownloadsView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State private var shareItem: ShareURL?

    var body: some View {
        NavigationStack {
            Group {
                if store.downloads.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text("暂无下载").font(.subheadline)
                        Text("网页里点下载链接，文件会存到这里。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(24)
                } else {
                    List {
                        ForEach(store.downloads) { item in
                            HStack(spacing: 12) {
                                Image(systemName: icon(for: item))
                                    .font(.title3)
                                    .foregroundStyle(item.state == .failed ? Color.red : Color.accentColor)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.filename).font(.subheadline).lineLimit(1)
                                    Text(statusText(item))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if item.state == .downloading && item.progress >= 0 {
                                        ProgressView(value: item.progress)
                                            .progressViewStyle(.linear)
                                    }
                                }
                                Spacer()
                                if item.state == .finished, let path = item.filePath {
                                    Button { shareItem = ShareURL(url: URL(fileURLWithPath: path)) } label: {
                                        Image(systemName: "square.and.arrow.up")
                                    }
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) { store.deleteDownload(item) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
        }
    }

    private func icon(for item: DownloadItem) -> String {
        switch item.state {
        case .downloading: return "arrow.down.circle"
        case .finished: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        }
    }
    private func statusText(_ item: DownloadItem) -> String {
        switch item.state {
        case .downloading:
            return item.progress >= 0 ? "下载中 \(Int(item.progress * 100))%" : "下载中…"
        case .finished:
            if let path = item.filePath,
               let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 {
                return "已完成 · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
            }
            return "已完成"
        case .failed:
            return "失败：\(item.errorMessage ?? "未知错误")"
        }
    }
}

struct ShareURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}


// MARK: - iOS 26 Liquid Glass（低版本回退毛玻璃）
extension View {
    @ViewBuilder func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        }
    }
    @ViewBuilder func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        }
    }
}
