import Foundation

struct BootstrapServiceEndpoint: Codable, Equatable, Sendable {
    var name: String
    var primaryURL: String
    var fallbackURL: String?
    var defaultPath: String?
    var username: String
    var password: String
}

struct PrivateBackendBootstrapProfile: Codable, Equatable, Sendable {
    var version: Int?
    var readerServer: BootstrapServiceEndpoint?
    var webDAV: BootstrapServiceEndpoint?
    var goNovel: BootstrapServiceEndpoint?
}

struct PrivateBackendBootstrapEnvelope: Decodable, Sendable {
    var isSuccess: Bool
    var errorMsg: String?
    var data: PrivateBackendBootstrapProfile?
}

struct PrivateBackendBootstrapResult: Equatable, Sendable {
    var isSuccess: Bool
    var configuredItems: [String]
    var preservedItems: [String]
    var matchedEndpoint: URL?
    var message: String
}

extension AppStore {
    private static let bootstrapDismissedDefaultsKey = "MetaRead.didDismissBootstrapGuide"
    private static let bootstrapCompletedDefaultsKey = "MetaRead.didCompletePrivateBootstrap"
    private static let bootstrapPrimaryInfoKey = "MetaReadBootstrapURL"
    private static let bootstrapFallbackInfoKey = "MetaReadBootstrapFallbackURL"

    static var builtInBootstrapPrimaryURL: URL? {
        configuredInfoURL(forKey: bootstrapPrimaryInfoKey)
    }

    static var builtInBootstrapFallbackURL: URL? {
        configuredInfoURL(forKey: bootstrapFallbackInfoKey)
    }

    static var hasBuiltInBootstrapEndpoint: Bool {
        builtInBootstrapPrimaryURL != nil || builtInBootstrapFallbackURL != nil
    }

    var hasDismissedBootstrapGuide: Bool {
        UserDefaults.standard.bool(forKey: Self.bootstrapDismissedDefaultsKey)
    }

    func markBootstrapGuideDismissed() {
        UserDefaults.standard.set(true, forKey: Self.bootstrapDismissedDefaultsKey)
    }

    private static func configuredInfoURL(forKey key: String) -> URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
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

