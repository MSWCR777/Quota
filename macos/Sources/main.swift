import AppKit
import SwiftUI
import WebKit
import Combine

func currentCredentialStamp() -> String {
    let root = ProcessInfo.processInfo.environment["CODEX_HOME"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
    // Only file metadata; no token contents are read or stored.
    return ["auth.json", "config.toml"].map { name in
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: root + "/" + name) else { return "missing" }
        return [attrs[.modificationDate], attrs[.systemFileNumber], attrs[.size]].map { String(describing: $0) }.joined(separator: ":")
    }.joined(separator: "|")
}

func resetOutcomeMessage(_ outcome: String) -> String {
    switch outcome {
    case "reset": return "重置成功，已使用 1 张卡；正在刷新额度。"
    case "alreadyRedeemed": return "该次重置已完成，没有重复消耗卡片。"
    case "nothingToReset": return "当前没有符合条件的额度窗口，未消耗卡片。"
    case "noCredit": return "当前账号没有可用重置卡，未消耗卡片。"
    default: return "结果未确认。再次点击会复用同一次请求，避免重复扣卡。"
    }
}

struct QuotaWindow: Equatable {
    let usedPercent: Double
    let durationMinutes: Int
    let resetsAt: Date

    var team = false
    var pending = false
    var poolSize = 3
    var amount: String {
        if pending { return "待同步" }
        return team ? weeklyShare(remainingPercent,size:poolSize) : percent(remainingPercent)
    }
    var usedLabel: String {
        if pending { return "已用 —" }
        return "已用 " + (team ? weeklyShare(usedPercent,size:poolSize) : percent(usedPercent))
    }
    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }
}

struct ResetCredit: Equatable, Identifiable {
    let id: String
    let status: String
    let grantedAt: Date
    let expiresAt: Date?
    let title: String?

    var displayTitle: String { "全量重置（5小时＋7天）" }
}

struct QuotaSnapshot: Equatable {
    let scope: String?
    let accountID: String?
    let authStamp: String
    let primary: QuotaWindow?
    let secondary: QuotaWindow?
    let planType: String?
    let resetCredits: Int?
    let resetCreditItems: [ResetCredit]
    let updatedAt: Date
}

@MainActor
final class QuotaStore: ObservableObject {
    enum Status: Equatable {
        case loading
        case connected
        case error(String)
    }

    @Published var snapshot: QuotaSnapshot?
    @Published var status: Status = .loading
    @Published var resetBusy = false
    @Published var resetMessage = ""
    @Published var confirmingReset = false
    @Published var selectedCreditID: String?

    var canReset: Bool {
        snapshot?.accountID != nil && selectedCredit != nil && !resetBusy && status == .connected
    }

    var selectedCredit: ResetCredit? {
        guard let id = selectedCreditID else { return snapshot?.resetCreditItems.first }
        return snapshot?.resetCreditItems.first(where: { $0.id == id }) ?? snapshot?.resetCreditItems.first
    }

    func confirmReset() {
        confirmingReset = false
        guard canReset, let snapshot, let account = snapshot.accountID, let credit = selectedCredit else { return }
        guard snapshot.authStamp == currentCredentialStamp() else {
            resetMessage = "登录状态已变化，请等待新账号额度加载后重试。"
            start()
            return
        }
        // Persist one pending key per account. An uncertain response or restart
        // must never turn a retry into a second redemption.
        let storageKey = "pending-reset." + account + "." + credit.id
        let key = UserDefaults.standard.string(forKey: storageKey) ?? UUID().uuidString
        UserDefaults.standard.set(key, forKey: storageKey)
        resetBusy = true
        resetMessage = "正在使用重置卡…"
        let currentSession = session
        service.consumeReset(key: key, creditID: credit.id, expectedStamp: snapshot.authStamp) { [weak self] outcome in
            Task { @MainActor in
                if ["reset", "alreadyRedeemed", "nothingToReset", "noCredit"].contains(outcome) {
                    UserDefaults.standard.removeObject(forKey: storageKey)
                }
                guard self?.session == currentSession else { return }
                self?.resetBusy = false
                self?.resetMessage = resetOutcomeMessage(outcome)
                self?.refresh()
            }
        }
    }

    private var service = CodexQuotaService()
    private var pollTimer: Timer?
    private var session = UUID()

    func start() {
        stop()
        service = CodexQuotaService()
        let currentSession = session
        snapshot = nil
        resetMessage = ""
        status = .loading
        service.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in
                guard self?.session == currentSession else { return }
                TeamMode.shared.bind(snapshot.scope)
                self?.snapshot = snapshot
                let available = snapshot.resetCreditItems
                if self?.selectedCreditID == nil || !available.contains(where: { $0.id == self?.selectedCreditID }) {
                    self?.selectedCreditID = available.first?.id
                }
                self?.status = .connected
            }
        }
        service.onError = { [weak self] message in
            Task { @MainActor in
                guard self?.session == currentSession else { return }
                TeamMode.shared.bind(nil)
                self?.snapshot = nil
                self?.status = .error(message)
            }
        }
        service.start()
        let activeService = service
        let timer = Timer(timeInterval: 45, repeats: true) { _ in
            activeService.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func refresh() {
        status = snapshot == nil ? .loading : status
        service.refresh()
    }

    func stop() {
        session = UUID()
        pollTimer?.invalidate()
        pollTimer = nil
        snapshot = nil
        confirmingReset = false
        resetBusy = false
        service.stop()
    }
}

