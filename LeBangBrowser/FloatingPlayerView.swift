import SwiftUI
import AVFoundation

// MARK: - 悬浮小窗（拖动/缩放走 transform，松手才写回模型，避免每帧布局与重绘）
struct FloatingPlayerView: View {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    // 拖动/拉伸/捏合的瞬时状态只存本地 @State，不写 @Published 模型
    @State private var dragOffset: CGSize = .zero
    @State private var resizeDelta: CGSize = .zero
    @State private var showFullscreen = false
    // 控制栏显隐（每窗独立）：播放中无操作 2 秒自动隐藏，轻点视频切换
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?

    /// 标题栏原占位高度：视频铺满整窗后并入视频高度，窗口总尺寸不变、显隐不跳动
    static let titleBarHeight: CGFloat = 38

    private var baseWidth: CGFloat { window.isMinimized ? 220 : window.size.width }
    private var totalHeight: CGFloat {
        window.isMinimized ? Self.titleBarHeight : window.size.height + Self.titleBarHeight
    }
    // 拉伸时不改 frame（避免 AVPlayerLayer 每帧重新布局），只做 scaleEffect 变换
    private var resizeScaleX: CGFloat {
        guard !window.isMinimized, baseWidth > 0 else { return 1 }
        return max(140, baseWidth + resizeDelta.width) / baseWidth
    }
    private var resizeScaleY: CGFloat {
        guard !window.isMinimized, totalHeight > 0 else { return 1 }
        return max(80 + Self.titleBarHeight, totalHeight + resizeDelta.height) / totalHeight
    }

    // MARK: 控制栏自动隐藏
    private func scheduleHide() {
        hideTask?.cancel()
        guard window.isPlaying, !window.isMinimized else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            // 暂停/拖进度中不隐藏（拖窗/改尺寸/捏合开始时已取消本任务，结束才重新计时）
            guard window.isPlaying, !window.isMinimized, !window.isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
        }
    }

    /// 交互开始（拖窗/改尺寸/捏合/拖进度）：显示并取消计时；结束：重新计时 2 秒
    private func interactionChanged(_ active: Bool) {
        if active {
            hideTask?.cancel()
            if !showControls {
                withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
            }
        } else {
            if !showControls { showControls = true }
            scheduleHide()
        }
    }

    /// 轻点视频区：切换显隐；显示后 2 秒无操作再隐藏
    private func toggleControls() {
        if showControls {
            hideTask?.cancel()
            withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
            scheduleHide()
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            if !window.isMinimized {
                // 视频铺满整个小窗；标题栏/进度/工具栏悬浮覆盖，显隐不改变尺寸
                FloatingVideoArea(window: window, dragOffset: $dragOffset,
                                  resizeDelta: $resizeDelta, showFullscreen: $showFullscreen,
                                  videoHeight: totalHeight, showControls: showControls,
                                  onTapVideo: { toggleControls() },
                                  onInteraction: { interactionChanged($0) })
                    .equatable()
            }
            // Equatable 子视图：拖动状态变化时标题栏不重绘（显隐变化靠 == 里的 showControls 触发）
            FloatingTitleBar(window: window, dragOffset: $dragOffset,
                             showFullscreen: $showFullscreen,
                             showControls: window.isMinimized || showControls,
                             onInteraction: { interactionChanged($0) })
                .equatable()
                .opacity(window.isMinimized || showControls ? 1 : 0)
                .allowsHitTesting(window.isMinimized || showControls)
                .animation(.easeInOut(duration: 0.25), value: showControls)
        }
        .frame(width: baseWidth, height: totalHeight)
        // 阴影挂在静态背景形状上（简单圆角路径），不再按整窗含视频的 alpha 实时计算
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.black.opacity(0.9))
                .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 4)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        // 自由拉宽高：以左上角为锚点变换，右下角跟手（窗内捏合改为缩放画面，不改窗尺寸）
        .scaleEffect(x: resizeScaleX, y: resizeScaleY, anchor: .topLeading)
        .animation(nil, value: dragOffset)
        .animation(nil, value: resizeDelta)
        // position 只放已提交的位置；拖动中只改 offset（纯 transform，不触发布局）
        .position(window.position)
        .offset(dragOffset)
        .onAppear { window.controlsVisible = showControls; scheduleHide() }
        .onChange(of: showControls) { _, visible in
            window.controlsVisible = visible
            if visible { window.updateTimes() }
        }
        .onDisappear { hideTask?.cancel() }
        .onChange(of: window.errorMessage) { _, err in
            if err != nil { hideTask?.cancel(); showControls = true }
        }
        .onChange(of: window.isPlaying) { _, playing in
            // 暂停保持显示；恢复播放重新计时
            if playing { scheduleHide() } else {
                hideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
            }
        }
        .onChange(of: window.isMinimized) { _, minimized in
            if minimized {
                hideTask?.cancel()
                showControls = true
            } else {
                scheduleHide()
            }
        }
        .onChange(of: showFullscreen) { _, fullscreen in
            // 从全屏返回小窗：控制栏先显示，2 秒无操作再隐藏
            if !fullscreen {
                showControls = true
                scheduleHide()
            }
        }
        .fullScreenCover(isPresented: $showFullscreen) {
            FullscreenPlayerView(window: window)
        }
    }
}

