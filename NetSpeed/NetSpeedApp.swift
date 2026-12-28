import SwiftUI

@main
struct NetSpeedApp: App {
    @StateObject private var monitor = NetworkMonitor()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(monitor)
                .onAppear { monitor.start() }
        }
    }
}