final class CodexQuotaService {
    var onSnapshot: ((QuotaSnapshot) -> Void)?
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "app.codex.quota-island.transport")
    private var process: Process?
    private var stdin: FileHandle?
    private var stdout: Pipe?
    private var buffer = Data()
    private var nextRequestID = 1
    private var stopped = false
    private var generation = 0
    private var connectionStamp = ""
    private var pendingRead: Int?
    private var identityBefore: String?
    private var ratePayload: [String:Any]?
    private var readPhase = 0
    private var knownCredits: [String: Int] = [:]
    private var pendingReset: (id: Int, completion: (String) -> Void)?
    private let testExecutable: String?

    init(testExecutable: String? = nil) {
        self.testExecutable = testExecutable
    }

    func consumeReset(key: String, creditID: String, expectedStamp: String, completion: @escaping (String) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.stopped, self.process?.isRunning == true, self.pendingReset == nil,
                  expectedStamp == currentCredentialStamp(), expectedStamp == self.connectionStamp else {
                DispatchQueue.main.async { completion("uncertain") }
                return
            }
            let id = self.nextRequestID
            self.nextRequestID += 1
            self.pendingReset = (id, completion)
            self.send(["method": "account/rateLimitResetCredit/consume", "id": id,
                       "params": ["idempotencyKey": key, "creditId": creditID]])
            self.queue.asyncAfter(deadline: .now() + 25) { [weak self] in
                guard let self, self.pendingReset?.id == id else { return }
                self.completeReset("uncertain")
            }
        }
    }

    private func completeReset(_ outcome: String) {
        guard let pending = pendingReset else { return }
        pendingReset = nil
        DispatchQueue.main.async { pending.completion(outcome) }
    }

    func start() {
        queue.async { [weak self] in
            self?.stopped = false
            self?.launchServer()
        }
    }

    func stop() {
        queue.async { [self] in
            self.stopped = true
            self.completeReset("uncertain")
            self.pendingRead = nil
            self.generation += 1
            self.stdout?.fileHandleForReading.readabilityHandler = nil
            try? self.stdin?.close()
            self.process?.terminate()
            self.process = nil
            self.stdin = nil
            self.buffer.removeAll()
        }
    }

    func refresh() {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.stopped else { return }
            if self.process?.isRunning != true {
                self.launchServer()
                return
            }
            self.requestRateLimits()
        }
    }

    private func launchServer() {
        guard !stopped, process?.isRunning != true else { return }
        generation += 1
        connectionStamp = currentCredentialStamp()
        pendingRead = nil
        let connection = generation
        guard let executable = findCodexExecutable() else {
            reportError("未找到 Codex。请先安装或打开 Codex 桌面应用。")
            return
        }

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = testExecutable == nil ? ["app-server"] : ["--mock-server"]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.queue.asyncAfter(deadline: .now() + 4) {
                guard !self.stopped, self.generation == connection, self.process?.isRunning != true else { return }
                self.launchServer()
            }
        }

        do {
            try process.run()
        } catch {
            reportError("Codex 数据服务启动失败：\(error.localizedDescription)")
            return
        }

        self.process = process
        self.stdin = inputPipe.fileHandleForWriting
        self.stdout = outputPipe
        self.buffer.removeAll(keepingCapacity: true)

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.queue.async {
                guard let self, !self.stopped, self.generation == connection else { return }
                self.consume(data)
            }
        }

        send([
            "method": "initialize",
            "id": 0,
            "params": [
                "clientInfo": [
                    "name": "codex_quota_island",
                    "title": "Codex Quota Island",
                    "version": "1.0.0"
                ]
            ]
        ])
        send(["method": "initialized", "params": [String: Any]()])
        requestRateLimits()
    }

    private func requestRateLimits() {
        guard pendingRead == nil else { return }
        identityBefore = nil
        ratePayload = nil
        readStep(0)
    }

    private func readStep(_ phase: Int) {
        readPhase = phase
        let id = nextRequestID
        nextRequestID += 1
        pendingRead = id
        if phase == 1 {
            send(["method": "account/rateLimits/read", "id": id, "params": [String: Any]()])
        } else {
            send(["method": "account/read", "id": id, "params": ["refreshToken":false]])
        }
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.pendingRead == id else { return }
            self.pendingRead = nil
            self.reportError("额度读取超时，请刷新重试。")
        }
    }

    private func send(_ object: [String: Any]) {
        guard let stdin,
              JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        do {
            try stdin.write(contentsOf: data)
        } catch {
            reportError("读取额度时连接中断，正在重连…")
            process?.terminate()
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[..<newline]
            buffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            handle(object)
        }
    }

    private func handle(_ message: [String: Any]) {
        let id = message["id"] as? Int
        if let pending = pendingReset, id == pending.id {
            let result = message["result"] as? [String: Any]
            completeReset(result?["outcome"] as? String ?? "uncertain")
            requestRateLimits()
            return
        }
        if let id, id == pendingRead {
            pendingRead = nil
            let result = message["result"] as? [String:Any]
            let user = result?["account"] as? [String:Any]
            let email = user?["type"] as? String == "chatgpt" ? user?["email"] as? String : nil
            switch readPhase {
            case 0:
                identityBefore = email
                readStep(1)
            case 1:
                guard let result else { reportError("无法读取当前账号额度"); return }
                ratePayload = result
                readStep(2)
            default:
                guard let payload = ratePayload, identityBefore == email else {
                    reportError("账号切换中，暂停同步"); return
                }
                parseAndPublish(payload)
                ratePayload = nil
            }
            return
        }
        if message["method"] as? String == "account/updated" {
            pendingRead = nil
            reportError("正在确认当前账号")
            requestRateLimits()
            return
        }
        if message["method"] as? String == "account/rateLimits/updated",
           message["params"] != nil {
            // Update notifications can contain only the changed window. Read the
            // complete snapshot so the compact view never drops the weekly limit.
            requestRateLimits()
        }
    }

    private func parseAndPublish(_ payload: [String: Any]) {
        guard connectionStamp == currentCredentialStamp() else {
            reportError("登录状态发生变化，等待重新同步。")
            return
        }
        let bucket: [String: Any]?
        if let buckets = payload["rateLimitsByLimitId"] as? [String: Any] {
            bucket = (buckets["codex"] as? [String: Any]) ?? buckets.values.compactMap { $0 as? [String: Any] }.first
        } else {
            bucket = payload["rateLimits"] as? [String: Any]
        }
        guard let bucket else { return }

        let primary = parseWindow(bucket["primary"] as? [String: Any])
        let secondary = parseWindow(bucket["secondary"] as? [String: Any])
        guard primary != nil || secondary != nil else {
            reportError("当前账号没有可用的额度数据，请确认已在 Codex 登录。")
            return
        }

        let creditsContainer = payload["rateLimitResetCredits"] as? [String: Any]
        let accountID = payload["accountId"] as? String
        let returnedCredits = number(creditsContainer?["availableCount"]).map(Int.init)
        let creditItems = (creditsContainer?["credits"] as? [[String: Any]] ?? []).compactMap { item -> ResetCredit? in
            guard let id = item["id"] as? String,
                  let status = item["status"] as? String,
                  status == "available",
                  let granted = number(item["grantedAt"]) else { return nil }
            let expires = number(item["expiresAt"]).map { Date(timeIntervalSince1970: $0) }
            return ResetCredit(id: id, status: status, grantedAt: Date(timeIntervalSince1970: granted),
                               expiresAt: expires, title: item["title"] as? String)
        }.sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
        if let accountID, let returnedCredits { knownCredits[accountID] = returnedCredits }
        let credits = returnedCredits ?? accountID.flatMap { knownCredits[$0] }
        let snapshot = QuotaSnapshot(
            scope: accountScope(accountID, identityBefore),
            accountID: payload["accountId"] as? String,
            authStamp: connectionStamp,
            primary: primary,
            secondary: secondary,
            planType: bucket["planType"] as? String,
            resetCredits: credits,
            resetCreditItems: creditItems,
            updatedAt: Date()
        )
        let callback = onSnapshot
        DispatchQueue.main.async { callback?(snapshot) }
    }

    private func parseWindow(_ object: [String: Any]?) -> QuotaWindow? {
        guard let object,
              let used = number(object["usedPercent"]),
              let duration = number(object["windowDurationMins"]),
              let reset = number(object["resetsAt"]) else { return nil }
        return QuotaWindow(
            usedPercent: used,
            durationMinutes: Int(duration),
            resetsAt: Date(timeIntervalSince1970: reset)
        )
    }

    private func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private func reportError(_ message: String) {
        let callback = onError
        DispatchQueue.main.async { callback?(message) }
    }

    private func findCodexExecutable() -> String? {
        if let testExecutable { return testExecutable }
        let manager = FileManager.default
        let candidates = [ProcessInfo.processInfo.environment["QUOTANOOK_CODEX"] ?? "",
            // ChatGPT 1.2026.260+ bundles Codex inside CodexCLI.app.
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ]
        if let match = candidates.first(where: { manager.isExecutableFile(atPath: $0) }) {
            return match
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return path.split(separator: ":")
            .map { String($0) + "/codex" }
            .first(where: { manager.isExecutableFile(atPath: $0) })
    }
}

