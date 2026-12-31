import AppKit
import Foundation
import CryptoKit
import Security

func accountScope(_ id: String?, _ email: String?) -> String? {
    guard let id, !id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
          let email = email?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased(),
          !email.isEmpty else { return nil }
    return SHA256.hash(data: Data((id + "\0" + email).utf8)).map { String(format:"%02x",$0) }.joined()
}

struct SavedTeam: Codable {
    let project: String
    let key: String
    let refresh: String
    let account: String?
}

struct TeamVault {
    let service: String
    init(service: String) { self.service = service }
    init(scope: String) { service = "io.github.mswcr777.quota.team-v2." + scope }
    private var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:service,kSecAttrAccount as String:"current"]
    }
    // File-based login keychains can prompt even on updates. Limit this
    // process-local legacy setting to a synchronous Security call.
    @MainActor static func quiet<T>(_ operation: () throws -> T) throws -> T {
        var previous: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw TeamError.storage }
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try operation()
    }
    @MainActor func read() throws -> SavedTeam? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let code = try Self.quiet { SecItemCopyMatching(q as CFDictionary,&item) }
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = item as? Data else { throw TeamError.storage }
        return try JSONDecoder().decode(SavedTeam.self,from:data)
    }
    @MainActor func save(_ value: SavedTeam) throws {
        let change = [kSecValueData as String:try JSONEncoder().encode(value)]
        var code = try Self.quiet { SecItemUpdate(query as CFDictionary,change as CFDictionary) }
        if code == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = change[kSecValueData as String]
            code = try Self.quiet { SecItemAdd(add as CFDictionary,nil) }
        }
        guard code == errSecSuccess else { throw TeamError.storage }
    }
    @MainActor func forget() throws {
        let code = try Self.quiet { SecItemDelete(query as CFDictionary) }
        guard code == errSecSuccess || code == errSecItemNotFound else { throw TeamError.storage }
    }
}

enum TeamError: Error { case storage, expired, sync(String) }

func teamFailure(_ error: Error) -> String {
    if case TeamError.sync(let reason) = error { return reason }
    if let network = error as? URLError {
        switch network.code {
        case .timedOut: return "连接超时，请稍后重试"
        case .cannotParseResponse: return "团队服务返回的数据格式异常"
        default: return "无法连接团队服务，请检查网络后重试"
        }
    }
    if error is DecodingError { return "团队用量格式异常，请检查服务版本" }
    return "同步失败，请检查本机用量记录和团队配置"
}

func teamResponseError(_ data: Data, code: Int, auth: Bool) -> TeamError {
    let body = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
    if code == 429 { return .sync("请求过于频繁，请稍后重试") }
    if auth && [400,401,403].contains(code) { return .expired }
    switch body?["message"] as? String {
    case "Change initial password": return .sync("请点「管理与改密」设置自己的密码")
    case "Pool unavailable": return .sync("请管理员为当前 GPT 账号分配额度池")
    case "Weekly reset mismatch": return .sync("周重置时间与团队不一致，请核对当前 GPT 账号")
    case "Not a team member": return .sync("该邮箱尚未加入团队或成员已停用")
    case "Invalid sample": return .sync("额度数据或时间无效，请刷新后重试")
    default: return .sync("团队服务请求失败（HTTP \(code)），请稍后重试")
    }
}
struct TeamMember: Decodable {
    let label: String
    let mine: Bool
    let tokens: Int
    let remaining: Double
    let synced: Double?
}


struct TeamPreset: Decodable {
    let project: String
    let key: String

    static func load(_ url: URL? = Bundle.main.url(forResource: "QuotaTeam", withExtension: "json")) -> TeamPreset? {
        guard let url, let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(TeamPreset.self, from: data) else { return nil }
        let digest = SHA256.hash(data: Data((value.project + "|" + value.key).utf8))
        guard digest.map({ String(format: "%02x", $0) }).joined() == "bd9d04eb8e337748b8b6a7cf7b02b858e910c9e67472e4c1e147cb8dba776844" else { return nil }
        return value
    }
}

func weeklyShare(_ value: Double, size: Int) -> String {
    String(format:"%.2f%%", min(100,max(0,value))/(size == 2 ? 2 : 3))
}
func weeklyShare(_ value: Double) -> String {
    weeklyShare(value,size:3)
}

