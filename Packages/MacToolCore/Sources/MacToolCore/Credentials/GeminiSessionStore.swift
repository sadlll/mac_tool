import Foundation
import Security

/// Gemini 网页会话 Cookie 的持久化存储协议。
///
/// 遵循 ADR 0007 局部例外：仅用于 `mac_tool` 自管的 Gemini 网页会话，
/// 便于单元测试通过内存实现替代真实系统钥匙串。
public protocol GeminiSessionStore: Sendable {
    /// 检测当前是否存在可用的 Gemini 网页会话。
    func detectStatus() -> CredentialStatus

    /// 读取规范化后的请求头 `Cookie` 字符串（`name=value; ...`）。
    func loadCookieHeader() throws -> String

    /// 校验并保存原始或手动导入的 Cookie 字符串。
    func saveCookieHeader(_ rawInput: String) throws

    /// 清除已保存的 Gemini 会话。
    func clearSession() throws
}

/// 底层钥匙串存储后端抽象，用于将 `Security.framework` 与业务逻辑解耦。
public protocol GeminiKeychainBackend: Sendable {
    /// 读取指定服务与账号的通用密码；不存在时返回 `nil`。
    func read(service: String, account: String) throws -> String?

    /// 写入或更新指定服务与账号的通用密码。
    func upsert(_ value: String, service: String, account: String) throws

    /// 删除指定服务与账号的通用密码；不存在时静默成功。
    func delete(service: String, account: String) throws
}

/// 基于 Apple 原生 `Security.framework` 的自管钥匙串后端。
public struct SystemGeminiKeychainBackend: GeminiKeychainBackend {
    /// 创建系统钥匙串后端。
    public init() {}

    public func read(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8)
        else {
            throw ProviderError.credentialInvalid("无法读取 Gemini 自管钥匙串会话（状态码 \(status)）")
        }
        return value
    }

    public func upsert(_ value: String, service: String, account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw ProviderError.credentialInvalid("无法更新 Gemini 自管钥匙串会话（状态码 \(updateStatus)）")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw ProviderError.credentialInvalid("无法保存 Gemini 自管钥匙串会话（状态码 \(addStatus)）")
        }
    }

    public func delete(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProviderError.credentialInvalid("无法清除 Gemini 自管钥匙串会话（状态码 \(status)）")
        }
    }
}

/// Gemini 网页会话 Cookie 解析与校验器。
public enum GeminiCookieParser: Sendable {
    /// 判定为有效 Google 认证会话所需至少包含的一个核心 Cookie 名称。
    public static let requiredAuthCookieNames: Set<String> = [
        "__Secure-1PSID",
        "__Secure-3PSID",
        "SID",
    ]

    private static let ignoredAttributeNames: Set<String> = [
        "path",
        "domain",
        "expires",
        "max-age",
        "samesite",
        "priority",
        "secure",
        "httponly",
    ]

    /// 解析并规范化标准 `Cookie:` 请求头或分号分隔的 `name=value` 字符串。
    public static func parseAndNormalize(_ rawInput: String) throws -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProviderError.credentialInvalid("Cookie 内容为空")
        }
        guard !containsControlCharacters(trimmed) else {
            throw ProviderError.credentialInvalid("Cookie 包含非法换行或控制字符")
        }

        let body = stripCookieHeaderPrefix(trimmed)
        guard !body.isEmpty else {
            throw ProviderError.credentialInvalid("Cookie 内容为空")
        }

        var orderedNames: [String] = []
        var valuesByName: [String: String] = [:]

        for rawSegment in body.split(separator: ";", omittingEmptySubsequences: true) {
            guard let pair = try parseSegment(rawSegment) else {
                continue
            }
            if valuesByName[pair.name] == nil {
                orderedNames.append(pair.name)
            }
            valuesByName[pair.name] = pair.value
        }

        guard !orderedNames.isEmpty else {
            throw ProviderError.credentialInvalid("未解析到有效的 Cookie 键值对")
        }

        let hasRequiredAuth = orderedNames.contains { requiredAuthCookieNames.contains($0) }
        guard hasRequiredAuth else {
            throw ProviderError.credentialInvalid(
                "缺少 Google 登录认证 Cookie（需包含 __Secure-1PSID、__Secure-3PSID 或 SID）"
            )
        }

        return orderedNames.compactMap { name in
            valuesByName[name].map { "\(name)=\($0)" }
        }.joined(separator: "; ")
    }

    private static func parseSegment(_ rawSegment: Substring) throws -> (name: String, value: String)? {
        let segment = rawSegment.trimmingCharacters(in: .whitespaces)
        guard !segment.isEmpty, !ignoredAttributeNames.contains(segment.lowercased()) else {
            return nil
        }
        guard let separatorIndex = segment.firstIndex(of: "=") else {
            throw ProviderError.credentialInvalid("Cookie 格式无效，应为 name=value 键值对")
        }

        let name = String(segment[..<separatorIndex]).trimmingCharacters(in: .whitespaces)
        let value = String(segment[segment.index(after: separatorIndex)...])
            .trimmingCharacters(in: .whitespaces)

        if ignoredAttributeNames.contains(name.lowercased()) {
            return nil
        }
        guard isValidCookieName(name) else {
            throw ProviderError.credentialInvalid("Cookie 包含非法名称")
        }
        guard !value.isEmpty else {
            return nil
        }
        return (name, value)
    }

    /// 过滤并格式化适用于 `gemini.google.com` 的 `HTTPCookie` 列表。
    public static func format(cookies: [HTTPCookie], referenceDate: Date = Date()) throws -> String {
        let filtered = cookies.filter { cookie in
            guard isAllowedGeminiCookieDomain(cookie.domain),
                  isAllowedGeminiCookiePath(cookie.path)
            else {
                return false
            }
            if let expiresDate = cookie.expiresDate, expiresDate <= referenceDate {
                return false
            }
            let name = cookie.name.trimmingCharacters(in: .whitespaces)
            let value = cookie.value.trimmingCharacters(in: .whitespaces)
            guard isValidCookieName(name),
                  !value.isEmpty,
                  !containsControlCharacters(value),
                  !value.contains(";")
            else {
                return false
            }
            return true
        }

        // 先保留宽泛的 .google.com，再用更具体的 gemini.google.com 覆盖同名 Cookie。
        let orderedCookies = filtered.filter { normalizedDomain($0.domain) == "google.com" }
            + filtered.filter { normalizedDomain($0.domain) == "gemini.google.com" }

        let relevantPairs = orderedCookies.map { cookie in
            let name = cookie.name.trimmingCharacters(in: .whitespaces)
            let value = cookie.value.trimmingCharacters(in: .whitespaces)
            return "\(name)=\(value)"
        }
        return try parseAndNormalize(relevantPairs.joined(separator: "; "))
    }

    private static func stripCookieHeaderPrefix(_ input: String) -> String {
        let lowercased = input.lowercased()
        if lowercased.hasPrefix("cookie:") {
            return String(input.dropFirst("cookie:".count))
                .trimmingCharacters(in: .whitespaces)
        }
        return input
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }
    }

    private static func isValidCookieName(_ name: String) -> Bool {
        guard !name.isEmpty else {
            return false
        }
        let invalidSeparators = CharacterSet(charactersIn: " ()<>@,;:\\\"/[]?={}\t")
        return name.unicodeScalars.allSatisfy { scalar in
            scalar.value > 0x20 && scalar.value < 0x7F && !invalidSeparators.contains(scalar)
        }
    }

    private static func normalizedDomain(_ rawDomain: String) -> String {
        rawDomain.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func isAllowedGeminiCookieDomain(_ rawDomain: String) -> Bool {
        let normalized = normalizedDomain(rawDomain)
        return normalized == "google.com" || normalized == "gemini.google.com"
    }

    private static func isAllowedGeminiCookiePath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" {
            return true
        }
        let lowercased = trimmed.lowercased()
        return lowercased == "/usage" || lowercased.hasPrefix("/usage/")
    }
}