@MainActor
final class IslandPresentation: ObservableObject {
    @Published var expanded = false
}

struct IslandRootView: View {
    @ObservedObject var team: TeamMode
    @ObservedObject var store: QuotaStore
    @ObservedObject var presentation: IslandPresentation
    let toggle: () -> Void
    let dragChanged: (CGSize) -> Void
    let dragEnded: () -> Void

    var body: some View {
        Group {
            if presentation.expanded {
                ExpandedIslandView(
                    team: team,
                    store: store,
                    toggle: toggle,
                    dragChanged: dragChanged,
                    dragEnded: dragEnded
                )
            } else {
                CompactIslandView(
                    team: team,
                    store: store,
                    toggle: toggle,
                    dragChanged: dragChanged,
                    dragEnded: dragEnded
                )
            }
        }

    }
}

struct CompactIslandView: View {
    @ObservedObject var team: TeamMode
    @ObservedObject var store: QuotaStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    let toggle: () -> Void
    let dragChanged: (CGSize) -> Void
    let dragEnded: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            GPTLogo(size: 20)
                .frame(width: 24, height: 24)
            if !team.notice.isEmpty {
                Text(team.notice).font(.system(size:12, weight:.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.orange)
            } else if let primary = store.snapshot?.primary {
                CompactQuotaMetric(window: team.display(primary))
                Rectangle().fill(.white.opacity(0.16)).frame(width: 0.5, height: 20)
                if let weekly = store.snapshot?.secondary {
                    CompactQuotaMetric(window: team.display(weekly))
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CODEX QUOTA")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(statusText)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 16)
        .frame(width: 240, height: 40)
        .background {
            IslandAtmosphere()
                .clipShape(Capsule())
                .overlay {
                    Capsule().strokeBorder(LinearGradient(colors: [Color(red: 0.65, green: 0.82, blue: 0.70).opacity(hovering ? 0.40 : 0.24), .white.opacity(0.04), Color(red: 0.20, green: 0.43, blue: 0.32).opacity(0.22)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.7)
                }
        }
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: hovering)
        .onTapGesture(perform: toggle)
        .simultaneousGesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { dragChanged($0.translation) }
                .onEnded { _ in dragEnded() }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("点击查看额度详情，拖动可调整位置")
        .help("点击查看详情 · 拖动调整位置")
    }

    private var accentColor: Color {
        colorForRemaining(store.snapshot?.primary?.remainingPercent)
    }

    private var statusText: String {
        switch store.status {
        case .loading: return "正在连接…"
        case .connected: return "已连接"
        case .error: return "连接失败 · 点击查看"
        }
    }
}

struct GPTLogo: View {
    let size: CGFloat

    var body: some View {
        Text("Q")
        .font(.system(size: size, weight: .semibold, design: .rounded))
        .frame(width: size, height: size)
        .foregroundStyle(.white.opacity(0.95))
        .accessibilityLabel("Quota")
    }
}

struct CompactQuotaMetric: View {
    let window: QuotaWindow
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(window.team ? "周估" : windowLabel(window.durationMinutes))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.60))
                Spacer(minLength: 1)
                Text(window.amount)
                    .lineLimit(1).minimumScaleFactor(0.78)
                    .font(.system(size: window.team ? 11 : 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
            TotalQuotaBar(used: window.usedPercent)
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel((window.team ? "个人周份额估算" : windowLabel(window.durationMinutes)) + "，剩余" + window.amount)
    }
}

/// Decorative only: never changes the quota fill geometry or intercepts input.
struct IslandAtmosphere: View {
    @AppStorage("quotaMotion") private var motion = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color(red: 0.018, green: 0.033, blue: 0.025)
            LinearGradient(colors: [Color(red: 0.09, green: 0.20, blue: 0.14).opacity(0.78), Color(red: 0.025, green: 0.050, blue: 0.038), Color(red: 0.07, green: 0.14, blue: 0.10).opacity(0.62)], startPoint: .topLeading, endPoint: .bottomTrailing)
            TimelineView(.animation(minimumInterval: 1.0 / 15, paused: reduceMotion || !motion)) { timeline in
                Canvas { context, size in
                    let time = (reduceMotion || !motion) ? 0 : timeline.date.timeIntervalSinceReferenceDate

                    let drift = (sin(time * 0.27) + 1) / 2
                    let glowCenter = CGPoint(x: size.width * (0.12 + drift * 0.68), y: size.height * (0.10 + 0.12 * cos(time * 0.31)))
                    let glowRadius = max(70, min(size.width, size.height) * 0.72)
                    context.fill(Path(ellipseIn: CGRect(x: glowCenter.x - glowRadius, y: glowCenter.y - glowRadius * 0.68, width: glowRadius * 2, height: glowRadius * 1.36)),
                                 with: .radialGradient(Gradient(colors: [Color(red: 0.34, green: 0.88, blue: 0.59).opacity(0.16), .clear]), center: glowCenter, startRadius: 0, endRadius: glowRadius))

                    let secondary = CGPoint(x: size.width * (0.86 - drift * 0.34), y: size.height * 0.88)
                    context.fill(Path(ellipseIn: CGRect(x: secondary.x - glowRadius * 0.72, y: secondary.y - glowRadius * 0.55, width: glowRadius * 1.44, height: glowRadius * 1.1)),
                                 with: .radialGradient(Gradient(colors: [Color(red: 0.16, green: 0.48, blue: 0.32).opacity(0.13), .clear]), center: secondary, startRadius: 0, endRadius: glowRadius * 0.72))

                    for index in 0..<20 {
                        let seed = Double(index)
                        let x = (seed * 0.618 + time * (0.005 + seed.truncatingRemainder(dividingBy: 4) * 0.001)).truncatingRemainder(dividingBy: 1) * size.width
                        let edge = 2 + (sin(time * 0.55 + seed * 2.3) + 1) * min(5, size.height * 0.04)
                        let y = size.height < 80 ? (index.isMultiple(of: 2) ? edge : size.height - edge) : (seed * 47 + time * 1.2).truncatingRemainder(dividingBy: Double(size.height))
                        let radius = index.isMultiple(of: 3) ? 1.2 : 0.7
                        let alpha = 0.18 + 0.20 * (sin(time * 0.8 + seed) + 1) / 2
                        let dot = CGRect(x: x, y: y, width: radius * 2, height: radius * 2)
                        context.fill(Path(ellipseIn: dot.insetBy(dx: -2, dy: -2)), with: .color(Color(red: 0.61, green: 0.79, blue: 0.65).opacity(alpha * 0.12)))
                        context.fill(Path(ellipseIn: dot), with: .color(Color(red: 0.73, green: 0.86, blue: 0.75).opacity(alpha)))
                    }

                    let sweep = (time.truncatingRemainder(dividingBy: 7) / 7) * (size.width + 180) - 90
                    context.stroke(Path { path in
                        path.move(to: CGPoint(x: sweep, y: 0))
                        path.addLine(to: CGPoint(x: sweep - max(35, size.height * 0.24), y: size.height))
                    }, with: .linearGradient(Gradient(colors: [.clear, .white.opacity(0.075), .clear]), startPoint: CGPoint(x: sweep, y: 0), endPoint: CGPoint(x: sweep - max(35, size.height * 0.24), y: size.height)), lineWidth: size.height < 80 ? 18 : 42)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct TotalQuotaBar: View {
    @AppStorage("quotaMotion") private var motion = false
    let used: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color(white: 0.25))
                Rectangle().fill(LinearGradient(colors: [Color(red: 0.28, green: 0.68, blue: 0.47), Color(red: 0.43, green: 0.81, blue: 0.59), Color(red: 0.72, green: 0.91, blue: 0.75)], startPoint: .leading, endPoint: .trailing))
                    .overlay {
                        if motion && !reduceMotion {
                            TimelineView(.animation(minimumInterval: 1.0 / 15)) { context in
                                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 5) / 5
                                LinearGradient(colors: [.clear, .white.opacity(0.65), .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 28)
                                    .position(x: -28 + (geometry.size.width + 56) * min(1, phase * 1.5), y: 2.5)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(width: geometry.size.width * (100 - min(100, max(0, used))) / 100)
                    .clipped()
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.65), value: used)
            }
            .clipShape(RoundedRectangle(cornerRadius: 2))
        }
        .frame(height: 5)
        .help("完整底槽代表总额度 100%，翡翠绿为剩余，深灰色为已用。")
        .accessibilityLabel("总额度百分之百，已用百分之\(Int(used.rounded()))，翡翠绿剩余，深灰色已用")
    }
}

struct MemberBalanceRow: View {
    let member: TeamMember
    let size: Int
    private var tint: Color {
        member.remaining <= 10 ? .red : member.remaining <= 30 ? .orange : .mint
    }

    var body: some View {
        VStack(alignment:.leading, spacing:4) {
            HStack(spacing:5) {
                Text(member.label).bold().lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(member.label)
                if member.mine { Text("我").font(.system(size:9,weight:.bold)).padding(.horizontal,4).background(.mint.opacity(0.16),in:Capsule()).foregroundStyle(.mint) }
                Spacer(minLength:0)
                if member.synced != nil {
                    Text(weeklyShare(member.remaining,size:size)).bold().monospacedDigit().foregroundStyle(tint)
                }
            }
            if let stamp = member.synced {
                GeometryReader { geo in
                    Capsule().fill(.white.opacity(0.13))
                        .overlay(alignment:.leading) {
                            Capsule().fill(tint)
                                .frame(width:geo.size.width * min(100,max(0,member.remaining)) / 100)
                        }
                }.frame(height:5).accessibilityHidden(true)
                HStack {
                    Text("\(member.tokens.formatted()) Tokens")
                    Spacer()
                    Text("同步 " + DateFormatter.localizedString(from:Date(timeIntervalSince1970:stamp),dateStyle:.short,timeStyle:.short))
                }.font(.system(size:10)).foregroundStyle(.white.opacity(0.68))
            } else { Text("本周尚未同步").foregroundStyle(.secondary) }
        }.padding(.horizontal,10).padding(.vertical,6)
        .background(member.mine ? Color.mint.opacity(0.12) : Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:11))
        .overlay(RoundedRectangle(cornerRadius:11).stroke(member.mine ? Color.mint.opacity(0.34) : Color.white.opacity(0.07)))
    }
}

@MainActor
final class TeamConsole: NSObject, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate {
    static let shared = TeamConsole()
    private var window: NSWindow?
    private var account: String?

