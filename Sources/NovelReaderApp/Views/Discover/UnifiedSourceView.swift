import SwiftUI

struct UnifiedSourceView: View {
    @EnvironmentObject private var store: AppStore

    @State private var keyword = ""
    @State private var selectedSourceURL: String?
    @State private var useLocalFallbackMode = false
    @State private var showServerSourcesSheet = false
    @State private var showAddReaderServerSheet = false
    @State private var isSetupBannerDismissed = false

    @State private var busyAddingIDs: Set<String> = []
    @State private var busyOpeningIDs: Set<String> = []
    @State private var readerBook: Book?
    @State private var localActionBookIDs: Set<UUID> = []

    @FocusState private var isSearchFocused: Bool

    private var hasReaderServer: Bool {
        store.readerServerConnection != nil
    }

    private var isUsingReaderServer: Bool {
        hasReaderServer && !useLocalFallbackMode
    }

    private var enabledServerSources: [ReaderServerBookSource] {
        store.readerServerSources.filter(\.isEnabled)
    }

    private var enabledLocalSourcesCount: Int {
        store.sources.filter(\.isEnabled).count
    }

    private var isCurrentlySearching: Bool {
        isUsingReaderServer ? store.isReaderServerSearching : store.isSourceSearching
    }

    var body: some View {
        NavigationStack {
            AppScreen {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        headerRow
                            .padding(.top, 14)

                        if !hasReaderServer && !isSetupBannerDismissed {
                            readerServerIntroBanner
                        } else if hasReaderServer && useLocalFallbackMode {
                            localFallbackNoticeBar
                        }

                        searchBarCard

                        if isUsingReaderServer {
                            serverSourceFilterBar
                            serverSearchBody
                        } else {
                            localSearchBody
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 28)
                }
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
            }
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if isUsingReaderServer {
                        Button {
                            showServerSourcesSheet = true
                        } label: {
                            Label("书源", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    } else {
                        NavigationLink {
                            BookSourceManagementView()
                                .environmentObject(store)
                        } label: {
                            Label("本地书源", systemImage: "books.vertical")
                        }
                    }
                }
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        isSearchFocused = false
                    }
                }
                #endif
            }
            .task(id: store.readerServerConnection?.id) {
                guard store.readerServerConnection != nil else { return }
                if store.readerServerSources.isEmpty {
                    await store.loadReaderServerBookSources()
                }
            }
            .sheet(isPresented: $showServerSourcesSheet) {
                ReaderServerSourcesSheet(
                    onSwitchToLocalMode: {
                        showServerSourcesSheet = false
                        useLocalFallbackMode = true
                    }
                )
                .environmentObject(store)
            }
            .sheet(isPresented: $showAddReaderServerSheet) {
                NASConnectionEditorView(initialKind: .readerServer)
                    .environmentObject(store)
            }
            #if os(macOS)
            .sheet(item: $readerBook) { book in
                ReaderView(book: book)
                    .environmentObject(store)
                    .frame(minWidth: 620, minHeight: 650)
            }
            #else
            .fullScreenCover(item: $readerBook) { book in
                ReaderView(book: book)
                    .environmentObject(store)
            }
            #endif
        }
    }

    // MARK: - Header & Banners

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("书源")
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(AppTheme.ink)
                Text(headerSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.mutedInk)
                    .lineLimit(1)
            }
            Spacer()
            if isUsingReaderServer {
                Button {
                    showServerSourcesSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption.weight(.semibold))
                        Text(store.isLoadingReaderServerSources ? "加载中" : "\(enabledServerSources.count) 源")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(AppTheme.accent.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var headerSubtitle: String {
        if isUsingReaderServer {
            let name = store.readerServerConnection?.name ?? "阅读服务器"
            if store.isLoadingReaderServerSources {
                return "正在同步 \(name) 书源列表…"
            }
            return "\(name) · 已启用 \(enabledServerSources.count) 个质检书源"
        }
        return enabledLocalSourcesCount == 0
            ? "本机离线模式 · 暂无启用书源"
            : "本机离线模式 · 已启用 \(enabledLocalSourcesCount) 个书源"
    }

    private var readerServerIntroBanner: some View {
        PremiumCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    PremiumIcon(systemName: "server.rack", tint: AppTheme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("连接 Reader 阅读服务器")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text("连接后可直接使用服务器维护的质检书源搜索，并将书籍一键同步到云端书架。")
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            isSetupBannerDismissed = true
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.mutedInk)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起提示")
                }

                HStack(spacing: 10) {
                    Button {
                        showAddReaderServerSheet = true
                    } label: {
                        Label("配置阅读服务器", systemImage: "plus.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .controlSize(.small)

                    Spacer()
                }
            }
        }
    }

    private var localFallbackNoticeBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "iphone")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.mutedInk)
            Text("当前正在使用本机离线书源")
                .font(.caption)
                .foregroundStyle(AppTheme.mutedInk)
            Spacer()
            Button("切回服务器书源") {
                useLocalFallbackMode = false
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.accent)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppTheme.hairline, lineWidth: 1))
    }

    // MARK: - Search Bar & Filter Pills

    private var searchBarCard: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppTheme.mutedInk)
                TextField("搜索书名或作者", text: $keyword)
                    .textFieldStyle(.plain)
                    .foregroundStyle(AppTheme.ink)
                    .submitLabel(.search)
                    .focused($isSearchFocused)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { triggerSearch() }
                if !keyword.isEmpty {
                    Button {
                        keyword = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(AppTheme.mutedInk.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(AppTheme.hairline, lineWidth: 1)
            )

            Button {
                if isCurrentlySearching {
                    stopSearch()
                } else {
                    triggerSearch()
                }
            } label: {
                Text(isCurrentlySearching ? "停止" : "搜索")
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 56, minHeight: 42)
            }
            .buttonStyle(.borderedProminent)
            .tint(isCurrentlySearching ? AppTheme.destructive : AppTheme.accent)
            .disabled(!isCurrentlySearching && keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder
    private var serverSourceFilterBar: some View {
        if !enabledServerSources.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterChip(
                        title: "全部启用源 (\(enabledServerSources.count))",
                        isSelected: selectedSourceURL == nil
                    ) {
                        selectSourceFilter(nil)
                    }

                    ForEach(enabledServerSources) { source in
                        filterChip(
                            title: source.bookSourceName,
                            isSelected: selectedSourceURL == source.bookSourceUrl
                        ) {
                            selectSourceFilter(source.bookSourceUrl)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : AppTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    isSelected ? AppTheme.accent : AppTheme.surface,
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .stroke(isSelected ? Color.clear : AppTheme.hairline, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Reader Server Search Body

    @ViewBuilder
    private var serverSearchBody: some View {
        if store.isReaderServerSearching {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(AppTheme.accent)
                HStack {
                    Text(store.activityMessage.isEmpty ? "正在搜索阅读服务器书源…" : store.activityMessage)
                        .font(.caption)
                        .foregroundStyle(AppTheme.mutedInk)
                        .lineLimit(1)
                    Spacer()
                    Text("\(store.readerServerSearchResults.count) 本")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .padding(.horizontal, 2)
        }

        if let error = store.readerServerSearchError {
            PremiumCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label("搜索未完成", systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(AppTheme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("重试") {
                            triggerSearch()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                        .controlSize(.small)

                        Button("查看书源") {
                            showServerSourcesSheet = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        if store.readerServerSearchResults.isEmpty && !store.isReaderServerSearching && store.readerServerSearchError == nil {
            PremiumCard {
                EmptyStateView(
                    systemImage: "text.magnifyingglass",
                    title: keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "搜索全网小说" : "未找到匹配结果",
                    subtitle: keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "输入书名或作者回车即搜，结果来自阅读服务器的已启用书源。"
                        : "可以换一个关键词，或切换上方书源筛选重试。"
                )
                .frame(minHeight: 280)
            }
        } else if !store.readerServerSearchResults.isEmpty {
            HStack {
                PremiumSectionLabel(title: "搜索结果（\(store.readerServerSearchResults.count)）")
                Spacer()
            }
            let serverBaseURL = store.readerServerConnection.map { store.activeBaseURL(for: $0) }
            ForEach(store.readerServerSearchResults) { item in
                let existing = existingShelfBook(for: item)
                ReaderServerSearchResultCard(
                    item: item,
                    serverBaseURL: serverBaseURL,
                    alreadyInShelf: existing != nil,
                    isAdding: busyAddingIDs.contains(item.id),
                    isOpening: busyOpeningIDs.contains(item.id),
                    onAdd: { addServerResult(item) },
                    onReadNow: { readServerResultNow(item, existing: existing) }
                )
            }
        }
    }

    // MARK: - Local Offline Book Source Fallback Body

    @ViewBuilder
    private var localSearchBody: some View {
        if enabledLocalSourcesCount == 0 && !store.isSourceSearching {
            PremiumCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("还没有启用本机书源")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                    Text("可以一键添加内置推荐书源，或导入自己的 Legado / 元阅 JSON 书源。")
                        .font(.callout)
                        .foregroundStyle(AppTheme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button {
                            store.installBuiltInBookSources()
                        } label: {
                            Label("添加推荐书源", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)

                        NavigationLink {
                            BookSourceManagementView()
                                .environmentObject(store)
                        } label: {
                            Label("导入/管理", systemImage: "books.vertical")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        if store.isSourceSearching {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: store.sourceSearchProgress)
                    .tint(AppTheme.accent)
                HStack {
                    Text(store.activityMessage.isEmpty ? "正在搜索本机书源…" : store.activityMessage)
                        .font(.caption)
                        .foregroundStyle(AppTheme.mutedInk)
                        .lineLimit(1)
                    Spacer()
                    Text("\(store.searchResults.count) 本")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .padding(.horizontal, 2)
        }

        if store.searchResults.isEmpty && !store.isSourceSearching {
            if enabledLocalSourcesCount > 0 {
                PremiumCard {
                    EmptyStateView(
                        systemImage: "magnifyingglass",
                        title: "本机书源搜索",
                        subtitle: "输入书名或作者开始并发搜索 \(enabledLocalSourcesCount) 个已启用本地书源。"
                    )
                    .frame(minHeight: 260)
                }
            }
        } else if !store.searchResults.isEmpty {
            PremiumSectionLabel(title: "本机书源结果（\(store.searchResults.count)）")
            ForEach(store.searchResults) { result in
                LocalSourceResultCard(
                    result: result,
                    existingBook: store.books.first { $0.remoteBookURL == result.bookURL },
                    isAdding: localActionBookIDs.contains(result.id),
                    onAdd: { addLocalResult(result) },
                    onReadNow: { book in readerBook = book },
                    onDownload: {
                        Task { await store.downloadSearchResult(result) }
                    }
                )
                .environmentObject(store)
            }
        }
    }

    // MARK: - Actions

    private func triggerSearch() {
        isSearchFocused = false
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isUsingReaderServer {
            store.startReaderServerSearch(keyword: trimmed, sourceURL: selectedSourceURL)
        } else {
            store.startSearch(keyword: trimmed)
        }
    }

    private func stopSearch() {
        isSearchFocused = false
        if isUsingReaderServer {
            store.cancelReaderServerSearch()
        } else {
            store.cancelSourceSearch()
        }
    }

    private func selectSourceFilter(_ sourceURL: String?) {
        selectedSourceURL = sourceURL
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && isUsingReaderServer {
            store.startReaderServerSearch(keyword: trimmed, sourceURL: sourceURL)
        }
    }

    private func existingShelfBook(for item: ReaderServerSearchBook) -> Book? {
        store.books.first { book in
            (book.remoteBookURLString ?? book.remoteBookURL?.absoluteString) == item.bookUrl
        }
    }

    private func addServerResult(_ item: ReaderServerSearchBook) {
        guard !busyAddingIDs.contains(item.id) else { return }
        busyAddingIDs.insert(item.id)
        Task {
            defer { busyAddingIDs.remove(item.id) }
            _ = await store.addReaderServerSearchBookToShelf(item, openAfterAdding: false)
        }
    }

    private func readServerResultNow(_ item: ReaderServerSearchBook, existing: Book?) {
        if let existing, !existing.chapters.isEmpty {
            store.selectedBook = existing
            readerBook = existing
            return
        }
        guard !busyOpeningIDs.contains(item.id) else { return }
        busyOpeningIDs.insert(item.id)
        Task {
            defer { busyOpeningIDs.remove(item.id) }
            if let book = await store.addReaderServerSearchBookToShelf(item, openAfterAdding: true) {
                readerBook = book
            }
        }
    }

    private func addLocalResult(_ result: SearchResult) {
        guard !localActionBookIDs.contains(result.id) else { return }
        localActionBookIDs.insert(result.id)
        Task {
            defer { localActionBookIDs.remove(result.id) }
            await store.addSearchResultToShelf(result)
        }
    }
}

// MARK: - Reader Server Result Card

private struct ReaderServerSearchResultCard: View {
    var item: ReaderServerSearchBook
    var serverBaseURL: URL?
    var alreadyInShelf: Bool
    var isAdding: Bool
    var isOpening: Bool
    var onAdd: () -> Void
    var onReadNow: () -> Void

    private var cleanedIntro: String {
        (item.intro ?? "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var authorText: String {
        let trimmed = (item.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知作者" : trimmed
    }

    private var sourceLabel: String {
        let trimmed = (item.originName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "服务器书源" : trimmed
    }

    var body: some View {
        PremiumCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .top, spacing: 12) {
                    SearchBookThumb(coverURLString: item.coverUrl, baseURL: serverBaseURL)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.name)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            SmallStatusChip(title: sourceLabel, tint: AppTheme.accent)
                        }

                        HStack(spacing: 6) {
                            Text(authorText)
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.mutedInk)
                                .lineLimit(1)
                            if let wordCount = item.wordCount?.trimmingCharacters(in: .whitespacesAndNewlines), !wordCount.isEmpty {
                                Text("· \(wordCount)")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.mutedInk)
                                    .lineLimit(1)
                            }
                        }

                        if let latest = item.latestChapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !latest.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "clock")
                                    .font(.caption2)
                                Text(latest)
                                    .lineLimit(1)
                            }
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedInk)
                        }

                        if !cleanedIntro.isEmpty {
                            Text(cleanedIntro)
                                .font(.caption)
                                .foregroundStyle(AppTheme.ink.opacity(0.72))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                HStack(spacing: 10) {
                    Spacer()

                    Button(action: onAdd) {
                        Group {
                            if isAdding {
                                ProgressView().controlSize(.small)
                            } else if alreadyInShelf {
                                Label("已在书架", systemImage: "checkmark")
                            } else {
                                Label("加入书架", systemImage: "plus")
                            }
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(alreadyInShelf ? AppTheme.success : AppTheme.accent)
                    .disabled(alreadyInShelf || isAdding || isOpening)

                    Button(action: onReadNow) {
                        Group {
                            if isOpening {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("准备中")
                                }
                            } else {
                                Label("立即阅读", systemImage: "book.fill")
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .disabled(isAdding || isOpening)
                }
            }
        }
    }
}

private struct SearchBookThumb: View {
    var coverURLString: String?
    var baseURL: URL?

    private var url: URL? {
        guard let raw = coverURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw)
        }
        if let baseURL {
            return URL(string: raw, relativeTo: baseURL)?.absoluteURL
        }
        return nil
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(AppTheme.accent.opacity(0.10))

            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        placeholderIcon
                    }
                }
            } else {
                placeholderIcon
            }
        }
        .frame(width: 52, height: 74)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(AppTheme.hairline, lineWidth: 0.5)
        )
    }

    private var placeholderIcon: some View {
        Image(systemName: "book.closed.fill")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(AppTheme.accent.opacity(0.75))
    }
}

// MARK: - Local Source Result Card

private struct LocalSourceResultCard: View {
    @EnvironmentObject private var store: AppStore
    var result: SearchResult
    var existingBook: Book?
    var isAdding: Bool
    var onAdd: () -> Void
    var onReadNow: (Book) -> Void
    var onDownload: () -> Void

    var body: some View {
        let downloadTask = store.downloadTask(for: result)
        let isActiveDownload = downloadTask.map { $0.state == .running || $0.state == .queued || $0.state == .paused } ?? false

        PremiumCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    PremiumIcon(systemName: "book.closed.fill", tint: AppTheme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(result.title)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            SmallStatusChip(title: result.sourceName, tint: AppTheme.accent)
                        }
                        Text(result.author.isEmpty ? "未知作者" : result.author)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.mutedInk)
                            .lineLimit(1)
                        if !result.summary.isEmpty {
                            Text(result.summary)
                                .font(.caption)
                                .foregroundStyle(AppTheme.ink.opacity(0.7))
                                .lineLimit(2)
                        }
                    }
                }

                HStack(spacing: 10) {
                    Spacer()

                    if let existingBook {
                        Button {
                            onReadNow(existingBook)
                        } label: {
                            Label("立即阅读", systemImage: "book.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                    } else {
                        Button(action: onAdd) {
                            if isAdding {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("加入书架", systemImage: "plus")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isAdding)

                        Button(action: onDownload) {
                            Label(isActiveDownload ? "下载中" : "下载整书", systemImage: isActiveDownload ? "arrow.down.circle.fill" : "arrow.down.circle")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                        .disabled(isActiveDownload)
                    }
                }
            }
        }
    }
}

// MARK: - Reader3 Server Book Sources Sheet

private struct ReaderServerSourcesSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var onSwitchToLocalMode: () -> Void

    @State private var filterText = ""
    @State private var updatingSourceURLs: Set<String> = []

    private var filteredSources: [ReaderServerBookSource] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.readerServerSources }
        return store.readerServerSources.filter { source in
            source.bookSourceName.localizedCaseInsensitiveContains(query)
                || (source.bookSourceGroup ?? "").localizedCaseInsensitiveContains(query)
                || source.bookSourceUrl.localizedCaseInsensitiveContains(query)
        }
    }

    private var enabledCount: Int {
        store.readerServerSources.filter(\.isEnabled).count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.isLoadingReaderServerSources && store.readerServerSources.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在从阅读服务器读取书源…")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.mutedInk)
                        }
                        .padding(.vertical, 8)
                    } else if filteredSources.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(store.readerServerSources.isEmpty ? "服务器暂无书源" : "没有匹配的书源")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                            Text("下拉可重新从阅读服务器拉取最新书源列表。")
                                .font(.caption)
                                .foregroundStyle(AppTheme.mutedInk)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(Array(filteredSources.enumerated()), id: \.element.id) { offset, source in
                            sourceRow(source, displayIndex: offset + 1)
                        }
                    }
                } header: {
                    Text("服务器书源（已启用 \(enabledCount) / \(store.readerServerSources.count)）")
                } footer: {
                    Text("由阅读服务器统一管理，修改开关即时同步。")
                }

                Section("离线备用") {
                    Button {
                        onSwitchToLocalMode()
                    } label: {
                        Label("切换到本机离线书源搜索", systemImage: "iphone")
                            .foregroundStyle(AppTheme.ink)
                    }

                    NavigationLink {
                        BookSourceManagementView()
                            .environmentObject(store)
                    } label: {
                        Label("管理本机离线书源（\(store.sources.count)）", systemImage: "books.vertical")
                            .foregroundStyle(AppTheme.ink)
                    }
                }
            }
            .searchable(text: $filterText, prompt: "筛选书源名称或分组")
            .refreshable {
                await store.loadReaderServerBookSources()
            }
            .navigationTitle("书源管理")
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await store.loadReaderServerBookSources() }
                    } label: {
                        if store.isLoadingReaderServerSources {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(store.isLoadingReaderServerSources)
                }
            }
            .task {
                if store.readerServerSources.isEmpty {
                    await store.loadReaderServerBookSources()
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 540)
            #endif
        }
    }

    private func sourceRow(_ source: ReaderServerBookSource, displayIndex: Int) -> some View {
        let isUpdating = updatingSourceURLs.contains(source.bookSourceUrl)
        let groupTags = parsedGroupTags(source.bookSourceGroup)

        return HStack(spacing: 12) {
            Text("\(displayIndex)")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(AppTheme.mutedInk)
                .frame(minWidth: 26, alignment: .trailing)

            VStack(alignment: .leading, spacing: 4) {
                Text(source.bookSourceName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1)

                if !groupTags.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(groupTags.prefix(3), id: \.self) { tag in
                            SmallStatusChip(title: tag, tint: AppTheme.accent)
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            if isUpdating {
                ProgressView()
                    .controlSize(.small)
            } else {
                Toggle("", isOn: Binding(
                    get: { source.isEnabled },
                    set: { newValue in
                        toggleSource(source, enabled: newValue)
                    }
                ))
                .labelsHidden()
                .tint(AppTheme.accent)
            }
        }
        .padding(.vertical, 2)
    }

    private func parsedGroupTags(_ group: String?) -> [String] {
        guard let raw = group?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        return raw
            .components(separatedBy: CharacterSet(charactersIn: ",，;；|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func toggleSource(_ source: ReaderServerBookSource, enabled: Bool) {
        updatingSourceURLs.insert(source.bookSourceUrl)
        Task {
            defer { updatingSourceURLs.remove(source.bookSourceUrl) }
            await store.setReaderServerBookSourceEnabled(source, enabled: enabled)
        }
    }
}