struct TeamReport: Decodable {
    var size: Int? = nil
    var capacity: Int { size == 2 ? 2 : 3 }
    let members: [TeamMember]?
    let name: String
    let remaining: Double
    let tokens: Int
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct LocalUsage {
    var started = Date()
    var offsets: [URL: UInt64] = [:]
    var days: [String: Int] = [:]
    var deadline = 0

    mutating func scan(_ root: URL, until end: Int) throws {
        if end != deadline { days = [:]; deadline = end }
        let fm = FileManager.default
        let iso = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        days[String(iso.string(from: Date()).prefix(10)), default: 0] += 0
        guard let paths = fm.enumerator(at: root, includingPropertiesForKeys:
            [.contentModificationDateKey,.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in paths where url.pathExtension == "jsonl" {
            try Task.checkCancellation()
            let attrs = try url.resourceValues(forKeys: [.contentModificationDateKey,.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            let offset = offsets[url] ?? 0
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
                  (attrs.contentModificationDate ?? .distantPast) >= started.addingTimeInterval(-2),
                  UInt64(attrs.fileSize ?? 0) > offset else { continue }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            var buffer = Data()
            while let chunk = try file.read(upToCount: 65536), !chunk.isEmpty {
                try Task.checkCancellation()
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer[..<newline]
                    defer { buffer.removeSubrange(...newline) }
                    offsets[url, default: 0] += UInt64(line.count+1)
                    guard line.range(of: Data("token_count".utf8)) != nil,
                          let obj = try? JSONSerialization.jsonObject(with: line) as? [String:Any],
                          obj["type"] as? String == "event_msg",
                          let payload = obj["payload"] as? [String:Any],
                          payload["type"] as? String == "token_count",
                          let info = payload["info"] as? [String:Any],
                          let usage = info["last_token_usage"] as? [String:Any],
                          let n = usage["total_tokens"] as? Int, n > 0,
                          let stamp = obj["timestamp"] as? String,
                          let date = precise.date(from: stamp) ?? iso.date(from: stamp),
                          date >= started, date.timeIntervalSince1970 >= Double(end-604800),
                          date.timeIntervalSince1970 < Double(end) else { continue }
                    days[String(iso.string(from: date).prefix(10)), default: 0] += n
                }
            }
        }
    }
}

// Never encoded. Discarded on sign-out or GPT identity change.
struct LiveSession {
    let saved: SavedTeam
    let access: String
    let expiry: Date
}

private actor TeamClient {
    let project: String
    let key: String
    let client = UUID().uuidString
    var access = "", refresh = ""
    var expiry = Date.distantPast
    var usage = LocalUsage()
    let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    let stamp = currentCredentialStamp()
    let account: String?
    nonisolated let temporary: Bool
    init(_ project: String, _ key: String, _ refresh: String, _ account: String?, temporary: Bool = false, access: String = "", expiry: Date = .distantPast) {
        self.access = access; self.expiry = expiry
        self.temporary = temporary
        self.project = project; self.key = key; self.refresh = refresh; self.account = account
    }
    func persist() async throws {
        if temporary { return }
        let value = SavedTeam(project:project,key:key,refresh:refresh,account:account)
        let live = LiveSession(saved:value, access:access, expiry:expiry)
        try await MainActor.run {
            try Task.checkCancellation()
            guard let scope = value.account, TeamMode.shared.bound == scope else { throw CancellationError() }
            TeamMode.shared.remember(live, scope:scope)
        }
    }
    deinit { session.invalidateAndCancel() }

    func post(_ path: String, _ body: [String: Any]) async throws -> Data {
        try Task.checkCancellation()
        guard stamp == currentCredentialStamp() else { throw CancellationError() }
        let host = project.hasPrefix("quota2:") ? String(project.dropFirst(7)) : project
        guard host.range(of:"^[a-z0-9]{20}\\z", options:.regularExpression) != nil else { throw TeamError.storage }
        var req = URLRequest(url: URL(string: "https://\(host).supabase.co"+path)!, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if path.hasPrefix("/rest/") { req.setValue("Bearer "+access, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data,response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw teamResponseError(data, code:http.statusCode, auth:path.hasPrefix("/auth/"))
        }
        return data
    }

    func sync(_ week: QuotaWindow, login: [String:String]?) async throws -> TeamReport {
        if login != nil || expiry <= Date() {
            let grant = login == nil ? "refresh_token" : "password"
            let data = try await post("/auth/v1/token?grant_type="+grant, login ?? ["refresh_token":refresh])
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String:Any],
                  let token = obj["access_token"] as? String, let next = obj["refresh_token"] as? String,
                  let ttl = obj["expires_in"] as? Double else { throw URLError(.cannotParseResponse) }
            access = token; refresh = next; expiry = Date().addingTimeInterval(ttl-90)
            if login == nil { try await persist() }
        }
        let end = Int(week.resetsAt.timeIntervalSince1970)
        func report(_ day: String, _ n: Int) async throws -> TeamReport {
            var payload: [String:Any] = ["p_deadline":end,"p_used":week.usedPercent,
                "p_client":client,"p_day":day,"p_tokens":n]
            let v2 = project.hasPrefix("quota2:")
            if v2 {
                guard let account else { throw TeamError.storage }
                payload["p_scope"] = account
            }
            let data = try await post("/rest/v1/rpc/quota_sync" + (v2 ? "_v2" : ""),payload)
            return try JSONDecoder().decode(TeamReport.self, from: data)
        }
        if login != nil {
            _ = try await report(String(ISO8601DateFormatter().string(from: Date()).prefix(10)), 0)
            try await persist()
            usage.started = Date()
        }
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory()+"/.codex"
        try usage.scan(URL(fileURLWithPath: home+"/sessions"), until: end)
        var result: TeamReport?
        for (day,n) in usage.days { result = try await report(day,n) }
        guard let result else { throw URLError(.cannotParseResponse) }
        return result
    }
}

@MainActor
final class TeamMode: ObservableObject {
    static let shared = TeamMode()
    @Published var report: TeamReport?
    @Published var status = ""
    @Published private(set) var retryLogin = false
    private var task: Task<Void,Never>?
    private var deadline: Date?
    @Published private(set) var notice = ""
    private var noticeTask: Task<Void,Never>?
    private var noticeSession: String?

    private func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        notice = ""
        noticeSession = nil
    }

    func checkBalance(_ value: Double, scope: String, project: String, member: String, reset: Int) {
        guard let digest = accountScope(scope + ":" + project, member) else { return }
        let key = "teamNotice." + digest
        let session = key + "." + String(reset)
        let level = value <= 0 ? 3 : value <= 10 ? 2 : value <= 30 ? 1 : 0
        let saved = defaults.dictionary(forKey:key)
        let previous = saved?["reset"] as? Int == reset ? (saved?["level"] as? Int ?? 0) : 0
        // First successful sync establishes a silent baseline, even after relaunch.
        let initial = noticeSession != session
        if initial { clearNotice(); noticeSession = session }
        guard level > previous else { return }
        defaults.set(["reset":reset,"level":level], forKey:key)
        guard !initial else { return }
        notice = level == 3 ? "本周个人份额预计已用完" : "个人周份额预计剩余不超过 " + (level == 2 ? "10%" : "30%")
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds:5_000_000_000)
            if !Task.isCancelled { self?.notice = "" }
        }
    }

    @Published var temporary = false
    @Published var active = false
    @Published var remembered = false
    private(set) var bound: String?
    private var revision = 0
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var live: LiveSession?
    @Published private(set) var memoryOnly = false

    var hasLiveSession: Bool { live != nil }

    func remember(_ session: LiveSession, scope: String, save: ((SavedTeam) throws -> Void)? = nil) {
        guard bound == scope, session.saved.account == scope else { return }
        live = session
        guard !memoryOnly else { return }
        do {
            if let save { try save(session.saved) }
            else { try TeamVault(scope:scope).save(session.saved) }
        }
        catch {
            memoryOnly = true
            defaults.set(false, forKey:"teamActive." + scope)
            defaults.set(false, forKey:"teamRemembered." + scope)
        }
    }

    func bind(_ scope: String?) {
        guard bound != scope else { return }
        if self === TeamMode.shared { TeamConsole.shared.closeForAccountChange() }
        stop()
        live = nil; memoryOnly = false
        revision += 1
        bound = scope
        remembered = scope.map { defaults.bool(forKey:"teamRemembered." + $0) } ?? false
        active = remembered && (scope.map { defaults.bool(forKey:"teamActive." + $0) } ?? false)
    }

    func personal() {
        stop()
        active = false
        if let bound { defaults.set(false,forKey:"teamActive." + bound) }
    }

    func logout() {
        guard let bound else { return }
        personal()
        live = nil; memoryOnly = false
        do { try TeamVault(scope:bound).forget() }
        catch { status = "已退出，钥匙串中的旧记录未清除" }
        remembered = false
        defaults.set(false,forKey:"teamRemembered." + bound)
    }

    func resumeIfNeeded(_ store: QuotaStore) {
        guard let snapshot = store.snapshot, snapshot.authStamp == currentCredentialStamp() else {
            bind(nil); return
        }
        bind(snapshot.scope)
        guard active, task == nil else { return }
        guard let week = snapshot.secondary, week.durationMinutes == 10080, week.resetsAt > Date() else { return }
        resume(store)
    }

    private func resume(_ store: QuotaStore) {
        do {
            guard let bound else { return }
            if let live, live.saved.account == bound, store.snapshot?.scope == bound {
                let saved = live.saved
                start(store, client:TeamClient(saved.project,saved.key,saved.refresh,bound,
                    access:live.access,expiry:live.expiry), credentials:nil)
                return
            }
            guard let saved = try TeamVault(scope:bound).read() else { personal(); remembered = false; defaults.set(false,forKey:"teamRemembered." + bound); return }
            guard saved.account == bound, bound == store.snapshot?.scope else {
                personal()
                loginFailure("Codex 账号已变化，请退出团队账号再登录")
                return
            }
            start(store,client:TeamClient(saved.project,saved.key,saved.refresh,saved.account),credentials:nil)
        } catch {
            personal()
            status = "钥匙串不可用 · 可选择临时登录"
        }
    }

    func display(_ window: QuotaWindow) -> QuotaWindow {
        guard active, window.durationMinutes == 10080 else { return window }
        guard let report, window.resetsAt == deadline, window.resetsAt > Date() else {
            return QuotaWindow(usedPercent:100, durationMinutes:10080, resetsAt:window.resetsAt, team:true, pending:true)
        }
        return QuotaWindow(usedPercent:100-report.remaining, durationMinutes:10080, resetsAt:window.resetsAt, team:true, poolSize:report.capacity)
    }

    func stop() {
        temporary = false
        retryLogin = false
        task?.cancel(); task = nil; report = nil; status = ""; clearNotice(); deadline = nil
    }

    func loginFailure(_ message: String) {
        retryLogin = true
        status = message
    }

    func toggle(_ store: QuotaStore, temporaryLogin: Bool = false, project: String = "", key: String = "", email: String = "", password: String = "") {
        if task != nil { return }
        guard let first = store.snapshot?.secondary, first.durationMinutes == 10080, first.resetsAt > Date()
        else { loginFailure("请先连接 Codex 并等待周额度返回"); return }
        guard let bound, bound == store.snapshot?.scope, store.snapshot?.authStamp == currentCredentialStamp()
        else { loginFailure("尚未确认 GPT 账号，团队同步已暂停"); return }
        let epoch = revision
        if remembered && !temporaryLogin { resume(store); return }
        var project = project.trimmingCharacters(in:.whitespacesAndNewlines)
        var key = key.trimmingCharacters(in:.whitespacesAndNewlines)
        if project.hasPrefix("quota2:") {
            let parts = project.components(separatedBy:":")
            guard parts.count == 3 else { loginFailure("配置码不完整"); return }
            project = "quota2:" + parts[1]
            key = parts[2]
        }
        guard project.range(of:"^(quota2:)?[a-z0-9]{20}\\z", options:.regularExpression) != nil,
              key.range(of:"^sb_publishable_[A-Za-z0-9_-]+\\z", options:.regularExpression) != nil,
              !email.isEmpty, !password.isEmpty
        else { loginFailure("请检查团队登录信息"); return }
        guard revision == epoch, bound == store.snapshot?.scope, store.snapshot?.authStamp == currentCredentialStamp()
        else { loginFailure("账号已变化，请重新登录"); return }
        if temporaryLogin { personal() }
        start(store,client:TeamClient(project,key,"",bound,temporary:temporaryLogin),
              credentials:["email":email,"password":password])
    }

    private func start(_ store: QuotaStore, client: TeamClient, credentials: [String:String]?) {
        guard let scope = bound, scope == store.snapshot?.scope else { return }
        retryLogin = false
        temporary = client.temporary
        active = true
        var login = credentials
        status = "正在登录…"
        let stamp = store.snapshot?.authStamp
        task = Task {
            while !Task.isCancelled {
                guard stamp == currentCredentialStamp(), scope == store.snapshot?.scope else { bind(nil); return }
                if let week = store.snapshot?.secondary, week.durationMinutes == 10080, week.resetsAt > Date() {
                    if deadline != week.resetsAt { deadline = week.resetsAt; report = nil; clearNotice() }
                    do {
                        let data = try await client.sync(week, login: login)
                        guard !Task.isCancelled else { return }
                        guard bound == scope, store.snapshot?.scope == scope,
                              stamp == currentCredentialStamp() else { bind(nil); return }
                        if memoryOnly { remembered = true }
                        else if !temporary && (!remembered || !defaults.bool(forKey:"teamActive." + scope)) {
                            remembered = true
                            defaults.set(true,forKey:"teamRemembered." + scope)
                            defaults.set(true,forKey:"teamActive." + scope)
                        }
                        login = nil
                        report = data
                        status = "\(data.name) · 估算剩余 \(weeklyShare(data.remaining,size:data.capacity)) · \(data.tokens) tokens"
                        checkBalance(data.remaining, scope:scope, project:client.project,
                                     member:data.members?.first(where: { $0.mine })?.label ?? data.name,
                                     reset:Int(week.resetsAt.timeIntervalSince1970))
                    } catch {
                        guard !Task.isCancelled else { return }
                        if case TeamError.expired = error {
                            if temporary || login != nil { personal() } else { logout() }
                            loginFailure("登录已失效或密码错误，请重新登录"); return
                        }
                        if login != nil { personal(); loginFailure(teamFailure(error)); return }
                        report = nil; status = teamFailure(error)
                    }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }
}
