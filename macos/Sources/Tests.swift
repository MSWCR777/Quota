import AppKit
import Foundation

enum IslandTests {
    static func mockServer() {
        var redeemed = Set<String>()
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = request["id"] as? Int else { continue }
            var result: [String: Any] = [:]
            switch request["method"] as? String {
            case "account/read":
                result = ["account":["type":"chatgpt","email":"test@example.test"]]
            case "account/rateLimits/read":
                result = ["accountId": "test-account", "rateLimits": [
                    "primary": ["usedPercent": 40, "windowDurationMins": 300, "resetsAt": 1900000000],
                    "secondary": ["usedPercent": 20, "windowDurationMins": 10080, "resetsAt": 1900100000],
                    "planType": "test"] as [String: Any], "rateLimitResetCredits": ["availableCount": 2, "credits": [[
                        "id": "credit-test", "status": "available", "resetType": "codexRateLimits",
                        "grantedAt": 1_890_000_000, "expiresAt": 1_900_000_000,
                        "title": "Full reset (Weekly + 5 hr)"
                    ]]]]
            case "account/rateLimitResetCredit/consume":
                let params = request["params"] as! [String: Any]
                let key = params["idempotencyKey"] as! String
                guard params["creditId"] as? String == "credit-test" else { continue }
                if key == "timeout" { continue }
                let outcome: String
                if key == "empty" { outcome = "noCredit" }
                else if key == "none" { outcome = "nothingToReset" }
                else if redeemed.contains(key) { outcome = "alreadyRedeemed" }
                else { redeemed.insert(key); outcome = "reset" }
                result = ["outcome": outcome]
            default: break
            }
            var response = try! JSONSerialization.data(withJSONObject: ["id": id, "result": result] as [String: Any])
            response.append(10)
            FileHandle.standardOutput.write(response)
        }
    }

    static func transport() {
        let service = CodexQuotaService(testExecutable: URL(fileURLWithPath: CommandLine.arguments[0]).path)
        let cases = [("one", "reset"), ("one", "alreadyRedeemed"), ("none", "nothingToReset"), ("empty", "noCredit"), ("timeout", "uncertain")]
        var started = false
        var complete = false
        var index = 0
        func next() {
            if index == cases.count { complete = true; return }
            let item = cases[index]
            service.consumeReset(key: item.0, creditID: "credit-test", expectedStamp: currentCredentialStamp()) { outcome in
                precondition(outcome == item.1, "Unexpected reset outcome: \(outcome)")
                index += 1
                next()
            }
        }
        service.onError = { message in fatalError(message) }
        service.onSnapshot = { snapshot in
            precondition(snapshot.accountID == "test-account")
            precondition(snapshot.scope == accountScope("test-account","test@example.test"))
            precondition(snapshot.primary?.remainingPercent == 60)
            precondition(snapshot.resetCredits == 2)
            precondition(snapshot.resetCreditItems.count == 1)
            precondition(snapshot.resetCreditItems.first?.id == "credit-test")
            guard !started else { return }
            started = true
            service.consumeReset(key: "never-send", creditID: "credit-test", expectedStamp: "stale-account") { outcome in
                precondition(outcome == "uncertain")
                next()
            }
        }
        service.start()
        let deadline = Date().addingTimeInterval(35)
        while !complete && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        service.stop()
        precondition(complete, "Transport test timed out")
        print("PASS: fake transport, snapshot decode, reset, idempotent retry, noCredit, nothingToReset, timeout, account guard; no live credits consumed")
    }

    @MainActor static func layout() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let store = QuotaStore()
        let controller = IslandWindowController(store: store)
        precondition(TeamMode.shared.status.isEmpty)
        let suite = "Quota.ScopeTest." + UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let mode = TeamMode(defaults:prefs)
        let mismatch = teamResponseError(Data(#"{"message":"Weekly reset mismatch"}"#.utf8),code:400,auth:false)
        mode.loginFailure(teamFailure(mismatch))
        precondition(mode.retryLogin && !mode.active && mode.status.contains("周重置时间"))
        mode.personal()
        precondition(!mode.retryLogin && mode.status.isEmpty)
        precondition(teamFailure(URLError(.timedOut)).contains("超时"))
        print("PASS: inline team errors and retry state")
        let a = accountScope("shared","A@example.test")!
        let b = accountScope("shared","B@example.test")!
        precondition(a != b && accountScope(nil,"test") == nil && accountScope("same",nil) == nil)
        prefs.set(true,forKey:"teamActive." + a)
        prefs.set(true,forKey:"teamRemembered." + a)
        mode.bind(a)
        precondition(mode.active && mode.remembered)
        let weekly = QuotaWindow(usedPercent:24,durationMinutes:10080,resetsAt:Date().addingTimeInterval(3600))
        let short = QuotaWindow(usedPercent:24,durationMinutes:300,resetsAt:weekly.resetsAt)
        precondition(mode.display(weekly).amount == "待同步")
        precondition(mode.display(short).amount == "76%")
        func sample(_ balance: Double, _ reset: Int = 1) {
            mode.checkBalance(balance, scope:a, project:"test", member:"member", reset:reset)
        }
        sample(25)
        precondition(mode.notice.isEmpty)
        sample(10)
        precondition(mode.notice.contains("10%"))
        mode.stop()
        sample(35); sample(9)
        precondition(mode.notice.isEmpty)
        sample(0)
        precondition(!mode.notice.isEmpty)
        sample(80,2)
        precondition(mode.notice.isEmpty)
        sample(30,2)
        precondition(mode.notice.contains("30%"))
        mode.stop()
        print("PASS: silent team entry, reminder deduplication and weekly rollover")
        precondition(weeklyShare(100,size:2) == "50.00%")
        precondition(QuotaWindow(usedPercent:25,durationMinutes:10080,resetsAt:Date(),team:true,poolSize:2).amount == "37.50%")
        precondition([100.0,85,76,0].map(weeklyShare) == ["33.33%","28.33%","25.33%","0.00%"])
        mode.bind(nil)
        precondition(mode.display(weekly).amount == "76%")
        precondition(!mode.active && !mode.remembered)
        mode.bind(b)
        precondition(!mode.active && !mode.remembered)
        mode.personal()
        mode.bind(a)
        precondition(mode.active && mode.remembered)
        mode.personal()
        mode.bind(b)
        mode.bind(a)
        precondition(!mode.active && mode.remembered)
        print("PASS: account A / unknown / B / A, separate mode preferences")
        let mock = LiveSession(saved:SavedTeam(project:"test",key:"test",refresh:"synthetic",account:a),
                               access:"synthetic",expiry:.distantFuture)
        var writes = 0
        for _ in 0..<2 {
            mode.remember(mock,scope:a) { _ in writes += 1; throw TeamError.storage }
        }
        mode.personal()
        precondition(writes == 1 && mode.hasLiveSession && mode.memoryOnly)
        precondition(!prefs.bool(forKey:"teamRemembered." + a))
        mode.bind(b)
        mode.remember(mock,scope:a) { _ in preconditionFailure() }
        precondition(!mode.hasLiveSession && !mode.memoryOnly)
        print("PASS: rejected writes stay in memory, account change clears session")
        if ProcessInfo.processInfo.environment["QUOTA_TEST_VAULT"] == "1" {
            var before: DarwinBoolean = true
            precondition(SecKeychainGetUserInteractionAllowed(&before) == errSecSuccess)
            do {
                try TeamVault.quiet {
                    var enabled: DarwinBoolean = true
                    precondition(SecKeychainGetUserInteractionAllowed(&enabled) == errSecSuccess && !enabled.boolValue)
                    throw TeamError.storage
                }
            } catch {}
            var after: DarwinBoolean = false
            precondition(SecKeychainGetUserInteractionAllowed(&after) == errSecSuccess && before.boolValue == after.boolValue)
            let vault = TeamVault(service:"Quota.Test."+UUID().uuidString)
            for value in ["first","second"] {
                try! vault.save(SavedTeam(project:"test",key:"test",refresh:value,account:nil))
                let item = try! vault.read()
                precondition(item?.refresh == value)
            }
            try! vault.forget()
            let cleared = try! vault.read()
            precondition(cleared == nil)
            print("PASS: isolated Keychain save, rotation and removal")
        }
        if Bundle.main.url(forResource: "QuotaTeam", withExtension: "json") != nil {
            precondition(TeamPreset.load() != nil)
            print("PASS: verified team preset")
        }
        controller.verifyLayout()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var usage = LocalUsage()
        usage.started = Date().addingTimeInterval(-10)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let row = #"{"type":"event_msg","timestamp":"\#(stamp)","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":43}}}}"#
        try! Data((row+"\n"+row).utf8).write(to: folder.appendingPathComponent("test.jsonl"))
        let end = Int(Date().timeIntervalSince1970)+86400
        try! usage.scan(folder, until: end)
        try! usage.scan(folder, until: end)
        precondition(usage.days.values.reduce(0,+) == 43)
        print("PASS: personal default and incremental local team counter")
        precondition(store.snapshot == nil)
        print("PASS: 40 offscreen expand/collapse cycles; fixed sizes; no network connection")
    }
}