    func bootstrapPrivateBackend(
        passcode: String,
        customPrimaryURL: URL? = nil,
        customFallbackURL: URL? = nil,
        overwriteExisting: Bool = false
    ) async -> PrivateBackendBootstrapResult {
        let trimmedCode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else {
            return PrivateBackendBootstrapResult(
                isSuccess: false,
                configuredItems: [],
                preservedItems: [],
                matchedEndpoint: nil,
                message: "请输入校验码"
            )
        }

        var candidates: [URL] = []
        let rawCandidates = [
            customPrimaryURL ?? Self.builtInBootstrapPrimaryURL,
            customFallbackURL ?? Self.builtInBootstrapFallbackURL
        ].compactMap { $0 }

        // Prefer LAN endpoint first with a tight timeout when on home Wi-Fi, then fall back to public HTTPS.
        let privateCandidates = rawCandidates.filter { Self.isPrivateNetworkHost($0) }
        let publicCandidates = rawCandidates.filter { !Self.isPrivateNetworkHost($0) }
        for url in privateCandidates + publicCandidates where !candidates.contains(url) {
            candidates.append(url)
        }

        guard !candidates.isEmpty else {
            return PrivateBackendBootstrapResult(
                isSuccess: false,
                configuredItems: [],
                preservedItems: [],
                matchedEndpoint: nil,
                message: "尚未配置引导地址，请展开「自定义引导地址」填写后端引导接口。"
            )
        }

        activityMessage = "正在验证校验码并获取后端配置…"

        var lastErrorMessage = "无法连接后端初始化服务，请检查网络后重试。"
        for (offset, endpoint) in candidates.enumerated() {
            let hasMore = offset < candidates.count - 1
            let timeout: TimeInterval = (hasMore && Self.isPrivateNetworkHost(endpoint)) ? 2.0 : 8.0

            var request = URLRequest(url: endpoint, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 YuanYue", forHTTPHeaderField: "User-Agent")
            request.setValue(trimmedCode, forHTTPHeaderField: "X-Herver-Bootstrap-Code")
            request.httpBody = Data("{}".utf8)

            do {
                let (data, response) = try await readerSession.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    lastErrorMessage = "引导服务响应无效"
                    continue
                }

                switch http.statusCode {
                case 200..<300:
                    let envelope = try JSONDecoder.appDecoder.decode(PrivateBackendBootstrapEnvelope.self, from: data)
                    guard envelope.isSuccess, let profile = envelope.data else {
                        let msg = envelope.errorMsg?.isEmpty == false ? envelope.errorMsg! : "后端未返回有效配置"
                        activityMessage = msg
                        return PrivateBackendBootstrapResult(
                            isSuccess: false,
                            configuredItems: [],
                            preservedItems: [],
                            matchedEndpoint: endpoint,
                            message: msg
                        )
                    }

                    let applied = applyPrivateBackendProfile(profile, overwriteExisting: overwriteExisting)
                    UserDefaults.standard.set(true, forKey: Self.bootstrapCompletedDefaultsKey)
                    UserDefaults.standard.set(true, forKey: Self.bootstrapDismissedDefaultsKey)
                    showServerSetup = false

                    let summary = Self.formatBootstrapSummary(
                        configured: applied.configured,
                        preserved: applied.preserved,
                        endpoint: endpoint
                    )
                    activityMessage = summary
                    readerServerSyncFeedback = ReaderServerSyncFeedback(
                        tone: .success,
                        title: "私人后端已就绪",
                        detail: summary,
                        timestamp: .now
                    )

                    if readerServerConnection != nil {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            async let sourcesTask: Void = self.loadReaderServerBookSources()
                            async let shelfTask: Void = self.syncReaderServerShelfToLocal()
                            _ = await (sourcesTask, shelfTask)
                        }
                    }

                    return PrivateBackendBootstrapResult(
                        isSuccess: true,
                        configuredItems: applied.configured,
                        preservedItems: applied.preserved,
                        matchedEndpoint: endpoint,
                        message: summary
                    )

                case 401:
                    let msg = Self.extractBootstrapError(from: data) ?? "校验码无效，请核对后重试"
                    activityMessage = msg
                    return PrivateBackendBootstrapResult(
                        isSuccess: false,
                        configuredItems: [],
                        preservedItems: [],
                        matchedEndpoint: endpoint,
                        message: msg
                    )

                case 429:
                    let msg = "验证过于频繁，请 1 分钟后再试"
                    activityMessage = msg
                    return PrivateBackendBootstrapResult(
                        isSuccess: false,
                        configuredItems: [],
                        preservedItems: [],
                        matchedEndpoint: endpoint,
                        message: msg
                    )

                case 405:
                    lastErrorMessage = "引导地址不支持初始化请求（HTTP 405）"
                    if hasMore { continue }

                case 502, 503, 504:
                    lastErrorMessage = "网关暂时不可用（HTTP \(http.statusCode)）"
                    if hasMore { continue }

                default:
                    lastErrorMessage = Self.extractBootstrapError(from: data) ?? "引导服务返回 HTTP \(http.statusCode)"
                    if hasMore { continue }
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    return PrivateBackendBootstrapResult(
                        isSuccess: false,
                        configuredItems: [],
                        preservedItems: [],
                        matchedEndpoint: nil,
                        message: "已取消初始化"
                    )
                }
                lastErrorMessage = Self.describeNetworkError(error)
                if hasMore { continue }
            }
        }

