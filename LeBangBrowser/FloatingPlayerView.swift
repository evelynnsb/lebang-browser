import SwiftUI
import AVFoundation

struct FloatingPlayerView: View {
    @EnvironmentObject var store: BrowserStore
    @ObservedObject var window: FloatingWindow
    @State private var dragOffset: CGSize = .zero
    @State private var resizeDelta: CGSize = .zero
    @State private var playerLayer: AVPlayerLayer?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "play.rectangle.fill").foregroundStyle(.white)
                Text(window.title).font(.caption).foregroundStyle(.white).lineLimit(1)
                Spacer()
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
                    PlayerLayerView(player: window.player) { layer in
                        DispatchQueue.main.async { playerLayer = layer }
                    }
                    .frame(width: max(160, window.size.width + resizeDelta.width),
                           height: max(100, window.size.height + resizeDelta.height))
                    .background(Color.black)
                    .onTapGesture { store.bringToFront(window.id) }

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
                        Button {
                            if let l = playerLayer { PiPManager.shared.start(layer: l) }
                        } label: { Image(systemName: "pip.enter") }
                        Spacer()
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .gesture(DragGesture()
                                .onChanged { resizeDelta = $0.translation }
                                .onEnded {
                                    window.size.width = max(160, window.size.width + $0.translation.width)
                                    window.size.height = max(100, window.size.height + $0.translation.height)
                                    resizeDelta = .zero
                                })
                    }
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .frame(width: window.isMinimized ? 220 : max(160, window.size.width + resizeDelta.width))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 12)
        .position(x: window.position.x + dragOffset.width,
                  y: window.position.y + dragOffset.height)
        .onTapGesture { store.bringToFront(window.id) }
    }
}
