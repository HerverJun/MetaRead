import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case shelf
    case nas
    case discover
    case downloads
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shelf:     "书架"
        case .nas:       "NAS"
        case .discover:  "书源"
        case .downloads: "下载"
        case .settings:  "设置"
        }
    }

    var icon: String {
        switch self {
        case .shelf:     "books.vertical"
        case .nas:       "externaldrive.connected.to.line.below"
        case .discover:  "magnifyingglass"
        case .downloads: "arrow.down.circle"
        case .settings:  "gearshape"
        }
    }
}

// MARK: - Root

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShowingStartupOverlay = true
    @State private var isStartupAnimating = false

    var body: some View {
        ZStack {
            #if os(macOS)
            WorkspaceLayout()
            #else
            // Keep the same navigation identity when a fold changes size classes.
            iOSLayout()
            #endif
        }
        .task { await dismissStartup() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                Task { try? await store.flushScheduledSave() }
            }
        }
        .preferredColorScheme(store.readerTheme.appearanceMode.colorScheme)
        .onAppear {
            isStartupAnimating = true
        }
        .overlay {
            if isShowingStartupOverlay {
                StartupLoadingView(isAnimating: isStartupAnimating)
                    .transition(.opacity)
                    .ignoresSafeArea()
            }
        }
        .sheet(isPresented: $store.showServerSetup) {
            ServerSetupGuideView()
                .environmentObject(store)
                .preferredColorScheme(store.readerTheme.appearanceMode.colorScheme)
        }
    }

    @MainActor
    private func dismissStartup() async {
        // wait at most 60 ms for the library to finish loading, then show immediately
        let deadline = Date().addingTimeInterval(0.06)
        while store.isLibraryLoading && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        withAnimation(.easeOut(duration: 0.12)) {
            isShowingStartupOverlay = false
        }
    }
}

// MARK: - iOS layout (tab bar)

#if !os(macOS)
private struct iOSLayout: View {
    @EnvironmentObject private var store: AppStore
    @State private var selection: AppSection = .shelf

    var body: some View {
        TabView(selection: $selection) {
            ShelfView()
                .environmentObject(store)
                .toolbarBackground(AppTheme.surface, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(AppSection.shelf.title, systemImage: AppSection.shelf.icon) }
                .tag(AppSection.shelf)

            NASView()
                .environmentObject(store)
                .toolbarBackground(AppTheme.surface, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(AppSection.nas.title, systemImage: AppSection.nas.icon) }
                .tag(AppSection.nas)

            UnifiedSourceView()
                .environmentObject(store)
                .toolbarBackground(AppTheme.surface, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(AppSection.discover.title, systemImage: AppSection.discover.icon) }
                .tag(AppSection.discover)

            SettingsView()
                .environmentObject(store)
                .toolbarBackground(AppTheme.surface, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(AppSection.settings.title, systemImage: AppSection.settings.icon) }
                .tag(AppSection.settings)
        }
        .tint(AppTheme.accent)
        .background(AppTheme.background.ignoresSafeArea())
    }
}
#endif

// MARK: - macOS layout (sidebar)

private struct WorkspaceLayout: View {
    @EnvironmentObject private var store: AppStore
    @State private var selection: AppSection? = .shelf

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(AppSection.allCases) { section in
                    Label(section.title, systemImage: section.icon)
                        .tag(section)
                }
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.background)
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
            .navigationTitle("蘅芜书斋")
        } detail: {
            switch selection ?? .shelf {
            case .shelf:     ShelfView().environmentObject(store)
            case .nas:       NASView().environmentObject(store)
            case .discover:  UnifiedSourceView().environmentObject(store)
            case .downloads: DownloadsView().environmentObject(store)
            case .settings:  SettingsView().environmentObject(store)
            }
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 560)
        #endif
        .tint(AppTheme.accent)
    }
}

// MARK: - Private backend passcode bootstrap guide