// MARK: - 标题栏（拖动区与按钮分离，minimumDistance 0 不吞按钮点击）
private struct FloatingTitleBar: View, Equatable {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    @Binding var dragOffset: CGSize
    @Binding var showFullscreen: Bool
    var showControls: Bool
    var onInteraction: (Bool) -> Void

    static func == (lhs: FloatingTitleBar, rhs: FloatingTitleBar) -> Bool {
        lhs.window.id == rhs.window.id && lhs.showControls == rhs.showControls
            && lhs.window.isMinimized == rhs.window.isMinimized
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "play.rectangle.fill").foregroundStyle(.white)
                Text(window.title).font(.caption).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { v in
                        onInteraction(true)
                        dragOffset = v.translation
                    }
                    .onEnded { v in
                        // 松手才写回模型位置，并与 offset 清零同帧完成，无跳变
                        window.userAdjusted = true
                        withTransaction(Transaction(animation: nil)) {
                            window.position.x += v.translation.width
                            window.position.y += v.translation.height
                            dragOffset = .zero
                        }
                        store.bringToFront(window.id)
                        onInteraction(false)
                    }
            )
            Button { showFullscreen = true; onInteraction(false) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.white)
            }
            Button { window.isMinimized.toggle(); onInteraction(false) } label: {
                Image(systemName: window.isMinimized ? "chevron.up" : "minus").foregroundStyle(.white)
            }
            Button { store.closeFloating(window.id) } label: {
                Image(systemName: "xmark").foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: FloatingPlayerView.titleBarHeight)
        // 悬浮覆盖在视频顶部：最小化时实底，正常时上黑下透渐变
        .background(
            LinearGradient(
                colors: window.isMinimized
                    ? [Color.black.opacity(0.9), Color.black.opacity(0.9)]
                    : [Color.black.opacity(0.85), Color.black.opacity(0.45), .clear],
                startPoint: .top, endPoint: .bottom)
        )
    }
}

// MARK: - 视频区（frame 固定为已提交尺寸，缩放/拉伸只改外层 transform）
private struct FloatingVideoArea: View, Equatable {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    @Binding var dragOffset: CGSize
    @Binding var resizeDelta: CGSize
    @Binding var showFullscreen: Bool
    var videoHeight: CGFloat
    var showControls: Bool
    var onTapVideo: () -> Void
    var onInteraction: (Bool) -> Void
    @State private var playerLayer: AVPlayerLayer?
    // 窗内画面缩放（每窗独立，关窗随视图销毁清除；全屏为独立状态互不影响）
    @State private var zoomScale: CGFloat = 1
    @State private var lastZoom: CGFloat = 1
    @State private var panOffset: CGSize = .zero
    @State private var lastPan: CGSize = .zero
    @State private var isPinching = false
    // 单指拖动模式：0 未定 1 移窗（1x） 2 平移画面（放大后） 3 被捏合打断作废
    @State private var dragMode = 0

    /// 平移钳制：放大后画面边缘不露黑边（按窗口框计算）
    private func clampedPan(_ pan: CGSize, scale: CGFloat) -> CGSize {
        let maxX = max(0, (window.size.width * scale - window.size.width) / 2)
        let maxY = max(0, (videoHeight * scale - videoHeight) / 2)
        return CGSize(width: min(maxX, max(-maxX, pan.width)),
                      height: min(maxY, max(-maxY, pan.height)))
    }

