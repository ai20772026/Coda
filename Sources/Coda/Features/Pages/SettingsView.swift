import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @Environment(\.openDestination) private var openDestination
    @StateObject private var storageModel = StorageSpaceModel()
    @State private var pendingStorageDeletion: StorageItem?
    @State private var automaticCacheLimitMB: Int?
    @State private var showsDisclaimer = false
    #if os(iOS)
    @ObservedObject private var bilibiliSyncService = SyncService.shared
    #endif

    /// iPhone presents settings in a sheet with its own stack; Mac and iPad
    /// show them in the main content column and push shared destinations.
    private enum SettingsPage: Hashable {
        case licenses
    }

    private var usesMainColumn: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        true
        #endif
    }

    var body: some View {
        settingsForm
            .accessibilityIdentifier("settingsForm")
    }

    private var settingsForm: some View {
        Form {
            Group {
                MusicAccountsSection(presentation: accountsPresentation)

                Section("音源") {
                    NavigationLink {
                        PluginManagementView(kind: .musicFree)
                    } label: {
                        Label("MusicFree 插件", systemImage: "puzzlepiece.extension")
                    }
                    .pageFormNavigationRow()

                    NavigationLink {
                        PluginManagementView(kind: .myGo)
                    } label: {
                        Label("MyGo Music 插件", systemImage: "puzzlepiece.extension.fill")
                    }
                    .pageFormNavigationRow()

                    NavigationLink {
                        CustomSourcesManagementView()
                    } label: {
                        Label("自定义音源", systemImage: "music.note.list")
                    }
                    .pageFormNavigationRow()
                }

                #if os(macOS)

                AutoMixSettingsSection()
                #endif

                #if os(iOS)
                Section("杂项") {
                    Toggle(isOn: $settings.keepNowPlayingAwake) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("播放页常亮")
                            Text("停留在播放页时屏幕不会自动锁定")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("播放页常亮")
                    .accessibilityHint("停留在播放页时屏幕不会自动锁定")
                    Toggle(isOn: $settings.mixWithOtherApps) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("允许与其他应用同时播放")
                            Text("锁屏、控制中心与车载将不显示播放的歌曲")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("允许与其他应用同时播放")
                    .accessibilityHint("锁屏、控制中心与车载将不显示播放的歌曲")
                }
                #endif

                #if os(macOS)
                Section("外观") {
                    Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                    if settings.showDesktopLyrics {
                        Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                    }
                    Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                #endif

                // On iPhone the sheet's openDestination closes settings first.
                StorageSpaceSections(model: storageModel, pendingDeletion: $pendingStorageDeletion,
                                     automaticLimitMB: automaticCacheLimitMB) {
                    openDestination(.downloaded)
                }

                #if os(macOS)
                Section("通用") {
                    NavigationLink(value: Destination.shortcuts) {
                        Label("快捷键", systemImage: "keyboard")
                    }
                    .pageFormNavigationRow()
                }
                #endif

                if account.provider == .netease { SyncSettingsSection() }

                if usesMainColumn {
                    AboutSections(licensesRoute: Destination.openSourceLicenses, showsDisclaimer: $showsDisclaimer)
                } else {
                    AboutSections(licensesRoute: SettingsPage.licenses, showsDisclaimer: $showsDisclaimer)
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        // Host presentations on the Form, never on a Section: iOS dismisses them when the List re-renders.
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation, onBilibiliLogin: {
            #if os(iOS)
            Task {
                await refreshBilibiliAccount()
                if bilibiliSyncService.enabled && bilibiliSyncService.connected {
                    await bilibiliSyncService.synchronizeNow(publishing: [.bilibiliLogin])
                }
            }
            #endif
        }))
        .storageSpaceHost(model: storageModel, pendingDeletion: $pendingStorageDeletion,
                          automaticLimitMB: $automaticCacheLimitMB)
        .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
        #if os(iOS)
        .alert("退出哔哩哔哩账号？", isPresented: $accountsPresentation.confirmBilibiliLogout) {
            Button("退出", role: .destructive) {
                do {
                    try BilibiliIOSAPI.shared.logout()
                    accountsPresentation.bilibiliAccountName = nil
                    Task {
                        if bilibiliSyncService.enabled && bilibiliSyncService.connected {
                            await bilibiliSyncService.synchronizeNow(publishing: [.bilibiliLogin])
                        }
                    }
                } catch {
                    accountsPresentation.errorMessage = error.localizedDescription
                }
            }
            Button("取消", role: .cancel) {}
        }
        .task { await refreshBilibiliAccount() }
        #endif
        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .licenses:
                OpenSourceLicensesView()
            }
        }
    }

    #if os(iOS)
    @MainActor
    private func refreshBilibiliAccount() async {
        guard BilibiliIOSAPI.shared.isLoggedIn else {
            accountsPresentation.bilibiliAccountName = nil
            accountsPresentation.errorMessage = nil
            return
        }
        do {
            accountsPresentation.bilibiliAccountName = try await BilibiliIOSAPI.shared.verifiedLogin()?.nickname
            accountsPresentation.errorMessage = nil
        } catch {
            accountsPresentation.errorMessage = error.localizedDescription
        }
    }
    #endif

}
