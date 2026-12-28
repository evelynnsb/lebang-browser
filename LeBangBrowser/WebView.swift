import SwiftUI
import WebKit
import AVFoundation
import AVKit

struct WebViewContainer: UIViewRepresentable {
    @EnvironmentObject var store: BrowserStore
    let tab: BrowserTab
    func makeUIView(context: Context) -> WKWebView {
        let w = store.webView(for: tab)
        // 网页顶部对齐安全区下沿：禁止系统再自动加顶部 inset（会留白边/双重偏移），
        // 顶部 inset 恒为 0，页面（含 fixed 顶栏）从状态栏下方开始，不与时间/信号重叠。
        // 底部 inset 由 BrowserStore 手动设（给悬浮底栏留位），这里不动。
        w.scrollView.contentInsetAdjustmentBehavior = .never
        w.scrollView.contentInset.top = 0
        w.scrollView.verticalScrollIndicatorInsets.top = 0
        // 加载/滚动回弹时露出的是页面协调的系统背景，而不是透明黑
        w.scrollView.isScrollEnabled = true
        w.scrollView.panGestureRecognizer.isEnabled = true
        w.isOpaque = true
        w.backgroundColor = .systemBackground
        w.scrollView.backgroundColor = .systemBackground
        return w
    }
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
        override init(frame: CGRect) {
            super.init(frame: frame)
            // 不透明黑底：拖动时少一层 alpha 合成
            isOpaque = true
            backgroundColor = .black
            playerLayer.backgroundColor = UIColor.black.cgColor
            playerLayer.isOpaque = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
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
