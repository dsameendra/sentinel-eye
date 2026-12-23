// Feeds the toolbar bell and the Dock badge from `BellModel` (AC-510, AC-515).

import AppKit
import Foundation
import Observation
import SentinelCore

@MainActor
@Observable
final class BellCenter {
    private(set) var snapshot: BellSnapshot?

    @ObservationIgnored private unowned let features: ShellFeatures
    @ObservationIgnored private let model: BellModel
    @ObservationIgnored private var isClosed: Bool { features.bell !== self }

    init(context: AppContext, features: ShellFeatures, principal: AppPrincipal, accountID: String) {
        self.features = features
        model = BellModel(principal: principal, accountID: accountID, store: AppPreferences.shared) { [weak context] query in
            guard let context else { throw CancellationError() }
            return try await context.decode([EventDTO].self, from: .timelineEvents, query: query)
        }
    }

    func refresh() async {
        await model.refresh(cameras: features.allCameras, now: Date())
        await publish()
    }

    /// The popover opening: clears the dot and the badge.
    func open() async {
        await model.open(cameras: features.allCameras, now: Date())
        await publish()
    }

    private func publish() async {
        let next = await model.snapshot
        // An answer for an account that has since signed out must not put its badge back.
        guard !isClosed else { return }
        if next != snapshot { snapshot = next }
        NSApp.dockTile.badgeLabel = next.dockBadge
    }
}
