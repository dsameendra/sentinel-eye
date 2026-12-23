// What the signed-in account's screens share and what keeps running while their views are gone: the cameras, the
// recorder's UTC offset, the bell (with the Dock badge), the exports tray and the events list. A viewer gets none of
// it, so nothing is ever asked on a viewer's behalf (F-111).

import AppKit
import Foundation
import Observation
import SentinelCore

@MainActor
@Observable
final class ShellFeatures {
    private struct Account: Equatable {
        let id: String
        let role: UserRole
        let userID: Int?
    }

    @ObservationIgnored private unowned let context: AppContext
    @ObservationIgnored private var account: Account?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    private(set) var userID: Int?
    /// Every channel in the settings, enabled or not.
    private(set) var allCameras: [ChannelDTO] = []
    /// The enabled ones in `display.order`.
    private(set) var cameras: [ChannelDTO] = []
    /// Tells "no camera is enabled" apart from "not read yet".
    private(set) var hasReadCameras = false
    /// Nil until the recorder has told; never guessed.
    private(set) var recorderOffsetMinutes: Int?
    private(set) var events: EventsModel?
    private(set) var bell: BellCenter?
    private(set) var exports: ExportsCenter?

    init(context: AppContext) {
        self.context = context
    }

    /// Called whenever the shell opens; the same account again keeps what it has.
    func open(_ me: MeDTO) {
        let principal = AppPrincipal.from(me: me)
        let next = Account(id: BellText.accountID(for: me), role: principal.role, userID: me.user?.id)
        guard next != account else { return }
        close()
        account = next
        userID = next.userID
        guard principal.isOperatorOrHigher else { return }

        let cached = AppPreferences.shared.recorderUtcOffsetCache
        recorderOffsetMinutes = try? cached?.displayOffsetMinutes(at: Date())
        events = EventsModel(context: context, features: self)
        let bell = BellCenter(context: context, features: self, principal: principal, accountID: next.id)
        let exports = ExportsCenter(context: context, features: self)
        self.bell = bell
        self.exports = exports

        tasks = [
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshContext()
                    // Keep asking until the recorder has said; after that the screens ask when they open.
                    if self?.recorderOffsetMinutes != nil, self?.cameras.isEmpty == false { return }
                    try? await Task.sleep(for: .seconds(5))
                }
            },
            // The bell's cadence is the web's: Live lights its dot on a 4 s event poll (F-061, bar.js:97-113).
            // It runs with the window closed, because the Dock badge is still on screen.
            Task { [weak self] in
                // The list names cameras, so read them before the first answer is turned into rows.
                await self?.refreshContext()
                while !Task.isCancelled {
                    if self?.mayPoll == true { await bell.refresh() }
                    try? await Task.sleep(for: .seconds(4))
                }
            },
            Task { await exports.run() },
        ]
    }

    func close() {
        tasks.forEach { $0.cancel() }
        tasks = []
        account = nil
        userID = nil
        events = nil
        bell = nil
        exports = nil
        allCameras = []
        cameras = []
        hasReadCameras = false
        recorderOffsetMinutes = nil
        NSApp?.dockTile.badgeLabel = nil
    }

    var mayPoll: Bool {
        context.isShellOpen && !context.isRestarting
    }

    /// Reads the cameras and the recorder's offset again; keeps what it had when the server can't say.
    func refreshContext() async {
        guard mayPoll, let account else { return }
        if let settings = try? await context.decode(CameraListDTO.self, from: .settingsGet), account == self.account {
            allCameras = settings.channels
            let ordered = EventsFilter.orderedCameras(settings.channels, order: settings.display.order ?? [])
            if ordered != cameras { cameras = ordered }
            hasReadCameras = true
        }
        if let clock = try? await context.decode(RecorderClockDTO.self, from: .timelineTz), account == self.account,
           let offset = clock.offsetMinutes, TimeFormat.isValidOffset(minutes: offset)
        {
            if offset != recorderOffsetMinutes { recorderOffsetMinutes = offset }
            AppPreferences.shared.recorderUtcOffsetCache = RecorderOffsetCache(offsetMinutes: offset, fetchedAt: Date())
        }
    }
}
