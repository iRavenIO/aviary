import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The requests of one host, opened by a click on a host of the
/// Network page: the map of the loaded requests, then every request to the host in the page's
/// filters, newest first, as Timeline rows, 50 a page with more on scroll. A hovered request
/// leaves only its place on the map; a click opens its full detail (`RunEventDetail`), and
/// Back returns to the list.
struct HostDetailSheet: View {
    @Environment(\.serviceReachable) private var serviceReachable
    let model: HostRequestsModel
    /// The run events, for the detail; nil when the app has no daemon to ask.
    var events: (any EventsClient)?
    var loader: (any EventBlobLoading)?
    var onClose: () -> Void = {}
    /// The request whose detail is open.
    @State private var detail: ActivityDetail?

    init(
        model: HostRequestsModel, events: (any EventsClient)? = nil,
        loader: (any EventBlobLoading)? = nil, onClose: @escaping () -> Void = {}
    ) {
        self.model = model
        self.events = events
        self.loader = loader
        self.onClose = onClose
    }

    static let subtitle = "Every request to this host in the page's filters, newest first."
    static let loadingSentence = "Loading the requests of this host."
    static let emptyTitle = "No requests"
    static let emptyMessage = "No request to this host matches the page's filters."
    static let noDetail = "The detail needs the Aviary service. Start it and open the host again."
    static let minWidth = 760.0
    static let minHeight = 640.0

    var body: some View {
        Group {
            if let detail {
                RunEventDetail(
                    feed: detail.feed, eventId: detail.eventId,
                    ids: model.rows.filter { $0.runId == detail.feed.runId }.map(\.step.id),
                    loader: loader, onSelect: { self.detail?.eventId = $0 },
                    onClose: { self.detail = nil })
            } else {
                // No scroll view while the sheet fits: the render tests cannot draw one.
                ViewThatFits(in: .vertical) {
                    content.frame(maxHeight: .infinity, alignment: .top)
                    ScrollView { content }
                }
            }
        }
        .frame(minWidth: Self.minWidth, minHeight: Self.minHeight, alignment: .topLeading)
        .background(Color.av.bgWindow)
        .task {
            if !model.hasLoaded { await model.refresh() }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow(model.host, subtitle: Self.subtitle) {
                Button("Close") { onClose() }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
            }
            if model.hasMap {
                NetworkMapSection(model: model, live: false)
            }
            if serviceReachable, let error = model.errorText, !model.rows.isEmpty {
                ResultLine(
                    text: error, tone: .failure, kept: "The requests read before are kept.")
            }
            if events == nil, !model.rows.isEmpty { NoteLine(text: Self.noDetail) }
            list
        }
        .padding(Tokens.Spacing.contentPadding)
    }

    @ViewBuilder private var list: some View {
        if model.rows.isEmpty {
            if !model.hasLoaded {
                ContentShape(sentence: Self.loadingSentence) {
                    ActivityPage.sampleRows.pageCard()
                }
            } else if let error = model.errorText, serviceReachable {
                ProblemStateView(
                    .failed, title: "The requests could not be read", message: error,
                    kept: "The runs and their requests are kept.", actionTitle: "Try again",
                    busy: model.isLoading
                ) { Task { await model.refresh() } }
                .pageCard()
            } else {
                EmptyStateView(
                    symbol: Tokens.Icons.Thing.network.symbol, title: Self.emptyTitle,
                    message: Self.emptyMessage
                )
                .pageCard()
            }
        } else {
            // Once for all rows: there can be thousands.
            let names = ProjectNames(model.rows.map(\.projectId))
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.shownRows) { row in
                    if row.id != model.shownRows.first?.id { ListRowLine() }
                    Button {
                        open(row)
                    } label: {
                        ActivityRowView(row: row, names: names)
                    }
                    .buttonStyle(ListRowStyle())
                    .disabled(events == nil)
                    .onHover { inside in
                        if inside {
                            model.hoveredId = row.id
                        } else if model.hoveredId == row.id {
                            model.hoveredId = nil
                        }
                    }
                    .onAppear {
                        // The last row on screen asks for the next page.
                        if row.id == model.shownRows.last?.id, model.canLoadMore {
                            Task { await model.loadMore() }
                        }
                    }
                }
            }
            .pageCard()
            if model.canLoadMore {
                Button("Load more") { Task { await model.loadMore() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoadingMore))
                    .disabled(model.isLoadingMore)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// Opens the request's detail, loaded from the events around it.
    private func open(_ row: ActivityRow) {
        guard let events else { return }
        model.selectedId = row.id
        let feed = EventFeed(
            client: AroundEventClient(base: events, eventId: row.step.id), runId: row.runId)
        detail = ActivityDetail(feed: feed, eventId: row.step.id)
        Task { await feed.fetch() }
    }
}
