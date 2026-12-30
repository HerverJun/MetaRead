import Foundation
import SwiftUI

private struct ReaderServerEnvelope<T: Decodable>: Decodable {
    var isSuccess: Bool
    var errorMsg: String?   // optional — server may omit it on success
    var data: T?            // optional — server sends null when isSuccess=false
}

private struct ReaderServerStatusEnvelope: Decodable {
    var isSuccess: Bool
    var errorMsg: String?
}

struct ReaderServerShelfBook: Decodable, Sendable {
    var bookUrl: String
    var tocUrl: String?
    var originName: String?
    var name: String
    var author: String?
    var coverUrl: String?
    var intro: String?
    var durChapterTitle: String?
    var durChapterIndex: Int?
}

struct ReaderServerChapter: Decodable, Sendable {
    var url: String?
    var title: String
    var index: Int?
}

struct ReaderServerRoute: Sendable {
    var book: ReaderServerShelfBook
    var chapters: [ReaderServerChapter]
}

struct NASConnectionTestResult: Sendable, Equatable {
    var isReachable: Bool
    var matchedURL: URL?
    var isFallback: Bool
    var message: String
}

struct ReaderServerSyncFeedback: Sendable, Equatable {
    enum Tone: Sendable, Equatable {
        case success
        case info
        case failure
    }

    var tone: Tone
    var title: String
    var detail: String
    var timestamp: Date
}

private enum ReaderServerReachabilityOutcome: Sendable {
    case reachable(URL, isFallback: Bool)
    case unauthorized(URL)
    case unreachable(String)
}

private enum ReaderServerReadError: LocalizedError {
    case emptyDirectory
    case chapterNotMatched
    case emptyContent

    var errorDescription: String? {
        switch self {
        case .emptyDirectory:
            "服务器已连接，但这本书的书源目录已失效。请在阅读服务器中为这本书换源，再重新读取；本地缓存不会删除。"
        case .chapterNotMatched:
            "服务器上的书源已变化，但无法唯一匹配当前章节。为避免读错章节，已停止读取；请从服务器书架确认目录。"
        case .emptyContent:
            "服务器返回了空正文，未将此章标记为已缓存。请稍后重试或在服务器中检查书源。"
        }
    }
}

enum ReaderServerChapterMatching {
    static func titleKey(_ title: String) -> String {
        // Ignore source-specific reward notes, but retain meaningful parts such as (上)/(下).
        let withoutNote = title.replacingOccurrences(
            of: #"[（(][^（(]*(?:盟主|加更|月票|求订阅|求票).*$"#,
            with: "", options: .regularExpression
        )
        return withoutNote.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
        }.map(String.init).joined()
    }
}

/// Preserves complete raw JSON payloads of Reader3 book sources keyed by `(storeID, bookSourceUrl)`
/// so toggling `enabled` never overwrites or strips rule fields managed by server-side scripts.
@MainActor
private enum ReaderServerSourceRawCache {
    static var byStore: [ObjectIdentifier: [String: Data]] = [:]

    static func store(_ rawMap: [String: Data], for store: AppStore) {
        byStore[ObjectIdentifier(store)] = rawMap
    }

    static func rawData(for sourceURL: String, in store: AppStore) -> Data? {
        byStore[ObjectIdentifier(store)]?[sourceURL]
    }

    static func update(_ data: Data, for sourceURL: String, in store: AppStore) {
        let key = ObjectIdentifier(store)
        var map = byStore[key] ?? [:]
        map[sourceURL] = data
        byStore[key] = map
    }
}

private enum ReaderServerQueryEncoding {
    private static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func makeURL(baseURL: URL, path: String, queryParameters: [(String, String)] = []) -> URL? {
        let normalizedBase = normalizedBaseURL(baseURL)
        let targetURL: URL
        if path.isEmpty {
            targetURL = normalizedBase
        } else {
            guard let resolved = URL(string: path, relativeTo: normalizedBase)?.absoluteURL else {
                return nil
            }
            targetURL = resolved
        }
        guard !queryParameters.isEmpty else { return targetURL }
        guard var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: true) else {
            return nil
        }
        let encodedPairs = queryParameters.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
        if let existing = components.percentEncodedQuery, !existing.isEmpty {
            components.percentEncodedQuery = "\(existing)&\(encodedPairs)"
        } else {
            components.percentEncodedQuery = encodedPairs
        }
        return components.url
    }

    static func normalizedBaseURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url
        }
        if components.path.isEmpty {
            components.path = "/"
        } else if !components.path.hasSuffix("/") {
            components.path += "/"
        }
        return components.url ?? url
    }
}

extension AppStore {
    func canLoadReaderServerContent(for book: Book) -> Bool {
        book.novelIdentity != nil || isReaderServerBackedBook(book)
    }

    @discardableResult
    func loadChapterContentIfNeeded(bookID: UUID, chapterIndex: Int) async -> Bool {
        if let book = books.first(where: { $0.id == bookID }), book.chapters.indices.contains(chapterIndex),
           let pending = prefetchTasks[book.chapters[chapterIndex].id], await pending.value { return true }
        return await readChapter(bookID: bookID, chapterIndex: chapterIndex, silent: false)
    }

    func readChapter(bookID: UUID, chapterIndex: Int, silent: Bool) async -> Bool {
        do { try hydrateIfNeeded(bookID) } catch { activityMessage = error.localizedDescription; return false }
        func report(_ message: String) { if !silent { activityMessage = message } }
        if books.first(where: { $0.id == bookID })?.novelIdentity != nil {
            do { try await loadNovelChapter(bookID: bookID, chapterIndex: chapterIndex, persistImmediately: !silent); return true }
            catch { report(error.localizedDescription); return false }
        }
        guard let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              books[bookIndex].chapters.indices.contains(chapterIndex) else {
            report("未找到要阅读的章节")
            return false
        }
        let chapter = books[bookIndex].chapters[chapterIndex]
        guard chapter.localText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        guard isReaderServerBackedBook(books[bookIndex]) else {
            return false
        }
        guard let remoteBookURLString = books[bookIndex].remoteBookURLString ?? books[bookIndex].remoteBookURL?.absoluteString,
              let connection = readerServerConnection else {
            report("Reader 服务不可用，无法在线读取正文")
            return false
        }

        let requestedBook = books[bookIndex]
        report("正在从 Reader 服务读取：\(chapter.title)")
        do {
            let content = try await readerServerContent(for: requestedBook, chapter: chapter, connection: connection)
            try Task.checkCancellation()
            guard let latestBook = books.first(where: { $0.id == bookID }),
                  latestBook.chapters.indices.contains(chapterIndex),
                  latestBook.chapters[chapterIndex].id == chapter.id,
                  (latestBook.remoteBookURLString ?? latestBook.remoteBookURL?.absoluteString) == remoteBookURLString else {
                return false
            }
            storeReaderServerContent(content, bookID: bookID, chapterIndex: chapterIndex)
            if !silent { try await flushSave() }
            report("已读取并缓存：\(chapter.title)")
            return true
        } catch let error as ReaderServerReadError {
            report(error.localizedDescription)
            return false
        } catch let appErr as AppServiceError {
            // Server returned isSuccess:false with an errorMsg
            report(appErr.localizedDescription)
            return false
        } catch {
            let nsErr = error as NSError
            let isNetworkError = nsErr.domain == NSURLErrorDomain
            if isNetworkError {
                switch nsErr.code {
                case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                    report("当前无网络连接")
                case NSURLErrorTimedOut:
                    report("连接超时，服务器可能不在线")
                case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
                    report("无法连接到阅读服务器，请检查地址和端口")
                default:
                    report("网络错误：\(nsErr.localizedDescription)")
                }
            } else if let decodingErr = error as? DecodingError {
                // JSON format mismatch
                report("服务器返回了无法识别的格式，请确认 Reader 版本兼容")
                _ = decodingErr
            } else {
                report("读取失败：\(nsErr.localizedDescription)")
            }
            return false
        }
    }

    func isReaderServerBackedBook(_ book: Book) -> Bool {
        if book.novelIdentity != nil { return false }
        if book.isReaderServerBacked == true { return true }
        guard book.format == .web, book.remoteBookURL != nil else { return false }
        return !sources.contains { $0.name == book.sourceName }
    }

    func syncLocalReadingStateWithReaderServerIfNeeded() async {
        guard !pendingReaderSyncBookIDs.isEmpty else { return }
        await syncLocalReadingStateWithReaderServer(manual: false)
    }