struct ServerSetupGuideView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var passcode = ""
    @State private var showAdvanced = !AppStore.hasBuiltInBootstrapEndpoint
    @State private var customPrimaryURLText = ""
    @State private var customFallbackURLText = ""
    @State private var overwriteExisting = false
    @State private var isSubmitting = false
    @State private var result: PrivateBackendBootstrapResult?

    private var hasExistingConnections: Bool {
        !store.nasConnections.isEmpty
    }

    private var resolvedCustomPrimaryURL: URL? {
        Self.parseHTTPURL(customPrimaryURLText)
    }

    private var resolvedCustomFallbackURL: URL? {
        Self.parseHTTPURL(customFallbackURLText)
    }

    private var hasEffectiveEndpoint: Bool {
        AppStore.hasBuiltInBootstrapEndpoint || resolvedCustomPrimaryURL != nil || resolvedCustomFallbackURL != nil
    }

    private var canSubmit: Bool {
        !passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasEffectiveEndpoint && !isSubmitting
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    headerSection
                    formSection
                }
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("")
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        store.markBootstrapGuideDismissed()
                        store.showServerSetup = false
                        dismiss()
                    }
                }
            }
        }
        .tint(AppTheme.accent)
    }

    private var headerSection: some View {
        VStack(spacing: 6) {
            Image("LaunchIcon")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
                .padding(.bottom, 8)

            Text("私人书库一键初始化")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(AppTheme.ink)

            Text("输入校验码后自动配置阅读服务器、WebDAV 书库与书源，凭据仅保存于本机 Keychain。")
                .font(.subheadline)
                .foregroundStyle(AppTheme.mutedInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .padding(.top, 24)
        .padding(.bottom, 24)
    }

    private var formSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            PremiumSectionLabel(title: "身份校验")

            PremiumCard {
                HStack(spacing: 12) {
                    Text("校验码")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.ink)
                        .frame(width: 64, alignment: .leading)
                    SecureField("输入私人校验码", text: $passcode)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.ink)
                        .submitLabel(.go)
                        .onSubmit {
                            if canSubmit { submit() }
                        }
                        #if os(iOS)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        #endif
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }

            if hasExistingConnections {
                PremiumCard {
                    Toggle(isOn: $overwriteExisting) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("覆盖已有连接配置")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.ink)
                            Text("默认保留你已手动修改的连接，仅补齐未配置项。")
                                .font(.caption)
                                .foregroundStyle(AppTheme.mutedInk)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(AppTheme.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            DisclosureGroup("自定义引导地址（选填）", isExpanded: $showAdvanced) {
                PremiumCard {
                    VStack(spacing: 0) {
                        endpointField(label: "主引导地址", placeholder: "https://example.com/reader3/bootstrap", text: $customPrimaryURLText)
                        RowDivider()
                        endpointField(label: "备用地址", placeholder: "http://192.168.1.100:4396/reader3/bootstrap", text: $customFallbackURLText)
                    }
                }
                .padding(.top, 8)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(AppTheme.mutedInk)

            if let result {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.isSuccess ? AppTheme.success : AppTheme.destructive)
                    Text(result.message)
                        .font(.footnote)
                        .foregroundStyle(result.isSuccess ? AppTheme.success : AppTheme.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 10) {
                Button {
                    submit()
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isSubmitting ? "正在验证并初始化…" : "验证并自动配置")
                            .font(.headline.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .disabled(!canSubmit)

                Button {
                    store.markBootstrapGuideDismissed()
                    store.showServerSetup = false
                    dismiss()
                } label: {
                    Text("暂时跳过，稍后手动配置")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.mutedInk)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 32)
    }

    private func endpointField(label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(AppTheme.ink)
                .frame(width: 84, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(AppTheme.ink)
                #if os(iOS)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func submit() {
        isSubmitting = true
        result = nil
        Task {
            let outcome = await store.bootstrapPrivateBackend(
                passcode: passcode,
                customPrimaryURL: resolvedCustomPrimaryURL,
                customFallbackURL: resolvedCustomFallbackURL,
                overwriteExisting: overwriteExisting
            )
            isSubmitting = false
            result = outcome
            if outcome.isSuccess {
                dismiss()
            }
        }
    }

    private static func parseHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }
}

// MARK: - Startup overlay

private struct StartupLoadingView: View {
    var isAnimating: Bool

    var body: some View {
        ZStack {
            Color(red: 0.937, green: 0.953, blue: 0.937).ignoresSafeArea()

            VStack(spacing: 0) {
                Image("LaunchIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 80, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.10), radius: 14, x: 0, y: 6)
                    .scaleEffect(isAnimating ? 1.018 : 0.99)
                    .animation(.easeInOut(duration: 0.86).repeatForever(autoreverses: true), value: isAnimating)

                Text("蘅芜书斋")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color(red: 0.129, green: 0.212, blue: 0.180))
                    .padding(.top, 20)

                Text("蘅芷清芬")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(red: 0.302, green: 0.400, blue: 0.361).opacity(0.72))
                    .padding(.top, 6)

                ProgressView()
                    .controlSize(.small)
                    .tint(Color(red: 0.302, green: 0.400, blue: 0.361).opacity(0.62))
                    .padding(.top, 20)
            }
            .offset(y: -14)
        }
    }
}
