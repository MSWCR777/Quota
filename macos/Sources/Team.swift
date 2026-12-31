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
    func read(interactive: Bool = true) throws -> SavedTeam? {
        var q = query
        q[kSecReturnData as String] = true
        if !interactive { q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        var item: CFTypeRef?
        let code = SecItemCopyMatching(q as CFDictionary,&item)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = item as? Data else { throw TeamError.storage }
        return try JSONDecoder().decode(SavedTeam.self,from:data)
    }
    func save(_ value: SavedTeam) throws {
        let change = [kSecValueData as String:try JSONEncoder().encode(value)]
        var code = SecItemUpdate(query as CFDictionary,change as CFDictionary)
        if code == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = change[kSecValueData as String]
            code = SecItemAdd(add as CFDictionary,nil)
        }
        guard code == errSecSuccess else { throw TeamError.storage }
    }
    func forget() throws {
        let code = SecItemDelete(query as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw TeamError.storage }
    }
}

enum TeamError: Error { case storage, expired }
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

func weeklyShare(_ value: Double) -> String {
    String(format:"%.2f%%", min(100,max(0,value))/3)
}

struct TeamReport: Decodable {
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
    init(_ project: String, _ key: String, _ refresh: String, _ account: String?, temporary: Bool = false) {
        self.temporary = temporary
        self.project = project; self.key = key; self.refresh = refresh; self.account = account
    }
    func persist() async throws {
        if temporary { return }
        let value = SavedTeam(project:project,key:key,refresh:refresh,account:account)
        try await MainActor.run {
            try Task.checkCancellation()
            guard let scope = value.account, TeamMode.shared.bound == scope else { throw CancellationError() }
            try TeamVault(scope:scope).save(value)
        }
    }
    deinit { session.invalidateAndCancel() }

