import SwiftUI
import AVFoundation

struct FloatingPlayerView: View {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    @State private var dragOffset: CGSize = .zero
    @State private var resizeDelta: CGSize = .zero
    @State private var pinchScale: CGFloat = 1
    @State private var playerLayer: AVPlayerLayer?
    @State private var showFullscreen = false

    private var currentWidth: CGFloat {
        let base = window.isMinimized ? 220 : window.size.width + resizeDelta.width
        return max(140, base * pinchScale)
    }
    private var currentHeight: CGFloat {
        max(80, (window.size.height + resizeDelta.height) * pinchScale)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏：拖动移动小窗
            HStack(spacing: 10) {
                Image(systemName: "play.rectangle.fill").foregroundStyle(.white)
                Text(window.title).font(.caption).foregroundStyle(.white).lineLimit(1)
                Spacer()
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
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.black.opacity(0.85))
            .gesture(DragGesture()
                .onChanged { dragOffset = $0.translation }
                .onEnded { window.position.x += $0.translation.width
                           window.position.y += $0.translation.height
                           dragOffset = .zero })

            if !window.isMinimized {
                ZStack(alignment: .bottomTrailing) {
                    PlayerLayerView(player: window.player, gravity: window.aspectMode.gravity) { layer in
                        DispatchQueue.main.async { playerLayer = layer }
                    }
                    .frame(width: currentWidth, height: currentHeight)
                    .background(Color.black)
                    .clipped()
                    .onTapGesture { store.bringToFront(window.id) }
                    // 双指捏合缩放小窗大小
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { pinchScale = min(2.5, max(0.4, $0)) }
                            .onEnded { scale in
                                let s = min(2.5, max(0.4, scale))
                                window.size.width = max(140, window.size.width * s)
                                window.size.height = max(80, window.size.height * s)
                                pinchScale = 1
                            }
                    )

                    if let err = window.errorMessage {
                        Text(err)
                            .font(.caption).foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black.opacity(0.75))
                    } else if !window.isReady {
                        ProgressView().tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                        // 右下角拖动：自由拉宽高，不锁比例
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .padding(6)
                            .background(Color.white.opacity(0.2), in: Circle())
                            .gesture(DragGesture()
                                .onChanged { resizeDelta = $0.translation }
                                .onEnded {
                                    window.size.width = max(140, window.size.width + $0.translation.width)
                                    window.size.height = max(80, window.size.height + $0.translation.height)
                                    resizeDelta = .zero
                                })
                    }
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                }
                .frame(width: currentWidth, height: currentHeight)
            }
        }
        .frame(width: currentWidth)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 12)
        .position(x: window.position.x + dragOffset.width,
                  y: window.position.y + dragOffset.height)
        .onTapGesture { store.bringToFront(window.id) }
        .fullScreenCover(isPresented: $showFullscreen) {
            FullscreenPlayerView(window: window)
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
    @State private var playerLayer: AVPlayerLayer?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                PlayerLayerView(player: window.player, gravity: window.aspectMode.gravity) { layer in
                    DispatchQueue.main.async { playerLayer = layer }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .clipped()
                .gesture(
                    MagnificationGesture()
                        .onChanged { scale = min(6, max(0.5, lastScale * $0)) }
                        .onEnded { _ in lastScale = scale }
                )
                .simultaneousGesture(
                    DragGesture()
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
                VStack {
                    HStack {
                        Text(window.title).font(.subheadline).foregroundStyle(.white).lineLimit(1)
                        Spacer()
                        Button { dismiss() } label: {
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
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
    }
}