/// 基于 `mac_tool` 自管钥匙串与进程内存缓存的 Gemini 会话存储。
///
/// 会话 Cookie 仅保存于自管钥匙串与内存中，不写入快照、日志或 `UserDefaults`。
public final class KeychainGeminiSessionStore: GeminiSessionStore, @unchecked Sendable {
    /// 默认钥匙串服务名（归属 `mac_tool` 自身）。
    public static let defaultService = "com.sadlll.mac-tool.gemini-session"
    /// 默认钥匙串账号名。
    public static let defaultAccount = "gemini-web-session"
    /// 界面展示的脱敏凭据来源描述。
    public static let defaultDisplaySource = "mac_tool 钥匙串"

    private enum CacheState {
        case unloaded
        case missing
        case available(String)
        case invalid(String)
    }

    private let service: String
    private let account: String
    private let displaySource: String
    private let backend: any GeminiKeychainBackend
    private let lock = NSLock()
    private var cache: CacheState = .unloaded

    /// 初始化自管钥匙串会话存储。
    public init(
        service: String = KeychainGeminiSessionStore.defaultService,
        account: String = KeychainGeminiSessionStore.defaultAccount,
        displaySource: String = KeychainGeminiSessionStore.defaultDisplaySource,
        backend: any GeminiKeychainBackend = SystemGeminiKeychainBackend()
    ) {
        self.service = service
        self.account = account
        self.displaySource = displaySource
        self.backend = backend
    }

    public func detectStatus() -> CredentialStatus {
        let state = resolveCacheState()
        switch state {
        case .unloaded, .missing:
            return .missing
        case .available:
            return .available(source: displaySource)
        case let .invalid(reason):
            return .invalid(reason: reason)
        }
    }

    public func loadCookieHeader() throws -> String {
        let state = resolveCacheState()
        switch state {
        case .unloaded, .missing:
            throw ProviderError.credentialMissing
        case let .available(cookieHeader):
            return cookieHeader
        case let .invalid(reason):
            throw ProviderError.credentialInvalid(reason)
        }
    }

    public func saveCookieHeader(_ rawInput: String) throws {
        let normalized = try GeminiCookieParser.parseAndNormalize(rawInput)
        try lock.withLock {
            try backend.upsert(normalized, service: service, account: account)
            cache = .available(normalized)
        }
    }

    public func clearSession() throws {
        try lock.withLock {
            try backend.delete(service: service, account: account)
            cache = .missing
        }
    }

    private func resolveCacheState() -> CacheState {
        lock.withLock {
            if case .unloaded = cache {
                cache = loadFromBackendLocked()
            }
            return cache
        }
    }

    private func loadFromBackendLocked() -> CacheState {
        do {
            guard let rawValue = try backend.read(service: service, account: account) else {
                return .missing
            }
            let normalized = try GeminiCookieParser.parseAndNormalize(rawValue)
            return .available(normalized)
        } catch let error as ProviderError {
            return .invalid(error.localizedDescription)
        } catch {
            return .invalid(error.localizedDescription)
        }
    }
}