    func post(_ path: String, _ body: [String: Any]) async throws -> Data {
        try Task.checkCancellation()
        guard stamp == currentCredentialStamp() else { throw CancellationError() }
        var req = URLRequest(url: URL(string: "https://\(project).supabase.co"+path)!, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if path.hasPrefix("/rest/") { req.setValue("Bearer "+access, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data,response) = try await session.data(for: req)
        if path.hasPrefix("/auth/"), let http = response as? HTTPURLResponse,
           [400,401,403].contains(http.statusCode) { throw TeamError.expired }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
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
            let data = try await post("/rest/v1/rpc/quota_sync", ["p_deadline":end,"p_used":week.usedPercent,
                "p_client":client,"p_day":day,"p_tokens":n])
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
    private var task: Task<Void,Never>?
    private var deadline: Date?
    private var level = 0

    @Published var temporary = false
    @Published var active = false
    @Published var remembered = false
    private(set) var bound: String?
    private var revision = 0
    private var panel: NSAlert?
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func bind(_ scope: String?) {
        guard bound != scope else { return }
        stop()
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
        do { try TeamVault(scope:bound).forget() }
        catch { alert("未能清除钥匙串中的团队登录，请重试"); return }
        remembered = false
        defaults.set(false,forKey:"teamRemembered." + bound)
    }

    func showMembers() {
        guard let members = report?.members else { return }
        let box = NSAlert()
        box.messageText = "本周团队用量"
        box.informativeText = "每人上限 33.33%，数字以整周总额度为基准。"
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x:0,y:0,width:370,height:CGFloat(members.count*78))
        for member in members {
            let title = NSTextField(labelWithString:member.label + (member.mine ? "  ·  我" : ""))
            title.font = .boldSystemFont(ofSize:14)
            title.lineBreakMode = .byTruncatingMiddle
            title.widthAnchor.constraint(equalToConstant:366).isActive = true
            stack.addArrangedSubview(title)
            var subtitle = "本周尚未同步"
            if let time = member.synced {
                let stamp = DateFormatter.localizedString(from:Date(timeIntervalSince1970:time),dateStyle:.short,timeStyle:.short)
                subtitle = "\(member.tokens.formatted()) Tokens    ·    个人估算剩余 \(weeklyShare(member.remaining))\n最近同步  \(stamp)"
            }
            let detail = NSTextField(labelWithString:subtitle)
            detail.maximumNumberOfLines = 2
            detail.textColor = .secondaryLabelColor
            stack.addArrangedSubview(detail)
            stack.setCustomSpacing(15, after:detail)
        }
        box.accessoryView = stack
        box.window.level = .popUpMenu
        box.addButton(withTitle:"关闭")
        panel = box
        box.runModal()
        panel = nil
    }

    func resumeIfNeeded(_ store: QuotaStore) {
        guard let snapshot = store.snapshot, snapshot.authStamp == currentCredentialStamp() else {
            bind(nil); return
        }
        bind(snapshot.scope)
        guard active, task == nil else { return }
        guard let week = snapshot.secondary, week.durationMinutes == 10080, week.resetsAt > Date() else { return }
        resume(store, interactive:false)
    }

    private func resume(_ store: QuotaStore, interactive: Bool = true) {
        do {
            guard let bound else { return }
            guard let saved = try TeamVault(scope:bound).read(interactive:interactive) else { personal(); remembered = false; defaults.set(false,forKey:"teamRemembered." + bound); return }
            guard saved.account == bound, bound == store.snapshot?.scope else {
                personal()
                alert("Codex 账号已变化，请退出团队账号再登录")
                return
            }
            start(store,client:TeamClient(saved.project,saved.key,saved.refresh,saved.account),credentials:nil)
        } catch {
            personal()
            status = "钥匙串不可用 · 可选择临时登录"
            if interactive { alert("右键额度岛，选择「临时登录团队」即可不使用钥匙串。") }
        }
    }

    func display(_ window: QuotaWindow) -> QuotaWindow {
        guard active, window.durationMinutes == 10080 else { return window }
        guard let report, window.resetsAt == deadline, window.resetsAt > Date() else {
            return QuotaWindow(usedPercent:100, durationMinutes:10080, resetsAt:window.resetsAt, team:true, pending:true)
        }
        return QuotaWindow(usedPercent:100-report.remaining, durationMinutes:10080, resetsAt:window.resetsAt, team:true)
    }

    func stop() {
        if panel != nil { NSApp.abortModal() }
        temporary = false
        task?.cancel(); task = nil; report = nil; status = ""; level = 0; deadline = nil
    }

    private func alert(_ message: String) {
        let box = NSAlert()
        box.messageText = message
        box.window.level = .popUpMenu
        box.runModal()
    }

    func toggle(_ store: QuotaStore, temporaryLogin: Bool = false) {
        if task != nil { return }
        guard let first = store.snapshot?.secondary, first.durationMinutes == 10080, first.resetsAt > Date()
        else { alert("请先连接 Codex 并等待周额度返回"); return }
        guard let bound, bound == store.snapshot?.scope, store.snapshot?.authStamp == currentCredentialStamp()
        else { alert("尚未确认 GPT 账号，团队同步已暂停"); return }
        let epoch = revision
        if remembered && !temporaryLogin { resume(store); return }
        var saved = TeamPreset.load()
        let fields: [NSTextField] = [NSTextField(), NSTextField(), NSTextField(), NSSecureTextField()]
        for (field,title) in zip(fields,["Supabase 项目 ID（20 位）","sb_publishable_…","团队邮箱","团队密码（请勿使用 GPT 密码）"]) {
            field.placeholderString = title
            field.widthAnchor.constraint(equalToConstant: 336).isActive = true
        }
        NSApp.activate(ignoringOtherApps: true)
        while true {
            let box = NSAlert()
            box.messageText = saved == nil ? "团队登录 · 自定义项目" : "Quota-Team · 团队登录"
            box.informativeText = (saved.map { $0.project + "\n" } ?? "") +
                "登录后同步本机 Token 数、周用量和重置时间。团队成员可查看彼此邮箱和汇总用量。" +
                (temporaryLogin ? "本次不使用钥匙串，切换模式或退出后需重新登录。" : "钥匙串将记住登录。")
            let visible = saved == nil ? fields : Array(fields.suffix(2))
            let stack = NSStackView(views: visible)
            stack.orientation = .vertical
            stack.frame = NSRect(x:0,y:0,width:340,height:CGFloat(visible.count*32))
            box.accessoryView = stack
            box.addButton(withTitle:"登录并开启同步")
            box.addButton(withTitle:"取消")
            if saved != nil { box.addButton(withTitle:"高级设置 · 其他项目") }
            box.window.level = .popUpMenu
            box.window.initialFirstResponder = visible.first
            let response = box.runModal()
            if response == .alertThirdButtonReturn {
                saved = nil
                fields[3].stringValue = ""
                visible.forEach { $0.removeFromSuperview() }
                continue
            }
            guard response == .alertFirstButtonReturn else { return }
            break
        }
        let project = saved?.project ?? fields[0].stringValue
        let key = saved?.key ?? fields[1].stringValue
        guard project.range(of:"^[a-z0-9]{20}\\z", options:.regularExpression) != nil,
              key.range(of:"^sb_publishable_[A-Za-z0-9_-]+\\z", options:.regularExpression) != nil,
              !fields[2].stringValue.isEmpty, !fields[3].stringValue.isEmpty
        else { alert("请检查团队登录信息"); return }
        guard revision == epoch, bound == store.snapshot?.scope, store.snapshot?.authStamp == currentCredentialStamp()
        else { alert("账号已变化，请重新登录"); return }
        if temporaryLogin { personal() }
        start(store,client:TeamClient(project,key,"",bound,temporary:temporaryLogin),
              credentials:["email":fields[2].stringValue,"password":fields[3].stringValue])
    }

    private func start(_ store: QuotaStore, client: TeamClient, credentials: [String:String]?) {
        guard let scope = bound, scope == store.snapshot?.scope else { return }
        temporary = client.temporary
        active = true
        var login = credentials
        status = "正在登录…"
        let stamp = store.snapshot?.authStamp
        task = Task {
            while !Task.isCancelled {
                guard stamp == currentCredentialStamp(), scope == store.snapshot?.scope else { bind(nil); return }
                if let week = store.snapshot?.secondary, week.durationMinutes == 10080, week.resetsAt > Date() {
                    if deadline != week.resetsAt { deadline = week.resetsAt; report = nil; level = 0 }
                    do {
                        let data = try await client.sync(week, login: login)
                        guard !Task.isCancelled else { return }
                        guard bound == scope, store.snapshot?.scope == scope,
                              stamp == currentCredentialStamp() else { bind(nil); return }
                        if !temporary && (!remembered || !defaults.bool(forKey:"teamActive." + scope)) {
                            remembered = true
                            defaults.set(true,forKey:"teamRemembered." + scope)
                            defaults.set(true,forKey:"teamActive." + scope)
                        }
                        login = nil
                        report = data
                        status = "\(data.name) · 估算剩余 \(weeklyShare(data.remaining)) · \(data.tokens) tokens"
                        let next = data.remaining <= 0 ? 3 : data.remaining <= 10 ? 2 : data.remaining <= 30 ? 1 : 0
                        if next > level { alert("团队周份额提醒 · "+status) }
                        level = next
                    } catch {
                        guard !Task.isCancelled else { return }
                        if case TeamError.expired = error {
                            if temporary { personal() } else { logout() }
                            alert("登录已失效或密码错误，请重新登录"); return
                        }
                        if case TeamError.storage = error {
                            personal(); alert("无法保存登录。可右键选择「临时登录团队」"); return
                        }
                        if login != nil { personal(); alert("登录失败，请检查团队配置、成员权限、网络及周重置时间"); return }
                        report = nil; status = "同步失败 · 自动重试或退出后重新登录"
                    }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }
}