    private func resetZoom() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            zoomScale = 1; panOffset = .zero
        }
        lastZoom = 1; lastPan = .zero
    }

    static func == (lhs: FloatingVideoArea, rhs: FloatingVideoArea) -> Bool {
        lhs.window.id == rhs.window.id && lhs.showControls == rhs.showControls
            && lhs.videoHeight == rhs.videoHeight
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // 窗内缩放：只变换画面（scaleEffect/offset），窗口尺寸位置不变、比例不变形
            PlayerLayerView(player: window.player, gravity: window.aspectMode.gravity) { layer in
                DispatchQueue.main.async {
                    if playerLayer !== layer { playerLayer = layer }
                }
            }
            .frame(width: window.size.width, height: videoHeight)
            .scaleEffect(zoomScale)
            .offset(panOffset)
            .animation(nil, value: zoomScale)
            .animation(nil, value: panOffset)
            .frame(width: window.size.width, height: videoHeight)
            .background(Color.black)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { resetZoom() }
            .onTapGesture {
                store.bringToFront(window.id)
                onTapVideo()
            }
            // 双指捏合：以双指中心为锚点缩放画面 0.85x–5x，松手小于 1x 回弹到 1x
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        if !isPinching { onInteraction(true) }
                        isPinching = true
                        if dragMode == 1 { dragOffset = .zero }
                        if dragMode != 0 { dragMode = 3 }
                        let newScale = min(5, max(0.85, lastZoom * v.magnification))
                        // 锚点相对画面中心；保持锚点下的内容点不动
                        let ax = (v.startAnchor.x - 0.5) * window.size.width
                        let ay = (v.startAnchor.y - 0.5) * videoHeight
                        let px = (ax - lastPan.width) / lastZoom
                        let py = (ay - lastPan.height) / lastZoom
                        zoomScale = newScale
                        panOffset = clampedPan(
                            CGSize(width: ax - px * newScale, height: ay - py * newScale),
                            scale: newScale)
                    }
                    .onEnded { _ in
                        isPinching = false
                        onInteraction(false)
                        if zoomScale < 1 {
                            resetZoom()
                        } else {
                            lastZoom = zoomScale
                            panOffset = clampedPan(panOffset, scale: zoomScale)
                            lastPan = panOffset
                        }
                    }
            )
            // 单指拖动：放大后平移画面；1x 时移动小窗
            .simultaneousGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { v in
                        if isPinching {
                            if dragMode == 1 { dragOffset = .zero }
                            dragMode = 3
                            return
                        }
                        if dragMode == 0 {
                            dragMode = zoomScale > 1.01 ? 2 : 1
                            store.bringToFront(window.id)
                            onInteraction(true)
                        }
                        if dragMode == 1 {
                            dragOffset = v.translation
                        } else if dragMode == 2 {
                            panOffset = clampedPan(
                                CGSize(width: lastPan.width + v.translation.width,
                                       height: lastPan.height + v.translation.height),
                                scale: zoomScale)
                        }
                    }
                    .onEnded { v in
                        if dragMode == 1 {
                            window.userAdjusted = true
                            withTransaction(Transaction(animation: nil)) {
                                window.position.x += v.translation.width
                                window.position.y += v.translation.height
                                dragOffset = .zero
                            }
                        } else if dragMode == 2 {
                            lastPan = panOffset
                        }
                        if dragMode == 1 || dragMode == 2 { onInteraction(false) }
                        dragMode = 0
                    }
            )

            if let err = window.errorMessage {
                Text(err)
                    .font(.caption).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(10)
                    .frame(width: window.size.width, height: videoHeight)
                    .background(Color.black.opacity(0.75))
                    .allowsHitTesting(false)
            } else if !window.isReady {
                // 加载圈随控制栏显隐：隐藏时小窗只剩纯视频画面
                ProgressView().tint(.white)
                    .frame(width: window.size.width, height: videoHeight)
                    .opacity(showControls ? 1 : 0)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 2) {
                PlaybackProgressBar(window: window,
                                    showTimes: window.size.width >= 220,
                                    onScrubbingChanged: { onInteraction($0) })
                HStack(spacing: 14) {
                Button { window.togglePlay(); onInteraction(false) } label: {
                    Image(systemName: window.isPlaying ? "pause.fill" : "play.fill")
                }
                Button { window.toggleMute(); onInteraction(false) } label: {
                    Image(systemName: window.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                Button { window.cycleRate(); onInteraction(false) } label: {
                    Text(window.rateLabel)
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button { window.aspectMode = window.aspectMode.next; onInteraction(false) } label: {
                    Text(window.aspectMode.rawValue)
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button { showFullscreen = true; onInteraction(false) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                Button {
                    if let l = playerLayer { PiPManager.shared.start(layer: l) }
                    onInteraction(false)
                } label: { Image(systemName: "pip.enter") }
                Spacer()
                // 右下角拖动：自由拉宽高不锁比例；变换中只改 resizeDelta，松手写回 size
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .padding(8)
                    .background(Color.white.opacity(0.2), in: Circle())
                    .contentShape(Circle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { v in
                                onInteraction(true)
                                resizeDelta = v.translation
                            }
                            .onEnded { v in
                                window.userAdjusted = true
                                withTransaction(Transaction(animation: nil)) {
                                    window.size.width = max(140, window.size.width + v.translation.width)
                                    window.size.height = max(80, window.size.height + v.translation.height)
                                    resizeDelta = .zero
                                }
                                // 窗口尺寸变了，放大状态下重新钳制平移
                                panOffset = clampedPan(panOffset, scale: zoomScale)
                                lastPan = panOffset
                                onInteraction(false)
                            }
                    )
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.top, 14).padding(.bottom, 6)
            .frame(width: window.size.width)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            .opacity(showControls ? 1 : 0)
            .allowsHitTesting(showControls)
            .animation(.easeInOut(duration: 0.25), value: showControls)
        }
        .frame(width: window.size.width, height: videoHeight)
    }
}

// MARK: - 进度条（小窗/全屏共用）：已播+缓冲+拖柄，可拖动/点按 seek，直播显示标记
private struct PlaybackProgressBar: View {
    @ObservedObject var window: FloatingWindow
    var showTimes: Bool = true
    var onScrubbingChanged: ((Bool) -> Void)? = nil
    @State private var scrubFraction: Double? = nil
    @State private var livePulse = false

    private var duration: Double { window.duration }
    private var displayTime: Double {
        if let f = scrubFraction, duration > 0 { return f * duration }
        return window.currentTime
    }
    private var playedFraction: Double {
        if window.isLive { return 1 }
        if let f = scrubFraction { return f }
        guard duration > 0 else { return 0 }
        return min(1, max(0, window.currentTime / duration))
    }
    private var bufferedFraction: Double {
        guard duration > 0 else { return window.isLive ? 1 : 0 }
        return min(1, max(0, window.bufferedEnd / duration))
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.25))
                        .frame(height: 4)
                    Capsule().fill(Color.white.opacity(0.45))
                        .frame(width: w * bufferedFraction, height: 4)
                    Capsule().fill(window.isLive ? Color.red : Color.white)
                        .frame(width: w * playedFraction, height: 4)
                        .opacity(window.isLive && livePulse ? 0.45 : 1)
                    if !window.isLive {
                        Circle().fill(Color.white)
                            .frame(width: scrubFraction != nil ? 16 : 12,
                                   height: scrubFraction != nil ? 16 : 12)
                            .shadow(color: .black.opacity(0.4), radius: 2)
                            .offset(x: min(max(0, w * playedFraction - 6), w - 12))
                    }
                    if let f = scrubFraction, duration > 0 {
                        Text(Self.formatTime(f * duration))
                            .font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .offset(x: min(max(0, w * f - 22), max(0, w - 44)), y: -22)
                    }
                }
                .frame(width: w, height: 24)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard !window.isLive, duration > 0 else { return }
                            if scrubFraction == nil { onScrubbingChanged?(true) }
                            window.isScrubbing = true
                            scrubFraction = min(1, max(0, v.location.x / w))
                        }
                        .onEnded { v in
                            guard !window.isLive, duration > 0 else {
                                scrubFraction = nil; window.isScrubbing = false; return
                            }
                            let f = min(1, max(0, v.location.x / w))
                            scrubFraction = nil
                            window.isScrubbing = false
                            window.seek(to: f * duration)
                            onScrubbingChanged?(false)
                        }
                )
            }
            .frame(height: 24)
            if showTimes {
                HStack(spacing: 6) {
                    if window.isLive {
                        Text("直播")
                            .font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.red, in: Capsule())
                        Text(Self.formatTime(window.currentTime))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.85))
                        Spacer(minLength: 0)
                    } else {
                        Text(Self.formatTime(displayTime))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white)
                        Spacer()
                        Text(Self.formatTime(duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
        }
        .onAppear {
            if window.isLive {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    livePulse = true
                }
            }
        }
        .onChange(of: window.isLive) { _, live in
            if live {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    livePulse = true
                }
            } else {
                livePulse = false
            }
        }
    }
}