    func present(_ scope: String) {
        guard scope.range(of:"^[a-f0-9]{64}$", options:.regularExpression) != nil,
              let file = Bundle.main.url(forResource:"QuotaTeam",withExtension:"html"),
              let source = try? String(contentsOf:file,encoding:.utf8) else { return }
        if account != scope { window?.close() }
        if window == nil {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame:.zero,configuration:config)
            web.uiDelegate = self
            web.navigationDelegate = self
            let panel = NSWindow(contentRect:NSRect(x:0,y:0,width:690,height:710),
                styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
            panel.title = "Quota · 团队管理"
            panel.minSize = NSSize(width:400,height:440)
            panel.isReleasedWhenClosed = false
            panel.level = NSWindow.Level(rawValue:NSWindow.Level.statusBar.rawValue + 2)
            panel.delegate = self
            panel.contentView = web
            panel.center()
            window = panel
            account = scope
            web.loadHTMLString(source.replacingOccurrences(of:"location.hash.slice(1)",with:"'"+scope+"'"),baseURL:nil)
        }
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
        account = nil
    }

    func closeForAccountChange() { window?.close() }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, url.scheme == "about" { decisionHandler(.allow); return }
        if let url = action.request.url, url.scheme == "https", url.host == "supabase.com" {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message:String,
                 initiatedByFrame frame:WKFrameInfo, completionHandler:@escaping (Bool)->Void) {
        guard let window else { completionHandler(false); return }
        let box = NSAlert()
        box.messageText = message
        box.addButton(withTitle:"确认")
        box.addButton(withTitle:"取消")
        box.beginSheetModal(for:window) { completionHandler($0 == .alertFirstButtonReturn) }
    }
}

private struct LoginStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain).font(.system(size:12))
            .padding(.horizontal,11).frame(height:30)
            .background(Color.black.opacity(0.24), in:RoundedRectangle(cornerRadius:9))
            .overlay(RoundedRectangle(cornerRadius:9).stroke(.white.opacity(0.16)))
    }
}