    func syncLocalReadingStateWithReaderServer(manual: Bool = false) async {
        guard let connection = readerServerConnection else {
            isReaderServerReachable = false
            let msg = "还没有配置阅读服务器"
            activityMessage = msg
            if manual {
                readerServerSyncFeedback = ReaderServerSyncFeedback(
                    tone: .failure,
                    title: "无法同步进度",
                    detail: msg,
                    timestamp: .now
                )
            }
            return
        }

        guard !isReaderServerSyncing else { return }
        isReaderServerSyncing = true
        if manual {
            readerServerSyncFeedback = nil
        }
        activityMessage = "正在连接阅读服务器…"
        defer { isReaderServerSyncing = false }

        let probe = await probeReaderServerReachability(connection)
        let matchedURL: URL
        let usedFallback: Bool
        switch probe {
        case .reachable(let url, let isFallback):
            isReaderServerReachable = true
            matchedURL = url
            usedFallback = isFallback
        case .unauthorized:
            isReaderServerReachable = false
            let msg = "认证失败（401），请检查阅读服务器用户名和密码"
            activityMessage = msg
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .failure,
                title: "进度同步失败",
                detail: msg,
                timestamp: .now
            )
            return
        case .unreachable(let reason):
            isReaderServerReachable = false
            let pendingCount = pendingReaderSyncBookIDs.count
            let msg = pendingCount > 0
                ? "无法连接阅读服务器（\(reason)），已保留 \(pendingCount) 本待同步"
                : "无法连接阅读服务器：\(reason)"
            activityMessage = msg
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .failure,
                title: "连接失败",
                detail: msg,
                timestamp: .now
            )
            return
        }

        let routeLabel = routeTag(for: matchedURL, isFallback: usedFallback)
        let pendingIDs = pendingReaderSyncBookIDs
        var completedIDs = Set<UUID>()
        var pushedCount = 0
        var localOnlyCount = 0
        var lastFailureMessage: String?

        if !pendingIDs.isEmpty {
            activityMessage = "正在上传 \(pendingIDs.count) 本阅读进度…"
            for bookID in pendingIDs {
                guard let book = books.first(where: { $0.id == bookID }) else {
                    completedIDs.insert(bookID)
                    continue
                }

                guard isReaderServerBackedBook(book) else {
                    localOnlyCount += 1
                    completedIDs.insert(bookID)
                    continue
                }

                do {
                    try await pushProgress(book, toReaderServer: connection)
                    pushedCount += 1
                    completedIDs.insert(bookID)
                } catch {
                    lastFailureMessage = Self.describeNetworkError(error)
                }
            }

            pendingReaderSyncBookIDs.subtract(completedIDs)
            if !completedIDs.isEmpty {
                lastReaderServerSyncAt = .now
            }
            persistReaderSyncState()
        }

        // On manual sync, also run a lightweight shelf progress check (single GET) so users get
        // immediate two-way confirmation even when local pendingReaderSyncBookIDs is empty.
        var pulledCount = 0
        var pullErrorMessage: String?
        if manual && lastFailureMessage == nil {
            activityMessage = "正在核对服务器阅读进度…"
            do {
                pulledCount = try await pullRemoteProgressSnapshot(from: connection)
                lastReaderServerSyncAt = .now
                persistReaderSyncState()
            } catch {
                pullErrorMessage = Self.describeNetworkError(error)
            }
        }

        let readerBackedCount = books.filter { isReaderServerBackedBook($0) }.count
        let localBookCount = max(0, books.count - readerBackedCount)

        if let failure = lastFailureMessage ?? pullErrorMessage {
            let remaining = pendingReaderSyncBookIDs.count
            let detail: String
            if pushedCount > 0 || remaining > 0 {
                detail = "已上传 \(pushedCount) 本，仍有 \(remaining) 本失败（\(routeLabel)）：\(failure)"
            } else {
                detail = "通过\(routeLabel)核对失败：\(failure)"
            }
            activityMessage = detail
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .failure,
                title: "进度同步未完成",
                detail: detail,
                timestamp: .now
            )
            return
        }

        if pushedCount > 0 || pulledCount > 0 {
            var parts: [String] = []
            if pushedCount > 0 { parts.append("上传 \(pushedCount) 本") }
            if pulledCount > 0 { parts.append("拉回更新 \(pulledCount) 本") }
            if localOnlyCount > 0 { parts.append("跳过 \(localOnlyCount) 本纯本地/WebDAV 书") }
            let detail = "已通过\(routeLabel)完成进度同步（\(parts.joined(separator: "，"))）。"
            activityMessage = detail
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .success,
                title: "进度同步成功",
                detail: detail,
                timestamp: .now
            )
        } else if localOnlyCount > 0 {
            let detail = "已通过\(routeLabel)连接，本机书架进度已保留；纯本地/WebDAV 导入书籍不上传至阅读服务器。"
            activityMessage = detail
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .info,
                title: "无需上传进度",
                detail: detail,
                timestamp: .now
            )
        } else if readerBackedCount == 0 && localBookCount > 0 {
            let detail = "已通过\(routeLabel)连接成功。当前书架仅含 \(localBookCount) 本本地/WebDAV 书（仅本机保存进度），在线书源书籍才会同步到阅读服务器。"
            activityMessage = detail
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .info,
                title: "当前无待同步记录",
                detail: detail,
                timestamp: .now
            )
        } else {
            let detail = "已通过\(routeLabel)核对 \(readerBackedCount) 本在线书籍，阅读进度均已是最新，无待同步记录。"
            activityMessage = detail
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .info,
                title: "进度已是最新",
                detail: detail,
                timestamp: .now
            )
        }
    }

    private func pullRemoteProgressSnapshot(from connection: NASConnection) async throws -> Int {
        let shelf: ReaderServerEnvelope<[ReaderServerShelfBook]> = try await readerServerGET(
            "reader3/getShelfBookWithCacheInfo",
            timeout: 8,
            connection: connection
        )
        guard shelf.isSuccess, let shelfBooks = shelf.data else {
            throw AppServiceError.serverError(shelf.errorMsg ?? "读取服务器进度失败")
        }

        var updatedCount = 0
        for shelfBook in shelfBooks {
            guard let remoteIndex = shelfBook.durChapterIndex, remoteIndex >= 0 else { continue }
            guard let bookIndex = books.firstIndex(where: {
                ($0.remoteBookURLString ?? $0.remoteBookURL?.absoluteString) == shelfBook.bookUrl
                    || (URL(string: shelfBook.bookUrl) != nil && $0.remoteBookURL == URL(string: shelfBook.bookUrl))
            }) else {
                continue
            }
            let localBook = books[bookIndex]
            guard !pendingReaderSyncBookIDs.contains(localBook.id),
                  !localBook.chapters.isEmpty else {
                continue
            }
            let targetLocalIndex = localBook.chapters.firstIndex(where: { ($0.remoteIndex ?? $0.index) == remoteIndex })
                ?? min(remoteIndex, localBook.chapters.count - 1)
            guard localBook.chapters.indices.contains(targetLocalIndex),
                  localBook.progress.chapterIndex != targetLocalIndex else {
                continue
            }
            let denominator = max(localBook.chapters.count - 1, 1)
            books[bookIndex].progress = ReadingProgress(
                chapterIndex: targetLocalIndex,
                scrollOffset: 0,
                percentage: Double(targetLocalIndex) / Double(denominator)
            )
            books[bookIndex].status = targetLocalIndex > 0 ? .reading : books[bookIndex].status
            books[bookIndex].updatedAt = .now
            if selectedBook?.id == books[bookIndex].id {
                selectedBook = books[bookIndex]
            }
            updatedCount += 1
        }
        if updatedCount > 0 {
            saveMetadata()
        }
        return updatedCount
    }

    private func routeTag(for url: URL, isFallback: Bool) -> String {
        let host = url.host ?? url.absoluteString
        let kind = isFallback ? "备用地址" : "主地址"
        return "\(kind)（\(host)）"
    }

    func syncReaderServerShelfToLocal() async {
        guard let connection = readerServerConnection else {
            isReaderServerReachable = false
            let msg = "还没有配置阅读服务器"
            activityMessage = msg
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .failure,
                title: "无法同步书架",
                detail: msg,
                timestamp: .now
            )
            return
        }

        guard !isReaderServerSyncing else { return }
        isReaderServerSyncing = true
        readerServerSyncFeedback = nil
        activityMessage = "正在同步阅读服务器书架…"
        defer { isReaderServerSyncing = false }

        do {
            let shelf: ReaderServerEnvelope<[ReaderServerShelfBook]> = try await readerServerGET("reader3/getShelfBookWithCacheInfo", connection: connection)
            isReaderServerReachable = true
            guard shelf.isSuccess, let shelfBooks = shelf.data else {
                let msg = shelf.errorMsg?.isEmpty == false ? shelf.errorMsg! : "Reader 书架同步失败"
                activityMessage = msg
                readerServerSyncFeedback = ReaderServerSyncFeedback(
                    tone: .failure,
                    title: "书架同步失败",
                    detail: msg,
                    timestamp: .now
                )
                return
            }

            var importedCount = 0
            var updatedCount = 0

            for shelfBook in shelfBooks {
                guard let remoteURL = URL(string: shelfBook.bookUrl) else { continue }
                let originalBookURLString = shelfBook.bookUrl
                let chapters = (try? await readerServerChapters(for: shelfBook, connection: connection)) ?? []
                let currentIndex = max(shelfBook.durChapterIndex ?? 0, 0)
                let currentContent = (try? await readerServerContent(bookURLString: originalBookURLString, index: currentIndex, connection: connection)) ?? ""
                let coverImageURL = await readerServerCoverURL(for: shelfBook, connection: connection)
                let book = makeLocalBook(from: shelfBook, chapters: chapters, currentContent: currentContent, coverImageURL: coverImageURL)

                if let index = books.firstIndex(where: { ($0.remoteBookURLString ?? $0.remoteBookURL?.absoluteString) == originalBookURLString || $0.remoteBookURL == remoteURL }) {
                    try hydrateIfNeeded(books[index].id)
                    books[index].summary = book.summary
                    books[index].sourceName = book.sourceName
                    books[index].remoteBookURL = remoteURL
                    books[index].remoteBookURLString = originalBookURLString
                    books[index].isReaderServerBacked = true
                    books[index].coverImageURL = book.coverImageURL ?? books[index].coverImageURL
                    books[index].progress = book.progress
                    books[index].updatedAt = .now
                    if !book.chapters.isEmpty {
                        books[index].chapters = mergeLocalChapters(existing: books[index].chapters, incoming: book.chapters)
                    }
                    updatedCount += 1
                } else {
                    books.insert(book, at: 0)
                    importedCount += 1
                }
            }

            lastReaderServerSyncAt = .now
            persistReaderSyncState()
            save()
            let active = activeBaseURL(for: connection)
            let tag = routeTag(for: active, isFallback: isUsingFallbackBaseURL(for: connection))
            let msg = "已通过\(tag)同步书架：新增 \(importedCount) 本，更新 \(updatedCount) 本。"
            activityMessage = msg
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .success,
                title: "书架同步完成",
                detail: msg,
                timestamp: .now
            )
        } catch {
            let reason = Self.describeNetworkError(error)
            let msg = "Reader 书架同步失败：\(reason)"
            activityMessage = msg
            readerServerSyncFeedback = ReaderServerSyncFeedback(
                tone: .failure,
                title: "书架同步失败",
                detail: msg,
                timestamp: .now
            )
        }
    }

    // MARK: - Reader3 Book Sources & Native Search

    func loadReaderServerBookSources() async {
        guard let connection = readerServerConnection else {
            isReaderServerReachable = false
            readerServerSources = []
            return
        }

        isLoadingReaderServerSources = true
        defer { isLoadingReaderServerSources = false }

        do {
            let (data, _, _) = try await readerServerData(
                path: "reader3/getBookSources",
                method: "GET",
                timeout: 10,
                connection: connection
            )
            isReaderServerReachable = true

            let decoded = try parseReaderServerSourcesPayload(data)
            ReaderServerSourceRawCache.store(decoded.rawMap, for: self)
            readerServerSources = decoded.sources.sorted { lhs, rhs in
                let leftOrder = lhs.customOrder ?? Int.max
                let rightOrder = rhs.customOrder ?? Int.max
                if leftOrder != rightOrder {
                    return leftOrder < rightOrder
                }
                return lhs.bookSourceName.localizedStandardCompare(rhs.bookSourceName) == .orderedAscending
            }
        } catch {
            activityMessage = "读取服务器书源失败：\(error.localizedDescription)"
        }
    }

    func setReaderServerBookSourceEnabled(_ source: ReaderServerBookSource, enabled: Bool) async {
        guard let connection = readerServerConnection else {
            activityMessage = "尚未配置阅读服务器"
            return
        }

        let previousIndex = readerServerSources.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl })
        let previousEnabled = previousIndex.flatMap { readerServerSources[$0].enabled }
        if let index = previousIndex {
            readerServerSources[index].enabled = enabled
        }

        do {
            var rawData = ReaderServerSourceRawCache.rawData(for: source.bookSourceUrl, in: self)
            if rawData == nil {
                let (data, _, _) = try await readerServerData(
                    path: "reader3/getBookSources",
                    method: "GET",
                    timeout: 10,
                    connection: connection
                )
                let parsed = try parseReaderServerSourcesPayload(data)
                ReaderServerSourceRawCache.store(parsed.rawMap, for: self)
                rawData = parsed.rawMap[source.bookSourceUrl]
            }

            guard let sourceData = rawData,
                  var rawObject = try JSONSerialization.jsonObject(with: sourceData) as? [String: Any] else {
                throw AppServiceError.serverError("未在阅读服务器中找到完整书源配置，已取消修改以保护书源规则")
            }

            rawObject["enabled"] = enabled
            let updatedData = try JSONSerialization.data(withJSONObject: rawObject)
            let response: ReaderServerStatusEnvelope = try await readerServerPOSTData(
                "reader3/saveBookSource",
                bodyData: updatedData,
                timeout: 12,
                connection: connection
            )
            guard response.isSuccess else {
                throw AppServiceError.serverError(response.errorMsg ?? "更新书源状态失败")
            }

            ReaderServerSourceRawCache.update(updatedData, for: source.bookSourceUrl, in: self)
            isReaderServerReachable = true
            activityMessage = enabled ? "已启用书源：\(source.bookSourceName)" : "已停用书源：\(source.bookSourceName)"
        } catch {
            if let index = previousIndex, readerServerSources.indices.contains(index) {
                readerServerSources[index].enabled = previousEnabled
            }
            activityMessage = "更新书源状态失败：\(error.localizedDescription)"
        }
    }

    func startReaderServerSearch(keyword: String, sourceURL: String? = nil) {
        readerServerSearchTask?.cancel()
        readerServerSearchTask = nil

        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            readerServerSearchResults = []
            readerServerSearchError = nil
            isReaderServerSearching = false
            return
        }

        guard let connection = readerServerConnection else {
            readerServerSearchResults = []
            readerServerSearchError = "尚未配置阅读服务器"
            isReaderServerSearching = false
            return
        }

        isReaderServerSearching = true
        readerServerSearchError = nil
        readerServerSearchResults = []

        readerServerSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runReaderServerSearch(keyword: trimmed, sourceURL: sourceURL, connection: connection)
        }
    }

    func cancelReaderServerSearch() {
        readerServerSearchTask?.cancel()
        readerServerSearchTask = nil
        isReaderServerSearching = false
        activityMessage = readerServerSearchResults.isEmpty
            ? "已停止搜索"
            : "已停止搜索，保留 \(readerServerSearchResults.count) 条结果"
    }

    @discardableResult
    func addReaderServerSearchBookToShelf(_ item: ReaderServerSearchBook, openAfterAdding: Bool = false) async -> Book? {
        guard let connection = readerServerConnection else {
            activityMessage = "还没有配置阅读服务器"
            return nil
        }

        var payload: [String: Any] = [
            "name": item.name,
            "author": item.author ?? "",
            "bookUrl": item.bookUrl,
            "origin": item.origin,
            "originName": item.originName ?? "",
            "type": 0
        ]
        if let tocUrl = item.tocUrl, !tocUrl.isEmpty { payload["tocUrl"] = tocUrl }
        if let coverUrl = item.coverUrl, !coverUrl.isEmpty { payload["coverUrl"] = coverUrl }
        if let intro = item.intro, !intro.isEmpty { payload["intro"] = intro }
        if let latest = item.latestChapterTitle, !latest.isEmpty { payload["latestChapterTitle"] = latest }
        if let kind = item.kind, !kind.isEmpty { payload["kind"] = kind }
        if let wordCount = item.wordCount, !wordCount.isEmpty { payload["wordCount"] = wordCount }

        activityMessage = "正在加入书架：\(item.name)"
        do {
            let status: ReaderServerStatusEnvelope = try await readerServerPOST(
                "reader3/saveBook",
                body: payload,
                timeout: 15,
                connection: connection
            )
            isReaderServerReachable = true
            guard status.isSuccess else {
                activityMessage = status.errorMsg?.isEmpty == false ? status.errorMsg! : "保存到阅读服务器书架失败"
                return nil
            }

            let shelfBook = ReaderServerShelfBook(
                bookUrl: item.bookUrl,
                tocUrl: item.tocUrl,
                originName: item.originName,
                name: item.name,
                author: item.author,
                coverUrl: item.coverUrl,
                intro: item.intro,
                durChapterTitle: item.latestChapterTitle,
                durChapterIndex: 0
            )

            var chapters = (try? await readerServerChapters(for: shelfBook, connection: connection)) ?? []
            if chapters.isEmpty {
                chapters = (try? await readerServerChapters(for: shelfBook, connection: connection, refresh: true)) ?? []
            }
            let firstRemoteIndex = max(chapters.first?.index ?? 0, 0)
            let firstContent: String
            if openAfterAdding {
                firstContent = (try? await readerServerContent(bookURLString: item.bookUrl, index: firstRemoteIndex, connection: connection)) ?? ""
            } else {
                firstContent = ""
            }
            var resolvedShelfBook = shelfBook
            resolvedShelfBook.durChapterIndex = firstRemoteIndex
            let coverImageURL = await readerServerCoverURL(for: resolvedShelfBook, connection: connection)
            let incomingBook = makeLocalBook(
                from: resolvedShelfBook,
                chapters: chapters,
                currentContent: firstContent,
                coverImageURL: coverImageURL
            )

            let remoteURL = URL(string: item.bookUrl)
            let resultBook: Book
            if let existingIndex = books.firstIndex(where: {
                ($0.remoteBookURLString ?? $0.remoteBookURL?.absoluteString) == item.bookUrl
                    || (remoteURL != nil && $0.remoteBookURL == remoteURL)
            }) {
                try? hydrateIfNeeded(books[existingIndex].id)
                books[existingIndex].title = incomingBook.title
                books[existingIndex].author = incomingBook.author
                if !incomingBook.summary.isEmpty {
                    books[existingIndex].summary = incomingBook.summary
                }
                books[existingIndex].sourceName = incomingBook.sourceName
                books[existingIndex].remoteBookURL = remoteURL
                books[existingIndex].remoteBookURLString = item.bookUrl
                books[existingIndex].isReaderServerBacked = true
                books[existingIndex].coverImageURL = incomingBook.coverImageURL ?? books[existingIndex].coverImageURL
                books[existingIndex].updatedAt = .now
                if !incomingBook.chapters.isEmpty {
                    books[existingIndex].chapters = mergeLocalChapters(existing: books[existingIndex].chapters, incoming: incomingBook.chapters)
                }
                resultBook = books[existingIndex]
            } else {
                books.insert(incomingBook, at: 0)
                resultBook = incomingBook
            }

            if openAfterAdding {
                selectedBook = resultBook
            }
            lastReaderServerSyncAt = .now
            persistReaderSyncState()
            save()
            activityMessage = "已加入书架：\(resultBook.title)"
            return resultBook
        } catch {
            activityMessage = "加入书架失败：\(error.localizedDescription)"
            return nil
        }
    }

    // MARK: - Connection Test & WebDAV Fallback Helpers

    func testNASConnection(_ connection: NASConnection) async -> NASConnectionTestResult {
        var orderedCandidates: [(url: URL, isFallback: Bool)] = [(connection.baseURL, false)]
        if let fallback = connection.fallbackURL, fallback != connection.baseURL {
            orderedCandidates.append((fallback, true))
        }

        switch connection.kind {
        case .readerServer:
            var lastErrorMessage = "无法连接到阅读服务器"
            let prioritized = orderedCandidates.sorted { lhs, rhs in
                Self.isPrivateNetworkHost(lhs.url) && !Self.isPrivateNetworkHost(rhs.url)
            }
            for (offset, candidate) in prioritized.enumerated() {
                guard let probeURL = ReaderServerQueryEncoding.makeURL(baseURL: candidate.url, path: "") else {
                    continue
                }
                let hasMore = offset < prioritized.count - 1
                let timeout: TimeInterval = (hasMore && Self.isPrivateNetworkHost(candidate.url)) ? 1.8 : 5.0
                var request = URLRequest(url: probeURL, timeoutInterval: timeout)
                request.httpMethod = "GET"
                request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                request.setValue("Mozilla/5.0 YuanYue", forHTTPHeaderField: "User-Agent")
                if let auth = readerServerAuthHeader(for: connection) {
                    request.setValue(auth, forHTTPHeaderField: "Authorization")
                }
                do {
                    let (_, response) = try await readerSession.data(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        lastErrorMessage = "服务器响应无效"
                        continue
                    }
                    if http.statusCode == 401 {
                        return NASConnectionTestResult(
                            isReachable: false,
                            matchedURL: candidate.url,
                            isFallback: candidate.isFallback,
                            message: "认证失败，请检查用户名和密码"
                        )
                    }
                    if (200..<500).contains(http.statusCode) {
                        markActiveBaseURL(candidate.url, for: connection)
                        let tag = candidate.isFallback ? "备用地址" : "主地址"
                        return NASConnectionTestResult(
                            isReachable: true,
                            matchedURL: candidate.url,
                            isFallback: candidate.isFallback,
                            message: "连接成功 · 命中\(tag)（\(candidate.url.host ?? candidate.url.absoluteString)）"
                        )
                    }
                    lastErrorMessage = "服务器返回 HTTP \(http.statusCode)"
                } catch {
                    lastErrorMessage = error.localizedDescription
                }
            }
            return NASConnectionTestResult(isReachable: false, matchedURL: nil, isFallback: false, message: lastErrorMessage)

        case .webDAV:
            var lastErrorMessage = "无法连接 WebDAV 服务"
            let prioritizedCandidates = orderedCandidates.sorted { lhs, rhs in
                Self.isPrivateNetworkHost(lhs.url) && !Self.isPrivateNetworkHost(rhs.url)
            }
            for (offset, candidate) in prioritizedCandidates.enumerated() {
                let hasMore = offset < prioritizedCandidates.count - 1
                let timeout: TimeInterval = (hasMore && Self.isPrivateNetworkHost(candidate.url)) ? 2.0 : 8.0
                let targetPath = resolvedWebDAVPath(baseURL: candidate.url, defaultPath: connection.defaultPath)
                do {
                    let items = try await webDAVClient.listDirectory(connection: connection, path: targetPath, timeoutInterval: timeout)
                    markActiveBaseURL(candidate.url, for: connection)
                    let tag = candidate.isFallback ? "备用地址" : "主地址"
                    return NASConnectionTestResult(
                        isReachable: true,
                        matchedURL: candidate.url,
                        isFallback: candidate.isFallback,
                        message: "连接成功 · 命中\(tag)（读取到 \(items.count) 项）"
                    )
                } catch AppServiceError.unauthorized {
                    return NASConnectionTestResult(
                        isReachable: false,
                        matchedURL: candidate.url,
                        isFallback: candidate.isFallback,
                        message: "认证失败，请检查用户名和密码"
                    )
                } catch AppServiceError.forbidden {
                    return NASConnectionTestResult(
                        isReachable: false,
                        matchedURL: candidate.url,
                        isFallback: candidate.isFallback,
                        message: "没有权限访问目标目录，请检查账号权限或默认目录"
                    )
                } catch {
                    lastErrorMessage = error.localizedDescription
                }
            }
            return NASConnectionTestResult(isReachable: false, matchedURL: nil, isFallback: false, message: lastErrorMessage)

        case .goNovel, .smb, .sftp:
            return NASConnectionTestResult(
                isReachable: false,
                matchedURL: nil,
                isFallback: false,
                message: "\(connection.kind.title) 暂不支持在线连接测试"
            )
        }
    }

    func initialWebDAVURL(for connection: NASConnection) -> URL {
        resolvedWebDAVPath(baseURL: activeBaseURL(for: connection), defaultPath: connection.defaultPath)
    }

    func isUsingFallbackBaseURL(for connection: NASConnection) -> Bool {
        guard let fallback = connection.fallbackURL else { return false }
        return activeNASBaseURLs[connection.id] == fallback && fallback != connection.baseURL
    }

    @discardableResult
    func browseWebDAVWithFallback(_ connection: NASConnection, path: URL) async -> URL {
        var resolvedPath = path
        let candidates = candidateBaseURLs(for: connection)
        await browseNAS(connection) {
            var lastError: Error = AppServiceError.invalidResponse
            for (offset, candidateBase) in candidates.enumerated() {
                let hasMore = offset < candidates.count - 1
                let timeout: TimeInterval = (hasMore && Self.isPrivateNetworkHost(candidateBase)) ? 2.0 : 12.0
                let target = self.rebasedWebDAVURL(path, in: connection, to: candidateBase)
                do {
                    let items = try await self.webDAVClient.listDirectory(connection: connection, path: target, timeoutInterval: timeout)
                    self.markActiveBaseURL(candidateBase, for: connection)
                    resolvedPath = target
                    return items
                } catch {
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                        throw error
                    }
                    lastError = error
                    let hasMore = offset < candidates.count - 1
                    if hasMore && self.shouldFallbackToNextBaseURL(after: error) {
                        continue
                    }
                    throw error
                }
            }
            throw lastError
        }
        return resolvedPath
    }

    @discardableResult
    func importNASItemWithFallback(_ item: NASItem, from connection: NASConnection) async -> Bool {
        guard !item.isDirectory else { return false }
        guard BookFormat.localFileFormat(for: item.url) != nil else {
            activityMessage = "请选择 TXT、EPUB、PDF、CBZ 或图片 ZIP 文件。"
            return false
        }

        let taskID = UUID()
        downloads.insert(
            DownloadTaskItem(
                id: taskID,
                bookID: UUID(),
                title: item.name,
                sourceName: connection.name,
                progress: 0.1,
                state: .running,
                message: "正在缓存 NAS 文件",
                createdAt: .now
            ),
            at: 0
        )
        saveMetadata()

        let candidates = candidateBaseURLs(for: connection)
        do {
            var cachedURL: URL?
            var lastError: Error = AppServiceError.invalidResponse
            for (offset, candidateBase) in candidates.enumerated() {
                let hasMore = offset < candidates.count - 1
                let timeout: TimeInterval = (hasMore && Self.isPrivateNetworkHost(candidateBase)) ? 2.5 : 30.0
                let targetURL = rebasedWebDAVURL(item.url, in: connection, to: candidateBase)
                var candidateItem = item
                candidateItem.url = targetURL
                do {
                    cachedURL = try await webDAVClient.downloadFile(connection: connection, item: candidateItem, cache: cache, timeoutInterval: timeout)
                    markActiveBaseURL(candidateBase, for: connection)
                    break
                } catch {
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                        throw error
                    }
                    lastError = error
                    let hasMore = offset < candidates.count - 1
                    if hasMore && shouldFallbackToNextBaseURL(after: error) {
                        continue
                    }
                    throw error
                }
            }

            guard let fileURL = cachedURL else { throw lastError }
            let sourceName = connection.name
            let book = try await Task.detached(priority: .userInitiated) { [cache] in
                do {
                    return try self.buildImportedBook(from: fileURL, defaultAuthor: "NAS", sourceName: sourceName)
                } catch {
                    cache.discardFailedImport(fileURL)
                    throw error
                }
            }.value

            books.insert(book, at: 0)
            selectedBook = book
            if let index = downloads.firstIndex(where: { $0.id == taskID }) {
                downloads[index].bookID = book.id
                downloads[index].progress = 1
                downloads[index].state = .finished
                downloads[index].message = "已导入 \(book.fileFormatTitle)"
            }
            activityMessage = "已导入 \(book.fileFormatTitle)：\(book.title)"
            save()
            return true
        } catch {
            if let index = downloads.firstIndex(where: { $0.id == taskID }) {
                downloads[index].progress = 0
                downloads[index].state = .failed
                downloads[index].message = error.localizedDescription
            }
            activityMessage = "导入失败：\(error.localizedDescription)"
            saveMetadata()
            return false
        }
    }

    var readerServerConnection: NASConnection? {
        nasConnections.first { $0.kind == .readerServer && $0.isEnabled }
    }

    func markBookNeedsReaderSync(_ bookID: UUID) {
        pendingReaderSyncBookIDs.insert(bookID)
        persistReaderSyncState()
    }

    func loadReaderSyncState() {
        let defaults = UserDefaults.standard
        let rawIDs = defaults.array(forKey: pendingReaderSyncKey) as? [String] ?? []
        pendingReaderSyncBookIDs = Set(rawIDs.compactMap(UUID.init(uuidString:)))
        lastReaderServerSyncAt = defaults.object(forKey: lastReaderSyncKey) as? Date
    }

    func persistReaderSyncState() {
        let defaults = UserDefaults.standard
        defaults.set(pendingReaderSyncBookIDs.map(\.uuidString), forKey: pendingReaderSyncKey)
        if let lastReaderServerSyncAt {
            defaults.set(lastReaderServerSyncAt, forKey: lastReaderSyncKey)
        } else {
            defaults.removeObject(forKey: lastReaderSyncKey)
        }
    }

    // MARK: - Private Reader3 Search Implementation

    private func runReaderServerSearch(keyword: String, sourceURL: String?, connection: NASConnection) async {
        defer {
            if !Task.isCancelled {
                isReaderServerSearching = false
            }
        }

        if readerServerSources.isEmpty {
            await loadReaderServerBookSources()
            if Task.isCancelled { return }
        }

        let targetSources: [ReaderServerBookSource]
        if let sourceURL, !sourceURL.isEmpty {
            if let match = readerServerSources.first(where: { $0.bookSourceUrl == sourceURL }) {
                targetSources = [match]
            } else {
                targetSources = [ReaderServerBookSource(bookSourceUrl: sourceURL, bookSourceName: sourceURL)]
            }
        } else {
            targetSources = readerServerSources.filter(\.isEnabled)
        }

        guard !targetSources.isEmpty else {
            readerServerSearchError = "阅读服务器中没有已启用的书源，请先在右上角「书源」中启用或刷新。"
            return
        }

        let session = readerSession
        let authHeader = readerServerAuthHeader(for: connection)
        let candidateURLs = candidateBaseURLs(for: connection)
        let orderMap = Dictionary(uniqueKeysWithValues: targetSources.enumerated().map { ($0.element.bookSourceUrl, $0.offset) })
        let totalCount = targetSources.count
        let maxConcurrency = 6

        activityMessage = "正在通过 \(totalCount) 个服务器书源搜索「\(keyword)」…"

        var seenKeys = Set<String>()
        var accumulated: [ReaderServerSearchBook] = []
        var completedCount = 0
        var successCount = 0
        var networkErrorCount = 0

        await withTaskGroup(of: (items: [ReaderServerSearchBook], matchedBase: URL?, networkFailed: Bool).self) { group in
            var nextIndex = 0
            let initialBatch = min(maxConcurrency, targetSources.count)
            for _ in 0..<initialBatch {
                let source = targetSources[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.fetchReaderServerSearchItems(
                        session: session,
                        candidateBaseURLs: candidateURLs,
                        authHeader: authHeader,
                        keyword: keyword,
                        source: source
                    )
                }
            }

            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                completedCount += 1
                if let matched = outcome.matchedBase {
                    markActiveBaseURL(matched, for: connection)
                    isReaderServerReachable = true
                    successCount += 1
                } else if outcome.networkFailed {
                    networkErrorCount += 1
                }

                var didAdd = false
                for item in outcome.items {
                    let dedupKey = "\(item.origin)|\(item.bookUrl)"
                    guard seenKeys.insert(dedupKey).inserted else { continue }
                    accumulated.append(item)
                    didAdd = true
                }

                if didAdd {
                    let sorted = Self.sortSearchResults(accumulated, keyword: keyword, orderMap: orderMap)
                    readerServerSearchResults = sorted
                }
                activityMessage = "已搜索 \(completedCount)/\(totalCount) 个书源，找到 \(accumulated.count) 本"

                if nextIndex < targetSources.count {
                    let source = targetSources[nextIndex]
                    nextIndex += 1
                    let updatedCandidates = candidateBaseURLs(for: connection)
                    group.addTask {
                        await Self.fetchReaderServerSearchItems(
                            session: session,
                            candidateBaseURLs: updatedCandidates,
                            authHeader: authHeader,
                            keyword: keyword,
                            source: source
                        )
                    }
                }
            }
        }

        if Task.isCancelled { return }
        if accumulated.isEmpty && successCount == 0 && networkErrorCount > 0 {
            readerServerSearchError = "无法连接到阅读服务器，请检查网络或主/备地址配置。"
        } else {
            readerServerSearchError = nil
            activityMessage = "搜索完成，共找到 \(accumulated.count) 本"
        }
    }

    private nonisolated static func fetchReaderServerSearchItems(
        session: URLSession,
        candidateBaseURLs: [URL],
        authHeader: String?,
        keyword: String,
        source: ReaderServerBookSource
    ) async -> (items: [ReaderServerSearchBook], matchedBase: URL?, networkFailed: Bool) {
        var sawNetworkError = false
        for (offset, baseURL) in candidateBaseURLs.enumerated() {
            guard !Task.isCancelled else { return ([], nil, false) }
            guard let url = ReaderServerQueryEncoding.makeURL(
                baseURL: baseURL,
                path: "reader3/searchBook",
                queryParameters: [
                    ("key", keyword),
                    ("bookSourceUrl", source.bookSourceUrl),
                    ("page", "1")
                ]
            ) else {
                continue
            }

            let hasMore = offset < candidateBaseURLs.count - 1
            var request = URLRequest(url: url, timeoutInterval: hasMore ? 6 : 12)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 YuanYue", forHTTPHeaderField: "User-Agent")
            if let authHeader {
                request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                if [502, 503, 504].contains(http.statusCode), hasMore {
                    sawNetworkError = true
                    continue
                }
                guard (200..<300).contains(http.statusCode) else {
                    return ([], baseURL, false)
                }
                let parsed = decodeSearchBooksLossy(from: data, fallbackSource: source)
                return (parsed, baseURL, false)
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    return ([], nil, false)
                }
                sawNetworkError = true
                if hasMore && Self.isFallbackWorthyError(error) {
                    continue
                }
                return ([], nil, true)
            }
        }
        return ([], nil, sawNetworkError)
    }

    private nonisolated static func decodeSearchBooksLossy(
        from data: Data,
        fallbackSource: ReaderServerBookSource
    ) -> [ReaderServerSearchBook] {
        if let envelope = try? JSONDecoder.appDecoder.decode(ReaderServerEnvelope<[ReaderServerSearchBook]>.self, from: data),
           envelope.isSuccess, let books = envelope.data {
            return books.map { item in
                var normalized = item
                if normalized.origin.isEmpty { normalized.origin = fallbackSource.bookSourceUrl }
                if normalized.originName?.isEmpty != false { normalized.originName = fallbackSource.bookSourceName }
                return normalized
            }
        }

        // Fallback lossy parsing in case an individual source emits non-string values for optional fields.
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let isSuccess = root["isSuccess"] as? Bool, isSuccess,
              let rawItems = root["data"] as? [[String: Any]] else {
            return []
        }

        func stringValue(_ value: Any?) -> String? {
            if let text = value as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let number = value as? NSNumber {
                return number.stringValue
            }
            return nil
        }

        return rawItems.compactMap { dict in
            guard let bookUrl = stringValue(dict["bookUrl"]),
                  let name = stringValue(dict["name"]) else {
                return nil
            }
            let origin = stringValue(dict["origin"]) ?? fallbackSource.bookSourceUrl
            let originName = stringValue(dict["originName"]) ?? fallbackSource.bookSourceName
            return ReaderServerSearchBook(
                bookUrl: bookUrl,
                origin: origin,
                originName: originName,
                name: name,
                author: stringValue(dict["author"]),
                coverUrl: stringValue(dict["coverUrl"]),
                intro: stringValue(dict["intro"]),
                latestChapterTitle: stringValue(dict["latestChapterTitle"]),
                tocUrl: stringValue(dict["tocUrl"]),
                kind: stringValue(dict["kind"]),
                wordCount: stringValue(dict["wordCount"])
            )
        }
    }

    private nonisolated static func sortSearchResults(
        _ items: [ReaderServerSearchBook],
        keyword: String,
        orderMap: [String: Int]
    ) -> [ReaderServerSearchBook] {
        let lowerKeyword = keyword.lowercased()

        func relevanceRank(_ item: ReaderServerSearchBook) -> Int {
            let title = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let author = (item.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if title == lowerKeyword { return 0 }
            if title.hasPrefix(lowerKeyword) { return 1 }
            if title.contains(lowerKeyword) { return 2 }
            if author == lowerKeyword { return 3 }
            if author.contains(lowerKeyword) { return 4 }
            return 5
        }

        return items.sorted { lhs, rhs in
            let leftRank = relevanceRank(lhs)
            let rightRank = relevanceRank(rhs)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            let leftOrder = orderMap[lhs.origin] ?? Int.max
            let rightOrder = orderMap[rhs.origin] ?? Int.max
            if leftOrder != rightOrder {
                return leftOrder < rightOrder
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func parseReaderServerSourcesPayload(_ data: Data) throws -> (sources: [ReaderServerBookSource], rawMap: [String: Data]) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppServiceError.invalidResponse
        }
        guard let isSuccess = root["isSuccess"] as? Bool, isSuccess else {
            let msg = root["errorMsg"] as? String ?? "获取书源列表失败"
            throw AppServiceError.serverError(msg)
        }
        guard let rawItems = root["data"] as? [[String: Any]] else {
            return ([], [:])
        }

        var rawMap: [String: Data] = [:]
        var decodedSources: [ReaderServerBookSource] = []
        var seenURLs = Set<String>()
        rawMap.reserveCapacity(rawItems.count)
        decodedSources.reserveCapacity(rawItems.count)

        for dict in rawItems {
            guard let url = dict["bookSourceUrl"] as? String, !url.isEmpty else { continue }
            guard seenURLs.insert(url).inserted else { continue }
            if let itemData = try? JSONSerialization.data(withJSONObject: dict) {
                rawMap[url] = itemData
                if let source = try? JSONDecoder.appDecoder.decode(ReaderServerBookSource.self, from: itemData) {
                    decodedSources.append(source)
                    continue
                }
            }
            let name = (dict["bookSourceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let group = dict["bookSourceGroup"] as? String
            let enabled = dict["enabled"] as? Bool
            let customOrder = (dict["customOrder"] as? NSNumber)?.intValue
            decodedSources.append(
                ReaderServerBookSource(
                    bookSourceUrl: url,
                    bookSourceName: (name?.isEmpty == false ? name! : url),
                    bookSourceGroup: group,
                    enabled: enabled,
                    customOrder: customOrder
                )
            )
        }

        return (decodedSources, rawMap)
    }

    // MARK: - Private Network & Fallback Layer

    private func probeReaderServerReachability(_ connection: NASConnection) async -> ReaderServerReachabilityOutcome {
        var candidates: [(url: URL, isFallback: Bool)] = [(connection.baseURL, false)]
        if let fallback = connection.fallbackURL, fallback != connection.baseURL {
            candidates.append((fallback, true))
        }
        // Prefer LAN first with a tight 1.5s timeout so home Wi-Fi hits local NAS in milliseconds
        // while cellular/VPN falls back to public HTTPS quickly without stalling.
        let ordered = candidates.sorted { lhs, rhs in
            let leftPrivate = Self.isPrivateNetworkHost(lhs.url)
            let rightPrivate = Self.isPrivateNetworkHost(rhs.url)
            if leftPrivate != rightPrivate { return leftPrivate }
            return !lhs.isFallback && rhs.isFallback
        }

        var lastFailure = "连接超时或服务器未响应"
        for (offset, candidate) in ordered.enumerated() {
            let hasMore = offset < ordered.count - 1
            let timeout: TimeInterval = (hasMore && Self.isPrivateNetworkHost(candidate.url)) ? 1.5 : 5.0
            var request = URLRequest(url: candidate.url, timeoutInterval: timeout)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("Mozilla/5.0 YuanYue", forHTTPHeaderField: "User-Agent")
            if let auth = readerServerAuthHeader(for: connection) {
                request.setValue(auth, forHTTPHeaderField: "Authorization")
            }
            do {
                let (_, response) = try await readerSession.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    lastFailure = "服务器响应格式无效"
                    continue
                }
                if http.statusCode == 401 {
                    return .unauthorized(candidate.url)
                }
                if (200..<500).contains(http.statusCode) {
                    markActiveBaseURL(candidate.url, for: connection)
                    return .reachable(candidate.url, isFallback: candidate.isFallback)
                }
                lastFailure = "服务器返回 HTTP \(http.statusCode)"
            } catch {
                if Task.isCancelled { return .unreachable("操作已取消") }
                lastFailure = Self.describeNetworkError(error)
                continue
            }
        }
        return .unreachable(lastFailure)
    }

    private func pushProgress(_ book: Book, toReaderServer connection: NASConnection) async throws {
        guard book.chapters.indices.contains(book.progress.chapterIndex) else {
            throw AppServiceError.invalidResponse
        }

        let chapter = book.chapters[book.progress.chapterIndex]
        // Reuse cached session route when available to avoid re-fetching full chapter lists on every sync;
        // refresh once if the server-side source has changed.
        let route: ReaderServerRoute
        let serverIndex: Int
        do {
            let initialRoute = try await resolveReaderServerRoute(for: book, connection: connection, forceRefresh: false)
            serverIndex = try matchedReaderServerIndex(for: chapter, route: initialRoute)
            route = initialRoute
        } catch {
            let refreshedRoute = try await resolveReaderServerRoute(for: book, connection: connection, forceRefresh: true)
            serverIndex = try matchedReaderServerIndex(for: chapter, route: refreshedRoute)
            route = refreshedRoute
        }

        let bodyData = try JSONSerialization.data(withJSONObject: [
            "url": route.book.bookUrl,
            "index": serverIndex
        ])
        let (data, _, _) = try await readerServerData(
            path: "reader3/saveBookProgress",
            method: "POST",
            bodyData: bodyData,
            timeout: 8,
            connection: connection
        )
        if let envelope = try? JSONDecoder.appDecoder.decode(ReaderServerStatusEnvelope.self, from: data),
           !envelope.isSuccess {
            throw AppServiceError.serverError(envelope.errorMsg ?? "阅读服务器拒绝保存进度")
        }
    }

    private func readerServerAuthHeader(for connection: NASConnection) -> String? {
        guard !connection.username.isEmpty else { return nil }
        let cred = "\(connection.username):\(connection.password)"
        guard let data = cred.data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    private func readerServerData(
        path: String,
        queryParameters: [(String, String)] = [],
        method: String,
        bodyData: Data? = nil,
        timeout: TimeInterval,
        connection: NASConnection
    ) async throws -> (Data, HTTPURLResponse, URL) {
        let candidates = candidateBaseURLs(for: connection)
        guard !candidates.isEmpty else {
            throw AppServiceError.invalidResponse
        }

        var lastError: Error = AppServiceError.invalidResponse
        for (offset, baseURL) in candidates.enumerated() {
            try Task.checkCancellation()
            guard let url = ReaderServerQueryEncoding.makeURL(baseURL: baseURL, path: path, queryParameters: queryParameters) else {
                lastError = AppServiceError.invalidResponse
                continue
            }
            let hasMore = offset < candidates.count - 1
            let effectiveTimeout: TimeInterval = if hasMore {
                Self.isPrivateNetworkHost(baseURL) ? min(timeout, 1.8) : min(timeout, 6)
            } else {
                timeout
            }

            var request = URLRequest(url: url, timeoutInterval: effectiveTimeout)
            request.httpMethod = method
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if bodyData != nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = bodyData
            }
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 YuanYue", forHTTPHeaderField: "User-Agent")
            if let auth = readerServerAuthHeader(for: connection) {
                request.setValue(auth, forHTTPHeaderField: "Authorization")
            }

            do {
                let (data, response) = try await readerSession.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    lastError = AppServiceError.invalidResponse
                    if hasMore { continue }
                    throw lastError
                }
                if (200..<300).contains(http.statusCode) {
                    markActiveBaseURL(baseURL, for: connection)
                    return (data, http, baseURL)
                }
                if http.statusCode == 401 {
                    throw AppServiceError.unauthorized
                }
                if http.statusCode == 403 {
                    throw AppServiceError.forbidden
                }
                if http.statusCode == 429 {
                    throw AppServiceError.serverError("请求过于频繁（HTTP 429），请稍后再试")
                }
                lastError = AppServiceError.serverError("服务器返回 HTTP \(http.statusCode)")
                if hasMore && [502, 503, 504].contains(http.statusCode) {
                    continue
                }
                throw lastError
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                lastError = error
                if hasMore && shouldFallbackToNextBaseURL(after: error) {
                    continue
                }
                throw error
            }
        }
        throw lastError
    }

    private func readerServerGET<T: Decodable>(
        _ path: String,
        queryParameters: [(String, String)] = [],
        timeout: TimeInterval = 8,
        connection: NASConnection
    ) async throws -> T {
        let (data, _, _) = try await readerServerData(
            path: path,
            queryParameters: queryParameters,
            method: "GET",
            timeout: timeout,
            connection: connection
        )
        return try JSONDecoder.appDecoder.decode(T.self, from: data)
    }

    private func readerServerPOST<T: Decodable>(
        _ path: String,
        body: [String: Any],
        timeout: TimeInterval = 20,
        connection: NASConnection
    ) async throws -> T {
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        return try await readerServerPOSTData(path, bodyData: bodyData, timeout: timeout, connection: connection)
    }

    private func readerServerPOSTData<T: Decodable>(
        _ path: String,
        bodyData: Data,
        timeout: TimeInterval = 20,
        connection: NASConnection
    ) async throws -> T {
        let (data, _, _) = try await readerServerData(
            path: path,
            method: "POST",
            bodyData: bodyData,
            timeout: timeout,
            connection: connection
        )
        return try JSONDecoder.appDecoder.decode(T.self, from: data)
    }

    private func shouldFallbackToNextBaseURL(after error: Error) -> Bool {
        Self.isFallbackWorthyError(error)
    }

    private nonisolated static func isFallbackWorthyError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return nsError.code != NSURLErrorCancelled
        }
        return false
    }

    private func resolvedWebDAVPath(baseURL: URL, defaultPath: String?) -> URL {
        guard let rawPath = defaultPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty, rawPath != "/" else {
            return baseURL
        }
        let cleanSegment = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanSegment.isEmpty else { return baseURL }
        let baseNormalized = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if baseNormalized == cleanSegment || baseNormalized.hasSuffix("/" + cleanSegment) {
            return baseURL
        }
        var target = baseURL
        for component in cleanSegment.split(separator: "/").map(String.init) {
            target = target.appending(path: component, directoryHint: .isDirectory)
        }
        return target
    }

    private func rebasedWebDAVURL(_ url: URL, in connection: NASConnection, to candidateBase: URL) -> URL {
        guard let targetComponents = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let candidateComponents = URLComponents(url: candidateBase, resolvingAgainstBaseURL: true) else {
            return url
        }
        let sameOrigin = targetComponents.scheme?.lowercased() == candidateComponents.scheme?.lowercased()
            && targetComponents.host?.lowercased() == candidateComponents.host?.lowercased()
            && targetComponents.port == candidateComponents.port
        if sameOrigin {
            return url
        }

        let knownBases = [connection.baseURL, connection.fallbackURL].compactMap { $0 }
        let matchedOriginBase = knownBases.first { base in
            guard let comps = URLComponents(url: base, resolvingAgainstBaseURL: true) else { return false }
            return comps.scheme?.lowercased() == targetComponents.scheme?.lowercased()
                && comps.host?.lowercased() == targetComponents.host?.lowercased()
                && comps.port == targetComponents.port
        }

        let relativeSuffix: String
        if let originBase = matchedOriginBase,
           let originComponents = URLComponents(url: originBase, resolvingAgainstBaseURL: true) {
            let originPath = originComponents.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let currentPath = targetComponents.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if originPath.isEmpty {
                relativeSuffix = currentPath
            } else if currentPath == originPath {
                relativeSuffix = ""
            } else if currentPath.hasPrefix(originPath + "/") {
                relativeSuffix = String(currentPath.dropFirst(originPath.count + 1))
            } else {
                relativeSuffix = currentPath
            }
        } else {
            relativeSuffix = targetComponents.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        var rebased = candidateComponents
        let basePath = candidateComponents.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trailingSlash = url.absoluteString.hasSuffix("/")
        let combinedParts = [basePath, relativeSuffix].filter { !$0.isEmpty }
        if combinedParts.isEmpty {
            rebased.path = "/"
        } else {
            rebased.path = "/" + combinedParts.joined(separator: "/") + (trailingSlash ? "/" : "")
        }
        rebased.query = targetComponents.query
        return rebased.url ?? candidateBase
    }

    private func readerServerChapters(for book: ReaderServerShelfBook, connection: NASConnection, refresh: Bool = false) async throws -> [ReaderServerChapter] {
        let response: ReaderServerEnvelope<[ReaderServerChapter]> = try await readerServerPOST(
            "reader3/getChapterList",
            body: ["url": book.bookUrl, "refresh": refresh ? 1 : 0],
            connection: connection
        )
        guard response.isSuccess, let chapters = response.data else {
            if isEmptyReaderDirectoryError(response.errorMsg) { throw ReaderServerReadError.emptyDirectory }
            throw AppServiceError.serverError(response.errorMsg ?? "获取章节列表失败")
        }
        guard !chapters.isEmpty else { throw ReaderServerReadError.emptyDirectory }
        return chapters.sorted { ($0.index ?? 0) < ($1.index ?? 0) }
    }

    private func isEmptyReaderDirectoryError(_ message: String?) -> Bool {
        message?.contains("TocEmpty") == true || message?.contains("目录为空") == true
    }

    private func readerServerRouteKey(for book: Book, connection: NASConnection) -> String {
        "\(connection.id)|\(connection.baseURL.absoluteString)|\(connection.username)|\(book.remoteBookURLString ?? book.remoteBookURL?.absoluteString ?? "")"
    }

    private func resolveReaderServerRoute(for book: Book, connection: NASConnection, forceRefresh: Bool = false) async throws -> ReaderServerRoute {
        let key = readerServerRouteKey(for: book, connection: connection)
        if !forceRefresh, let cached = readerServerRoutes[key] {
            return cached
        }
        if let pending = readerServerRouteRequests[key] { return try await pending.value }
        let task = Task { @MainActor in
            let shelf: ReaderServerEnvelope<[ReaderServerShelfBook]> = try await self.readerServerGET(
                "reader3/getShelfBookWithCacheInfo", connection: connection
            )
            guard shelf.isSuccess, let items = shelf.data else {
                throw AppServiceError.serverError(shelf.errorMsg ?? "无法核对服务器书架")
            }
            let originalURL = book.remoteBookURLString ?? book.remoteBookURL?.absoluteString
            let exact = items.filter { $0.bookUrl == originalURL }
            let sameBook = items.filter {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == book.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    && $0.author?.trimmingCharacters(in: .whitespacesAndNewlines) == book.author.trimmingCharacters(in: .whitespacesAndNewlines)
                    && !book.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && book.author != "未知作者"
            }
            let candidates = exact.isEmpty ? sameBook : exact
            guard candidates.count == 1, let current = candidates.first else {
                throw candidates.isEmpty ? ReaderServerReadError.emptyDirectory : ReaderServerReadError.chapterNotMatched
            }
            let chapters: [ReaderServerChapter]
            do {
                chapters = try await self.readerServerChapters(for: current, connection: connection)
            } catch ReaderServerReadError.emptyDirectory {
                chapters = try await self.readerServerChapters(for: current, connection: connection, refresh: true)
            }
            return ReaderServerRoute(book: current, chapters: chapters)
        }
        readerServerRouteRequests[key] = task
        defer { readerServerRouteRequests[key] = nil }
        let route = try await task.value
        try Task.checkCancellation()
        readerServerRoutes[key] = route
        return route
    }

    private func matchedReaderServerIndex(for chapter: Chapter, route: ReaderServerRoute) throws -> Int {
        let urlMatches = route.chapters.enumerated().filter { item in
            guard let url = chapter.url, let remoteURL = item.element.url else { return false }
            return remoteURL == url.absoluteString
        }
        let titleKey = ReaderServerChapterMatching.titleKey(chapter.title)
        let matches = urlMatches.isEmpty ? route.chapters.enumerated().filter {
            !titleKey.isEmpty && ReaderServerChapterMatching.titleKey($0.element.title) == titleKey
        } : urlMatches
        guard matches.count == 1, let match = matches.first else { throw ReaderServerReadError.chapterNotMatched }
        let index = match.element.index ?? match.offset
        guard index >= 0 else { throw ReaderServerReadError.chapterNotMatched }
        return index
    }

    func readerServerContent(for book: Book, chapter: Chapter, connection: NASConnection) async throws -> String {
        guard let originalURL = book.remoteBookURLString ?? book.remoteBookURL?.absoluteString else {
            throw AppServiceError.invalidResponse
        }
        let key = readerServerRouteKey(for: book, connection: connection)
        if let route = readerServerRoutes[key] {
            do {
                return try await readMatchedReaderServerContent(book: book, chapter: chapter, route: route, connection: connection)
            } catch ReaderServerReadError.emptyDirectory {
                readerServerRoutes[key] = nil
            }
        } else {
            do {
                return try await readerServerContent(bookURLString: originalURL, index: readerServerIndex(for: chapter, fallback: chapter.index), connection: connection)
            } catch ReaderServerReadError.emptyDirectory {
                // The NAS may have changed this book's source since our last shelf sync.
            }
        }
        let route = try await resolveReaderServerRoute(for: book, connection: connection)
        return try await readMatchedReaderServerContent(book: book, chapter: chapter, route: route, connection: connection)
    }

    private func readMatchedReaderServerContent(book: Book, chapter: Chapter, route: ReaderServerRoute, connection: NASConnection) async throws -> String {
        let index = try matchedReaderServerIndex(for: chapter, route: route)
        let content = try await readerServerContent(bookURLString: route.book.bookUrl, index: index, connection: connection)
        try Task.checkCancellation()
        if route.book.bookUrl != (book.remoteBookURLString ?? book.remoteBookURL?.absoluteString) {
            readerServerRecoveryNotes[chapter.id] = "已按服务器当前书源“\(route.book.originName ?? "Reader")”匹配章节，本地缓存已保留。"
        }
        return content
    }

    /// Fetch chapter content from the reader server.
    /// - Parameter bookURLString: The **original, unmodified** bookUrl string from the server.
    ///   Using `URL.absoluteString` would percent-encode embedded JSON and break books
    ///   from sources like "阅读助手" (e.g. 剑来, 神秘复苏).
    func readerServerContent(bookURLString: String, index: Int, connection: NASConnection) async throws -> String {
        let response: ReaderServerEnvelope<String> = try await readerServerPOST(
            "reader3/getBookContent",
            body: ["url": bookURLString, "index": index],
            connection: connection
        )
        guard response.isSuccess, let text = response.data else {
            let errorMsg = response.errorMsg ?? "服务器未返回正文"
            if isEmptyReaderDirectoryError(errorMsg) { throw ReaderServerReadError.emptyDirectory }
            throw AppServiceError.serverError(errorMsg)
        }
        let content = normalizeReaderServerContent(text)
        guard !content.isEmpty else { throw ReaderServerReadError.emptyContent }
        return content
    }

    private func readerServerIndex(for chapter: Chapter, fallback: Int) -> Int {
        max(chapter.remoteIndex ?? fallback, 0)
    }

    private func normalizeReaderServerContent(_ content: String) -> String {
        content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func storeReaderServerContent(_ content: String, bookID: UUID, chapterIndex: Int) {
        guard let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              books[bookIndex].chapters.indices.contains(chapterIndex) else {
            return
        }
        books[bookIndex].chapters[chapterIndex].localText = normalizeReaderServerContent(content)
        books[bookIndex].chapters[chapterIndex].isDownloaded = true
        saveChapter(books[bookIndex], at: chapterIndex)
        books[bookIndex].updatedAt = .now
        if selectedBook?.id == books[bookIndex].id {
            selectedBook = books[bookIndex]
        }
    }

    private func readerServerCoverURL(for book: ReaderServerShelfBook, connection: NASConnection) async -> URL? {
        guard let rawCover = book.coverUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCover.isEmpty,
              let remoteURL = URL(string: rawCover, relativeTo: activeBaseURL(for: connection))?.absoluteURL else {
            return nil
        }
        return await cacheRemoteCover(remoteURL, fallback: remoteURL)
    }

    private func cacheRemoteCover(_ remoteURL: URL, fallback: URL) async -> URL? {
        guard remoteURL.scheme == "http" || remoteURL.scheme == "https" else { return fallback }
        do {
            var request = URLRequest(url: remoteURL, timeoutInterval: 8)
            request.setValue("image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 YuanYue", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
                return fallback
            }
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appending(path: "NovelReaderApp/Covers", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let ext = remoteURL.pathExtension.isEmpty ? "jpg" : remoteURL.pathExtension
            let safeBase = remoteURL.absoluteString
                .replacingOccurrences(of: #"[^A-Za-z0-9_-]+"#, with: "-", options: .regularExpression)
                .prefix(80)
            let destination = directory.appending(path: "\(safeBase).\(ext)")
            try data.write(to: destination, options: [.atomic])
            return destination
        } catch {
            return fallback
        }
    }

    private func makeLocalBook(from shelfBook: ReaderServerShelfBook, chapters: [ReaderServerChapter], currentContent: String, coverImageURL: URL?) -> Book {
        let currentRemoteIndex = max(shelfBook.durChapterIndex ?? 0, 0)
        let chapterModels: [Chapter]
        if chapters.isEmpty {
            chapterModels = [
                Chapter(
                    index: 0,
                    title: shelfBook.durChapterTitle ?? "当前章节",
                    url: shelfBook.tocUrl.flatMap(URL.init(string:)),
                    localText: normalizeReaderServerContent(currentContent),
                    isDownloaded: !currentContent.isEmpty
                )
            ]
        } else {
            let currentLocalIndex = chapters.firstIndex { ($0.index ?? 0) == currentRemoteIndex } ?? min(currentRemoteIndex, max(chapters.count - 1, 0))
            chapterModels = chapters.enumerated().map { offset, chapter in
                Chapter(
                    index: offset,
                    remoteIndex: chapter.index,
                    title: chapter.title,
                    url: chapter.url.flatMap(URL.init(string:)),
                    localText: offset == currentLocalIndex ? normalizeReaderServerContent(currentContent) : "",
                    isDownloaded: offset == currentLocalIndex && !currentContent.isEmpty
                )
            }
        }

        let chapterCount = max(chapterModels.count - 1, 1)
        let safeIndex = chapterModels.firstIndex { ($0.remoteIndex ?? $0.index) == currentRemoteIndex } ?? min(currentRemoteIndex, max(chapterModels.count - 1, 0))
        let remoteURL = URL(string: shelfBook.bookUrl)
        return Book(
            title: shelfBook.name,
            author: shelfBook.author?.isEmpty == false ? shelfBook.author ?? "未知作者" : "未知作者",
            summary: shelfBook.intro ?? "",
            coverSymbol: "books.vertical.fill",
            coverImageURL: coverImageURL,
            format: .web,
            sourceName: shelfBook.originName ?? "Reader 服务",
            localURL: nil,
            remoteBookURL: remoteURL,
            remoteBookURLString: shelfBook.bookUrl,
            isReaderServerBacked: true,
            status: safeIndex > 0 ? .reading : .unread,
            progress: ReadingProgress(chapterIndex: safeIndex, scrollOffset: 0, percentage: Double(safeIndex) / Double(chapterCount)),
            chapters: chapterModels,
            addedAt: .now,
            updatedAt: .now
        )
    }

    private func mergeLocalChapters(existing: [Chapter], incoming: [Chapter]) -> [Chapter] {
        guard !existing.isEmpty else { return incoming }
        var merged = incoming
        for index in merged.indices {
            if merged[index].localText.isEmpty,
               let oldChapter = matchingExistingChapter(for: merged[index], in: existing),
               !oldChapter.localText.isEmpty {
                merged[index].localText = oldChapter.localText
                merged[index].isDownloaded = oldChapter.isDownloaded
            }
        }
        return merged
    }

    private func matchingExistingChapter(for incoming: Chapter, in existing: [Chapter]) -> Chapter? {
        if let remoteIndex = incoming.remoteIndex,
           let match = existing.first(where: { $0.remoteIndex == remoteIndex }) {
            return match
        }
        if let url = incoming.url,
           let match = existing.first(where: { $0.url == url }) {
            return match
        }
        if let match = existing.first(where: { $0.title == incoming.title }) {
            return match
        }
        guard incoming.remoteIndex == nil else { return nil }
        return existing.first { $0.remoteIndex == nil && $0.index == incoming.index }
    }
}
