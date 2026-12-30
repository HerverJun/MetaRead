import SwiftUI
@preconcurrency import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct NASView: View {
    @EnvironmentObject private var store: AppStore
    var embeddedInNavigationStack: Bool = false

    @State private var selectedConnection: NASConnection?
    @State private var editorPresentation: EditorPresentation?
    @State private var testFeedbackByID: [UUID: NASConnectionTestResult] = [:]
    @State private var testingIDs: Set<UUID> = []
    @State private var pendingDeleteConnection: NASConnection?

    private enum EditorPresentation: Identifiable {
        case add(NASKind)
        case edit(NASConnection)

        var id: String {
            switch self {
            case .add(let kind): "add-\(kind.rawValue)"
            case .edit(let connection): "edit-\(connection.id.uuidString)"
            }
        }
    }

    private var readerConnections: [NASConnection] {
        store.nasConnections.filter { $0.kind == .readerServer }
    }

    private var webDAVConnections: [NASConnection] {
        store.nasConnections.filter { $0.kind == .webDAV }
    }

    private var legacyConnections: [NASConnection] {
        store.nasConnections.filter { $0.kind != .readerServer && $0.kind != .webDAV }
    }

    private var discoveredCoreServices: [NASDiscoveryResult] {
        store.discoveredNASServices.filter { $0.kind == .webDAV || $0.kind == .readerServer }
    }

    var body: some View {
        Group {
            if embeddedInNavigationStack {
                mainContent
            } else {
                NavigationStack {
                    mainContent
                }
            }
        }
        .sheet(item: $editorPresentation) { presentation in
            switch presentation {
            case .add(let kind):
                NASConnectionEditorView(initialKind: kind)
                    .environmentObject(store)
            case .edit(let connection):
                NASConnectionEditorView(connection: connection)
                    .environmentObject(store)
            }
        }
        .confirmationDialog(
            "删除此连接？",
            isPresented: Binding(
                get: { pendingDeleteConnection != nil },
                set: { if !$0 { pendingDeleteConnection = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingDeleteConnection {
                Button("删除 \(target.name)", role: .destructive) {
                    delete(target)
                    pendingDeleteConnection = nil
                }
            }
            Button("取消", role: .cancel) {
                pendingDeleteConnection = nil
            }
        } message: {
            Text("删除连接不会移除已导入本机书架的书籍。")
        }
    }

    private var mainContent: some View {
        AppScreen {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    PageHeader(
                        title: "NAS",
                        subtitle: "连接 WebDAV 书库与阅读服务器，支持主备地址自动切换。"
                    )
                    .padding(.top, 16)

                    if store.nasConnections.isEmpty {
                        emptyConnectionCard
                    } else {
                        if !readerConnections.isEmpty {
                            readerServerSection
                        }
                        if !webDAVConnections.isEmpty {
                            webDAVSection
                        }
                        if !legacyConnections.isEmpty {
                            legacySection
                        }
                    }

                    if !discoveredCoreServices.isEmpty {
                        discoveredServicesSection
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 28)
            }
        }
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    store.startNASDiscovery()
                } label: {
                    Label("局域网发现", systemImage: "dot.radiowaves.left.and.right")
                }

                Menu {
                    Button {
                        store.showServerSetup = true
                    } label: {
                        Label("校验码一键初始化", systemImage: "key.fill")
                    }
                    Divider()
                    Button {
                        editorPresentation = .add(.readerServer)
                    } label: {
                        Label("手动添加阅读服务器", systemImage: "books.vertical")
                    }
                    Button {
                        editorPresentation = .add(.webDAV)
                    } label: {
                        Label("手动添加 WebDAV 文件库", systemImage: "externaldrive.connected.to.line.below")
                    }
                } label: {
                    Label("添加连接", systemImage: "plus")
                }
            }
        }
        .task {
            guard store.readerServerConnection != nil else { return }
            await store.syncLocalReadingStateWithReaderServerIfNeeded()
        }
        .navigationDestination(item: $selectedConnection) { connection in
            let liveConnection = store.nasConnections.first { $0.id == connection.id } ?? connection
            destination(for: liveConnection)
        }
    }

    private var emptyConnectionCard: some View {
        PremiumCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    PremiumIcon(systemName: "externaldrive.badge.plus", tint: AppTheme.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("还没有配置 NAS 连接")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text("连接 Reader 阅读服务器可直接搜书并同步书架，连接 WebDAV 可浏览并批量导入电子书。")
                            .font(.callout)
                            .foregroundStyle(AppTheme.mutedInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(spacing: 10) {
                    Button {
                        store.showServerSetup = true
                    } label: {
                        Label("校验码一键初始化全部服务", systemImage: "key.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)

                    Button {
                        editorPresentation = .add(.readerServer)
                    } label: {
                        Label("手动添加 Reader 阅读服务器", systemImage: "books.vertical.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        editorPresentation = .add(.webDAV)
                    } label: {
                        Label("手动添加 WebDAV 文件库", systemImage: "folder.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var readerServerSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            PremiumSectionLabel(title: "阅读服务器")
            ForEach(readerConnections) { connection in
                readerServerCard(for: connection)
            }
        }
    }

    private func readerServerCard(for connection: NASConnection) -> some View {
        let activeURL = store.activeBaseURL(for: connection)
        let usingFallback = store.isUsingFallbackBaseURL(for: connection)
        let isPrimaryReader = store.readerServerConnection?.id == connection.id
        let testResult = testFeedbackByID[connection.id]
        let isTesting = testingIDs.contains(connection.id)

        return PremiumCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    PremiumIcon(systemName: "books.vertical.fill", tint: AppTheme.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(connection.name)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(1)
                            if connection.fallbackURL != nil {
                                SmallStatusChip(
                                    title: usingFallback ? "备用地址" : "主地址",
                                    tint: usingFallback ? .orange : AppTheme.success
                                )
                            } else if isPrimaryReader && store.isReaderServerReachable {
                                SmallStatusChip(title: "在线", tint: AppTheme.success)
                            }
                            if isPrimaryReader && !store.pendingReaderSyncBookIDs.isEmpty {
                                SmallStatusChip(title: "\(store.pendingReaderSyncBookIDs.count) 本待同步", tint: .orange)
                            }
                        }

                        Text(activeURL.absoluteString)
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                            .lineLimit(1)

                        if isPrimaryReader, let lastSync = store.lastReaderServerSyncAt {
                            Text("上次同步：\(lastSync.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.mutedInk)
                        }
                    }

                    Spacer(minLength: 4)

                    connectionMenu(for: connection)
                }

                if let testResult {
                    testFeedbackBanner(testResult) {
                        testFeedbackByID.removeValue(forKey: connection.id)
                    }
                } else if isTesting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在检测连接…")
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                    }
                }

                if isPrimaryReader {
                    if store.isReaderServerSyncing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(store.activityMessage.isEmpty ? "正在连接阅读服务器…" : store.activityMessage)
                                .font(.caption)
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(AppTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else if let feedback = store.readerServerSyncFeedback {
                        syncFeedbackBanner(feedback) {
                            store.readerServerSyncFeedback = nil
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await store.syncReaderServerShelfToLocal() }
                        } label: {
                            Label("同步书架", systemImage: "books.vertical")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)

                        Button {
                            Task { await store.syncLocalReadingStateWithReaderServer(manual: true) }
                        } label: {
                            Label("同步进度", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .disabled(store.isReaderServerSyncing)

                    HStack(spacing: 14) {
                        Button {
                            selectedConnection = connection
                        } label: {
                            Label("查看服务器网页版", systemImage: "safari")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.mutedInk)
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if store.books.contains(where: { $0.status == .reading && $0.format == .web }) {
                            Button {
                                store.cacheAllReadingBooksForOffline()
                            } label: {
                                Label("缓存在读", systemImage: "arrow.down.circle")
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.mutedInk)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 2)
                } else {
                    Button {
                        selectedConnection = connection
                    } label: {
                        Label("查看服务器网页版", systemImage: "safari")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var webDAVSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            PremiumSectionLabel(title: "WebDAV 文件库")
            ForEach(webDAVConnections) { connection in
                webDAVCard(for: connection)
            }
        }
    }

    private func webDAVCard(for connection: NASConnection) -> some View {
        let activeURL = store.activeBaseURL(for: connection)
        let usingFallback = store.isUsingFallbackBaseURL(for: connection)
        let testResult = testFeedbackByID[connection.id]
        let isTesting = testingIDs.contains(connection.id)

        return PremiumCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    PremiumIcon(systemName: "externaldrive.connected.to.line.below.fill", tint: AppTheme.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(connection.name)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(1)
                            if connection.fallbackURL != nil {
                                SmallStatusChip(
                                    title: usingFallback ? "备用地址" : "双地址",
                                    tint: usingFallback ? .orange : AppTheme.accent
                                )
                            }
                            if let path = connection.defaultPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
                                SmallStatusChip(title: path, tint: AppTheme.mutedInk)
                            }
                        }

                        Text(activeURL.absoluteString)
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    connectionMenu(for: connection)
                }

                if let testResult {
                    testFeedbackBanner(testResult) {
                        testFeedbackByID.removeValue(forKey: connection.id)
                    }
                } else if isTesting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在检测 WebDAV 连接…")
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                    }
                }

                Button {
                    selectedConnection = connection
                } label: {
                    Label("浏览并导入电子书", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
            }
        }
    }

    private var legacySection: some View {
        VStack(alignment: .leading, spacing: 9) {
            PremiumSectionLabel(title: "其他已保存连接")
            PremiumCard {
                VStack(spacing: 0) {
                    ForEach(Array(legacyConnections.enumerated()), id: \.element.id) { index, connection in
                        NASConnectionRow(
                            connection: connection,
                            openAction: { selectedConnection = connection },
                            editAction: { editorPresentation = .edit(connection) },
                            deleteAction: { pendingDeleteConnection = connection }
                        )
                        if index < legacyConnections.count - 1 {
                            RowDivider()
                        }
                    }
                }
            }
        }
    }

    private var discoveredServicesSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            PremiumSectionLabel(title: "局域网发现")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(discoveredCoreServices) { service in
                        Button {
                            store.addDiscoveredConnection(service)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(AppTheme.accent)
                                Text("\(service.name) · \(service.kind.title)")
                                    .lineLimit(1)
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 12)
                            .frame(height: 38)
                            .background(AppTheme.surface, in: Capsule())
                            .overlay(Capsule().stroke(AppTheme.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func connectionMenu(for connection: NASConnection) -> some View {
        Menu {
            Button {
                runConnectionTest(for: connection)
            } label: {
                Label("测试连接", systemImage: "network")
            }
            Button {
                editorPresentation = .edit(connection)
            } label: {
                Label("编辑连接", systemImage: "pencil")
            }
            Button(role: .destructive) {
                pendingDeleteConnection = connection
            } label: {
                Label("删除连接", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AppTheme.mutedInk)
                .frame(width: 36, height: 36)
        }
        .accessibilityLabel("管理连接")
    }

    private func testFeedbackBanner(_ result: NASConnectionTestResult, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: result.isReachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.isReachable ? AppTheme.success : AppTheme.destructive)
            Text(result.message)
                .font(.caption)
                .foregroundStyle(AppTheme.ink)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.mutedInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            (result.isReachable ? AppTheme.success : AppTheme.destructive).opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private func syncFeedbackBanner(_ feedback: ReaderServerSyncFeedback, onDismiss: @escaping () -> Void) -> some View {
        let tint: Color
        let icon: String
        switch feedback.tone {
        case .success:
            tint = AppTheme.success
            icon = "checkmark.circle.fill"
        case .info:
            tint = AppTheme.accent
            icon = "info.circle.fill"
        case .failure:
            tint = AppTheme.destructive
            icon = "exclamationmark.triangle.fill"
        }

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(feedback.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                    Text(feedback.timestamp.formatted(date: .omitted, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(AppTheme.mutedInk)
                }
                Text(feedback.detail)
                    .font(.caption)
                    .foregroundStyle(AppTheme.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.mutedInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func runConnectionTest(for connection: NASConnection) {
        testingIDs.insert(connection.id)
        testFeedbackByID.removeValue(forKey: connection.id)
        Task {
            let result = await store.testNASConnection(connection)
            testingIDs.remove(connection.id)
            testFeedbackByID[connection.id] = result
        }
    }

    private func delete(_ connection: NASConnection) {
        store.deleteConnection(connection)
        testFeedbackByID.removeValue(forKey: connection.id)
        if selectedConnection?.id == connection.id {
            selectedConnection = nil
        }
    }

    @ViewBuilder
    private func destination(for connection: NASConnection) -> some View {
        if connection.kind == .goNovel {
            NovelServiceSettingsView()
        } else if connection.kind == .readerServer {
            ReaderServerView(connection: connection)
                .id(connection.id)
        } else {
            NASBrowserDetail(
                connection: connection,
                editAction: { editorPresentation = .edit(connection) },
                deleteAction: { pendingDeleteConnection = connection }
            )
            .environmentObject(store)
            .id(connection.id)
        }
    }
}

struct NASConnectionRow: View {
    var connection: NASConnection
    var openAction: () -> Void
    var editAction: () -> Void
    var deleteAction: () -> Void

    var body: some View {
        PremiumRow {
            PremiumIcon(systemName: connection.kind == .readerServer ? "books.vertical.fill" : "server.rack", tint: AppTheme.accent)
        } content: {
            Button(action: openAction) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(connection.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                            .lineLimit(1)
                        SmallStatusChip(title: connection.kind.title, tint: AppTheme.accent)
                    }
                    Text(connection.baseURL.absoluteString)
                        .font(.caption)
                        .foregroundStyle(AppTheme.mutedInk)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        } trailing: {
            Menu {
                Button(action: openAction) {
                    Label("打开", systemImage: connection.kind == .readerServer ? "safari" : "folder")
                }
                Button(action: editAction) {
                    Label("编辑", systemImage: "pencil")
                }
                Button(role: .destructive, action: deleteAction) {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(AppTheme.mutedInk)
            }
            .buttonStyle(.plain)
        }
        .contextMenu {
            Button(action: openAction) {
                Label("打开", systemImage: connection.kind == .readerServer ? "safari" : "folder")
            }
            Button(action: editAction) {
                Label("编辑", systemImage: "pencil")
            }
            Button(role: .destructive, action: deleteAction) {
                Label("删除", systemImage: "trash")
            }
        }
    }
}

// MARK: - Reader Server Web Viewer (Secondary Tool)

struct ReaderServerView: View {
    @EnvironmentObject private var store: AppStore
    var connection: NASConnection
    @StateObject private var webModel = ReaderServerWebModel()
    @State private var loadedURL: URL?

    private var currentURL: URL {
        loadedURL ?? store.activeBaseURL(for: connection)
    }

    var body: some View {
        AppScreen {
            VStack(spacing: 0) {
                readerChrome

                ZStack(alignment: .top) {
                    ReaderServerWebContainer(model: webModel)
                        .background(AppTheme.elevatedSurface)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if webModel.isLoading {
                        ProgressView(value: 0.68)
                            .progressViewStyle(.linear)
                            .tint(AppTheme.accent)
                            .frame(height: 2)
                            .transition(.opacity)
                    }

                    if let lastError = webModel.lastError {
                        ReaderServerFailureView(
                            message: lastError,
                            fallbackAvailable: connection.fallbackURL != nil,
                            retry: { webModel.reload() },
                            switchAddress: { switchBaseAddress() }
                        )
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(connection.name)
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    webModel.goBack()
                } label: {
                    Label("后退", systemImage: "chevron.left")
                }
                .disabled(!webModel.canGoBack)

                Button {
                    webModel.goForward()
                } label: {
                    Label("前进", systemImage: "chevron.right")
                }
                .disabled(!webModel.canGoForward)

                Button {
                    webModel.reload()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }

                if connection.fallbackURL != nil {
                    Button {
                        switchBaseAddress()
                    } label: {
                        Label("切换地址", systemImage: "arrow.left.arrow.right")
                    }
                }

                Button {
                    openExternally(currentURL)
                } label: {
                    Label("外部打开", systemImage: "safari")
                }
            }
        }
        .task(id: connection.id) {
            let target = store.activeBaseURL(for: connection)
            loadedURL = target
            webModel.load(target)
            await store.syncLocalReadingStateWithReaderServerIfNeeded()
        }
    }

    private func switchBaseAddress() {
        guard let fallback = connection.fallbackURL else { return }
        let next = (currentURL == connection.baseURL) ? fallback : connection.baseURL
        loadedURL = next
        store.markActiveBaseURL(next, for: connection)
        webModel.load(next)
    }

    private var readerChrome: some View {
        HStack(spacing: 12) {
            PremiumIcon(systemName: "books.vertical.fill", tint: AppTheme.accent)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(webModel.pageTitle.isEmpty ? connection.name : webModel.pageTitle)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .lineLimit(1)
                    SmallStatusChip(title: webModel.isLoading ? "载入中" : "网页版", tint: webModel.isLoading ? .orange : AppTheme.success)
                }
                Text(currentURL.absoluteString)
                    .font(.caption)
                    .foregroundStyle(AppTheme.mutedInk)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            Button {
                Task { await store.syncReaderServerShelfToLocal() }
            } label: {
                if store.isReaderServerSyncing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 34, height: 34)
                } else {
                    Label("同步", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .buttonStyle(.bordered)
            .disabled(store.isReaderServerSyncing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(AppTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppTheme.hairline)
                .frame(height: 1)
        }
    }

    private func openExternally(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
}

@MainActor
final class ReaderServerWebModel: NSObject, ObservableObject {
    let webView: WKWebView
    @Published var pageTitle = ""
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var lastError: String?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        #if os(iOS)
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.backgroundColor = .clear
        #endif
    }

    func load(_ url: URL) {
        guard webView.url != url else {
            updateState()
            return
        }
        lastError = nil
        webView.load(URLRequest(url: url, timeoutInterval: 12))
        updateState()
    }

    func goBack() {
        guard webView.canGoBack else { return }
        webView.goBack()
        updateState()
    }

    func goForward() {
        guard webView.canGoForward else { return }
        webView.goForward()
        updateState()
    }

    func reload() {
        lastError = nil
        webView.reload()
        updateState()
    }

    private func updateState() {
        pageTitle = webView.title ?? pageTitle
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }
}

extension ReaderServerWebModel: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.lastError = nil
            self?.isLoading = true
            self?.updateState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.updateState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.lastError = nil
            self?.updateState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.lastError = error.localizedDescription
            self?.updateState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.lastError = error.localizedDescription
            self?.updateState()
        }
    }
}

private struct ReaderServerFailureView: View {
    let message: String
    let fallbackAvailable: Bool
    let retry: () -> Void
    let switchAddress: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(AppTheme.accent)
            Text("阅读服务器暂时不可达")
                .font(.headline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
            Text(message)
                .font(.callout)
                .foregroundStyle(AppTheme.mutedInk)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            HStack(spacing: 10) {
                Button {
                    retry()
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)

                if fallbackAvailable {
                    Button {
                        switchAddress()
                    } label: {
                        Label("切换备用地址", systemImage: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(22)
        .frame(maxWidth: 360)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 18, y: 10)
    }
}

extension ReaderServerWebModel: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil,
              let url = navigationAction.request.url else {
            return nil
        }
        Task { @MainActor in
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

#if os(macOS)
struct ReaderServerWebContainer: NSViewRepresentable {
    @ObservedObject var model: ReaderServerWebModel

    func makeNSView(context: Context) -> WKWebView {
        model.webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
struct ReaderServerWebContainer: UIViewRepresentable {
    @ObservedObject var model: ReaderServerWebModel

    func makeUIView(context: Context) -> WKWebView {
        model.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

// MARK: - WebDAV Browser with Fallback, Shelf Matching & Batch Import

struct NASBrowserDetail: View {
    @EnvironmentObject private var store: AppStore
    var connection: NASConnection
    var editAction: () -> Void
    var deleteAction: () -> Void

    @State private var currentURL: URL?
    @State private var history: [URL] = []
    @State private var newFolderName = ""
    @State private var showingNewFolder = false

    @State private var isSelecting = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var importingItemIDs: Set<UUID> = []
    @State private var batchProgressText: String?
    @State private var statusBanner: String?

    private var activeURL: URL {
        currentURL ?? store.initialWebDAVURL(for: connection)
    }

    private var shelfFileKeys: Set<String> {
        var keys = Set<String>()
        for book in store.books {
            let trimmedTitle = book.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmedTitle.isEmpty {
                keys.insert(trimmedTitle)
            }
            if let fileName = book.localURL?.lastPathComponent.lowercased(), !fileName.isEmpty {
                keys.insert(fileName)
                let stem = book.localURL?.deletingPathExtension().lastPathComponent.lowercased() ?? ""
                if !stem.isEmpty {
                    keys.insert(stem)
                }
            }
        }
        return keys
    }

    private var importableItems: [NASItem] {
        store.nasItems.filter { !$0.isDirectory && BookFormat.localFileFormat(for: $0.url) != nil }
    }

    private var unimportedSelectableItems: [NASItem] {
        importableItems.filter { !isItemInShelf($0) }
    }

    var body: some View {
        AppScreen {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        browserHeader
                            .padding(.top, 14)

                        if let statusBanner {
                            bannerCard(statusBanner)
                        }

                        if connection.kind == .webDAV {
                            switch store.nasBrowseState {
                            case .idle, .loading:
                                ProgressView("正在读取目录…")
                                    .frame(maxWidth: .infinity, minHeight: 160)
                            case .failed(let message):
                                failureCard(message: message)
                            case .loaded:
                                browserActions
                                NASFileList(
                                    items: store.nasItems,
                                    isSelecting: isSelecting,
                                    selectedIDs: selectedItemIDs,
                                    importingIDs: importingItemIDs,
                                    isInShelf: isItemInShelf,
                                    openAction: open,
                                    toggleSelectionAction: toggleSelection,
                                    importAction: importSingle,
                                    deleteAction: { item in
                                        Task {
                                            await store.deleteNASItem(item, from: connection, refreshPath: activeURL)
                                        }
                                    }
                                )
                            }
                        } else {
                            PremiumCard {
                                EmptyStateView(
                                    systemImage: "externaldrive.trianglebadge.exclamationmark",
                                    title: "\(connection.kind.title) 文件管理待接入",
                                    subtitle: "此连接已保存。浏览和导入电子书请使用 WebDAV。"
                                )
                                .frame(minHeight: 300)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, isSelecting ? 88 : 28)
                }

                if isSelecting && connection.kind == .webDAV {
                    batchImportBar
                }
            }
        }
        .navigationTitle(connection.name)
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if connection.kind == .webDAV && store.nasBrowseState == .loaded && !importableItems.isEmpty {
                    Button(isSelecting ? "完成" : "批量选择") {
                        withAnimation(.snappy(duration: 0.2)) {
                            isSelecting.toggle()
                            if !isSelecting {
                                selectedItemIDs.removeAll()
                            }
                        }
                    }
                    .disabled(batchProgressText != nil)
                }

                Menu {
                    if connection.kind == .webDAV {
                        Button {
                            showingNewFolder = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        Button(action: refresh) {
                            Label("刷新目录", systemImage: "arrow.clockwise")
                        }
                    }
                    Button(action: editAction) {
                        Label("编辑连接", systemImage: "pencil")
                    }
                    Button(role: .destructive, action: deleteAction) {
                        Label("删除连接", systemImage: "trash")
                    }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
            }
        }
        .alert("新建文件夹", isPresented: $showingNewFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {
                newFolderName = ""
            }
            Button("创建") {
                let name = newFolderName
                newFolderName = ""
                Task { await store.makeNASFolder(named: name, in: connection, parentURL: activeURL) }
            }
            .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onDisappear {
            store.nasBrowseState = .idle
            store.nasItems = []
        }
        .task(id: connection) {
            let startURL = store.initialWebDAVURL(for: connection)
            currentURL = startURL
            history.removeAll()
            isSelecting = false
            selectedItemIDs.removeAll()
            statusBanner = nil
            if connection.kind == .webDAV {
                let resolved = await store.browseWebDAVWithFallback(connection, path: startURL)
                currentURL = resolved
            }
        }
    }

    private func isItemInShelf(_ item: NASItem) -> Bool {
        guard !item.isDirectory else { return false }
        let fileName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stem = (item.name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return shelfFileKeys.contains(fileName) || (!stem.isEmpty && shelfFileKeys.contains(stem))
    }

    private var browserHeader: some View {
        let usingFallback = store.isUsingFallbackBaseURL(for: connection)
        let displayPath = activeURL.path.isEmpty ? "/" : activeURL.path

        return PremiumCard {
            HStack(alignment: .top, spacing: 12) {
                PremiumIcon(systemName: "folder.fill", tint: AppTheme.accent)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(displayPath)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                            .lineLimit(2)
                        if connection.fallbackURL != nil {
                            SmallStatusChip(
                                title: usingFallback ? "备用地址" : "主地址",
                                tint: usingFallback ? .orange : AppTheme.success
                            )
                        }
                    }
                    Text(activeURL.host ?? activeURL.absoluteString)
                        .font(.caption)
                        .foregroundStyle(AppTheme.mutedInk)
                        .lineLimit(1)
                    if connection.kind == .webDAV, store.nasBrowseState == .loaded {
                        let bookCount = importableItems.count
                        let inShelfCount = importableItems.filter { isItemInShelf($0) }.count
                        Text("共 \(store.nasItems.count) 项 · \(bookCount) 本电子书（\(inShelfCount) 本已在书架）")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.mutedInk)
                    }
                }
                Spacer()
            }
        }
    }

    private func bannerCard(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(AppTheme.success)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.ink)
            Spacer()
            Button {
                statusBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.mutedInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppTheme.hairline, lineWidth: 1))
    }

    private func failureCard(message: String) -> some View {
        PremiumCard {
            VStack(alignment: .leading, spacing: 12) {
                Label("无法读取目录", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(AppTheme.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("重试", action: refresh)
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                    Button("编辑连接", action: editAction)
                        .buttonStyle(.bordered)
                    if !history.isEmpty {
                        Button("返回上级", action: goBack)
                            .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var browserActions: some View {
        HStack(spacing: 10) {
            if !history.isEmpty {
                Button(action: goBack) {
                    Label("返回上级", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
            }

            if isSelecting {
                Button {
                    let targets = unimportedSelectableItems.isEmpty ? importableItems : unimportedSelectableItems
                    selectedItemIDs = Set(targets.map(\.id))
                } label: {
                    Text(unimportedSelectableItems.isEmpty ? "全选电子书" : "全选未导入 (\(unimportedSelectableItems.count))")
                }
                .buttonStyle(.bordered)

                if !selectedItemIDs.isEmpty {
                    Button("清空") {
                        selectedItemIDs.removeAll()
                    }
                    .buttonStyle(.bordered)
                }
            }

            Spacer()

            Button(action: refresh) {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
        }
        .font(.subheadline.weight(.medium))
    }

    private var batchImportBar: some View {
        VStack(spacing: 8) {
            Divider()
            if let batchProgressText {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(batchProgressText)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.ink)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 12) {
                    Text("已选 \(selectedItemIDs.count) 本")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                    Spacer()
                    Button {
                        importSelectedBatch()
                    } label: {
                        Label("批量导入书架", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .disabled(selectedItemIDs.isEmpty)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
        }
        .background(AppTheme.surface)
    }

    private func toggleSelection(_ item: NASItem) {
        guard !item.isDirectory, BookFormat.localFileFormat(for: item.url) != nil else { return }
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
        } else {
            selectedItemIDs.insert(item.id)
        }
    }

    private func importSingle(_ item: NASItem) {
        guard !importingItemIDs.contains(item.id) else { return }
        importingItemIDs.insert(item.id)
        Task {
            defer { importingItemIDs.remove(item.id) }
            let ok = await store.importNASItemWithFallback(item, from: connection)
            statusBanner = ok ? "已导入书架：\(item.name)" : store.activityMessage
        }
    }

    private func importSelectedBatch() {
        let targets = store.nasItems.filter { selectedItemIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        Task {
            var successCount = 0
            var failCount = 0
            for (index, item) in targets.enumerated() {
                batchProgressText = "正在导入 \(index + 1)/\(targets.count)：\(item.name)"
                importingItemIDs.insert(item.id)
                let ok = await store.importNASItemWithFallback(item, from: connection)
                importingItemIDs.remove(item.id)
                if ok {
                    successCount += 1
                    selectedItemIDs.remove(item.id)
                } else {
                    failCount += 1
                }
            }
            batchProgressText = nil
            isSelecting = false
            selectedItemIDs.removeAll()
            if failCount == 0 {
                statusBanner = "批量导入完成：成功导入 \(successCount) 本到书架"
            } else {
                statusBanner = "批量导入完成：成功 \(successCount) 本，失败 \(failCount) 本"
            }
        }
    }

    private func open(_ item: NASItem) {
        guard item.isDirectory else { return }
        history.append(activeURL)
        currentURL = item.url
        selectedItemIDs.removeAll()
        Task {
            let resolved = await store.browseWebDAVWithFallback(connection, path: item.url)
            currentURL = resolved
        }
    }

    private func goBack() {
        guard let previous = history.popLast() else { return }
        currentURL = previous
        selectedItemIDs.removeAll()
        Task {
            let resolved = await store.browseWebDAVWithFallback(connection, path: previous)
            currentURL = resolved
        }
    }

    private func refresh() {
        Task {
            let resolved = await store.browseWebDAVWithFallback(connection, path: activeURL)
            currentURL = resolved
        }
    }
}

struct NASFileList: View {
    var items: [NASItem]
    var isSelecting: Bool = false
    var selectedIDs: Set<UUID> = []
    var importingIDs: Set<UUID> = []
    var isInShelf: (NASItem) -> Bool = { _ in false }
    var openAction: (NASItem) -> Void
    var toggleSelectionAction: (NASItem) -> Void = { _ in }
    var importAction: (NASItem) -> Void
    var deleteAction: (NASItem) -> Void

    var body: some View {
        if items.isEmpty {
            PremiumCard {
                EmptyStateView(
                    systemImage: "folder",
                    title: "目录为空",
                    subtitle: "刷新目录，或在 NAS 上放入 TXT、EPUB、PDF 或 CBZ / ZIP 漫画。"
                )
                .frame(minHeight: 300)
            }
        } else {
            LazyVStack(spacing: 10) {
                ForEach(items) { item in
                    NASItemRow(
                        item: item,
                        isSelecting: isSelecting,
                        isSelected: selectedIDs.contains(item.id),
                        isImporting: importingIDs.contains(item.id),
                        inShelf: isInShelf(item),
                        openAction: { openAction(item) },
                        toggleSelectionAction: { toggleSelectionAction(item) },
                        importAction: { importAction(item) },
                        deleteAction: { deleteAction(item) }
                    )
                }
            }
        }
    }
}

struct NASItemRow: View {
    var item: NASItem
    var isSelecting: Bool = false
    var isSelected: Bool = false
    var isImporting: Bool = false
    var inShelf: Bool = false
    var openAction: () -> Void
    var toggleSelectionAction: () -> Void = {}
    var importAction: () -> Void
    var deleteAction: () -> Void

    private var isSupportedBook: Bool {
        !item.isDirectory && BookFormat.localFileFormat(for: item.url) != nil
    }

    private var fileIcon: String {
        if item.isDirectory { return "folder.fill" }
        switch BookFormat.localFileFormat(for: item.url) {
        case .cbz: return "photo.stack.fill"
        case .pdf: return "doc.richtext.fill"
        case .epub: return "book.closed.fill"
        case .txt: return "doc.text.fill"
        case .web, nil: return "doc.fill"
        }
    }

    var body: some View {
        Button {
            if item.isDirectory {
                openAction()
            } else if isSelecting {
                if isSupportedBook { toggleSelectionAction() }
            } else if isSupportedBook {
                importAction()
            }
        } label: {
            PremiumCard {
                HStack(spacing: 12) {
                    if isSelecting && !item.isDirectory {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? AppTheme.accent : AppTheme.mutedInk.opacity(isSupportedBook ? 0.7 : 0.25))
                            .frame(width: 26)
                    } else {
                        PremiumIcon(
                            systemName: fileIcon,
                            tint: item.isDirectory ? AppTheme.accent : (inShelf ? AppTheme.success : AppTheme.mutedInk)
                        )
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(1)
                            if inShelf {
                                SmallStatusChip(title: "已在书架", tint: AppTheme.success)
                            }
                        }
                        Text(metadata)
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    trailingControl
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if item.isDirectory {
                Button(action: openAction) {
                    Label("进入目录", systemImage: "folder")
                }
            } else if isSupportedBook {
                Button(action: importAction) {
                    Label(inShelf ? "重新导入书架" : "导入书架", systemImage: "square.and.arrow.down")
                }
            }
            Button(role: .destructive, action: deleteAction) {
                Label("从 NAS 删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        if isImporting {
            ProgressView()
                .controlSize(.small)
                .frame(width: 32, height: 32)
        } else if item.isDirectory {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.mutedInk)
        } else if !isSelecting && isSupportedBook {
            Image(systemName: inShelf ? "checkmark.circle.fill" : "arrow.down.circle")
                .font(.title3)
                .foregroundStyle(inShelf ? AppTheme.success : AppTheme.accent)
        }
    }

    private var metadata: String {
        if item.isDirectory {
            return "文件夹"
        }
        let size = item.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知大小"
        let extLabel = switch item.url.pathExtension.lowercased() {
        case "epub": "EPUB · \(size)"
        case "pdf": "PDF · \(size)"
        case "txt": "TXT · \(size)"
        case "cbz": "CBZ 漫画 · \(size)"
        case "zip": "ZIP 漫画 · \(size)"
        default: size
        }
        if let modifiedAt = item.modifiedAt {
            return "\(extLabel) · \(modifiedAt.formatted(date: .abbreviated, time: .shortened))"
        }
        return extLabel
    }
}

// MARK: - Address Validator (Public Contract Kept Compatible with Tests)

enum NASAddress {
    static func resolve(
        kind: NASKind, full: String? = nil, host: String = "", port: String = "",
        path: String = "", secure: Bool = false
    ) -> URL? {
        let schemes: [String] = switch kind {
        case .webDAV, .readerServer, .goNovel: ["http", "https"]
        case .smb: ["smb"]
        case .sftp: ["sftp"]
        }
        var components = URLComponents()
        if let full {
            let address = full.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = URLComponents(string: address),
                  schemes.contains(parsed.scheme?.lowercased() ?? ""),
                  parsed.user == nil, parsed.password == nil else { return nil }
            components = parsed
        } else {
            var hostname = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if hostname.contains(":"), !hostname.hasPrefix("[") {
                guard hostname.filter({ $0 == ":" }).count > 1 else { return nil }
                hostname = "[\(hostname)]"
            }
            components.scheme = secure ? schemes.last : schemes.first
            components.host = hostname
            let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
            if !portText.isEmpty {
                guard portText.allSatisfy(\.isNumber), let value = Int(portText),
                      (1...65535).contains(value) else { return nil }
                components.port = value
            }
            let directory = path.trimmingCharacters(in: .whitespacesAndNewlines)
            components.path = directory.hasPrefix("/") ? directory : "/" + directory
        }
        guard let host = components.host, !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/\\@?#"))) == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return components.url
    }
}

// MARK: - Simplified Dual-Address Connection Editor

struct NASConnectionEditorView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    private let editingConnection: NASConnection?
    @State private var name: String
    @State private var kind: NASKind
    @State private var primaryURLText: String
    @State private var fallbackURLText: String
    @State private var defaultPath: String
    @State private var username: String
    @State private var password: String
    @State private var isTesting = false
    @State private var testResult: NASConnectionTestResult?

    init(connection: NASConnection? = nil, initialKind: NASKind = .readerServer) {
        editingConnection = connection
        _name = State(initialValue: connection?.name ?? "")
        _kind = State(initialValue: connection?.kind ?? initialKind)
        _primaryURLText = State(initialValue: connection?.baseURL.absoluteString ?? "")
        _fallbackURLText = State(initialValue: connection?.fallbackURL?.absoluteString ?? "")
        _defaultPath = State(initialValue: connection?.defaultPath ?? "")
        _username = State(initialValue: connection?.username ?? "")
        _password = State(initialValue: connection?.password ?? "")
    }

    private var availableKinds: [NASKind] {
        var kinds: [NASKind] = [.readerServer, .webDAV]
        if let existingKind = editingConnection?.kind, !kinds.contains(existingKind) {
            kinds.append(existingKind)
        }
        return kinds
    }

    private var resolvedPrimaryURL: URL? {
        NASAddress.resolve(kind: kind, full: primaryURLText)
    }

    private var trimmedFallbackText: String {
        fallbackURLText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resolvedFallbackURL: URL? {
        guard !trimmedFallbackText.isEmpty else { return nil }
        return NASAddress.resolve(kind: kind, full: trimmedFallbackText)
    }

    private var isFallbackValid: Bool {
        trimmedFallbackText.isEmpty || resolvedFallbackURL != nil
    }

    private var canSave: Bool {
        resolvedPrimaryURL != nil && isFallbackValid
    }

    private var normalizedDefaultPath: String? {
        guard kind == .webDAV else { return nil }
        let trimmed = defaultPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本设置") {
                    Picker("服务类型", selection: $kind) {
                        ForEach(availableKinds) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    TextField("连接名称（选填）", text: $name, prompt: Text(namePlaceholder))
                }

                Section {
                    TextField("主地址", text: $primaryURLText, prompt: Text(primaryPlaceholder))
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    TextField("备用地址（选填，局域网/内网自动切换）", text: $fallbackURLText, prompt: Text(fallbackPlaceholder))
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    if kind == .webDAV {
                        TextField("默认书库目录（选填）", text: $defaultPath, prompt: Text("/Books"))
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("服务地址")
                } footer: {
                    Text(addressFooterText)
                }

                Section("账号认证（选填）") {
                    TextField("用户名", text: $username)
                        .textContentType(.username)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    SecureField("密码", text: $password)
                        .textContentType(.password)
                }

                Section {
                    Button {
                        runTest()
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "network")
                            }
                            Text(isTesting ? "正在测试连接…" : "测试连接")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(!canSave || isTesting)

                    if let testResult {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: testResult.isReachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(testResult.isReachable ? AppTheme.success : AppTheme.destructive)
                            Text(testResult.message)
                                .font(.footnote)
                                .foregroundStyle(testResult.isReachable ? AppTheme.success : AppTheme.destructive)
                        }
                    }
                }
            }
            .navigationTitle(editingConnection == nil ? "添加连接" : "编辑连接")
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!canSave)
                }
            }
            #if os(macOS)
            .frame(width: 520, height: 580)
            #endif
        }
        .onChange(of: kind) { _, _ in
            testResult = nil
        }
    }

    private var namePlaceholder: String {
        kind == .readerServer ? "例如：阅读服务器" : "例如：家庭书库 WebDAV"
    }

    private var primaryPlaceholder: String {
        switch kind {
        case .readerServer: "https://reader.example.com"
        case .webDAV: "https://dav.example.com:5006"
        case .goNovel: "http://192.168.1.100:4397/novel"
        case .smb: "smb://192.168.1.100/books"
        case .sftp: "sftp://192.168.1.100:22/"
        }
    }

    private var fallbackPlaceholder: String {
        switch kind {
        case .readerServer: "http://192.168.1.100:4396"
        case .webDAV: "http://192.168.1.100:5005"
        case .goNovel: "http://192.168.1.100:4397/novel"
        case .smb: "smb://192.168.1.100/books"
        case .sftp: "sftp://192.168.1.100:22/"
        }
    }

    private var addressFooterText: String {
        if !primaryURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && resolvedPrimaryURL == nil {
            return "主地址格式无效，请以 http:// 或 https:// 开头，且不要在地址中内嵌账号密码。"
        }
        if !isFallbackValid {
            return "备用地址格式无效，请留空或填写完整的 http:// / https:// 地址。"
        }
        return "可主地址填公网 HTTPS、备用地址填局域网地址（如 http://192.168.1.100:4396），外出与在家自动无缝回退切换。"
    }

    private func buildDraftConnection() -> NASConnection? {
        guard let primaryURL = resolvedPrimaryURL, isFallbackValid else { return nil }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return NASConnection(
            id: editingConnection?.id ?? UUID(),
            name: trimmedName.isEmpty ? defaultName(for: primaryURL) : trimmedName,
            kind: kind,
            baseURL: primaryURL,
            fallbackURL: resolvedFallbackURL,
            defaultPath: normalizedDefaultPath,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            isEnabled: true
        )
    }

    private func runTest() {
        guard let draft = buildDraftConnection() else { return }
        isTesting = true
        testResult = nil
        Task {
            let result = await store.testNASConnection(draft)
            isTesting = false
            testResult = result
        }
    }

    private func save() {
        guard let connection = buildDraftConnection() else { return }
        if editingConnection == nil {
            store.addConnection(connection)
        } else {
            store.updateConnection(connection)
        }
        dismiss()
    }

    private func defaultName(for url: URL) -> String {
        if kind == .readerServer {
            return url.host.map { "Reader · \($0)" } ?? "阅读服务器"
        }
        if kind == .webDAV {
            return url.host.map { "WebDAV · \($0)" } ?? "WebDAV 书库"
        }
        return url.host.map { "NAS · \($0)" } ?? kind.title
    }
}