struct ModePage: View {
    @ObservedObject var team: TeamMode
    @ObservedObject var store: QuotaStore
    @AppStorage("quotaMotion") private var motion = false
    private enum LoginField: Hashable { case project, key, email, password }
    @FocusState private var loginFocus: LoginField?
    @State private var project = ""
    @State private var key = ""
    @State private var email = ""
    @State private var password = ""
    @State private var custom = false
    @State private var temporary = false
    private static let preset = TeamPreset.load()
    private var size: Int { team.report?.capacity ?? 3 }
    private func console() {
        if let scope = store.snapshot?.scope { TeamConsole.shared.present(scope) }
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(team.active ? "本周份额" : "团队登录").font(.system(size:16,weight:.semibold))
                Spacer()
                Button(action:console) { Label("管理与改密",systemImage:"arrow.up.right.square") }
                    .buttonStyle(.plain).foregroundStyle(.mint).help("打开本地管理页 · 自建、改密与成员管理")
            }
            if team.active {
                if let members = team.report?.members, !members.isEmpty {
                    Text(team.notice.isEmpty ? "\(size) 人共享    /    每人上限 " + weeklyShare(100,size:size) + "   ·   估算值" : team.notice)
                        .font(.system(size:11)).foregroundStyle(team.notice.isEmpty ? Color.white.opacity(0.62) : Color.orange)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    ScrollView {
                        VStack(spacing: 5) {
                            ForEach(Array(members.enumerated()), id: \.offset) { _, member in
                                MemberBalanceRow(member:member,size:size)
                            }
                        }
                    }
                } else {
                    Spacer()
                    Text(team.status).foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                ScrollView {
                VStack(spacing:6) {
                if !team.status.isEmpty {
                    Text(team.status).font(.system(size:11,weight:.medium))
                        .foregroundStyle(.orange).lineLimit(2).minimumScaleFactor(0.85)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                Text("同步 Token 数、周用量和重置时间，成员可互看邮箱及汇总。").font(.system(size:10)).foregroundStyle(.white.opacity(0.65)).frame(maxWidth:.infinity,alignment:.leading)
                if custom || Self.preset == nil {
                    TextField("团队配置码 / 旧版项目 ID", text:$project).focused($loginFocus, equals:.project)
                        .onChange(of:project) { _ in password = "" }
                    if !project.isEmpty && !project.hasPrefix("quota2:") {
                        TextField("旧版公开密钥 · 配置码无需填写", text:$key).focused($loginFocus, equals:.key)
                    }
                }
                TextField("团队邮箱", text:$email).focused($loginFocus, equals:.email)
                    .onAppear {
                        DispatchQueue.main.async {
                            guard !team.active, loginFocus == nil else { return }
                            loginFocus = !email.isEmpty ? .password : (Self.preset == nil ? .project : .email)
                        }
                    }
                    .onSubmit { loginFocus = .password }
                SecureField("团队密码（请勿使用 GPT 密码）", text:$password).focused($loginFocus, equals:.password)
                HStack {
                    Toggle("临时登录（不用钥匙串）", isOn:$temporary).disabled(team.remembered)
                    Spacer()
                    if Self.preset != nil {
                        Button(custom ? "默认项目" : "其他项目") { custom.toggle(); password = "" }
                    }
                }
                Button {
                    let saved = custom ? nil : Self.preset
                    team.toggle(store, temporaryLogin:temporary || team.remembered, project:saved?.project ?? project,
                        key:saved?.key ?? key, email:email.trimmingCharacters(in:.whitespacesAndNewlines), password:password)
                    password = ""
                } label: {
                    Text(temporary ? "临时登录并同步   →" : "登录并同步   →")
                        .font(.system(size:13,weight:.semibold)).frame(maxWidth:.infinity).frame(height:30)
                        .foregroundStyle(Color(red:0.03,green:0.16,blue:0.12))
                        .background(Color.mint.opacity(email.isEmpty || password.isEmpty ? 0.55 : 1),in:RoundedRectangle(cornerRadius:9))
                }.buttonStyle(.plain).disabled(email.isEmpty || password.isEmpty)
                }.textFieldStyle(LoginStyle()).padding(.horizontal,1)
                }
            }
            HStack {
                Toggle("动效", isOn:$motion).toggleStyle(.switch)
                Spacer()
                if team.memoryOnly { Text("仅本次有效").font(.system(size:10)).foregroundStyle(.orange) }
                if !team.active && !temporary { Text("钥匙串记住登录").foregroundStyle(.secondary).font(.system(size:10)) }
                if team.temporary { Button("结束临时登录") { team.personal() } }
                else if team.remembered { Button("退出团队账号") { team.logout() } }
            }
        }.buttonStyle(.bordered).controlSize(.small).font(.system(size:12))
        .environment(\.colorScheme,.dark).padding(.horizontal,24)
        .frame(height:264,alignment:.top)
        .onAppear { temporary = team.remembered && !team.active }
    }
}

struct ExpandedIslandView: View {
    @State private var joining = false
    @AppStorage("quotaMotion") private var motion = false
    @ObservedObject var team: TeamMode
    @ObservedObject var store: QuotaStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    let toggle: () -> Void
    let dragChanged: (CGSize) -> Void
    let dragEnded: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            GPTLogo(size: 20)
                            Text("Quota")
                                .font(.system(size: 18, weight: .semibold))
                        }
                        Text(connectionSubtitle).lineLimit(1).minimumScaleFactor(0.72)
                            .font(.system(size: 9, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.43))
                    }
                    Spacer()
                    HStack(spacing:5) {
                        Text("个人").opacity(team.active || joining || team.retryLogin ? 0.55 : 1)
                        Toggle("团队模式", isOn: Binding(
                            get: { team.active || joining || team.retryLogin },
                            set: { enabled in
                                if enabled {
                                    if team.remembered { team.toggle(store) }
                                    joining = !team.active
                                } else {
                                    joining = false
                                    team.personal()
                                }
                            }
                        )).labelsHidden().toggleStyle(.switch).tint(.mint)
                        Text("团队").opacity(team.active || joining || team.retryLogin ? 1 : 0.55)
                    }.font(.system(size:12,weight:.medium)).fixedSize()
                    Button(action: { store.refresh() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .help("立即刷新")

                    Button(action: toggle) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .help("收起")
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 16)

                if joining && store.snapshot?.scope == nil {
                    VStack(spacing:14) {
                        Text("正在确认账号，确认后自动打开团队页面").font(.system(size:13))
                        Button("重试") { store.refresh() }
                    }.frame(height:180)
                } else if team.active || joining || team.retryLogin {
                    ModePage(team:team, store:store).id(store.snapshot?.scope)
                } else {
                if let snapshot = store.snapshot {
                    VStack(spacing: 12) {
                        if let primary = snapshot.primary {
                            QuotaRow(window: team.display(primary), now: context.date)
                        }
                        if let secondary = snapshot.secondary {
                            Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5)
                            QuotaRow(window: team.display(secondary), now: context.date)
                        }
                    }
                    .padding(.horizontal, 24)
                } else {
                    errorOrLoading
                        .frame(maxWidth: .infinity, minHeight: 130)
                        .padding(.horizontal, 18)
                }

                Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5)
                    .padding(.horizontal, 24).padding(.top, 12)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(store.snapshot?.resetCredits.map { "重置卡 · \($0) 张" } ?? "重置卡 · 暂未返回数量")
                            .font(.system(size: 10))
                        Spacer()
                        Button(store.resetBusy ? "处理中…" : "使用重置卡") {
                            store.confirmingReset = true
                        }
                        .disabled(!store.canReset)
                    }
                    if store.selectedCredit == nil && (store.snapshot?.resetCredits ?? 0) > 0 {
                        Text("服务未返回每张卡的明细，暂时无法安全选择。")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange.opacity(0.75))
                    }
                    if !store.resetMessage.isEmpty && !store.confirmingReset {
                        Text(store.resetMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                            .help(store.resetMessage)
                    }
                }
                .buttonStyle(.bordered)
                .tint(.gray)
                .padding(.horizontal, 24)
                .padding(.top, 12)

                if !store.confirmingReset {
                    Spacer().frame(height: 10)
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(store.snapshot == nil ? Color.orange : Color.green)
                                .frame(width: 5, height: 5)
                            Text(footerText)
                                .font(.system(size: 9, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.42))
                        }
                        Spacer()
                        Toggle("动效", isOn:$motion).toggleStyle(.switch).controlSize(.mini).font(.system(size:10))
                        Button("退出") { NSApplication.shared.terminate(nil) }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 14)
                }
                }
            }
            .opacity(reduceMotion || appeared ? 1 : 0)
            .offset(y: reduceMotion || appeared ? 0 : 4)
            .frame(width: 350, height: 350, alignment: .top)
            .foregroundStyle(.white)
            .background {
                IslandAtmosphere()
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [Color(red: 0.65, green: 0.82, blue: 0.70).opacity(0.24), .white.opacity(0.04), Color(red: 0.20, green: 0.43, blue: 0.32).opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.7)
                    }
            }
        }
        .onChange(of:store.snapshot?.scope) { [old = store.snapshot?.scope] scope in
            if old != nil || scope == nil || team.active { joining = false }
            else if joining && team.remembered {
                team.toggle(store)
                joining = !team.active
            }
        }
        .onChange(of:team.active) { active in if active { joining = false } }
        // Give controls first priority. The rest of the expanded panel, including
        // labels, progress bars and padding, shares the compact panel drag logic.
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { dragChanged($0.translation) }
                .onEnded { _ in dragEnded() }
        )
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                appeared = true
            }
        }
        .sheet(isPresented: $store.confirmingReset) {
            ResetCreditSheet(store: store)
        }
    }

    @ViewBuilder
    private var errorOrLoading: some View {
        switch store.status {
        case .loading, .connected:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small).tint(.white)
                Text("正在读取 Codex 额度…")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
            }
        case .error(let message):
            VStack(spacing: 9) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                Button("重试", action: { store.refresh() })
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(.white.opacity(0.10)))
            }
        }
    }

    private var connectionSubtitle: String {
        guard let snapshot = store.snapshot else { return "LOCAL APP SERVER" }
        let plan = snapshot.planType?.uppercased() ?? "CHATGPT"
        return "\(plan) · 每 45 秒自动刷新"
    }

    private var footerText: String {
        if !team.active && !team.status.isEmpty { return team.status }
        guard let snapshot = store.snapshot else { return "等待 Codex 数据服务" }
        var parts = ["实时连接"]
        if let credits = snapshot.resetCredits { parts.append("重置券 \(credits)") }
        parts.append("更新于 \(snapshot.updatedAt.formatted(date: .omitted, time: .shortened))")
        return parts.joined(separator: " · ")
    }
}

