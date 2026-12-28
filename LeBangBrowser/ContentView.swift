import SwiftUI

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
    @FocusState private var addressFocused: Bool

    private var isStartPage: Bool { store.activeTab?.urlString == BrowserStore.startPageURL }
    private var compact: Bool { store.barCompact && !editingAddress }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    if isStartPage {
                        StartPageView { url in store.navigate(url) }
                            .environmentObject(store)
                    } else if let tab = store.activeTab {
                        WebViewContainer(tab: tab).id(tab.id)
                            .ignoresSafeArea(.container, edges: .top)
                    }
                    if store.isLoading && !isStartPage {
                        ProgressView(value: store.progress)
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                    }
                    if let err = store.loadError {
                        loadErrorView(err)
                    }
                }
                if !store.sniffedVideos.isEmpty && !isStartPage {
                    HStack {
                        Spacer()
                        Button { store.collectVideos { showVideos = true } } label: {
                            Label("小窗播放 (\(store.sniffedVideos.count))",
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
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: store.sniffedVideos.count)
            ForEach(store.floatingWindows) { w in
                FloatingPlayerView(window: w).zIndex(100)
            }
        }
        .sheet(isPresented: $showTabs) {
            TabsGridView().environmentObject(store)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showLibrary) { LibraryView().environmentObject(store) }
        .sheet(isPresented: $showScripts) { ScriptManagerView().environmentObject(store) }
        .sheet(isPresented: $showShare) {
            if let u = URL(string: store.activeTab?.urlString ?? ""), !isStartPage {
                ShareSheet(items: [u])
            }
        }
        .sheet(isPresented: $showVideos) {
            VideoSniffSheet().environmentObject(store)
                .presentationDetents([.medium, .large])
        }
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

    // MARK: 底部栏
    private var bottomBar: some View {
        VStack(spacing: 0) {
            addressCapsule
                .padding(.horizontal, compact ? 72 : 16)
                .padding(.top, compact ? 6 : 8)
                .padding(.bottom, compact ? 6 : 4)
            if !compact {
                toolbar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: compact)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: editingAddress)
    }

    private var addressCapsule: some View {
        HStack(spacing: 6) {
            if editingAddress {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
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
                // 左侧页面菜单：油猴 / 小窗 / 收藏（不占工具栏，保持 Safari 五图标）
                Menu {
                    Button { store.collectVideos { showVideos = true } } label: {
                        Label(store.sniffedVideos.isEmpty ? "小窗播放" : "小窗播放 (\(store.sniffedVideos.count))", systemImage: "play.rectangle.on.rectangle")
                    }
                    Button { showScripts = true } label: {
                        Label("油猴脚本", systemImage: "puzzlepiece.extension")
                    }
                    Divider()
                    Button { store.toggleBookmark() } label: {
                        Label(store.isBookmarked ? "取消收藏" : "添加书签",
                              systemImage: store.isBookmarked ? "bookmark.fill" : "bookmark")
                    }
                    Button { showLibrary = true } label: {
                        Label("书签与历史", systemImage: "book")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: compact ? 15 : 17))
                        .foregroundStyle(.secondary)
                }
                .disabled(isStartPage && store.bookmarks.isEmpty)

                // 居中锁 + 域名
                Button { beginEditing() } label: {
                    HStack(spacing: 4) {
                        if !isStartPage {
                            Image(systemName: isSecure ? "lock.fill" : "lock.slash")
                                .font(.system(size: compact ? 10 : 11))
                        }
                        Text(displayHost)
                            .font(.system(size: compact ? 13 : 15))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // 右侧刷新 / 停止
                if !isStartPage {
                    Button {
                        if store.isLoading { store.stopLoading() } else { store.reload() }
                    } label: {
                        Image(systemName: store.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.system(size: compact ? 13 : 15, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: compact ? 34 : 44)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .overlay(alignment: .trailing) {
            if editingAddress {
                Button("取消") { endEditing() }
                    .font(.system(size: 17))
                    .offset(x: 52)
            }
        }
        .padding(.trailing, editingAddress ? 56 : 0)
    }

    private var toolbar: some View {
        HStack {
            toolbarButton("chevron.left", disabled: !store.canGoBack) { store.goBack() }
            Spacer()
            toolbarButton("chevron.right", disabled: !store.canGoForward) { store.goForward() }
            Spacer()
            toolbarButton("square.and.arrow.up", disabled: isStartPage) { showShare = true }
            Spacer()
            toolbarButton("book") { showLibrary = true }
            Spacer()
            toolbarButton("square.on.square") { showTabs = true }
        }
        .padding(.horizontal, 32)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func toolbarButton(_ icon: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .regular))
                .frame(width: 44, height: 36)
                .contentShape(Rectangle())
        }
        .disabled(disabled)
        .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.accentColor)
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
        addressText = isStartPage ? "" : (store.activeTab?.urlString ?? "")
        editingAddress = true
        addressFocused = true
        // 全选已有网址，和 Safari 一样直接打字覆盖
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
        }
    }
    private func endEditing() {
        editingAddress = false
        addressFocused = false
    }
    private func submitAddress() {
        let text = addressText
        endEditing()
        store.navigate(text)
    }
}

// MARK: - 起始页（仿 Safari 收藏夹 + 经常访问）
struct StartPageView: View {
    @EnvironmentObject var store: BrowserStore
    let open: (String) -> Void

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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                section(title: "收藏夹",
                        items: store.bookmarks.isEmpty
                            ? defaults.map { ($0.0, $0.1) }
                            : store.bookmarks.prefix(8).map { ($0.title.isEmpty ? host(of: $0.urlString) : $0.title, $0.urlString) })
                if !store.history.isEmpty {
                    section(title: "经常访问",
                            items: store.history.prefix(8).map {
                                ($0.title.isEmpty ? host(of: $0.urlString) : $0.title, $0.urlString)
                            })
                }
                Spacer(minLength: 40)
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func section(title: String, items: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.bold())
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button { open(item.1) } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color(.secondarySystemGroupedBackground))
                                    .frame(width: 60, height: 60)
                                    .shadow(color: .black.opacity(0.06), radius: 4, y: 1)
                                Text(String(item.0.prefix(1)).uppercased())
                                    .font(.system(size: 26, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.0)
                                .font(.caption).foregroundStyle(.primary)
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

// MARK: - 分享
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 标签页网格（仿 Safari）
struct TabsGridView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16),
                                    GridItem(.flexible(), spacing: 16)], spacing: 20) {
                    ForEach(store.tabs) { tab in
                        tabCard(tab)
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    HStack {
                        Spacer()
                        Button { store.newTab(); dismiss() } label: {
                            Image(systemName: "plus").font(.system(size: 20))
                        }
                        Spacer()
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
    }

    private func tabCard(_ tab: BrowserTab) -> some View {
        let isActive = tab.id == store.activeTabID
        let isStart = tab.urlString == BrowserStore.startPageURL
        return VStack(spacing: 0) {
            // 卡片头：标题 + 关闭
            HStack(spacing: 6) {
                Image(systemName: isStart ? "house" : "globe")
                    .font(.caption).foregroundStyle(.secondary)
                Text(isStart ? "起始页" : (tab.title.isEmpty ? host(of: tab.urlString) : tab.title))
                    .font(.caption).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Button { store.closeTab(tab.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color(.tertiarySystemGroupedBackground))

            // 卡片体
            ZStack {
                Color(.secondarySystemGroupedBackground)
                VStack(spacing: 8) {
                    Text(String((isStart ? "起" : host(of: tab.urlString)).prefix(1)).uppercased())
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    if !isStart {
                        Text(host(of: tab.urlString))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .padding(.horizontal, 8)
                    }
                }
            }
            .frame(height: 150)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isActive ? Color.accentColor : Color.primary.opacity(0.08),
                        lineWidth: isActive ? 2.5 : 0.5)
        )
        .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture { store.selectTab(tab.id); dismiss() }
    }

    private func host(of s: String) -> String { URL(string: s)?.host ?? s }
}

// MARK: - 书签 / 历史
struct LibraryView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    @State private var section = 0
    var body: some View {
        NavigationStack {
            VStack {
                Picker("", selection: $section) {
                    Text("书签").tag(0); Text("历史").tag(1)
                }.pickerStyle(.segmented).padding(.horizontal)
                List {
                    if section == 0 {
                        ForEach(store.bookmarks) { b in
                            row(title: b.title, url: b.urlString)
                        }.onDelete { idx in
                            store.bookmarks.remove(atOffsets: idx)
                        }
                    } else {
                        ForEach(store.history) { h in
                            row(title: h.title, url: h.urlString)
                        }.onDelete { idx in
                            store.history.remove(atOffsets: idx)
                        }
                    }
                }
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
            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? url : title).foregroundStyle(.primary).lineLimit(1)
                Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                            Text(store.sniffStatus)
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
