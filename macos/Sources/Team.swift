import AppKit
import Foundation

struct TeamReport: Decodable {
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
    init(_ project: String, _ key: String) { self.project = project; self.key = key }
    deinit { session.invalidateAndCancel() }

    func post(_ path: String, _ body: [String: Any]) async throws -> Data {
        try Task.checkCancellation()
        var req = URLRequest(url: URL(string: "https://\(project).supabase.co"+path)!, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if path.hasPrefix("/rest/") { req.setValue("Bearer "+access, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data,response) = try await session.data(for: req)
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
        }
        let end = Int(week.resetsAt.timeIntervalSince1970)
        func report(_ day: String, _ n: Int) async throws -> TeamReport {
            let data = try await post("/rest/v1/rpc/quota_sync", ["p_deadline":end,"p_used":week.usedPercent,
                "p_client":client,"p_day":day,"p_tokens":n])
            return try JSONDecoder().decode(TeamReport.self, from: data)
        }
        if login != nil {
            _ = try await report(String(ISO8601DateFormatter().string(from: Date()).prefix(10)), 0)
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

    func estimate(_ window: QuotaWindow) -> QuotaWindow? {
        guard let report, window.durationMinutes == 10080, window.resetsAt == deadline else { return nil }
        return QuotaWindow(usedPercent: 100-report.remaining, durationMinutes: 10080, resetsAt: window.resetsAt)
    }

    func stop() {
        task?.cancel(); task = nil; report = nil; status = ""; level = 0; deadline = nil
    }

    private func alert(_ message: String) {
        let box = NSAlert()
        box.messageText = message
        box.window.level = .popUpMenu
        box.runModal()
    }

    func toggle(_ store: QuotaStore) {
        if task != nil { stop(); return }
        guard let first = store.snapshot?.secondary, first.durationMinutes == 10080, first.resetsAt > Date()
        else { alert("请先连接 Codex 并等待周额度返回"); return }
        let box = NSAlert()
        box.messageText = "可选团队模式"
        box.informativeText = "登录后读取本机 Codex 用量，向团队项目同步 Token 数、周用量和重置时间。仅估算和提醒。只使用可信项目。"
        let fields: [NSTextField] = [NSTextField(), NSTextField(), NSTextField(), NSSecureTextField()]
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.frame = NSRect(x:0,y:0,width:340,height:128)
        for (field,title) in zip(fields,["Supabase 项目 ID（20 位）","sb_publishable_…","团队邮箱","团队密码（请勿使用 GPT 密码）"]) {
            field.placeholderString = title
            field.widthAnchor.constraint(equalToConstant: 336).isActive = true
        }
        box.accessoryView = stack
        box.addButton(withTitle:"登录并开启同步"); box.addButton(withTitle:"取消")
        box.window.level = .popUpMenu
        NSApp.activate(ignoringOtherApps: true)
        guard box.runModal() == .alertFirstButtonReturn else { return }
        let project = fields[0].stringValue, key = fields[1].stringValue
        guard project.range(of:"^[a-z0-9]{20}\\z", options:.regularExpression) != nil,
              key.range(of:"^sb_publishable_[A-Za-z0-9_-]+\\z", options:.regularExpression) != nil
        else { alert("请输入项目 ID 和公开密钥"); return }
        let client = TeamClient(project,key)
        var login: [String:String]? = ["email":fields[2].stringValue,"password":fields[3].stringValue]
        status = "正在登录…"
        let stamp = store.snapshot?.authStamp
        task = Task {
            while !Task.isCancelled {
                guard stamp == currentCredentialStamp() else { stop(); return }
                if let week = store.snapshot?.secondary, week.durationMinutes == 10080, week.resetsAt > Date() {
                    if deadline != week.resetsAt { deadline = week.resetsAt; report = nil; level = 0 }
                    do {
                        let data = try await client.sync(week, login: login)
                        guard !Task.isCancelled else { return }
                        login = nil
                        report = data
                        status = "\(data.name) · 估算剩余 \(percent(data.remaining)) · \(data.tokens) tokens"
                        let next = data.remaining <= 0 ? 3 : data.remaining <= 10 ? 2 : data.remaining <= 30 ? 1 : 0
                        if next > level { alert("团队周份额提醒 · "+status) }
                        level = next
                    } catch {
                        guard !Task.isCancelled else { return }
                        if login != nil { stop(); alert("登录失败，请检查团队配置、成员权限、网络及周重置时间"); return }
                        report = nil; status = "同步失败 · 自动重试或退出后重新登录"
                    }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }
}
