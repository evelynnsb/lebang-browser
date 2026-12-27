import SwiftUI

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

    var body: some View {
        GeometryReader { geo in
            ZStack {
                VStack(spacing: 0) {
                    ZStack(alignment: .top) {
                        if let tab = store.activeTab {
                            WebViewContainer(tab: tab).id(tab.id)
                        }
                        if store.isLoading {
                            ProgressView(value: store.progress)
                                .progressViewStyle(.linear)
                                .tint(.blue)
                        }
                        if let err = store.loadError {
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
                    }
                    bottomBar
                }
                ForEach(store.floatingWindows) { w in
                    FloatingPlayerView(window: w)
                }
            }
        }
        .sheet(isPresented: $showTabs) { TabsGridView().environmentObject(store) }
        .sheet(isPresented: $showLibrary) { LibraryView().environmentObject(store) }
        .sheet(isPresented: $showScripts) { ScriptManagerView().environmentObject(store) }
        .sheet(isPresented: $showShare) {
            if let u = URL(string: store.activeTab?.urlString ?? "") {
                ShareSheet(items: [u])
            }
        }
        .confirmationDialog("嗅探到的视频", isPresented: $showVideos, titleVisibility: .visible) {
            ForEach(store.sniffedVideos, id: \.self) { src in
                Button(shortName(src)) {
                    store.openFloating(urlString: src, title: store.activeTab?.title ?? "视频")
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(store.sniffedVideos.isEmpty ? "没嗅探到可直链的视频（blob 加密流不支持）。先点播放再试。" : "点一个弹出小窗，可多选多次开多个小窗同时播。")
        }
    }

    private func shortName(_ s: String) -> String {
        let host = URL(string: s)?.host ?? s
        return "\(host) · \(s.suffix(28))"
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            // Safari 式胶囊地址栏
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                if editingAddress {
                    TextField("搜索或输入网址", text: $addressText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.webSearch)
                        .focused($addressFocused)
                        .onSubmit {
                            store.navigate(addressText)
                            editingAddress = false
                        }
                    Button("取消") { editingAddress = false }
                        .font(.subheadline)
                } else {
                    Text(displayHost)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            addressText = store.activeTab?.urlString ?? ""
                            editingAddress = true
                            addressFocused = true
                        }
                    Button {
                        store.collectVideos { showVideos = true }
                    } label: {
                        Image(systemName: "play.rectangle.on.rectangle")
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color(.secondarySystemBackground))
            .clipShape(Capsule())
            .padding(.horizontal, 16)

            // Safari 式底部工具栏
            HStack {
                toolbarButton("chevron.left", disabled: !store.canGoBack) { store.goBack() }
                Spacer()
                toolbarButton("chevron.right", disabled: !store.canGoForward) { store.goForward() }
                Spacer()
                toolbarButton("square.and.arrow.up") { showShare = true }
                Spacer()
                toolbarButton("book") { showLibrary = true }
                Spacer()
                toolbarButton("puzzlepiece.extension") { showScripts = true }
                Spacer()
                toolbarButton("square.on.square") { showTabs = true }
            }
            .padding(.horizontal, 28).padding(.bottom, 4)
        }
        .padding(.top, 8)
        .background(.ultraThinMaterial)
    }

    private var displayHost: String {
        guard let s = store.activeTab?.urlString, let u = URL(string: s) else { return "搜索或输入网址" }
        return u.host ?? s
    }

    private func toolbarButton(_ icon: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 20))
        }
        .disabled(disabled)
        .opacity(disabled ? 0.3 : 1)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct TabsGridView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
                    ForEach(store.tabs) { tab in
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack(alignment: .topTrailing) {
                                RoundedRectangle(cornerRadius: 14)
                                    .fill(Color(.secondarySystemBackground))
                                    .frame(height: 170)
                                    .overlay {
                                        VStack(spacing: 8) {
                                            Image(systemName: "globe").font(.largeTitle).foregroundStyle(.secondary)
                                            Text(URL(string: tab.urlString)?.host ?? tab.urlString)
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }.padding(8)
                                    }
                                    .overlay(RoundedRectangle(cornerRadius: 14)
                                        .stroke(tab.id == store.activeTabID ? Color.blue : Color.clear, lineWidth: 3))
                                Button { store.closeTab(tab.id) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .background(Circle().fill(.white))
                                }.padding(6)
                            }
                            Text(tab.title).font(.subheadline).lineLimit(1)
                        }
                        .onTapGesture { store.selectTab(tab.id); dismiss() }
                    }
                }.padding()
            }
            .navigationTitle("标签页")
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button { store.newTab(); dismiss() } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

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
