import SwiftUI
import AVFoundation

// MARK: - 悬浮小窗（拖动/缩放走 transform，松手才写回模型，避免每帧布局与重绘）
struct FloatingPlayerView: View {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    // 拖动/拉伸/捏合的瞬时状态只存本地 @State，不写 @Published 模型
    @State private var dragOffset: CGSize = .zero
    @State private var resizeDelta: CGSize = .zero
    @State private var pinchScale: CGFloat = 1
    @State private var showFullscreen = false

    private var baseWidth: CGFloat { window.isMinimized ? 220 : window.size.width }
    // 拉伸时不改 frame（避免 AVPlayerLayer 每帧重新布局），只做 scaleEffect 变换
    private var resizeScaleX: CGFloat {
        guard !window.isMinimized, baseWidth > 0 else { return 1 }
        return max(140, baseWidth + resizeDelta.width) / baseWidth
    }
    private var resizeScaleY: CGFloat {
        guard !window.isMinimized, window.size.height > 0 else { return 1 }
        return max(80, window.size.height + resizeDelta.height) / window.size.height
    }

    var body: some View {
        VStack(spacing: 0) {
            // Equatable 子视图：拖动状态变化时标题栏/视频区不重绘
            FloatingTitleBar(window: window, dragOffset: $dragOffset,
                             showFullscreen: $showFullscreen)
                .equatable()
            if !window.isMinimized {
                FloatingVideoArea(window: window, resizeDelta: $resizeDelta,
                                  pinchScale: $pinchScale, showFullscreen: $showFullscreen)
                    .equatable()
            }
        }
        .frame(width: baseWidth)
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
        // 自由拉宽高：以左上角为锚点变换，右下角跟手；捏合以中心变换
        .scaleEffect(x: resizeScaleX, y: resizeScaleY, anchor: .topLeading)
        .scaleEffect(pinchScale)
        .animation(nil, value: dragOffset)
        .animation(nil, value: resizeDelta)
        .animation(nil, value: pinchScale)
        // position 只放已提交的位置；拖动中只改 offset（纯 transform，不触发布局）
        .position(window.position)
        .offset(dragOffset)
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

    static func == (lhs: FloatingTitleBar, rhs: FloatingTitleBar) -> Bool {
        lhs.window.id == rhs.window.id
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
                    .onChanged { dragOffset = $0.translation }
                    .onEnded { v in
                        // 松手才写回模型位置，并与 offset 清零同帧完成，无跳变
                        withTransaction(Transaction(animation: nil)) {
                            window.position.x += v.translation.width
                            window.position.y += v.translation.height
                            dragOffset = .zero
                        }
                        store.bringToFront(window.id)
                    }
            )
            Button { showFullscreen = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.white)
            }
            Button { window.isMinimized.toggle() } label: {
                Image(systemName: window.isMinimized ? "chevron.up" : "minus").foregroundStyle(.white)
            }
            Button { store.closeFloating(window.id) } label: {
                Image(systemName: "xmark").foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(Color.black.opacity(0.85))
    }
}

// MARK: - 视频区（frame 固定为已提交尺寸，缩放/拉伸只改外层 transform）
private struct FloatingVideoArea: View, Equatable {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    @Binding var resizeDelta: CGSize
    @Binding var pinchScale: CGFloat
    @Binding var showFullscreen: Bool
    @State private var playerLayer: AVPlayerLayer?

    static func == (lhs: FloatingVideoArea, rhs: FloatingVideoArea) -> Bool {
        lhs.window.id == rhs.window.id
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            PlayerLayerView(player: window.player, gravity: window.aspectMode.gravity) { layer in
                DispatchQueue.main.async {
                    if playerLayer !== layer { playerLayer = layer }
                }
            }
            .frame(width: window.size.width, height: window.size.height)
            .background(Color.black)
            .clipped()
            .onTapGesture { store.bringToFront(window.id) }
            // 双指捏合缩放小窗：变换中只改 pinchScale，松手写回 size
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { pinchScale = min(2.5, max(0.4, $0)) }
                    .onEnded { scale in
                        let s = min(2.5, max(0.4, scale))
                        withTransaction(Transaction(animation: nil)) {
                            window.size.width = max(140, window.size.width * s)
                            window.size.height = max(80, window.size.height * s)
                            pinchScale = 1
                        }
                    }
            )

