// Events: filters, search, results and row actions (AC-501..AC-505, K-008). Preview and CSV export are U-48's.

import SentinelCore
import SwiftUI

struct EventsScreen: View {
    let context: AppContext

    var body: some View {
        Group {
            if let model = context.features.events {
                EventsContent(context: context, features: context.features, model: model)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen.events")
    }
}

private struct EventsContent: View {
    let context: AppContext
    let features: ShellFeatures
    @Bindable var model: EventsModel

    @FocusState private var isSearchFocused: Bool
    @State private var isShowingFilters = false
    @State private var bookmarkToDelete: Int?

    var body: some View {
        GeometryReader { geometry in
            let narrow = EventsLayout.isNarrow(width: geometry.size.width)
            VStack(spacing: 0) {
                header(narrow: narrow)
                Divider()
                HStack(spacing: 0) {
                    if !narrow {
                        EventsFiltersPanel(features: features, model: model, showsRange: false)
                            .frame(width: 220)
                        Divider()
                    }
                    results
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background { shortcuts }
        .sheet(isPresented: $isShowingFilters) { filterSheet }
        .task { await model.appear() }
        .onChange(of: features.cameras) { model.camerasChanged() }
        .onChange(of: features.recorderOffsetMinutes) { model.clockChanged() }
        .alert(
            EventActions.deleteConfirmTitle,
            isPresented: Binding(get: { bookmarkToDelete != nil }, set: { if !$0 { bookmarkToDelete = nil } }),
            presenting: bookmarkToDelete
        ) { bookmarkID in
            Button("Delete", role: .destructive) {
                Task { await model.deleteBookmark(bookmarkID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(EventActions.deleteConfirmMessage)
        }
    }

    // MARK: - Header

    private func header(narrow: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text("Events")
                .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            TextField("Search events…", text: $model.search)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .focused($isSearchFocused)
                .onKeyPress(.escape) {
                    model.search = ""
                    return .handled
                }
                .onExitCommand { model.search = "" }
                .accessibilityIdentifier("events.search")
            Spacer(minLength: 0)
            if narrow {
                Button {
                    isShowingFilters = true
                } label: {
                    let count = model.filter?.activeFilterCount(cameras: features.cameras) ?? 0
                    Label(count > 0 ? "Filters (\(count))" : "Filters", systemImage: "line.3.horizontal.decrease")
                }
                .accessibilityIdentifier("events.filters")
            } else {
                EventsRangeControl(features: features, model: model)
            }
        }
        .padding(DesignTokens.Spacing.md)
    }

    /// `/` and Cmd-F focus the search field; `/` is left alone while it is being typed into.
    private var shortcuts: some View {
        ZStack {
            Button("Search events") { isSearchFocused = true }
                .keyboardShortcut("/", modifiers: [])
                .disabled(isSearchFocused)
            Button("Find") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var filterSheet: some View {
        VStack(spacing: 0) {
            EventsFiltersPanel(features: features, model: model, showsRange: true)
            Divider()
            HStack {
                Spacer()
                Button("Done") { isShowingFilters = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("events.filters.done")
            }
            .padding(DesignTokens.Spacing.md)
        }
        .frame(width: 320, height: 480)
        .background(Color.sentinelGraphitePanel)
    }

    // MARK: - Results

    @ViewBuilder
    private var results: some View {
        let matching = model.matching
        if model.isWaitingForClock {
            message(title: TimeFormat.waitingPlaceholder, detail: nil)
        } else if let state = EventsEmptyState.resolve(
            isSearching: model.isSearching, loaded: model.items.count, matching: matching.count,
            search: model.search, hasMore: model.hasMore
        ) {
            message(title: state.title, detail: state.message)
        } else {
            ScrollView {
                if let offset = features.recorderOffsetMinutes {
                    RecorderZoneTag(instant: Date(), offsetMinutes: offset)
                        .padding(.top, DesignTokens.Spacing.sm)
                }
                if model.showThumbnails {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 220), spacing: DesignTokens.Spacing.sm)],
                        spacing: DesignTokens.Spacing.sm
                    ) {
                        ForEach(matching) { entry in
                            EventCard(
                                item: entry, loader: model.thumbnails, mayDelete: model.mayDelete(entry),
                                offsetMinutes: features.recorderOffsetMinutes,
                                open: { open(entry) }, delete: { bookmarkToDelete = entry.row.bookmarkID }
                            )
                        }
                    }
                    .padding(DesignTokens.Spacing.md)
                } else {
                    LazyVStack(spacing: DesignTokens.Spacing.xs) {
                        ForEach(matching) { entry in
                            EventListRow(
                                item: entry, mayDelete: model.mayDelete(entry),
                                offsetMinutes: features.recorderOffsetMinutes,
                                open: { open(entry) }, delete: { bookmarkToDelete = entry.row.bookmarkID }
                            )
                        }
                    }
                    .padding(DesignTokens.Spacing.md)
                }
                footer(shown: matching.count)
            }
        }
    }

    private func footer(shown: Int) -> some View {
        // Scrolling near the end is what loads the next page.
        VStack(spacing: DesignTokens.Spacing.sm) {
            Text(EventsText.footer(
                shown: shown, loaded: model.items.count, search: model.search, hasMore: model.hasMore
            ))
            .font(.system(size: DesignTokens.Typography.label))
            .foregroundStyle(Color.sentinelTextMuted)
            .accessibilityIdentifier("events.footer")
            if model.hasMore {
                Button(model.isLoadingMore ? "Loading…" : "Load more") { model.loadMore() }
                    .disabled(model.isLoadingMore)
                    .accessibilityIdentifier("events.loadMore")
                    .onScrollVisibilityChange { visible in
                        if visible { model.loadMore() }
                    }
                    // A new button after each page, so one still in view asks for the next.
                    .id(model.items.count)
            }
        }
        .padding(.bottom, DesignTokens.Spacing.md)
    }

    private func message(title: String, detail: String?) -> some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Text(title)
                .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            if let detail {
                Text(detail)
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextMuted)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("events.empty")
    }

    private func open(_ item: EventItem) {
        if let route = item.row.playbackRoute {
            context.router.navigate(to: route)
        }
    }
}
