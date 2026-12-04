import SwiftUI

struct ExternalPluginBrowseView: View {
    let reference: ExternalPluginBrowseReference

    @State private var page: ExternalPluginBrowsePage?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if let page {
                    if let imageURL = page.imageURL {
                        CachedAsyncImage(url: imageURL.resizedImageURL(512))
                            .frame(width: 132, height: 132)
                            .clipShape(Circle())
                            .padding(.horizontal, Theme.Layout.contentInset)
                    }
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        Text(page.title).font(Theme.Typography.pageTitle)
                        if !page.subtitle.isEmpty {
                            Text(page.subtitle).font(Theme.Typography.secondary).foregroundStyle(.secondary)
                        }
                        if let description = page.description, !description.isEmpty {
                            Text(description).font(Theme.Typography.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    ForEach(page.sections) { section in
                        sectionView(section)
                    }
                    if isLoadingMore {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                } else if isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 320)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load(reset: true) } }
                        .frame(minHeight: 320)
                }
                PlayerClearanceSpacer()
            }
        }
        .musicLibraryArtworkBackground(page?.imageURL)
        .musicLibraryNavigationTitle(page?.title ?? reference.title, enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: reference) { await load(reset: true) }
    }

    @ViewBuilder
    private func sectionView(_ section: ExternalPluginBrowseSection) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            if !section.title.isEmpty {
                SectionHeader(title: LocalizedStringKey(section.title))
                    .padding(.horizontal, Theme.Layout.contentInset)
            }
            if !section.tracks.isEmpty {
                MusicTrackPanel(tracks: section.tracks, scrollsHorizontally: true)
            }
            if !section.items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Spacing.control) {
                        ForEach(section.items) { item in
                            NavigationLink(destination: ExternalPluginMediaDetailView(reference: item.reference)) {
                                CoverCardBody(coverURL: item.reference.imageURL?.resizedImageURL(384),
                                              title: item.reference.title,
                                              subtitle: item.reference.subtitle)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
            }
            if !section.links.isEmpty {
                ForEach(section.links) { link in
                    NavigationLink(destination: ExternalPluginBrowseView(reference: link.reference)) {
                        HStack(spacing: Theme.Spacing.control) {
                            CachedAsyncImage(url: link.imageURL?.resizedImageURL(128))
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small))
                            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                                Text(link.title).foregroundStyle(.primary).lineLimit(1)
                                if !link.subtitle.isEmpty {
                                    Text(link.subtitle).font(Theme.Typography.caption)
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    }
                    .buttonStyle(.plain)
                }
            }
            if section.tracks.isEmpty && section.items.isEmpty && section.links.isEmpty,
               let emptyText = section.emptyText, !emptyText.isEmpty {
                Text(emptyText)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }
            if let more = section.more {
                if more.pluginKind == .myGo {
                    NavigationLink(destination: ExternalPluginBrowseView(reference: more)) {
                        Label("查看更多", systemImage: "chevron.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    Button("加载更多") { Task { await loadMore(more, sectionID: section.id) } }
                        .disabled(isLoadingMore)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func load(reset: Bool) async {
        guard !isLoading, !isLoadingMore else { return }
        if reset { page = nil }
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil
        do {
            let store = ExternalPluginRegistry.store(for: reference.pluginKind)
            page = reference.page == "__home__"
                ? try await store.home(pluginID: reference.pluginID)
                : try await store.browse(reference)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore(_ next: ExternalPluginBrowseReference, sectionID: String) async {
        guard !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let nextPage = try await ExternalPluginRegistry.store(for: next.pluginKind).browse(next)
            guard let nextSection = nextPage.sections.first,
                  let index = page?.sections.firstIndex(where: { $0.id == sectionID }) else { return }
            var sections = page?.sections ?? []
            let current = sections[index]
            var seen = Set(current.items.map(\.id))
            let items = current.items + nextSection.items.filter { seen.insert($0.id).inserted }
            sections[index] = ExternalPluginBrowseSection(
                id: current.id, title: current.title, tracks: current.tracks + nextSection.tracks,
                items: items, links: current.links + nextSection.links,
                more: nextSection.more, emptyText: current.emptyText)
            if let page {
                self.page = ExternalPluginBrowsePage(title: page.title, subtitle: page.subtitle,
                    imageURL: page.imageURL, description: page.description, sections: sections)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