            if let err = window.errorMessage {
                Text(err)
                    .font(.caption).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(10)
                    .frame(width: window.size.width, height: window.size.height)
                    .background(Color.black.opacity(0.75))
            } else if !window.isReady {
                ProgressView().tint(.white)
                    .frame(width: window.size.width, height: window.size.height)
            }

            HStack(spacing: 14) {
                Button { window.togglePlay() } label: {
                    Image(systemName: window.isPlaying ? "pause.fill" : "play.fill")
                }
                Button { window.toggleMute() } label: {
                    Image(systemName: window.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                Button { window.cycleRate() } label: {
                    Text(window.rateLabel)
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button { window.aspectMode = window.aspectMode.next } label: {
                    Text(window.aspectMode.rawValue)
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button { showFullscreen = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                Button {
                    if let l = playerLayer { PiPManager.shared.start(layer: l) }
                } label: { Image(systemName: "pip.enter") }
                Spacer()
                // 右下角拖动：自由拉宽高不锁比例；变换中只改 resizeDelta，松手写回 size
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .padding(8)
                    .background(Color.white.opacity(0.2), in: Circle())
                    .contentShape(Circle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { resizeDelta = $0.translation }
                            .onEnded { v in
                                withTransaction(Transaction(animation: nil)) {
                                    window.size.width = max(140, window.size.width + v.translation.width)
                                    window.size.height = max(80, window.size.height + v.translation.height)
                                    resizeDelta = .zero
                                }
                            }
                    )
            }
            .foregroundStyle(.white)
            .padding(8)
            .frame(width: window.size.width)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
        }
        .frame(width: window.size.width, height: window.size.height)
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
    @State private var playerLayer: AVPlayerLayer?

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
                            .onChanged { scale = min(6, max(0.5, lastScale * $0)) }
                            .onEnded { _ in lastScale = scale }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 5)
                            .onChanged { v in
                                offset = CGSize(width: lastOffset.width + v.translation.width,
                                                height: lastOffset.height + v.translation.height)
                            }
                            .onEnded { _ in lastOffset = offset }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
                        }
                    }
                    .onTapGesture { withAnimation { showControls.toggle() } }
            }
            .ignoresSafeArea()

            if let err = window.errorMessage {
                Text(err).font(.subheadline).foregroundStyle(.white)
                    .multilineTextAlignment(.center).padding()
            } else if !window.isReady {
                ProgressView().tint(.white)
            }

            if showControls {
                FullscreenControls(window: window, playerLayer: playerLayer) { dismiss() }
                    .equatable()
                    .transition(.opacity)
            }
        }
        .statusBarHidden(true)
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
            HStack(spacing: 22) {
                Button { window.togglePlay() } label: {
                    Image(systemName: window.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                }
                Button { window.toggleMute() } label: {
                    Image(systemName: window.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.title3)
                }
                Button { window.cycleRate() } label: {
                    Text(window.rateLabel).font(.subheadline.bold())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button { window.aspectMode = window.aspectMode.next } label: {
                    Text(window.aspectMode.rawValue).font(.subheadline.bold())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.white.opacity(0.25), in: Capsule())
                }
                Button {
                    if let l = playerLayer { PiPManager.shared.start(layer: l) }
                } label: { Image(systemName: "pip.enter").font(.title3) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(.ultraThinMaterial, in: Capsule())
            Text("双指缩放画面 · 拖动平移 · 双击还原")
                .font(.caption2).foregroundStyle(.white.opacity(0.7))
                .padding(.top, 8)
        }
        .padding()
    }
}
