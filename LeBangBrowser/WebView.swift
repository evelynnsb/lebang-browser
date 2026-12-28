import SwiftUI
import WebKit
import AVFoundation
import AVKit

struct WebViewContainer: UIViewRepresentable {
    @EnvironmentObject var store: BrowserStore
    let tab: BrowserTab
    func makeUIView(context: Context) -> WKWebView {
        let w = store.webView(for: tab)
        // 网页在系统安全区内排版（根视图不忽略安全区）：顶部在状态栏下方，
        // 页面（含 fixed 顶栏）不与时间/信号重叠；底部由 safeAreaInset 预留底栏空间。
        // 禁止系统自动加 inset，上下恒为 0，避免白边/双重偏移与页尾大片空白
        // （BrowserStore 旧版设的底部 66 是悬浮底栏时代的留位，现已不需要）。
        w.scrollView.contentInsetAdjustmentBehavior = .never
        w.scrollView.contentInset.top = 0
        w.scrollView.contentInset.bottom = 0
        w.scrollView.verticalScrollIndicatorInsets.top = 0
        w.scrollView.verticalScrollIndicatorInsets.bottom = 0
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