struct ResetCreditSheet: View {
    @ObservedObject var store: QuotaStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cancelHovering = false
    @State private var confirmHovering = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("选择重置卡")
                            .font(.system(size: 21, weight: .semibold))
                        Text("将同时恢复 5 小时和 7 天额度")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                    Spacer()
                    Button { store.refresh() } label: {
                        Image(systemName: "arrow.counterclockwise.circle.fill")
                            .font(.system(size: 27))
                            .foregroundStyle(Color(red: 0.55, green: 0.88, blue: 0.68))
                    }
                    .buttonStyle(.plain)
                    .help("重新读取重置卡")
                }

                ScrollView {
                    VStack(spacing: 9) {
                        if store.snapshot?.resetCreditItems.isEmpty != false {
                            VStack(spacing: 9) {
                                ProgressView().controlSize(.small).tint(.white)
                                Text("正在读取重置卡明细…")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.48))
                            }
                            .frame(maxWidth: .infinity, minHeight: 92)
                        }
                        ForEach(Array((store.snapshot?.resetCreditItems ?? []).enumerated()), id: \.element.id) { index, credit in
                        let selected = store.selectedCredit?.id == credit.id
                        Button {
                            store.selectedCreditID = credit.id
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle().fill(selected ? Color(red: 0.55, green: 0.88, blue: 0.68) : .white.opacity(0.08))
                                    Image(systemName: selected ? "checkmark" : "creditcard")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(selected ? Color.black : .white.opacity(0.55))
                                }
                                .frame(width: 26, height: 26)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("第 \(index + 1) 张 · 全量重置")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(creditValidity(credit, now: context.date))
                                        .font(.system(size: 10))
                                        .foregroundStyle(selected ? .white.opacity(0.72) : .white.opacity(0.42))
                                }
                                Spacer()
                                Text(creditRemainingBadge(credit, now: context.date))
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .background(Capsule().fill(selected ? Color(red: 0.55, green: 0.88, blue: 0.68).opacity(0.16) : .white.opacity(0.05)))
                                    .foregroundStyle(selected ? Color(red: 0.65, green: 0.94, blue: 0.75) : .white.opacity(0.42))
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 58)
                            .background(RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(selected ? Color(red: 0.13, green: 0.24, blue: 0.17) : .white.opacity(0.035)))
                            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(selected ? Color(red: 0.55, green: 0.88, blue: 0.68).opacity(0.38) : .white.opacity(0.07), lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 226)

                HStack(spacing: 10) {
                    Button { dismiss() } label: {
                        Text("取消")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(ResetDialogButtonStyle(primary: false, hovering: cancelHovering))
                        .frame(maxWidth: .infinity).frame(height: 38)
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                        .onHover { cancelHovering = $0 }
                    Button { store.confirmReset() } label: {
                        Text(store.resetBusy ? "正在使用…" : "确认使用所选卡")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(ResetDialogButtonStyle(primary: true, hovering: confirmHovering))
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 38)
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                        .onHover { confirmHovering = $0 }
                        .disabled(!store.canReset)
                }
            }
            .padding(22)
            .frame(width: 360, height: 390, alignment: .top)
            .foregroundStyle(.white)
            .background {
                ResetDialogAtmosphere(paused: reduceMotion)
            }
        }
    }
}