// MARK: - 全屏播放：双指缩放画面、拖动平移、双击还原、比例切换
struct FullscreenPlayerView: View {
    @ObservedObject var window: FloatingWindow
    @Environment(\.dismiss) var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var playerLayer: AVPlayerLayer?

    private func scheduleHide() {
        hideTask?.cancel()
        guard window.isPlaying else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            guard window.isPlaying, !window.isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
        }
    }

    private func interactionChanged(_ active: Bool) {
        if active {
            hideTask?.cancel()
            if !showControls {
                withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
            }
        } else {
            if !showControls { showControls = true }
            scheduleHide()
        }
    }

    private func toggleControls() {
        if showControls {
            hideTask?.cancel()
            withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
            scheduleHide()
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                // Equatable 播放面：缩放/平移状态变化时不重绘播放层与控制条毛玻璃
                FullscreenPlayerSurface(window: window, playerLayer: $playerLayer)
                    .equatable()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(scale)
                    .offset(offset)
                    .animation(nil, value: scale)
                    .animation(nil, value: offset)
                    .clipped()
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in
                                interactionChanged(true)
                                scale = min(6, max(0.5, lastScale * v))
                            }
                            .onEnded { _ in
                                lastScale = scale
                                interactionChanged(false)
                            }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 5)
                            .onChanged { v in
                                interactionChanged(true)
                                offset = CGSize(width: lastOffset.width + v.translation.width,
                                                height: lastOffset.height + v.translation.height)
                            }
                            .onEnded { _ in
                                lastOffset = offset
                                interactionChanged(false)
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
                        }
                        interactionChanged(false)
                    }
                    .onTapGesture { toggleControls() }
            }
            .ignoresSafeArea()

            if let err = window.errorMessage {
                Text(err).font(.subheadline).foregroundStyle(.white)
                    .multilineTextAlignment(.center).padding()
            } else if !window.isReady {
                ProgressView().tint(.white)
            }

            if showControls {
                FullscreenControls(window: window, playerLayer: playerLayer,
                                   onInteraction: { interactionChanged($0) }) { dismiss() }
                    .equatable()
                    .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .onAppear { scheduleHide() }
        .onDisappear { hideTask?.cancel() }
        .onChange(of: window.errorMessage) { _, err in
            if err != nil { hideTask?.cancel(); showControls = true }
        }
        .onChange(of: window.isPlaying) { _, playing in
            if playing { scheduleHide() } else {
                hideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
            }
        }
    }
}

