import SwiftUI
import AVFoundation

@main
struct LeBangBrowserApp: App {
    @StateObject private var store = BrowserStore()
    init() {
        // 多路小窗混音：不打断彼此
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
    }
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(store) }
    }
}