        activityMessage = lastErrorMessage
        return PrivateBackendBootstrapResult(
            isSuccess: false,
            configuredItems: [],
            preservedItems: [],
            matchedEndpoint: nil,
            message: lastErrorMessage
        )
    }

    @discardableResult
    func applyPrivateBackendProfile(
        _ profile: PrivateBackendBootstrapProfile,
        overwriteExisting: Bool
    ) -> (configured: [String], preserved: [String]) {
        var configured: [String] = []
        var preserved: [String] = []

        if let reader = profile.readerServer,
           let baseURL = URL(string: reader.primaryURL) {
            let fallbackURL = reader.fallbackURL.flatMap(URL.init(string:))
            let outcome = upsertBootstrapConnection(
                kind: .readerServer,
                name: reader.name.isEmpty ? "阅读服务器" : reader.name,
                baseURL: baseURL,
                fallbackURL: fallbackURL,
                defaultPath: reader.defaultPath,
                username: reader.username,
                password: reader.password,
                overwriteExisting: overwriteExisting
            )
            switch outcome {
            case .added, .updated: configured.append("阅读服务器")
            case .preserved: preserved.append("阅读服务器")
            }
        }

        if let webDAV = profile.webDAV,
           let baseURL = URL(string: webDAV.primaryURL) {
            let fallbackURL = webDAV.fallbackURL.flatMap(URL.init(string:))
            let normalizedPath: String? = {
                let raw = webDAV.defaultPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "/"
                return raw.isEmpty ? "/" : raw
            }()
            let outcome = upsertBootstrapConnection(
                kind: .webDAV,
                name: webDAV.name.isEmpty ? "WebDAV 书库" : webDAV.name,
                baseURL: baseURL,
                fallbackURL: fallbackURL,
                defaultPath: normalizedPath,
                username: webDAV.username,
                password: webDAV.password,
                overwriteExisting: overwriteExisting
            )
            switch outcome {
            case .added, .updated: configured.append("WebDAV 书库")
            case .preserved: preserved.append("WebDAV 书库")
            }
        }

        if !configured.isEmpty {
            save()
        }
        return (configured, preserved)
    }

    private enum BootstrapUpsertOutcome {
        case added
        case updated
        case preserved
    }

    private func upsertBootstrapConnection(
        kind: NASKind,
        name: String,
        baseURL: URL,
        fallbackURL: URL?,
        defaultPath: String?,
        username: String,
        password: String,
        overwriteExisting: Bool
    ) -> BootstrapUpsertOutcome {
        if let existingIndex = nasConnections.firstIndex(where: { $0.kind == kind }) {
            guard overwriteExisting else {
                return .preserved
            }
            var updated = nasConnections[existingIndex]
            updated.name = name
            updated.baseURL = baseURL
            updated.fallbackURL = fallbackURL
            updated.defaultPath = defaultPath
            updated.username = username
            updated.password = password
            updated.isEnabled = true
            nasConnections[existingIndex] = updated
            activeNASBaseURLs.removeValue(forKey: updated.id)
            return .updated
        }

        let connection = NASConnection(
            name: name,
            kind: kind,
            baseURL: baseURL,
            fallbackURL: fallbackURL,
            defaultPath: defaultPath,
            username: username,
            password: password,
            isEnabled: true
        )
        if kind == .readerServer {
            nasConnections.insert(connection, at: 0)
        } else {
            nasConnections.append(connection)
        }
        return .added
    }

    private static func extractBootstrapError(from data: Data) -> String? {
        if let envelope = try? JSONDecoder.appDecoder.decode(PrivateBackendBootstrapEnvelope.self, from: data),
           let msg = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines),
           !msg.isEmpty {
            return msg
        }
        return nil
    }

    private static func formatBootstrapSummary(configured: [String], preserved: [String], endpoint: URL) -> String {
        let via = isPrivateNetworkHost(endpoint) ? "局域网" : "公网 HTTPS"
        if !configured.isEmpty && !preserved.isEmpty {
            return "已通过\(via)自动初始化 \(configured.joined(separator: "、"))；已保留手动配置的 \(preserved.joined(separator: "、"))。"
        }
        if !configured.isEmpty {
            return "已通过\(via)自动初始化 \(configured.joined(separator: "、"))，正在同步书架与质检书源。"
        }
        if !preserved.isEmpty {
            return "校验通过（\(via)），已保留你当前手动配置的 \(preserved.joined(separator: "、"))。"
        }
        return "校验通过，后端暂未下发连接项。"
    }

    nonisolated static func describeNetworkError(_ error: Error) -> String {
        if let serviceError = error as? AppServiceError {
            return serviceError.localizedDescription
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            switch nsErr.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "当前无网络连接，请检查 Wi-Fi 或蜂窝网络"
            case NSURLErrorTimedOut:
                return "连接超时，请检查网络或代理设置后重试"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "无法解析服务器域名，请检查 DNS 或网络"
            case NSURLErrorCannotConnectToHost:
                return "无法连接到服务器端口，请确认 NAS 服务在线"
            case NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return "系统限制明文连接，请改用 HTTPS 主地址"
            default:
                return "网络错误：\(nsErr.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}

