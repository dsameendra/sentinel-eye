import SwiftUI

@main
struct SentinelEyeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Sentinel Eye") {
            ZStack {
                Color(red: 0.09, green: 0.095, blue: 0.11)
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Text("Sentinel Eye")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Sentinel Eye — video engine starting…")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .padding(32)
            }
            .frame(minWidth: 640, minHeight: 400)
            .preferredColorScheme(.dark)
        }
    }
}
