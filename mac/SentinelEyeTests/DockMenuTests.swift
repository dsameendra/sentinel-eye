// U-49: the Dock menu as AppKit gets it, and what a viewer's shell is given. The XCUITests can't reach the Dock.

import AppKit
import SentinelCore
@testable import SentinelEye
import XCTest

@MainActor
final class DockMenuTests: XCTestCase {
    private func makeContext(role: UserRole, shellOpen: Bool = true) -> AppContext {
        let sockets = SocketRegistry()
        let session = SessionStore(keychain: MemoryKeychain(), closeAllSockets: { await sockets.closeAll() })
        let context = AppContext(session: session, router: Router(), sockets: sockets)
        context.router.updatePrincipal(AppPrincipal(role: role, sessionKind: .person))
        context.isShellOpen = shellOpen
        return context
    }

    /// `NSApp.delegate` is SwiftUI's own object, so this is what tells that our delegate is asked at all.
    func testTheApplicationDelegateOffersADockMenu() throws {
        let delegate = try XCTUnwrap(NSApp.delegate)
        XCTAssertTrue(delegate.responds(to: #selector(NSApplicationDelegate.applicationDockMenu(_:))))
    }

    func testNothingToOfferBeforeTheShellIsOpen() {
        XCTAssertNil(DockMenu.make(context: makeContext(role: .admin, shellOpen: false), showMainWindow: {}))
    }

    func testAViewersLockedItemsStayDisabled() throws {
        let menu = try XCTUnwrap(DockMenu.make(context: makeContext(role: .viewer), showMainWindow: {}))
        XCTAssertFalse(menu.autoenablesItems)
        XCTAssertEqual(menu.items.map(\.title), ["Live", "Playback", "Events", "Settings", "New Window"])
        XCTAssertEqual(menu.items.map(\.isEnabled), [true, false, false, true, true])
        XCTAssertEqual(menu.items[2].toolTip, RoleMatrix.lockedToast(for: .events))
    }

    func testAnItemShowsTheWindowAndNavigates() throws {
        let context = makeContext(role: .operatorRole)
        var shown = 0
        let menu = try XCTUnwrap(DockMenu.make(context: context, showMainWindow: { shown += 1 }))
        menu.performActionForItem(at: 2)
        XCTAssertEqual(context.router.currentRoute, .events)
        XCTAssertEqual(shown, 1)
    }

    func testAViewersShellHoldsNoEventBellOrExportState() {
        let context = makeContext(role: .viewer)
        context.features.open(MeDTO(
            authEnabled: true, via: "session", role: "viewer", limited: false,
            user: MeUserDTO(id: 7, username: "v", kind: "person", role: "viewer")
        ))
        XCTAssertNil(context.features.events)
        XCTAssertNil(context.features.bell)
        XCTAssertNil(context.features.exports)
    }

    func testSignOutDropsTheStateAndTheDockBadge() {
        let context = makeContext(role: .operatorRole, shellOpen: false) // closed, so nothing is polled
        context.features.open(MeDTO(
            authEnabled: true, via: "session", role: "operator", limited: false,
            user: MeUserDTO(id: 8, username: "o", kind: "person", role: "operator")
        ))
        XCTAssertNotNil(context.features.bell)
        NSApp.dockTile.badgeLabel = "3"
        context.features.close()
        XCTAssertNil(context.features.bell)
        XCTAssertNil(context.features.exports)
        XCTAssertNil(NSApp.dockTile.badgeLabel)
    }
}
