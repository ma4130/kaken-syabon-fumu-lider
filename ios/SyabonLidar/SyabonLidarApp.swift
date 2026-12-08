import SwiftUI

@main
struct SyabonLidarApp: App {
    @StateObject private var tracker = FootTracker()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(tracker)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true   // 映しっぱなし：画面を消さない
                    tracker.start()
                }
        }
    }
}