private struct FullscreenPlayerSurface: View, Equatable {
    @ObservedObject var window: FloatingWindow
    @Binding var playerLayer: AVPlayerLayer?

    static func == (lhs: FullscreenPlayerSurface, rhs: FullscreenPlayerSurface) -> Bool {
        lhs.window.id == rhs.window.id
    }

    var body: some View {
        PlayerLayerView(player: window.player, gravity: window.aspectMode.gravity) { layer in
            DispatchQueue.main.async {
                if playerLayer !== layer { playerLayer = layer }
            }
        }
        .background(Color.black)
    }
}

private struct FullscreenControls: View, Equatable {
    @ObservedObject var window: FloatingWindow
    var playerLayer: AVPlayerLayer?
    var onInteraction: (Bool) -> Void
    var onDismiss: () -> Void

    static func == (lhs: FullscreenControls, rhs: FullscreenControls) -> Bool {
        lhs.window.id == rhs.window.id && lhs.playerLayer === rhs.playerLayer
    }

    var body: some View {
        VStack {
            HStack {
                Text(window.title).font(.subheadline).foregroundStyle(.white).lineLimit(1)
                Spacer()
                Button { onDismiss() } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(Color.white.opacity(0.2), in: Circle())
                }
            }
            Spacer()
            PlaybackProgressBar(window: window, showTimes: true,
                                onScrubbingChanged: { onInteraction($0) })
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            HStack(spacing: 22) {
                Button { window.togglePlay(); onInteraction(false) } label: {
                    Image(systemName: window.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                }
                Button { window.toggleMute(); onInteraction(false) } label: {
                    Image(systemName: window.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.title3)
                }
                Button { window.cycleRate(); onInteraction(false) } label: {
                    Text(window.rateLabel).font(.subheadline.bold())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button { window.aspectMode = window.aspectMode.next; onInteraction(false) } label: {
                    Text(window.aspectMode.rawValue).font(.subheadline.bold())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button {
                    if let l = playerLayer { PiPManager.shared.start(layer: l) }
                    onInteraction(false)
                } label: { Image(systemName: "pip.enter").font(.title3) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(Color.black.opacity(0.55), in: Capsule())
            Text("双指缩放画面 · 拖动平移 · 双击还原")
                .font(.caption2).foregroundStyle(.white.opacity(0.7))
                .padding(.top, 8)
        }
        .padding()
    }
}
