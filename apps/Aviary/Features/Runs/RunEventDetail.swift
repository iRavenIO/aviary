import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The window of one row (ruling E28), as a sheet over the trace. Core describes the tabs
/// (`EventDetail`); this view fetches the blobs they name and turns each part into what the
/// design system draws. Everything shown is plain text (ruling E11).
struct RunEventDetail: View {
    let feed: EventFeed
    let eventId: Int
    /// The ids of the rows of the open tab, for Previous and Next.
    let ids: [Int]
    /// Nil until the daemon call of a later task exists.
    let loader: (any EventBlobLoading)?
    let timeZone: TimeZone
    let initialTab: String?
    let onSelect: (Int) -> Void
    let onClose: () -> Void
    @State private var store: EventBlobStore
    @State private var shownTab: String?

    init(
        feed: EventFeed, eventId: Int, ids: [Int], loader: (any EventBlobLoading)?,
        timeZone: TimeZone = .current, initialTab: String? = nil,
        initialStates: [BlobSlot: BlobState] = [:], onSelect: @escaping (Int) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.feed = feed
        self.eventId = eventId
        self.ids = ids
        self.loader = loader
        self.timeZone = timeZone
        self.initialTab = initialTab
        self.onSelect = onSelect
        self.onClose = onClose
        self._store = State(
            initialValue: EventBlobStore(
                runId: feed.runId, loader: loader, initial: initialStates))
    }

    static let loaderMissing = "Requests and long text cannot be loaded in this version."

    private var event: Event? { feed.event(id: eventId) }

    private var position: (index: Int, count: Int)? {
        ids.firstIndex(of: eventId).map { ($0, ids.count) }
    }

    /// What the load task depends on: the event and the tab that is shown.
    private struct LoadKey: Hashable {
        let eventId: Int
        let tab: String?
    }

    var body: some View {
        Group {
            if let event {
                let partner = EventDetail.partner(of: event, in: feed.events)
                let tabs = EventDetail.tabs(for: event, partner: partner, timeZone: timeZone)
                EventDetailWindow(
                    title: EventDetail.title(for: event),
                    position: position.map { "\($0.index + 1) of \($0.count)" },
                    tabs: tabs.map(windowTab), initialTab: shownTab ?? initialTab,
                    onPrevious: neighbour(-1), onNext: neighbour(1), onClose: onClose,
                    onCopy: { RunsFolder.copy($0) },
                    onSelectTab: { shownTab = $0 }
                )
                .id(eventId)
                .task(id: LoadKey(eventId: eventId, tab: shownTab)) {
                    store.keep(eventId: eventId)
                    await store.load(tabs.first { $0.id == shownTab } ?? tabs.first)
                }
            } else {
                EventDetailWindow(
                    title: "Event",
                    tabs: [
                        DetailWindowTab(
                            id: "Details", title: "Details",
                            blocks: [.message(title: nil, missingText)], copyText: "")
                    ], onClose: onClose)
            }
        }
    }

    /// What the window says while the event is not in the feed (owner's request, 6 December
    /// 2026): Aviary deletes no event by itself, so this is the load, a failure to read, or a
    /// run the person deleted; never "no longer kept in memory".
    private var missingText: String {
        if let error = feed.errorText { return error }
        if !feed.hasLoaded { return "Loading the event." }
        return "This event was not found. Its run may have been deleted."
    }

    /// `ids` are in the visible order, newest first (ruling L13): Previous is the row above
    /// (newer), Next the row below (older).
    private func neighbour(_ step: Int) -> (() -> Void)? {
        guard let target = EventRows.neighbour(of: eventId, in: ids, step: step) else {
            return nil
        }
        return { onSelect(target) }
    }

    // MARK: From Core's parts to the window's blocks

    private func windowTab(_ tab: DetailTab) -> DetailWindowTab {
        let blocks = tab.parts.flatMap(blocks)
        let copy = blocks.compactMap { block -> String? in
            switch block {
            case .table(_, let rows): rows.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
            case .json(_, let text), .text(_, let text): text
            case .message, .loading: nil
            }
        }
        return DetailWindowTab(
            id: tab.title, title: tab.title, blocks: blocks,
            copyText: copy.joined(separator: "\n\n"))
    }

    private func blocks(_ part: DetailPart) -> [DetailBlock] {
        switch part {
        case .table(let title, let rows):
            return [
                .table(title: title, rows: rows.map { KeyValueRow(key: $0.key, value: $0.value) })
            ]
        case .text(let title, let text): return [.text(title: title, text: text)]
        case .json(let title, let text): return [.json(title: title, text: text)]
        case .message(let text): return [.message(title: nil, text)]
        case .notCaptured(let title): return [.message(title: title, EventDetail.notCapturedText)]
        case .blob(let title, let slot): return loaded(slot, title: title)
        }
    }

    private func loaded(_ slot: BlobSlot, title: String?) -> [DetailBlock] {
        if !store.canLoad && store.states[slot] == nil {
            return [.message(title: title, Self.loaderMissing)]
        }
        switch store.states[slot] {
        case nil, .loading?: return [.loading]
        case .failed(let text)?: return [.message(title: title, text)]
        case .loaded(let data, let cut)?:
            var out = rendered(slot, title: title)
            if let note = EventDetail.cutNote(
                dataCount: data.count, daemonCut: cut, capturedCut: slot.isCut)
            {
                out.append(.message(title: nil, note))
            }
            return out
        }
    }

    /// Only reads what the store made ready; nothing is parsed or formatted here.
    private func rendered(_ slot: BlobSlot, title: String?) -> [DetailBlock] {
        switch store.renders[slot] {
        case nil: return [.loading]
        case .headers(let rows)?:
            return [
                .table(title: title, rows: rows.map { KeyValueRow(key: $0.key, value: $0.value) })
            ]
        case .plain(let text)?: return [.text(title: title, text: text)]
        case .body(let render)?: return body(render, title: title)
        }
    }

    private func body(_ render: BodyRender, title: String?) -> [DetailBlock] {
        switch render {
        case .json(let text): return [.json(title: title, text: text)]
        case .text(let text): return [.text(title: title, text: text)]
        case .binary(let count):
            return [.message(title: title, EventDetail.binaryText(count))]
        case .unformatted(let text):
            return [.text(title: title, text: text), .message(title: nil, "Too large to format")]
        case .events(let events, let omitted):
            var out: [DetailBlock] = [
                .message(title: title, "\(events.count + omitted) events")
            ]
            for event in events {
                let name = event.name.flatMap { $0.isEmpty ? nil : $0 } ?? "data"
                switch event.data {
                case .json(let text): out.append(.json(title: name, text: text))
                case .text(let text): out.append(.text(title: name, text: text))
                }
            }
            if omitted > 0 {
                out.append(.message(title: nil, "\(omitted) more events are not shown."))
            }
            return out
        }
    }
}