struct ResetDialogAtmosphere: View {
    let paused: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: paused)) { timeline in
            let time = paused ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.025, green: 0.050, blue: 0.039),
                        Color(red: 0.040, green: 0.075, blue: 0.057),
                        Color(red: 0.020, green: 0.031, blue: 0.026)
                    ]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)))

                let drift = (sin(time * 0.32) + 1) / 2
                let glowCenter = CGPoint(x: size.width * (0.20 + 0.52 * drift), y: size.height * (0.08 + 0.10 * cos(time * 0.24)))
                context.fill(Path(ellipseIn: CGRect(x: glowCenter.x - 145, y: glowCenter.y - 120, width: 290, height: 240)),
                             with: .radialGradient(Gradient(colors: [Color(red: 0.36, green: 0.88, blue: 0.61).opacity(0.18), .clear]),
                                                   center: glowCenter, startRadius: 0, endRadius: 145))

                for index in 0..<18 {
                    let seed = Double(index)
                    let x = (seed * 37.7 + time * (2.0 + seed.truncatingRemainder(dividingBy: 3))).truncatingRemainder(dividingBy: Double(size.width + 30)) - 15
                    let y = 18 + (seed * 53.0).truncatingRemainder(dividingBy: Double(max(40, size.height - 36))) + sin(time * 0.5 + seed) * 5
                    let radius = index.isMultiple(of: 4) ? 1.25 : 0.7
                    let alpha = 0.16 + 0.16 * (sin(time * 0.7 + seed * 1.7) + 1) / 2
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: radius * 2, height: radius * 2)),
                                 with: .color(Color(red: 0.65, green: 0.96, blue: 0.76).opacity(alpha)))
                }

                let sweep = (time.truncatingRemainder(dividingBy: 6) / 6) * (size.width + 160) - 80
                context.stroke(Path { path in
                    path.move(to: CGPoint(x: sweep, y: 0))
                    path.addLine(to: CGPoint(x: sweep - 95, y: size.height))
                }, with: .linearGradient(Gradient(colors: [.clear, .white.opacity(0.10), .clear]),
                                         startPoint: CGPoint(x: sweep, y: 0), endPoint: CGPoint(x: sweep - 95, y: size.height)), lineWidth: 34)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color(red: 0.55, green: 0.92, blue: 0.68).opacity(0.30), .white.opacity(0.07), Color(red: 0.24, green: 0.56, blue: 0.39).opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ResetDialogButtonStyle: ButtonStyle {
    let primary: Bool
    let hovering: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(primary ? Color.black : Color.white)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(primary
                          ? Color(red: 0.55, green: 0.88, blue: 0.68).opacity(configuration.isPressed ? 0.68 : hovering ? 1.0 : 0.90)
                          : Color.white.opacity(configuration.isPressed ? 0.16 : hovering ? 0.11 : 0.07))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(configuration.isPressed ? 0.18 : 0.04), lineWidth: 0.7)
            }
            .scaleEffect(configuration.isPressed ? 0.965 : hovering ? 1.01 : 1)
            .animation(.easeOut(duration: 0.11), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: hovering)
    }
}

struct QuotaRow: View {
    let window: QuotaWindow
    let now: Date

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.team ? "我的周份额（估算）" : windowLabel(window.durationMinutes))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                Spacer()
                Text(window.amount)
                    .font(.system(size: 22, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                Text(window.pending ? "" : "剩余")
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.36))
            }

            TotalQuotaBar(used: window.usedPercent)
            HStack {
                Text(window.usedLabel)
                Spacer()
                Text(window.team ? "个人上限 " + weeklyShare(100,size:window.poolSize) : "总量 100%")
            }
            .font(.system(size: 10))
            .foregroundStyle(.white.opacity(0.52))
            Text("\(resetText(window.resetsAt, now: now))后恢复")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.white.opacity(0.42))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct CodexMark: View {
    let color: Color
    let spinning: Bool
    @State private var rotation = 0.0

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.13), lineWidth: 3)
            if spinning {
                Circle()
                    .trim(from: 0.06, to: 0.78)
                    .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(rotation))
            } else {
                Circle().stroke(color.opacity(0.85), lineWidth: 2)
            }
            Circle().fill(color).frame(width: 4, height: 4)
        }
        .frame(width: 22, height: 22)
        .onAppear {
            guard spinning else { return }
            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { rotation = 360 }
        }
        .onChange(of: spinning) { value in
            if value {
                rotation = 0
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { rotation = 360 }
            }
        }
    }
}

func colorForRemaining(_ value: Double?) -> Color {
    guard let value else { return .cyan }
    if value <= 15 { return Color(red: 1.0, green: 0.28, blue: 0.30) }
    if value <= 35 { return Color(red: 1.0, green: 0.64, blue: 0.18) }
    return Color(white: 0.85)
}

func percent(_ value: Double) -> String {
    "\(Int(value.rounded()))%"
}

func windowLabel(_ minutes: Int) -> String {
    if minutes >= 1440, minutes % 1440 == 0 { return "\(minutes / 1440)天" }
    if minutes >= 60, minutes % 60 == 0 { return "\(minutes / 60)小时" }
    return "\(minutes)分钟"
}

func windowName(_ minutes: Int) -> String {
    "\(windowLabel(minutes))窗口"
}

func resetText(_ date: Date, now: Date) -> String {
    let remaining = max(0, Int(date.timeIntervalSince(now)))
    if remaining == 0 { return "即将" }
    let days = remaining / 86_400
    let hours = (remaining % 86_400) / 3_600
    let minutes = (remaining % 3_600) / 60
    let seconds = remaining % 60
    if days > 0 { return "\(days)天 \(hours)小时" }
    if hours > 0 { return "\(hours)小时 \(minutes)分 \(seconds)秒" }
    return String(format: "%02d:%02d", minutes, seconds)
}

func creditValidity(_ credit: ResetCredit, now: Date) -> String {
    guard let expiry = credit.expiresAt else { return "长期有效" }
    let days = max(0, Int(ceil(expiry.timeIntervalSince(now) / 86_400)))
    let absolute = expiry.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
    return "有效期至 \(absolute)（剩余 \(days) 天）"
}

func creditRemainingBadge(_ credit: ResetCredit, now: Date) -> String {
    guard let expiry = credit.expiresAt else { return "长期有效" }
    return "剩 \(max(0, Int(ceil(expiry.timeIntervalSince(now) / 86_400)))) 天"
}

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Accessory panels have no standard Edit menu. Route shortcuts only to
    // the active field editor, preserving secure-field copy restrictions.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v": editor.paste(nil)
            case "a": editor.selectAll(nil)
            case "c": editor.copy(nil)
            case "x": editor.cut(nil)
            case "z": editor.undoManager?.undo()
            default: return super.performKeyEquivalent(with:event)
            }
            return true
        }
        return super.performKeyEquivalent(with:event)
    }
}

final class TransparentHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = []
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }
}

@MainActor
final class IslandWindowController: NSObject {
    private let panel: IslandPanel
    private let presentation: IslandPresentation
    private let compactSize = NSSize(width: 240, height: 40)
    private let expandedSize = NSSize(width: 350, height: 350)
    private var dragStartOrigin: NSPoint?
    private var dragStartMouseLocation: NSPoint?
    private var userPositioned = false

