import SwiftUI

struct PlaybackScreen: View {
    let context: AppContext

    var body: some View {
        PlaceholderScreen(
            title: "Playback",
            symbol: "clock.arrow.circlepath",
            identifier: "screen.playback",
            detail: detail
        )
    }

    private var detail: String? {
        guard case let .playback(cameraID, _) = context.router.currentRoute else { return nil }
        return cameraID.map { "Camera \($0)" }
    }
}
