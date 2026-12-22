import SwiftUI

struct LiveScreen: View {
    let context: AppContext

    var body: some View {
        PlaceholderScreen(
            title: "Live",
            symbol: "video.fill",
            identifier: "screen.live",
            detail: detail
        )
    }

    private var detail: String? {
        guard case let .live(cameraID) = context.router.currentRoute else { return nil }
        return cameraID.map { "Camera \($0)" }
    }
}