    init(store: QuotaStore) {
        self.presentation = IslandPresentation()
        self.panel = IslandPanel(
            contentRect: NSRect(origin: .zero, size: compactSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.becomesKeyOnlyIfNeeded = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none

        let root = IslandRootView(
            team: TeamMode.shared,
            store: store,
            presentation: presentation,
            toggle: { [weak self] in self?.toggle() },
            dragChanged: { [weak self] translation in self?.dragChanged(translation) },
            dragEnded: { [weak self] in self?.dragEnded() }
        )
        panel.contentView = TransparentHostingView(rootView: root)
        anchor(size: compactSize, animated: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func setVisible(_ visible: Bool) {
        guard panel.isVisible != visible else { return }
        if visible { panel.orderFrontRegardless() }
        else { panel.orderOut(nil) }
    }

    @objc private func screenParametersChanged() {
        let size = presentation.expanded ? expandedSize : compactSize
        if userPositioned {
            panel.setFrame(constrainedFrame(NSRect(origin: panel.frame.origin, size: size)), display: true)
        } else {
            anchor(size: size, animated: false)
        }
    }

    func toggle(activate: Bool = true) {
        presentation.expanded.toggle()
        let target = presentation.expanded ? expandedSize : compactSize
        if userPositioned {
            let current = panel.frame
            let proposed = NSRect(
                x: current.midX - target.width / 2,
                y: current.maxY - target.height,
                width: target.width,
                height: target.height
            )
            panel.setFrame(constrainedFrame(proposed), display: true, animate: false)
        } else {
            anchor(size: target, animated: false)
        }
        if activate { panel.makeKeyAndOrderFront(nil) }
    }

    func verifyLayout() {
        for _ in 0..<40 {
            toggle(activate: false)
            panel.contentView?.layoutSubtreeIfNeeded()
            let expected = presentation.expanded ? expandedSize : compactSize
            precondition(panel.frame.size == expected, "Unexpected window resize")
        }
        precondition(!presentation.expanded)
    }

    private func dragChanged(_ translation: CGSize) {
        if dragStartOrigin == nil {
            dragStartOrigin = panel.frame.origin
            // Include movement before SwiftUI recognized the gesture.
            let cursor = NSEvent.mouseLocation
            dragStartMouseLocation = NSPoint(x: cursor.x - translation.width,
                                             y: cursor.y + translation.height)
        }
        guard let start = dragStartOrigin,
              let mouseStart = dragStartMouseLocation else { return }
        let mouseNow = NSEvent.mouseLocation
        let proposed = NSRect(
            origin: NSPoint(
                x: start.x + mouseNow.x - mouseStart.x,
                y: start.y + mouseNow.y - mouseStart.y
            ),
            size: panel.frame.size
        )
        let origin = constrainedFrame(proposed).origin
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    private func dragEnded() {
        guard dragStartOrigin != nil else { return }
        dragStartOrigin = nil
        dragStartMouseLocation = nil
        userPositioned = true
    }

    private func constrainedFrame(_ proposed: NSRect) -> NSRect {
        let mouse = dragStartOrigin == nil ? NSPoint(x: panel.frame.midX, y: panel.frame.midY) : NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.screens.max(by: {
                $0.frame.intersection(proposed).width * $0.frame.intersection(proposed).height
                    < $1.frame.intersection(proposed).width * $1.frame.intersection(proposed).height
            })
            ?? NSScreen.main
        guard let screen else { return proposed }
        let margin: CGFloat = 4
        let minX = screen.frame.minX + margin
        let maxX = screen.frame.maxX - proposed.width - margin
        let minY = screen.visibleFrame.minY + margin
        let maxY = screen.frame.maxY - proposed.height - margin
        return NSRect(
            x: min(max(proposed.minX, minX), maxX),
            y: min(max(proposed.minY, minY), maxY),
            width: proposed.width,
            height: proposed.height
        )
    }

    private func anchor(size: NSSize, animated: Bool) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let x = screen.frame.midX - size.width / 2
        let y = screen.frame.maxY - size.height - 4
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
        panel.setFrame(frame, display: true, animate: animated)
    }
}

struct SyncState {
    enum Action: Equatable { case none, start, stop, reload }
    private(set) var running = false
    private var credentialStamp = ""

    mutating func update(running next: Bool, stamp: String) -> Action {
        defer { running = next; credentialStamp = stamp }
        if next != running { return next ? .start : .stop }
        if next && stamp != credentialStamp { return .reload }
        return .none
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: QuotaStore?
    private var islandController: IslandWindowController?
    private var syncTimer: Timer?
    private var syncState = SyncState()

    private func hasVisibleWindow(_ application: NSRunningApplication) -> Bool {
        guard !application.isHidden else { return false }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        return windows.contains { window in
            guard let owner = window[kCGWindowOwnerPID as String] as? NSNumber,
                  owner.int32Value == application.processIdentifier,
                  let layer = window[kCGWindowLayer as String] as? NSNumber,
                  layer.intValue == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? NSNumber,
                  let height = bounds["Height"] as? NSNumber else { return false }
            return width.doubleValue > 120 && height.doubleValue > 80
        }
    }

    @objc private func synchronize() {
        let host = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.openai.codex" && !$0.isTerminated
        }
        let running = host != nil
        let visible = host.map(hasVisibleWindow) ?? false
        let action = syncState.update(running: running, stamp: currentCredentialStamp())
        if action != .none { TeamMode.shared.bind(nil) }
        if action == .none, running, let store { TeamMode.shared.resumeIfNeeded(store) }
        switch action {
        case .start, .reload:
            store?.start()
            islandController?.setVisible(visible)
        case .stop:
            islandController?.setVisible(false)
            store?.stop()
        case .none:
            islandController?.setVisible(visible)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let menu = NSMenu()
        let edit = NSMenu(title:"编辑")
        let item = NSMenuItem()
        menu.addItem(item)
        item.submenu = edit
        for (title,command,key) in [("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a"),("撤销","undo:","z")] {
            edit.addItem(withTitle:title,action:Selector(command),keyEquivalent:key)
        }
        NSApp.mainMenu = menu
        let store = QuotaStore()
        self.store = store
        islandController = IslandWindowController(store: store)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didWakeNotification] {
            center.addObserver(self, selector: #selector(synchronize), name: name, object: nil)
        }
        synchronize()
        // Window minimization has no NSWorkspace notification. A short, cheap
        // window-list poll keeps the island visually attached to Codex without
        // requiring Accessibility permission.
        let timer = Timer(timeInterval: 0.5, target: self, selector: #selector(synchronize), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.stop()
        syncTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}

@main
enum CodexQuotaIslandMain {
    private static var appDelegate: AppDelegate?

    static func main() {
        if CommandLine.arguments.contains("--mock-server") { IslandTests.mockServer(); return }
        if CommandLine.arguments.contains("--transport-test") { IslandTests.transport(); return }
        if CommandLine.arguments.contains("--layout-test") { IslandTests.layout(); return }
        if CommandLine.arguments.contains("--self-test") {
            var state = SyncState()
            precondition(state.update(running: false, stamp: "A") == .none)
            precondition(state.update(running: true, stamp: "A") == .start)
            precondition(state.update(running: true, stamp: "A") == .none)
            precondition(state.update(running: true, stamp: "B") == .reload)
            precondition(state.update(running: true, stamp: "missing") == .reload)
            precondition(state.update(running: false, stamp: "missing") == .stop)
            precondition(state.update(running: false, stamp: "C") == .none)
            precondition(state.update(running: true, stamp: "C") == .start)
            print("PASS: launch, quit, relaunch, unchanged auth, account switch, logout, offline changes")
            return
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        appDelegate = delegate
        application.delegate = delegate
        application.run()
    }
}
