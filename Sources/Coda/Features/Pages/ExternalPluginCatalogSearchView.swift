import SwiftUI

struct ExternalPluginCatalogSearchView: View {
    let query: String
    let mediaKind: ExternalPluginMediaKind
    var compact = false

    @State private var pages: [ExternalPluginCatalogPage] = []
    @State private var isLoading = false
    @State private var loadingPluginIDs: Set<String> = []

    private let pageSize = 12

    var body: some View {
        Group {
            if isLoading && pages.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.section)
            } else {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    ForEach(pages) { page in
                        if !page.items.isEmpty {
                            pluginPage(page)
                        } else if let error = page.error {
                            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                                SectionHeader(title: LocalizedStringKey(page.source))
                                    .padding(.horizontal, Theme.Layout.contentInset)
                                ErrorStateView(message: error) {
                                    Task { await loadMore(page) }
                                }
                                .frame(minHeight: 100)
                            }
                        }
                    }
                }
            }
        }
        .task(id: "\(mediaKind.rawValue):\(query)") {
            await loadInitial()
        }
    }

    @ViewBuilder
    private func pluginPage(_ page: ExternalPluginCatalogPage) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            SectionHeader(title: LocalizedStringKey(page.source))
                .padding(.horizontal, Theme.Layout.contentInset)
            if compact {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Spacing.control) {
                        catalogCards(page.items)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
            } else {
                CardGrid(minWidth: 140, fixedColumnWidth: false) {
                    catalogCards(page.items)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
            if let error = page.error {
                Text(error)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }
            if page.hasMore || page.error != nil {
                if loadingPluginIDs.contains(page.pluginID) {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Button(page.error == nil ? "加载更多" : "重试") {
                        Task { await loadMore(page) }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private func catalogCards(_ items: [ExternalPluginCatalogItem]) -> some View {
        ForEach(items) { item in
            NavigationLink(value: Destination.externalPluginMedia(item.reference)) {
                if mediaKind == .artist {
                    VStack(spacing: Theme.Spacing.small) {
                        CachedAsyncImage(url: item.reference.imageURL?.resizedImageURL(256))
                            .frame(width: 128, height: 128)
                            .clipShape(Circle())
                        Text(item.reference.title)
                            .font(Theme.Typography.cardTitle)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !item.reference.subtitle.isEmpty {
                            Text(item.reference.subtitle)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(width: 140)
                } else {
                    CoverCardBody(coverURL: item.reference.imageURL?.resizedImageURL(384),
                                  title: item.reference.title,
                                  subtitle: item.reference.subtitle)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func loadInitial() async {
        pages = []
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        async let musicFree = ExternalPluginRegistry.musicFree.searchMedia(
            query, kind: mediaKind, limit: pageSize, offset: 0)
        async let myGo = ExternalPluginRegistry.myGo.searchMedia(
            query, kind: mediaKind, limit: pageSize, offset: 0)
        pages = await musicFree + myGo
    }

    private func loadMore(_ page: ExternalPluginCatalogPage) async {
        guard !loadingPluginIDs.contains(page.pluginID) else { return }
        loadingPluginIDs.insert(page.pluginID)
        defer { loadingPluginIDs.remove(page.pluginID) }
        let store = ExternalPluginRegistry.store(for: page.pluginKind)
        let results = await store.searchMedia(query, kind: mediaKind, limit: pageSize,
                                              offset: page.nextOffset, pluginID: page.pluginID)
        guard let next = results.first else { return }
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return }
        var known = Set(pages[index].items.map(\.id))
        let merged = pages[index].items + next.items.filter { known.insert($0.id).inserted }
        pages[index] = ExternalPluginCatalogPage(
            pluginKind: next.pluginKind, pluginID: next.pluginID, source: next.source, items: merged,
            nextOffset: next.nextOffset, hasMore: next.hasMore, error: next.error)
    }
}
