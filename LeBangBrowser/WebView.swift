import SwiftUI
import WebKit
import AVFoundation
import AVKit

struct WebViewContainer: UIViewRepresentable {
    @EnvironmentObject var store: BrowserStore
    let tab: BrowserTab
    func makeUIView(context: Context) -> WKWebView { store.webView(for: tab) }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    var onLayer: ((AVPlayerLayer) -> Void)? = nil
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = gravity
        onLayer?(v.playerLayer)
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        if uiView.playerLayer.player !== player { uiView.playerLayer.player = player }
        if uiView.playerLayer.videoGravity != gravity { uiView.playerLayer.videoGravity = gravity }
    }
    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

@MainActor
final class PiPManager: NSObject {
    static let shared = PiPManager()
    private var controller: AVPictureInPictureController?
    func start(layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if controller == nil || controller?.playerLayer !== layer {
            controller = AVPictureInPictureController(playerLayer: layer)
        }
        controller?.startPictureInPicture()
    }
}
