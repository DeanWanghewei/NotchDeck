import Foundation
import XCTest
import SwiftUI
import AppKit

final class SubscriptionQuotaTests: XCTestCase {
    func testCodexUsesMainBucketAndServerDurationsWithoutMixingModelQuotas() throws {
        let data = Data(#"{"rateLimits":{"primary":{"usedPercent":99}},"rateLimitsByLimitId":{"codex":{"planType":"plus","primary":{"usedPercent":32,"windowDurationMins":300,"resetsAt":1900000000},"secondary":{"usedPercent":57,"windowDurationMins":10080}},"review":{"primary":{"usedPercent":100}}}}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.codex(data)
        XCTAssertEqual(snapshot.plan, "plus")
        XCTAssertEqual(snapshot.windows.map(\.title), ["5 小时", "每周"])
        XCTAssertEqual(snapshot.windows.map(\.remainingPercent), [68, 43])
        XCTAssertEqual(snapshot.windows.first?.resetsAt, Date(timeIntervalSince1970: 1900000000))
        XCTAssertNil(snapshot.windows.last?.resetsAt)
    }

    func testCodexLegacyPayloadPreservesOverageAndDoesNotInventMissingWindows() throws {
        let data = Data(#"{"rateLimits":{"primary":{"usedPercent":120,"windowDurationMins":15,"resetsAt":1},"secondary":null}}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.codex(data)
        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows[0].title, "15 分钟")
        XCTAssertEqual(snapshot.windows[0].usedPercent, 120)
        XCTAssertEqual(snapshot.windows[0].remainingPercent, 0)
        XCTAssertEqual(snapshot.windows[0].fraction, 1)
        XCTAssertEqual(snapshot.windows[0].resetsAt, Date(timeIntervalSince1970: 1))
        XCTAssertThrowsError(try SubscriptionQuotaParser.codex(Data(#"{"rateLimits":{"primary":null}}"#.utf8)))
    }

    func testGLMReadsOfficialPluginFieldsWithoutGuessingResetPeriods() throws {
        let data = Data(#"{"code":200,"success":true,"data":{"level":"pro","limits":[{"type":"TOKENS_LIMIT","percentage":28},{"type":"TIME_LIMIT","percentage":60},{"type":"FUTURE_LIMIT","percentage":10}]}}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.glm(data)
        XCTAssertEqual(snapshot.plan, "pro")
        XCTAssertEqual(snapshot.windows.map(\.title), ["编码额度", "工具调用"])
        XCTAssertEqual(snapshot.windows.map(\.remainingPercent), [72, 40])
        XCTAssertTrue(snapshot.windows.allSatisfy { $0.resetsAt == nil })
    }

    func testGLMDistinguishesWindowsAndOnlyRemovesExactDuplicates() throws {
        let data = Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5},{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5},{"type":"TOKENS_LIMIT","percentage":28,"unit":6,"number":1},{"type":"TIME_LIMIT","percentage":12}]}"#.utf8)
        let result = try SubscriptionQuotaParser.glm(data)
        XCTAssertEqual(result.windows.map(\.title), ["5 小时", "每周", "工具调用"])
        XCTAssertEqual(result.windows.map(\.usedPercent), [28, 28, 12])
        let reverse = Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":73,"unit":6,"number":1},{"type":"TOKENS_LIMIT","percentage":12,"unit":3,"number":5}]}"#.utf8)
        let reversed = try SubscriptionQuotaParser.glm(reverse)
        XCTAssertEqual(reversed.windows.map(\.title), ["每周", "5 小时"])
        XCTAssertEqual(reversed.windows.map(\.usedPercent), [73, 12])
        let unknown = Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"future":"a"},{"type":"TOKENS_LIMIT","percentage":28,"future":"b"}]}"#.utf8)
        XCTAssertEqual(try SubscriptionQuotaParser.glm(unknown).windows.count, 2)
    }

    func testGLMReadsResetTimeFromConfirmedEndpointForms() throws {
        // 形态样本取自公开实现（zai-org/ZCode、Raycast agent-usage、zai-rs）的真实响应：
        // epoch 毫秒数字、RFC3339 字符串、数字字符串（按秒计）。
        let data = Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5,"nextResetTime":1781778751996},{"type":"TOKENS_LIMIT","percentage":60,"unit":6,"number":1,"nextResetTime":"2026-06-22T00:00:00Z"},{"type":"TIME_LIMIT","percentage":12,"nextResetTime":"1781778751.996"}]}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.glm(data)
        XCTAssertEqual(snapshot.windows.map(\.title), ["5 小时", "每周", "工具调用"])
        XCTAssertEqual(snapshot.windows[0].resetsAt, Date(timeIntervalSince1970: 1_781_778_751.996))
        XCTAssertEqual(snapshot.windows[1].resetsAt, Date(timeIntervalSince1970: 1_782_086_400))
        XCTAssertEqual(snapshot.windows[2].resetsAt, Date(timeIntervalSince1970: 1_781_778_751.996))
    }

    func testGLMIgnoresUnusableResetTimeValuesWithoutDroppingWindows() throws {
        for value in ["null", "0", "-5", "1e300", "true", #""abc""#, #""2026-13-99T99:99:99Z""#, #""""#] {
            let data = Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5,"nextResetTime":\#(value)}]}"#.utf8)
            let snapshot = try SubscriptionQuotaParser.glm(data)
            XCTAssertEqual(snapshot.windows.count, 1)
            XCTAssertNil(snapshot.windows[0].resetsAt, "值 \(value) 不应产生重置时间")
        }
    }

    func testGLMDuplicateRemovalKeepsResetTimeAlignedToFirstEntry() throws {
        let duplicate = #"{"type":"TIME_LIMIT","percentage":12,"nextResetTime":1781778751996}"#
        let data = Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28},{"type":"TOKENS_LIMIT","percentage":28},\#(duplicate),\#(duplicate)]}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.glm(data)
        XCTAssertEqual(snapshot.windows.map(\.title), ["编码额度", "工具调用"])
        XCTAssertNil(snapshot.windows[0].resetsAt)
        XCTAssertEqual(snapshot.windows[1].resetsAt, Date(timeIntervalSince1970: 1_781_778_751.996))
    }

    // MARK: - MiniMax M Plan

    /// 响应样本逐字取自 CodexBar 的 MiniMax 固件：general 桶带两个窗口，
    /// video 桶两个窗口都不在套餐内（状态 3、计数 0），按官方 CLI 口径跳过。
    func testMiniMaxReadsWindowsFromOfficialPayload() throws {
        let data = Data(#"""
        {"model_remains":[
          {"start_time":1782043200000,"end_time":1782057600000,"remains_time":7003536,
           "current_interval_total_count":0,"current_interval_usage_count":0,"model_name":"general",
           "current_weekly_total_count":0,"current_weekly_usage_count":0,
           "weekly_start_time":1781452800000,"weekly_end_time":1782057600000,"weekly_remains_time":7003536,
           "current_interval_status":1,"current_interval_remaining_percent":100,
           "current_weekly_status":1,"current_weekly_remaining_percent":70,"weekly_boost_permille":1500},
          {"start_time":1781971200000,"end_time":1782057600000,"remains_time":7003536,
           "current_interval_total_count":0,"current_interval_usage_count":0,"model_name":"video",
           "current_weekly_total_count":0,"current_weekly_usage_count":0,
           "weekly_start_time":1781452800000,"weekly_end_time":1782057600000,"weekly_remains_time":7003536,
           "current_interval_status":3,"current_interval_remaining_percent":100,
           "current_weekly_status":3,"current_weekly_remaining_percent":100}],
         "base_resp":{"status_code":0,"status_msg":"success"}}
        """#.utf8)
        let snapshot = try SubscriptionQuotaParser.minimax(data)
        XCTAssertEqual(snapshot.windows.map(\.title), ["5 小时", "每周"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [0, 30])
        XCTAssertEqual(snapshot.windows.map(\.remainingPercent), [100, 70])
        XCTAssertEqual(snapshot.windows[0].resetsAt, Date(timeIntervalSince1970: 1_782_057_600))
        XCTAssertEqual(snapshot.windows[1].resetsAt, Date(timeIntervalSince1970: 1_782_057_600))
    }

    /// 百分比实测有数字、数字字符串与带百分号字符串三种形态；控制台口径还会多包一层 data。
    func testMiniMaxAcceptsStringPercentsAndDataWrapper() throws {
        let data = Data(#"{"base_resp":{"status_code":0,"status_msg":"success"},"data":{"current_subscribe_title":"Token Plan Plus","points_balance":"14000","model_remains":[{"model_name":"general","current_interval_remaining_percent":"96%","current_interval_status":1,"current_weekly_remaining_percent":"70","current_weekly_status":1}]}}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.minimax(data)
        XCTAssertEqual(snapshot.plan, "Token Plan Plus")
        XCTAssertEqual(snapshot.windows.map(\.title), ["5 小时", "每周"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [4, 30])
        // 未提供重置时刻时不能凭空补一个。
        XCTAssertTrue(snapshot.windows.allSatisfy { $0.resetsAt == nil })
    }

    /// 缺少绝对重置时刻时，用"距重置剩余毫秒"兜底推算，不显示为未知。
    func testMiniMaxFallsBackToRemainingMillisecondsForReset() throws {
        let now = Date(timeIntervalSince1970: 1_782_057_600)
        let data = Data(#"{"model_remains":[{"model_name":"general","current_interval_status":1,"current_interval_remaining_percent":40,"remains_time":3600000,"current_weekly_status":1,"current_weekly_remaining_percent":10,"weekly_remains_time":7200000}],"base_resp":{"status_code":0}}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.minimax(data, now: now)
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [60, 90])
        XCTAssertEqual(snapshot.windows[0].resetsAt, now.addingTimeInterval(3600))
        XCTAssertEqual(snapshot.windows[1].resetsAt, now.addingTimeInterval(7200))
    }

    /// 视频桶只有周窗口：区间状态 3 时不补一条不存在的 5 小时额度。
    func testMiniMaxSkipsWindowsThatAreNotInThePlan() throws {
        let data = Data(#"{"model_remains":[{"model_name":"video","current_interval_status":3,"current_interval_remaining_percent":100,"current_weekly_status":1,"current_weekly_remaining_percent":40,"current_weekly_total_count":10}],"base_resp":{"status_code":0}}"#.utf8)
        let snapshot = try SubscriptionQuotaParser.minimax(data)
        XCTAssertEqual(snapshot.windows.map(\.title), ["每周"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [60])
    }

    func testMiniMaxBusinessFailuresNeverBecomeZeroUsage() throws {
        XCTAssertThrowsError(try SubscriptionQuotaParser.minimax(Data(#"{"base_resp":{"status_code":1004,"status_msg":"login fail"}}"#.utf8))) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .signInRequired)
        }
        XCTAssertThrowsError(try SubscriptionQuotaParser.minimax(Data(#"{"base_resp":{"status_code":1016,"status_msg":"invalid api key"}}"#.utf8))) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .signInRequired)
        }
        XCTAssertThrowsError(try SubscriptionQuotaParser.minimax(Data(#"{"base_resp":{"status_code":2062,"status_msg":"no active token plan"}}"#.utf8))) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .notInPlan)
        }
        for input in ["{}", "invalid", #"{"base_resp":{"status_code":0},"model_remains":[]}"#,
                      #"{"model_remains":[{"model_name":"general","current_interval_status":3,"current_weekly_status":3}]}"#] {
            XCTAssertThrowsError(try SubscriptionQuotaParser.minimax(Data(input.utf8)), input)
        }
    }

    func testMiniMaxTransportUsesFixedCNHostAndBearerAuth() {
        let finished = expectation(description: "订阅 Key 鉴权失败")
        QuotaURLProtocol.response = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.minimax.cn/v1/token_plan/remains")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-only-key")
            return (200, Data(#"{"base_resp":{"status_code":1004,"status_msg":"login fail"}}"#.utf8))
        }
        defer { QuotaURLProtocol.response = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuotaURLProtocol.self]
        let request = MiniMaxQuotaQuery.start(key: "test-only-key", configuration: config) { result in
            self.assertFailure(result, .signInRequired)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
        withExtendedLifetime(request) {}
    }

    @MainActor
    func testMiniMaxAccountUsesItsOwnKeyAndReportsMissingCredential() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .minimaxCN, alias: "个人")
            secrets.minimaxKeys[account.id] = "test-only-not-a-real-key"
            module.preferences.update { $0.accounts = [account] }
            module.start()
            defer { module.stop() }
            XCTAssertEqual(client.minimax.map(\.key), ["test-only-not-a-real-key"])
            XCTAssertEqual(client.glm.count, 0)
            XCTAssertEqual(client.codex.count, 0)
            client.minimax[0].completion(.success(.fixture(for: .minimaxCN)))
            settle()
            XCTAssertNotNil(module.snapshots[account.id])

            // 没有订阅 Key 时不联网，直接提示缺少凭据。
            let empty = SubscriptionAccount(provider: .minimaxCN)
            module.preferences.update { $0.accounts = [account, empty] }
            settle()
            module.refresh()
            settle()
            XCTAssertEqual(module.errors[empty.id], .missingKey)
        }
    }

    @MainActor
    func testMiniMaxSaveRejectsPayAsYouGoKeyAndKeepsOtherProvidersUntouched() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .minimaxCN)
            XCTAssertFalse(module.saveMiniMaxAccount(account, key: "sk-api-paygo-key"))
            XCTAssertTrue(secrets.minimaxKeys.isEmpty)
            XCTAssertTrue(module.preferences.value.accounts.isEmpty)
            XCTAssertTrue(module.settingsMessage?.contains("按量计费") == true)

            XCTAssertTrue(module.saveMiniMaxAccount(account, key: "sk-cp-subscription-key"))
            XCTAssertEqual(secrets.minimaxKeys[account.id], "sk-cp-subscription-key")
            XCTAssertTrue(secrets.keys.isEmpty)
            XCTAssertTrue(secrets.auth.isEmpty)
            module.removeAccount(account.id)
            XCTAssertTrue(secrets.minimaxKeys.isEmpty)
        }
    }

    func testPeriodLabelShortensOnlyNumericTimeUnits() {
        for (title, expected) in [("5 小时", "5h"), ("视频 · 5 小时", "视频 · 5h"),
                                  ("15 分钟", "15m"), ("2 天", "2d"), ("每周", "每周"), ("工具调用", "工具调用")] {
            let window = SubscriptionQuotaWindow(id: "w", title: title, usedPercent: 28)
            XCTAssertEqual(window.periodLabel, expected)
        }
    }

    func testRemainingDurationUsesMinuteGranularity() {
        let now = Date(timeIntervalSince1970: 1_782_086_400)
        func window(seconds: TimeInterval) -> SubscriptionQuotaWindow {
            SubscriptionQuotaWindow(id: "w", title: "5 小时", usedPercent: 28,
                                    resetsAt: seconds == 0 ? nil : now.addingTimeInterval(seconds))
        }
        XCTAssertNil(window(seconds: -30).remainingDuration(now: now))
        XCTAssertEqual(window(seconds: 15).remainingDuration(now: now), "1m")
        XCTAssertEqual(window(seconds: 59 * 60 + 59).remainingDuration(now: now), "1h")
        XCTAssertEqual(window(seconds: 3600).remainingDuration(now: now), "1h")
        XCTAssertEqual(window(seconds: 2 * 3600 + 5 * 60).remainingDuration(now: now), "2h5m")
        XCTAssertEqual(window(seconds: 2 * 86_400).remainingDuration(now: now), "2d")
        XCTAssertEqual(window(seconds: 2 * 86_400 + 3 * 3600 + 17 * 60).remainingDuration(now: now), "2d3h17m")
        XCTAssertNil(window(seconds: 0).remainingDuration(now: now))
    }

    func testRemainingDurationOmitsZeroUnitsAcrossPeriods() {
        let now = Date(timeIntervalSince1970: 1_782_086_400)
        for title in ["每周", "视频 · 每周"] {
            for (seconds, expected) in [(15.0, "1m"), (3600.0, "1h"),
                                        (86400.0, "1d"), (86700.0, "1d5m"), (184620.0, "2d3h17m")] {
                let window = SubscriptionQuotaWindow(id: "weekly", title: title, usedPercent: 28,
                                                     resetsAt: now.addingTimeInterval(seconds))
                XCTAssertEqual(window.remainingDuration(now: now), expected)
            }
        }
        let expired = SubscriptionQuotaWindow(id: "weekly", title: "每周", usedPercent: 28, resetsAt: now)
        XCTAssertNil(expired.remainingDuration(now: now))
        let other = SubscriptionQuotaWindow(id: "tool", title: "工具调用", usedPercent: 28,
                                           resetsAt: now.addingTimeInterval(184620))
        XCTAssertEqual(other.remainingDuration(now: now), "2d3h17m")
        let primary = SubscriptionQuotaWindow(id: "primary", title: "主要周期", usedPercent: 28,
                                             resetsAt: now.addingTimeInterval(3600))
        XCTAssertEqual(primary.remainingDuration(now: now), "1h")
    }

    func testResetDescriptionHighlightsCountdownAndStates() {
        let now = Date(timeIntervalSince1970: 1_782_086_400)
        let today = SubscriptionQuotaWindow(id: "w", title: "5 小时", usedPercent: 28,
                                            resetsAt: now.addingTimeInterval(3300))
        XCTAssertEqual(today.resetDescription(now: now),
                       "55m 后重置")
        let crossDay = SubscriptionQuotaWindow(id: "w", title: "每周", usedPercent: 38,
                                               resetsAt: now.addingTimeInterval(2 * 86_400 + 3600))
        XCTAssertEqual(crossDay.resetDescription(now: now),
                       "2d1h 后重置")
        XCTAssertEqual(SubscriptionQuotaWindow(id: "w", title: "每周", usedPercent: 38,
                                               resetsAt: now.addingTimeInterval(-1))
            .resetDescription(now: now), "周期已到，等待刷新")
        XCTAssertEqual(SubscriptionQuotaWindow(id: "w", title: "每周", usedPercent: 38, resetsAt: nil)
            .resetDescription(now: now), "服务未提供重置时间")
    }

    func testResetHelpDescriptionKeepsAbsoluteMoment() {
        let now = Date(timeIntervalSince1970: 1_782_086_400)
        let utc = TimeZone(identifier: "UTC")!
        let window = SubscriptionQuotaWindow(id: "w", title: "每周", usedPercent: 38, resetsAt: now.addingTimeInterval(3300))
        XCTAssertEqual(window.resetHelpDescription(now: now, timeZone: utc),
                       "55分钟后重置，重置于 2026-06-22 00:55:00")
        let expired = SubscriptionQuotaWindow(id: "w", title: "每周", usedPercent: 38, resetsAt: now.addingTimeInterval(-1))
        XCTAssertEqual(expired.resetHelpDescription(now: now), "周期已到，等待刷新")
        let missing = SubscriptionQuotaWindow(id: "w", title: "每周", usedPercent: 38, resetsAt: nil)
        XCTAssertEqual(missing.resetHelpDescription(now: now), "服务未提供重置时间")
    }

    // MARK: - 市场脚本适配

    /// 加载随测试打包的真实市场脚本：脚本改动必须与解析测试同步演进。
    private func marketplaceScript() throws -> String {
        let bundle = Bundle(for: PluginMarketplace.self)
        let url = try XCTUnwrap(bundle.url(forResource: "subscriptions-glm", withExtension: "js"), "测试资源缺少市场脚本")
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testMarketplaceScriptMatchesBuiltinParsingOnConfirmedPayloads() throws {
        let source = try marketplaceScript()
        let request = GLMScriptAdapter.request(from: source)
        XCTAssertEqual(request?.url.absoluteString, "https://open.bigmodel.cn/api/monitor/usage/quota/limit")
        XCTAssertEqual(request?.headers["Authorization"], "{credential}")
        for json in [
            #"{"code":200,"success":true,"data":{"level":"pro","limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5,"nextResetTime":1781778751996},{"type":"TOKENS_LIMIT","percentage":60,"unit":6,"number":1,"nextResetTime":"2026-06-22T00:00:00Z"},{"type":"TIME_LIMIT","percentage":12,"nextResetTime":"1781778751.996"}]}}"#,
            #"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5},{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5},{"type":"TOKENS_LIMIT","percentage":28,"unit":6,"number":1},{"type":"TIME_LIMIT","percentage":12}]}"#,
            #"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"future":"a"},{"type":"TOKENS_LIMIT","percentage":28,"future":"b"}]}"#,
            #"{"data":{"level":"max","limits":[{"type":"TOKENS_LIMIT","percentage":0},{"type":"TIME_LIMIT","percentage":100}]}}"#,
        ] {
            let data = Data(json.utf8)
            let builtin = try SubscriptionQuotaParser.glm(data)
            let scripted = try GLMScriptAdapter.parse(source: source, body: data)
            XCTAssertEqual(scripted.plan, builtin.plan)
            XCTAssertEqual(scripted.windows.map(\.title), builtin.windows.map(\.title))
            XCTAssertEqual(scripted.windows.map(\.usedPercent), builtin.windows.map(\.usedPercent))
            XCTAssertEqual(scripted.windows.map(\.resetsAt), builtin.windows.map(\.resetsAt))
        }
        // 认证语义与无效响应按内置口径抛出。
        XCTAssertThrowsError(try GLMScriptAdapter.parse(source: source, body: Data(#"{"code":1001,"success":false}"#.utf8))) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .signInRequired)
        }
        XCTAssertThrowsError(try GLMScriptAdapter.parse(source: source, body: Data("garbage".utf8))) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .invalidResponse)
        }
    }

    func testGLMScriptAdapterEnforcesHostAllowlistAndReturnContract() throws {
        func script(_ body: String) -> String { "var adapter = { \(body) };" }
        let request = #"request: { url: "https://api.z.ai/api/monitor/usage/quota/limit", headers: { "Authorization": "{credential}" } }"#
        XCTAssertNotNil(GLMScriptAdapter.request(from: script(request)))
        for hostile in ["https://evil.example.com/a", "https://open.bigmodel.cn.evil.example/a",
                        "http://open.bigmodel.cn/a", "https://user@open.bigmodel.cn/a"] {
            XCTAssertNil(GLMScriptAdapter.request(from: script(#"request: { url: "\#(hostile)", headers: { "Authorization": "{credential}" } }"#)),
                         "应拒绝 \(hostile)")
        }
        XCTAssertNil(GLMScriptAdapter.request(from: "syntax ((( error"))
        XCTAssertNil(GLMScriptAdapter.request(from: script(#"request: { url: "https://open.bigmodel.cn/api/x" }"#)), "缺少请求头")
        var windows = (0..<9).map { "{\"title\":\"w\($0)\",\"usedPercent\":10}" }.joined(separator: ",")
        XCTAssertThrowsError(try GLMScriptAdapter.parse(source: script("parse: function (b) { return { windows: [\(windows)] }; }"),
                                                      body: Data("{}".utf8)), "超过窗口上限")
        windows = (0..<8).map { "{\"title\":\"w\($0)\",\"usedPercent\":10}" }.joined(separator: ",")
        XCTAssertNoThrow(try GLMScriptAdapter.parse(source: script("parse: function (b) { return { windows: [\(windows)] }; }"),
                                                     body: Data("{}".utf8)))
        XCTAssertThrowsError(try GLMScriptAdapter.parse(source: script("parse: function (b) { return {}; }"),
                                                        body: Data("{}".utf8)))
    }

    @MainActor
    func testModuleInjectsMarketScriptTogglesOffAndHotReloadsOnUpdate() throws {
        let suite = "com.notchdeck.quotas.script.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try marketplaceScript()
        let sourceData = Data(source.utf8)
        let store = PluginScriptStore(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("notchdeck-mod-\(UUID().uuidString)"))
        try store.install(pluginID: "subscriptions", data: sourceData,
                          manifest: .init(version: "9.9.9", sha256: PluginScriptStore.sha256Hex(sourceData), downloadedAt: Date()))
        let secrets = QuotaTestSecrets()
        let client = QuotaTestClient()
        let module = SubscriptionQuotaModule(settings: SettingsStore(defaults: defaults), clients: client.clients,
                                             secrets: secrets, scriptStore: store)
        let account = SubscriptionAccount(provider: .glm)
        secrets.keys[account.id] = "test-only-not-a-real-key"
        module.preferences.update { $0.accounts = [account] }
        module.start()
        settle()
        XCTAssertEqual(module.scriptVersion, "9.9.9")
        XCTAssertEqual(client.glm.count, 1)
        let adapter = try XCTUnwrap(client.glm[0].adapter)
        let snapshot = try adapter.parse(Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":3,"number":5,"nextResetTime":1781778751996}]}"#.utf8))
        XCTAssertEqual(snapshot.windows.map(\.title), ["5 小时"])
        XCTAssertFalse(module.scriptDegraded)
        client.glm[0].completion(.success(.fixture(for: .glm)))
        settle()

        // 停用开关：新查询不带适配器（内置解析）。
        module.preferences.update { $0.glmScriptDisabled = true }
        settle()
        module.refresh()
        settle()
        XCTAssertEqual(client.glm.count, 2)
        XCTAssertNil(client.glm[1].adapter)
        client.glm[1].completion(.success(.fixture(for: .glm)))
        settle()

        // 市场脚本更新通知：热加载新版本并立即触发一次查询。
        module.preferences.update { $0.glmScriptDisabled = false }
        settle()
        let replacement = Data("var adapter = { version: '9.9.10', request: { url: 'https://open.bigmodel.cn/api/monitor/usage/quota/limit', headers: { 'Authorization': '{credential}' } }, parse: function (b) { throw new Error('broken'); } };".utf8)
        try store.install(pluginID: "subscriptions", data: replacement,
                          manifest: .init(version: "9.9.10", sha256: PluginScriptStore.sha256Hex(replacement), downloadedAt: Date()))
        NotificationCenter.default.post(name: .pluginScriptDidUpdate, object: "subscriptions")
        settle()
        XCTAssertEqual(module.scriptVersion, "9.9.10")
        XCTAssertEqual(client.glm.count, 3)
        let broken = try XCTUnwrap(client.glm[2].adapter)
        // 脚本解析失败在同一响应上回退内置解析，组件不中断，并在设置页提示降级。
        let fallback = try broken.parse(Data(#"{"limits":[{"type":"TOKENS_LIMIT","percentage":28,"unit":6,"number":1}]}"#.utf8))
        XCTAssertEqual(fallback.windows.map(\.title), ["每周"])
        settle()
        XCTAssertTrue(module.scriptDegraded)
        module.stop()
    }

    @MainActor
    func testGLMScriptUpdateReplacesInFlightQueryWithoutRefreshingOtherServices() throws {
        let suite = "com.notchdeck.quotas.reload.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = PluginScriptStore(root: root)
        func install(_ source: String, version: String) throws {
            let data = Data(source.utf8)
            try store.install(pluginID: "subscriptions", data: data,
                              manifest: .init(version: version, sha256: PluginScriptStore.sha256Hex(data), downloadedAt: Date()))
        }
        let source = try marketplaceScript()
        try install(source, version: "1.0")
        let secrets = QuotaTestSecrets()
        let client = QuotaTestClient()
        let module = SubscriptionQuotaModule(settings: SettingsStore(defaults: defaults), clients: client.clients,
                                             secrets: secrets, scriptStore: store)
        let glm = SubscriptionAccount(provider: .glm)
        let mini = SubscriptionAccount(provider: .minimaxCN)
        secrets.keys[glm.id] = "test-only-not-a-real-key"
        secrets.minimaxKeys[mini.id] = "sk-cp-subscription-key"
        module.preferences.update {
            $0.accounts = [glm, mini, SubscriptionAccount(provider: .codex)]
            $0.codexExecutable = "/usr/bin/true"
        }
        module.start()
        defer { module.stop() }
        let original = SubscriptionQuotaSnapshot.fixture(for: .glm)
        client.glm[0].completion(.success(original))
        settle()
        module.refresh()
        client.minimax[0].completion(.success(.fixture(for: .minimaxCN)))
        client.codex[0].completion(.init(quota: .success(.fixture(for: .codex))))
        settle()

        let old = try XCTUnwrap(client.glm.last)
        let oldAdapter = try XCTUnwrap(old.adapter)
        try install(source.replacingOccurrences(of: "open.bigmodel.cn", with: "api.z.ai"), version: "2.0")
        NotificationCenter.default.post(name: .pluginScriptDidUpdate, object: "subscriptions")
        XCTAssertTrue(old.request.isCancelled)
        XCTAssertEqual(client.glm.count, 3)
        XCTAssertEqual(client.glm.last?.adapter?.url.host, "api.z.ai")
        XCTAssertEqual(client.codex.count, 1)
        XCTAssertEqual(client.minimax.count, 1)
        // 取消时解析可能已在后台执行，迟到的降级提示和额度都不能污染新查询。
        XCTAssertThrowsError(try oldAdapter.parse(Data("invalid".utf8)))
        old.completion(.success(.init(plan: "旧结果", windows: original.windows, fetchedAt: original.fetchedAt)))
        settle()
        XCTAssertFalse(module.scriptDegraded)
        XCTAssertEqual(module.refreshing, [glm.id])
        XCTAssertEqual(module.snapshots[glm.id], original)
        client.glm.last?.completion(.failure(.network))
        settle()
        XCTAssertEqual(module.errors[glm.id], .network)
        XCTAssertEqual(module.snapshots[glm.id], original)

        module.preferences.update { $0.glmScriptDisabled = true }
        settle()
        try install(source, version: "3.0")
        NotificationCenter.default.post(name: .pluginScriptDidUpdate, object: "subscriptions")
        XCTAssertEqual(module.scriptVersion, "3.0")
        XCTAssertTrue(module.refreshing.isEmpty, "已停用脚本时只更新安装状态")
    }

    @MainActor
    func testModuleIgnoresCorruptedScriptAndQueriesWithBuiltinParser() throws {
        let suite = "com.notchdeck.quotas.corrupt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let garbage = Data("not javascript at all (((".utf8)
        let store = PluginScriptStore(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("notchdeck-corrupt-\(UUID().uuidString)"))
        try store.install(pluginID: "subscriptions", data: garbage,
                          manifest: .init(version: "0.0.1", sha256: PluginScriptStore.sha256Hex(garbage), downloadedAt: Date()))
        let secrets = QuotaTestSecrets()
        let client = QuotaTestClient()
        let module = SubscriptionQuotaModule(settings: SettingsStore(defaults: defaults), clients: client.clients,
                                             secrets: secrets, scriptStore: store)
        let account = SubscriptionAccount(provider: .glm)
        secrets.keys[account.id] = "test-only-not-a-real-key"
        module.preferences.update { $0.accounts = [account] }
        module.start()
        settle()
        // 脚本无法求值：请求模板不可用 → 不注入适配器，置降级提示，查询继续。
        XCTAssertEqual(client.glm.count, 1)
        XCTAssertNil(client.glm[0].adapter)
        XCTAssertTrue(module.scriptDegraded)
        module.stop()
    }

    func testPastedJSONErrorsAreSpecificAndDoNotExposeCredentials() throws {
        let cases: [(String, SubscriptionQuotaError)] = [
            ("/tmp/auth.json", .invalidAuthJSON),
            ("{broken", .invalidAuthJSON),
            (#"{"tokens":{}}"#, .missingAuthToken),
            (#"{"tokens":{"access_token":"  "}}"#, .missingAuthToken),
            (#"{"auth_mode":"apikey","OPENAI_API_KEY":"secret"}"#, .unsupportedAuthMode),
            (String(repeating: "x", count: 256 * 1024 + 1), .authJSONTooLarge)
        ]
        for (text, expected) in cases {
            XCTAssertThrowsError(try CodexAuthDocument.parsePastedJSON(text)) { error in
                XCTAssertEqual(error as? SubscriptionQuotaError, expected)
                XCTAssertFalse(expected.message(for: .codex).contains("secret"))
            }
        }
        XCTAssertEqual(try CodexAuthDocument.parsePastedJSON(String(decoding: authData(), as: UTF8.self)), authData())
    }

    @MainActor
    func testInvalidPastedJSONDoesNotStartQueryOrReplaceSavedAccount() {
        withFixture { settings, secrets, client in
            let account = SubscriptionAccount(provider: .codex)
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            var saved: Bool?
            module.saveCodexAccount(account, authJSON: "{bad") { saved = $0 }
            XCTAssertEqual(saved, false)
            XCTAssertTrue(client.codex.isEmpty)
            XCTAssertTrue(secrets.auth.isEmpty)
            XCTAssertFalse(module.verifying)
            XCTAssertTrue(module.settingsMessage?.contains("JSON 格式错误") == true)
        }
    }

    func testMissingInvalidAndUnauthorizedPayloadsNeverBecomeZeroUsage() {
        for input in ["{}", "invalid", #"{"limits":[{"type":"TOKENS_LIMIT"}]}"#,
                      #"{"limits":[{"type":"TOKENS_LIMIT","percentage":-1}]}"#,
                      #"{"success":false,"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":0}]}}"#] {
            XCTAssertThrowsError(try SubscriptionQuotaParser.glm(Data(input.utf8)))
        }
        XCTAssertThrowsError(try SubscriptionQuotaParser.glm(Data(#"{"code":1001,"success":false}"#.utf8))) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .signInRequired)
        }
        XCTAssertThrowsError(try SubscriptionQuotaParser.codex(Data(#"{"rateLimitsByLimitId":{"review":{"primary":{"usedPercent":0}}}}"#.utf8)))
    }

    func testGLMTransportUsesFixedHostAndRecognizesBusinessAuthenticationFailure() {
        let finished = expectation(description: "业务认证失败")
        QuotaURLProtocol.response = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://open.bigmodel.cn/api/monitor/usage/quota/limit")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "test-only-key")
            return (200, Data(#"{"code":1001,"success":false}"#.utf8))
        }
        defer { QuotaURLProtocol.response = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuotaURLProtocol.self]
        let request = GLMQuotaQuery.start(key: "test-only-key", configuration: config) { result in
            self.assertFailure(result, .signInRequired)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
        withExtendedLifetime(request) {}
    }

    func testGLMTransportRejectsHTTPFailuresAndExcessiveBodies() {
        for (status, body, expected) in [(403, Data(), SubscriptionQuotaError.signInRequired),
                                      (503, Data(), .http(503)),
                                      (200, Data(repeating: 32, count: 300 * 1024), .invalidResponse)] {
            let finished = expectation(description: "HTTP 或响应上限")
            QuotaURLProtocol.response = { _ in (status, body) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [QuotaURLProtocol.self]
            let request = GLMQuotaQuery.start(key: "test-only-key", configuration: config) { result in
                self.assertFailure(result, expected)
                finished.fulfill()
            }
            wait(for: [finished], timeout: 2)
            withExtendedLifetime(request) {}
        }
        QuotaURLProtocol.response = nil
    }

    func testCodexTransportCompletesHandshakeAndReadsOnlyQuotaResponse() throws {
        let executable = try script(#"""
        [ "$1" = "app-server" ] || exit 6
        [ "$2" = "-c" ] || exit 6
        [ "$3" = 'cli_auth_credentials_store="file"' ] || exit 6
        IFS= read -r request
        printf '%s\n' '{"id":1,"result":{}}'
        IFS= read -r initialized
        case "$initialized" in *initialized*) ;; *) exit 8;; esac
        IFS= read -r query
        case "$query" in *rateLimits*) ;; *) exit 9;; esac
        printf '%s\n' '{"method":"notice","params":{}}'
        printf '%s\n' '{"id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":41,"windowDurationMins":300}}}}'
        while IFS= read -r line; do :; done
        """#)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let result = CodexQuotaQuery.read(executable: executable.path, cancellation: SubscriptionQuotaRequest(), timeout: 5)
        XCTAssertEqual(try result.get().windows.first?.remainingPercent, 59)
    }

    func testCodexTransportHasHardDeadlineOutputLimitAndCancellation() throws {
        let silent = try script("while IFS= read -r line; do :; done")
        defer { try? FileManager.default.removeItem(at: silent.deletingLastPathComponent()) }
        let start = Date()
        assertFailure(CodexQuotaQuery.read(executable: silent.path, cancellation: SubscriptionQuotaRequest(), timeout: 0.1), .timeout)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let cancelled = SubscriptionQuotaRequest()
        cancelled.cancel()
        assertFailure(CodexQuotaQuery.read(executable: silent.path, cancellation: cancelled), .cancelled)
        let duringRead = SubscriptionQuotaRequest()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { duringRead.cancel() }
        assertFailure(CodexQuotaQuery.read(executable: silent.path, cancellation: duringRead, timeout: 2), .cancelled)
        let noisy = try script("while :; do printf '%0500d' 0; done")
        defer { try? FileManager.default.removeItem(at: noisy.deletingLastPathComponent()) }
        assertFailure(CodexQuotaQuery.read(executable: noisy.path, cancellation: SubscriptionQuotaRequest(), timeout: 5), .invalidResponse)
    }

    func testCodexTransportHandlesExitAndSanitizesAuthenticationError() throws {
        let executable = try script(#"""
        IFS= read -r request
        printf '%s\n' '{"id":1,"result":{}}'
        IFS= read -r initialized
        IFS= read -r query
        printf '%s\n' '{"id":2,"error":{"code":-32600,"message":"token has expired; fixture credentials must not reach the UI"}}'
        while IFS= read -r line; do :; done
        """#)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        assertFailure(CodexQuotaQuery.read(executable: executable.path, cancellation: SubscriptionQuotaRequest(), timeout: 5), .signInRequired)
        assertFailure(CodexQuotaQuery.read(executable: "/usr/bin/false", cancellation: SubscriptionQuotaRequest(), timeout: 1), .invalidResponse)
    }

    func testLegacyAccountsMigrateWithoutReadingCredentialsAndRoundTripMetadata() throws {
        let old = Data(#"{"demoMode":false,"glmEnabled":true,"codexEnabled":true,"codexExecutable":"/usr/bin/true"}"#.utf8)
        let value = try JSONDecoder().decode(SubscriptionQuotaPreferences.self, from: old)
        XCTAssertEqual(value.accounts.map(\.id), [SubscriptionAccount.legacyGLMID, SubscriptionAccount.legacyCodexID])
        XCTAssertEqual(value.accounts.map(\.provider), [.glm, .codex])
        XCTAssertFalse(value.accounts[1].codexAuthStored)
        XCTAssertEqual(try JSONDecoder().decode(SubscriptionQuotaPreferences.self, from: JSONEncoder().encode(value)), value)
    }

    func testOptionalAliasesAndDuplicateNamesDoNotChangeAccountIdentity() throws {
        let one = SubscriptionAccount(provider: .glm)
        var two = SubscriptionAccount(provider: .glm, alias: "  工作  ")
        XCTAssertEqual(one.displayName(in: [one, two]), "GLM 账号 1")
        XCTAssertEqual(two.displayName(in: [one, two]), "工作")
        two.alias = " "
        XCTAssertEqual(two.displayName(in: [one, two]), "GLM 账号 2")
        var value = SubscriptionQuotaPreferences()
        value.accounts = [one, one, two]
        let loaded = try JSONDecoder().decode(SubscriptionQuotaPreferences.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(loaded.accounts.map(\.id), [one.id, two.id])
    }

    func testAuthDocumentRejectsAPIKeysMalformedLargeAndMissingFiles() throws {
        XCTAssertEqual(try CodexAuthDocument.validate(authData()), authData())
        for data in [Data(), Data("invalid".utf8), Data(#"{"OPENAI_API_KEY":"fixture"}"#.utf8),
                     Data(#"{"tokens":{"access_token":""}}"#.utf8), Data(repeating: 32, count: CodexAuthDocument.maximumBytes + 1)] {
            XCTAssertThrowsError(try CodexAuthDocument.validate(data))
        }
        XCTAssertThrowsError(try CodexAuthDocument.load(path: "/tmp/notchdeck-missing-\(UUID())/auth.json")) {
            XCTAssertEqual($0 as? SubscriptionQuotaError, .authFileUnavailable)
        }
    }

    func testImportedAuthUsesPrivateHomePreservesSourceAndReturnsRotatedTokens() throws {
        let executable = try script(#"""
        test -n "$CODEX_HOME" || exit 21
        test "$(cd "$CODEX_HOME" && pwd -P)" = "$(pwd -P)" || exit 22
        test "$(stat -f%Lp "$CODEX_HOME")" = 700 || exit 23
        test "$(stat -f%Lp "$CODEX_HOME/auth.json")" = 600 || exit 24
        test -z "$OPENAI_API_KEY" || exit 25
        case "$*" in *'cli_auth_credentials_store="file"'*) ;; *) exit 26;; esac
        printf '%s' "$CODEX_HOME" > "$0.home"
        printf '%s' '{"tokens":{"access_token":"rotated-test-token"}}' > "$CODEX_HOME/auth.json"
        IFS= read -r request
        printf '%s\n' '{"id":1,"result":{}}'
        IFS= read -r initialized
        IFS= read -r query
        printf '%s\n' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":41}}}}'
        while IFS= read -r line; do :; done
        """#)
        let directory = executable.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("account backup.json")
        try authData().write(to: source)
        let response = CodexQuotaQuery.query(CodexQuotaInput(executable: executable.path, auth: .file(source.path)),
                                             cancellation: SubscriptionQuotaRequest(), timeout: 5)
        XCTAssertEqual(try response.quota.get().windows.first?.usedPercent, 41)
        XCTAssertEqual(response.authJSON, authData("rotated-test-token"))
        XCTAssertEqual(try Data(contentsOf: source), authData())
        let privateHome = try String(contentsOfFile: executable.path + ".home", encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateHome))
        try FileManager.default.removeItem(at: source)
        let restored = CodexQuotaQuery.query(CodexQuotaInput(executable: executable.path, auth: .saved(response.authJSON!)),
                                             cancellation: SubscriptionQuotaRequest(), timeout: 5)
        XCTAssertEqual(try restored.quota.get().windows.first?.usedPercent, 41)
    }

    @MainActor
    func testEmptyAndDisabledLifecycleNeverTouchCredentialsOrNetwork() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            module.refresh()
            XCTAssertTrue(module.snapshots.isEmpty)
            module.start()
            module.start()
            XCTAssertTrue(module.snapshots.isEmpty)
            XCTAssertEqual(module.displayedAccounts.filter { $0.provider == .glm }.count, 0)
            XCTAssertEqual(module.displayedAccounts.filter { $0.provider == .codex }.count, 0)
            XCTAssertEqual(secrets.readCount, 0)
            XCTAssertEqual(client.count, 0)
            module.stop()
            XCTAssertTrue(module.snapshots.isEmpty)
        }
    }

    @MainActor
    func testPanelExpansionThrottlesEachAccountFromItsActualQuery() {
        withFixture { settings, secrets, client in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets, now: { now })
            let first = SubscriptionAccount(provider: .glm)
            secrets.keys[first.id] = "test-first-key"
            module.preferences.update { $0.accounts = [first] }
            module.start()
            defer { module.stop() }
            client.glm[0].completion(.failure(.network))
            settle()
            module.panelDidExpand()
            XCTAssertEqual(client.count, 1, "首次查询即使失败也不应在展开面板时立刻重试")

            now.addTimeInterval(30)
            XCTAssertTrue(module.saveGLMAccount(SubscriptionAccount(provider: .glm), key: "test-second-key"))
            client.glm.last?.completion(.success(.fixture(for: .glm)))
            settle()
            now.addTimeInterval(30)
            module.panelDidExpand()
            XCTAssertEqual(client.glm.map(\.key), ["test-first-key", "test-second-key", "test-first-key"])
            client.glm.last?.completion(.success(.fixture(for: .glm)))
            settle()
            module.refresh()
            XCTAssertEqual(client.count, 5, "手动刷新应覆盖所有启用账号")
        }
    }

    @MainActor
    func testMultipleAccountsHaveIndependentQueriesAndBoundedConcurrency() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let glm = [SubscriptionAccount(provider: .glm), SubscriptionAccount(provider: .glm)]
            let codex = [SubscriptionAccount(provider: .codex), SubscriptionAccount(provider: .codex)]
            secrets.keys = [glm[0].id: "test-first-key", glm[1].id: "test-second-key"]
            module.preferences.update { $0.accounts = glm + codex; $0.codexExecutable = "/usr/bin/true" }
            module.start()
            defer { module.stop() }
            XCTAssertEqual(client.glm.map(\.key), ["test-first-key", "test-second-key"])
            XCTAssertEqual(client.codex.count, 1)
            XCTAssertEqual(module.refreshing.count, 4)
            module.refresh()
            XCTAssertEqual(client.count, 3)
            client.glm[0].completion(.success(.fixture(for: .glm)))
            settle()
            XCTAssertEqual(client.codex.count, 2)
            client.glm[1].completion(.failure(.signInRequired))
            client.codex[0].completion(CodexQuotaResult(quota: .success(.fixture(for: .codex))))
            settle()
            XCTAssertNotNil(module.snapshots[glm[0].id])
            XCTAssertNotNil(module.snapshots[codex[0].id])
            XCTAssertEqual(module.errors[glm[1].id], .signInRequired)
            XCTAssertNil(module.errors[codex[0].id])
        }
    }

    @MainActor
    func testAliasesDoNotRestartQueriesAndFailureKeepsOnlyThatAccountsSnapshot() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .codex)
            module.preferences.update { $0.accounts = [account]; $0.codexExecutable = "/usr/bin/true" }
            module.start()
            defer { module.stop() }
            module.preferences.update { $0.accounts[0].alias = "工作" }
            settle()
            XCTAssertEqual(client.count, 1)
            XCTAssertFalse(client.codex[0].request.isCancelled)
            let snapshot = SubscriptionQuotaSnapshot.fixture(for: .codex)
            client.codex[0].completion(CodexQuotaResult(quota: .success(snapshot)))
            settle()
            module.refresh()
            client.codex[1].completion(CodexQuotaResult(quota: .failure(.network)))
            settle()
            XCTAssertEqual(module.snapshots[account.id], snapshot)
            XCTAssertEqual(module.errors[account.id], .network)
            XCTAssertTrue(module.refreshing.isEmpty)
        }
    }

    @MainActor
    func testRemovalDisablingAndStopDiscardLateAccountResults() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let accounts = [SubscriptionAccount(provider: .glm), SubscriptionAccount(provider: .glm)]
            secrets.keys = [accounts[0].id: "test-one", accounts[1].id: "test-two"]
            module.preferences.update { $0.accounts = accounts }
            module.start()
            module.removeAccount(accounts[0].id)
            XCTAssertNil(secrets.keys[accounts[0].id])
            XCTAssertEqual(secrets.keys[accounts[1].id], "test-two")
            module.preferences.update { $0.accounts[0].enabled = false }
            settle()
            XCTAssertTrue(client.glm.allSatisfy { $0.request.isCancelled })
            client.glm.forEach { $0.completion(.success(.fixture(for: .glm))) }
            settle()
            XCTAssertTrue(module.snapshots.isEmpty)
            module.preferences.update { $0.accounts[0].enabled = true }
            settle()
            let current = client.glm.last!
            module.stop()
            current.completion(.success(.fixture(for: .glm)))
            settle()
            XCTAssertTrue(current.request.isCancelled)
            XCTAssertTrue(module.snapshots.isEmpty)
        }
    }

    @MainActor
    func testGLMReplacementOnlyCancelsSelectedAccountAndNeverStoresKeysInPreferences() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            module.start()
            defer { module.stop() }
            let one = SubscriptionAccount(provider: .glm), two = SubscriptionAccount(provider: .glm)
            XCTAssertTrue(module.saveGLMAccount(one, key: "test-only-not-a-real-key"))
            XCTAssertTrue(module.saveGLMAccount(two, key: "test-second-key"))
            settle()
            XCTAssertEqual(client.glm.count, 2)
            XCTAssertTrue(module.saveGLMAccount(one, key: "replacement-test-key"))
            settle()
            XCTAssertEqual(client.glm.count, 3)
            XCTAssertTrue(client.glm[0].request.isCancelled)
            XCTAssertFalse(client.glm[1].request.isCancelled)
            XCTAssertFalse(module.saveGLMAccount(one, key: "invalid\nheader"))
            XCTAssertEqual(secrets.keys[one.id], "replacement-test-key")
        }
    }

    @MainActor
    func testCodexImportValidatesBeforeSavingAndRestoresWithoutSourceFile() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            module.preferences.update { $0.codexExecutable = "/usr/bin/true" }
            module.start()
            let account = SubscriptionAccount(provider: .codex, alias: "工作")
            var saved: Bool?
            module.saveCodexAccount(account, authJSON: String(decoding: authData(), as: UTF8.self)) { saved = $0 }
            XCTAssertTrue(module.verifying)
            XCTAssertTrue(module.preferences.value.accounts.isEmpty)
            XCTAssertTrue(secrets.auth.isEmpty)
            if case .saved(let data) = client.codex[0].input.auth { XCTAssertEqual(data, authData()) }
            else { XCTFail("导入必须验证指定文件") }
            client.codex[0].completion(CodexQuotaResult(quota: .success(.fixture(for: .codex)), authJSON: authData()))
            settle()
            XCTAssertEqual(saved, true)
            XCTAssertEqual(secrets.auth[account.id], authData())
            XCTAssertTrue(module.preferences.value.accounts[0].codexAuthStored)
            module.panelDidExpand()
            XCTAssertEqual(client.codex.count, 1, "验证时已查到额度，立即展开面板不应再启动 CLI")
            module.stop()
            let restored = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            restored.start()
            defer { restored.stop() }
            if case .saved(let data) = client.codex.last!.input.auth { XCTAssertEqual(data, authData()) }
            else { XCTFail("重启后应使用独立保存的登录") }
            XCTAssertEqual(restored.preferences.value.accounts[0].alias, "工作")
        }
    }

    @MainActor
    func testFailedOrCancelledCodexImportDoesNotReplaceSavedAccount() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .codex, alias: "旧账号", codexAuthStored: true)
            secrets.auth[account.id] = authData()
            module.preferences.update { $0.codexExecutable = "/usr/bin/true"; $0.accounts = [account] }
            var replacement = account
            replacement.alias = "新账号"
            var saved: Bool?
            module.saveCodexAccount(replacement, authJSON: String(decoding: authData(), as: UTF8.self)) { saved = $0 }
            client.codex[0].completion(CodexQuotaResult(quota: .failure(.signInRequired), authJSON: authData("invalid-login")))
            settle()
            XCTAssertEqual(saved, false)
            XCTAssertEqual(secrets.auth[account.id], authData())
            XCTAssertEqual(module.preferences.value.accounts, [account])
            module.saveCodexAccount(replacement, authJSON: String(decoding: authData(), as: UTF8.self)) { saved = $0 }
            module.cancelAccountVerification()
            client.codex[1].completion(CodexQuotaResult(quota: .success(.fixture(for: .codex)), authJSON: authData("new-login")))
            settle()
            XCTAssertTrue(client.codex[1].request.isCancelled)
            XCTAssertEqual(secrets.auth[account.id], authData())
            XCTAssertEqual(module.preferences.value.accounts, [account])
        }
    }

    @MainActor
    func testCodexPollingSkipsWritingUnchangedLogin() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .codex, codexAuthStored: true)
            secrets.auth[account.id] = authData()
            module.preferences.update { $0.accounts = [account]; $0.codexExecutable = "/usr/bin/true" }
            module.start()
            defer { module.stop() }
            secrets.failCodexSave = true
            let snapshot = SubscriptionQuotaSnapshot.fixture(for: .codex)
            client.codex[0].completion(CodexQuotaResult(quota: .success(snapshot), authJSON: authData()))
            settle()
            XCTAssertEqual(module.snapshots[account.id], snapshot)
            XCTAssertNil(module.errors[account.id])

            module.refresh()
            client.codex[1].completion(CodexQuotaResult(quota: .success(snapshot), authJSON: authData("rotated-token")))
            settle()
            XCTAssertEqual(module.errors[account.id], .credentialStorage, "真正轮换后写入失败仍需上报")
        }
    }

    @MainActor
    func testRefreshedCodexLoginIsPersistedEvenWhenQuotaFailsAndNeverFallsBackToCurrentLogin() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .codex, codexAuthStored: true)
            secrets.auth[account.id] = authData()
            module.preferences.update { $0.accounts = [account]; $0.codexExecutable = "/usr/bin/true" }
            module.start()
            defer { module.stop() }
            client.codex[0].completion(CodexQuotaResult(quota: .failure(.network), authJSON: authData("rotated-token")))
            settle()
            XCTAssertEqual(secrets.auth[account.id], authData("rotated-token"))
            module.refresh()
            if case .saved(let data) = client.codex[1].input.auth { XCTAssertEqual(data, authData("rotated-token")) }
            else { XCTFail("不得回退到本机当前登录") }
            module.stop()
            secrets.auth.removeAll()
            module.start()
            settle()
            XCTAssertEqual(module.errors[account.id], .signInRequired)
            XCTAssertEqual(client.codex.count, 2)
        }
    }

    @MainActor
    func testDisablingAccountCancelsQueriesAndRejectsStaleCredentials() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let account = SubscriptionAccount(provider: .codex, codexAuthStored: true)
            secrets.auth[account.id] = authData()
            module.preferences.update { $0.accounts = [account]; $0.codexExecutable = "/usr/bin/true" }
            module.start()
            defer { module.stop() }
            module.preferences.update { $0.accounts[0].enabled = false }
            settle()
            client.codex[0].completion(CodexQuotaResult(quota: .success(.fixture(for: .codex)), authJSON: authData("stale-token")))
            settle()
            XCTAssertTrue(client.codex[0].request.isCancelled)
            XCTAssertTrue(module.snapshots.isEmpty)
            XCTAssertEqual(secrets.auth[account.id], authData())
        }
    }

    @MainActor
    func testTwoImportedCodexAccountsStayIndependentAcrossCLIChanges() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            module.preferences.update { $0.codexExecutable = "/usr/bin/true" }
            let accounts = [SubscriptionAccount(provider: .codex, alias: "相同别名"), SubscriptionAccount(provider: .codex, alias: "相同别名")]
            for (index, account) in accounts.enumerated() {
                module.saveCodexAccount(account, authJSON: String(decoding: authData(), as: UTF8.self)) { XCTAssertTrue($0) }
                client.codex[index].completion(CodexQuotaResult(quota: .success(.fixture(for: .codex)), authJSON: authData("account-\(index)-test-token")))
                settle()
            }
            module.start()
            defer { module.stop() }
            XCTAssertEqual(client.codex.count, 4)
            module.preferences.update { $0.codexExecutable = "/usr/bin/false" }
            settle()
            XCTAssertEqual(client.codex.count, 6)
            XCTAssertTrue(client.codex[2].request.isCancelled)
            XCTAssertTrue(client.codex[3].request.isCancelled)
            for (index, pending) in client.codex.suffix(2).enumerated() {
                if case .saved(let data) = pending.input.auth { XCTAssertEqual(data, authData("account-\(index)-test-token")) }
                else { XCTFail("CLI 路径改变不得改变已保存的账号登录") }
            }
            XCTAssertEqual(module.preferences.value.accounts.map(\.id), accounts.map(\.id))
            XCTAssertEqual(secrets.auth.count, 2)
        }
    }

    @MainActor
    func testCodexStorageSaveFailureDoesNotReportSuccessfulImport() {
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            module.preferences.update { $0.codexExecutable = "/usr/bin/true" }
            secrets.failCodexSave = true
            var saved: Bool?
            module.saveCodexAccount(SubscriptionAccount(provider: .codex), authJSON: String(decoding: authData(), as: UTF8.self)) { saved = $0 }
            client.codex[0].completion(CodexQuotaResult(quota: .success(.fixture(for: .codex)), authJSON: authData()))
            settle()
            XCTAssertEqual(saved, false)
            XCTAssertTrue(module.preferences.value.accounts.isEmpty)
            XCTAssertTrue(secrets.auth.isEmpty)
            XCTAssertFalse(module.verifying)
            XCTAssertNotNil(module.settingsMessage)
        }
    }

    private func authData(_ token: String = "synthetic-test-token") -> Data {
        Data("{\"tokens\":{\"access_token\":\"\(token)\"}}".utf8)
    }

    private func script(_ body: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notchdeck-quota-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("codex-fixture")
        try ("#!/bin/sh\n" + body + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    func testNotificationPreferenceMigrationAndThresholdBounds() throws {
        for (raw, expected) in [("{}", 100), (#"{"demoMode":true,"notificationThreshold":150}"#, 100), (#"{"notificationThreshold":0}"#, 1)] {
            let value = try JSONDecoder().decode(SubscriptionQuotaPreferences.self, from: Data(raw.utf8))
            XCTAssertFalse(value.notificationsEnabled)
            XCTAssertEqual(value.notificationThreshold, expected)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(value), as: UTF8.self).contains("demoMode"))
        }
    }

    @MainActor
    func testQuotaNotificationsUseSharedChannelAndDeduplicateSuccessfulSamples() {
        withFixture { settings, secrets, client in
            let notifications = QuotaTestNotifications()
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets, notifications: notifications)
            let accounts = [SubscriptionAccount(provider: .glm, alias: "个人"), SubscriptionAccount(provider: .glm, alias: "工作")]
            accounts.forEach { secrets.keys[$0.id] = "test-only-not-a-real-key" }
            module.preferences.update { $0.accounts = accounts }
            module.start()
            defer { module.stop() }
            let reset = Date().addingTimeInterval(3600)
            func snapshot(_ value: Double, _ cycle: Date? = nil) -> SubscriptionQuotaSnapshot {
                .init(plan: nil, windows: [.init(id: "weekly", title: "每周", usedPercent: value, resetsAt: cycle ?? reset)], fetchedAt: Date())
            }
            client.glm.forEach { $0.completion(.success(snapshot(100))) }
            settle()
            XCTAssertTrue(notifications.messages.isEmpty)
            module.preferences.update { $0.notificationsEnabled = true }
            settle()
            XCTAssertEqual(notifications.messages.count, 2)
            XCTAssertTrue(notifications.messages[0].body.contains("100%"))
            module.refresh()
            client.glm.suffix(2).forEach { $0.completion(.success(snapshot(105))) }
            settle()
            XCTAssertEqual(notifications.messages.count, 2)
            module.preferences.update { $0.notificationThreshold = 80 }
            settle()
            XCTAssertEqual(notifications.messages.count, 4)
            notifications.delivered = false
            module.refresh()
            client.glm.suffix(2).forEach { $0.completion(.success(snapshot(90, reset.addingTimeInterval(3600)))) }
            settle()
            XCTAssertEqual(notifications.messages.count, 6)
            notifications.delivered = true
            module.refresh()
            client.glm.suffix(2).forEach { $0.completion(.success(snapshot(90, reset.addingTimeInterval(3600)))) }
            settle()
            XCTAssertEqual(notifications.messages.count, 8)
            module.refresh()
            client.glm.suffix(2).forEach { $0.completion(.failure(.network)) }
            settle()
            XCTAssertEqual(notifications.messages.count, 8)
            module.stop()
            module.refresh()
            XCTAssertEqual(notifications.messages.count, 8)
        }
    }

    func testGLMRingLayersFollowPeriodsRegardlessOfResponseOrder() {
        let windows: [SubscriptionQuotaWindow] = [
            .init(id: "tool", title: "工具调用", usedPercent: 100, resetsAt: nil),
            .init(id: "unknown", title: "编码额度", usedPercent: 105, resetsAt: nil),
            .init(id: "weekly", title: "每周", usedPercent: 42, resetsAt: nil),
            .init(id: "short", title: "5 小时", usedPercent: 0, resetsAt: nil),
        ]
        let ordered = SubscriptionQuotaView.orderedGLMWindows(windows)
        XCTAssertEqual(ordered.map(\.id), ["short", "weekly", "tool", "unknown"])
        XCTAssertEqual(SubscriptionQuotaView.orderedGLMWindows(windows.reversed()), ordered)
        XCTAssertEqual(ordered.map(\.usedPercent), [0, 42, 100, 105])
        XCTAssertEqual(SubscriptionQuotaView.orderedGLMWindows([]), [])
    }

    func testQuotaFilterGroupsServicesAndRecoversAfterDisablingOne() {
        let accounts = [SubscriptionAccount(id: "c1", provider: .codex),
                        SubscriptionAccount(id: "m1", provider: .minimaxCN),
                        SubscriptionAccount(id: "c2", provider: .codex)]
        let providers = SubscriptionQuotaView.providers(in: accounts)
        XCTAssertEqual(providers, [.codex, .minimaxCN])
        func ids(_ filter: SubscriptionProvider?) -> [String] {
            SubscriptionQuotaView.accountRows(accounts, selected: filter).flatMap { $0.map(\.id) }
        }
        XCTAssertEqual(ids(nil), ["c1", "c2", "m1"])
        XCTAssertEqual(ids(.codex), ["c1", "c2"])
        XCTAssertEqual(ids(.glm), ids(nil))
    }

    func testQuotaLabelsDisambiguateAliasesAndKeepSettingsNumbers() {
        let accounts = [SubscriptionAccount(provider: .glm, alias: " 工作 ", enabled: false),
                        SubscriptionAccount(provider: .glm),
                        SubscriptionAccount(provider: .glm, alias: "工作"),
                        SubscriptionAccount(provider: .codex, alias: "工作")]
        XCTAssertEqual(accounts.map { $0.displayName(in: accounts, showsProvider: false) },
                       ["工作 · 1", "账号 2", "工作 · 3", "工作"])
        XCTAssertEqual(accounts[1].displayName(in: accounts), "GLM 账号 2")
    }

    func testAccountRowsPairOnlySameProvidersAndKeepOddAccounts() {
        let accounts = [SubscriptionAccount(id: "c1", provider: .codex),
                        SubscriptionAccount(id: "g1", provider: .glm),
                        SubscriptionAccount(id: "c2", provider: .codex),
                        SubscriptionAccount(id: "g2", provider: .glm),
                        SubscriptionAccount(id: "g3", provider: .glm)]
        XCTAssertEqual(SubscriptionQuotaView.accountRows(accounts).map { $0.map(\.id) },
                       [["c1", "c2"], ["g1", "g2"], ["g3"]])
        XCTAssertTrue(SubscriptionQuotaView.accountRows([]).isEmpty)
    }

    @MainActor
    func testRenderSubscriptionViewsWhenRequested() throws {
        guard let directory = ProcessInfo.processInfo.environment["NOTCHDECK_RENDER_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        withFixture { settings, secrets, client in
            let module = SubscriptionQuotaModule(settings: settings, clients: client.clients, secrets: secrets)
            let accounts = [SubscriptionAccount(provider: .glm, alias: "个人订阅"),
                            SubscriptionAccount(provider: .minimaxCN, alias: "M Plan"),
                            SubscriptionAccount(provider: .glm, alias: "工作订阅")]
            accounts.forEach { secrets.keys[$0.id] = "test-only-not-a-real-key" }
            accounts.filter { $0.provider == .minimaxCN }.forEach { secrets.minimaxKeys[$0.id] = "test-only-not-a-real-key" }
            module.preferences.update { $0.accounts = accounts }
            module.start()
            defer { module.stop() }
            let snapshot = SubscriptionQuotaSnapshot(plan: "Pro", windows: [
                .init(id: "short", title: "5 小时", usedPercent: 100,
                      resetsAt: Date().addingTimeInterval(3600)),
                .init(id: "weekly", title: "每周", usedPercent: 38,
                      resetsAt: Date().addingTimeInterval(2 * 86_400 + 3 * 3600)),
                .init(id: "extra", title: "工具调用", usedPercent: 0, resetsAt: Date().addingTimeInterval(-60)),
            ], fetchedAt: Date())
            let minimaxSnapshot = SubscriptionQuotaSnapshot(plan: "M Plan Plus", windows: [
                .init(id: "interval", title: "5 小时", usedPercent: 72,
                      resetsAt: Date().addingTimeInterval(2 * 3600 + 12 * 60)),
                .init(id: "weekly", title: "每周", usedPercent: 19,
                      resetsAt: Date().addingTimeInterval(3 * 86_400 + 5 * 3600)),
            ], fetchedAt: Date())
            client.glm.first?.completion(.success(snapshot))
            client.glm.last?.completion(.success(.init(plan: "Pro", windows: [
                .init(id: "weekly", title: "每周", usedPercent: 106, resetsAt: Date().addingTimeInterval(184620)),
                .init(id: "short", title: "5 小时", usedPercent: 24, resetsAt: Date().addingTimeInterval(7500)),
                .init(id: "extra", title: "工具调用", usedPercent: 46, resetsAt: nil)
            ], fetchedAt: Date())))
            client.minimax.forEach { $0.completion(.success(minimaxSnapshot)) }
            settle()
            for dark in [false, true] {
                for mode in ["cards", "rings", "rings-narrow", "compact", "compact-narrow", "settings"] {
                    let renderWidth: CGFloat = mode.hasSuffix("-narrow") ? 360 : 480
                    // 设置页随 Section 增多变长，渲染帧取最高视图的完整高度。
                    let renderHeight: CGFloat = mode == "settings" ? 880 : 580
                    let view: AnyView = mode == "settings" ?
                        AnyView(Form { SubscriptionQuotaSettingsView(module: module, preferences: module.preferences) }.formStyle(.grouped)) :
                        AnyView(SubscriptionQuotaView(module: module, preferences: module.preferences)
                            .environment(\.modulePresentation, .init(placement: .tab, displayModeID: mode.replacingOccurrences(of: "-narrow", with: ""))))
                    let host = NSHostingView(rootView: view.padding(16).frame(width: renderWidth, height: renderHeight, alignment: .topLeading)
                        .background(dark ? Color.black : Color.white).environment(\.colorScheme, dark ? .dark : .light))
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: renderWidth, height: renderHeight), styleMask: [.borderless], backing: .buffered, defer: false)
                    window.contentView = host
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    // 屏幕外呈现窗口，让 onAppear 与有限动画完成后再缓存，避免截到初始透明帧。
                    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                    window.orderFront(nil)
                    let rendered = expectation(description: "等待入场动画完成")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { rendered.fulfill() }
                    wait(for: [rendered], timeout: 2)
                    host.layoutSubtreeIfNeeded()
                    defer { window.orderOut(nil) }
                    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { XCTFail("无法渲染"); continue }
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let path = directory + "/subscriptions-" + mode + (dark ? "-dark.png" : "-light.png")
                    do { try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
                    catch { XCTFail("截图写入失败：\(error)") }
                }
            }
        }
    }

    private func assertFailure(_ result: Result<SubscriptionQuotaSnapshot, SubscriptionQuotaError>, _ expected: SubscriptionQuotaError,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = result else { return XCTFail("预期查询失败", file: file, line: line) }
        XCTAssertEqual(error, expected, file: file, line: line)
    }

    @MainActor
    private func withFixture(_ test: (SettingsStore, QuotaTestSecrets, QuotaTestClient) -> Void) {
        let suite = "com.notchdeck.quotas.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        test(SettingsStore(defaults: defaults), QuotaTestSecrets(), QuotaTestClient())
        let saved = defaults.data(forKey: "modules.preferences.subscriptions") ?? Data()
        for secret in ["test-only-not-a-real-key", "replacement-test-key", "synthetic-test-token", "rotated-token",
                       "sk-cp-subscription-key", "sk-api-paygo-key"] {
            XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(secret))
        }
    }

    @MainActor
    private func settle() {
        let ready = expectation(description: "主队列完成配置与查询回调")
        DispatchQueue.main.async { DispatchQueue.main.async { DispatchQueue.main.async { DispatchQueue.main.async { ready.fulfill() } } } }
        wait(for: [ready], timeout: 1)
    }
}

// 订阅额度的测试替身（不局限于本文件）：实机截图 `PanelLiveCaptureTests` 也用它们给面板喂样例账号。
final class QuotaTestSecrets: SubscriptionSecretStore {
    var keys: [String: String] = [:]
    var minimaxKeys: [String: String] = [:]
    var auth: [String: Data] = [:]
    var readCount = 0
    var failCodexSave = false
    func readGLMKey(accountID: String) throws -> String? { readCount += 1; return keys[accountID] }
    func saveGLMKey(_ key: String, accountID: String) throws { keys[accountID] = key }
    func removeGLMKey(accountID: String) throws { keys.removeValue(forKey: accountID) }
    func readCodexAuth(accountID: String) throws -> Data? { readCount += 1; return auth[accountID] }
    func saveCodexAuth(_ data: Data, accountID: String) throws {
        if failCodexSave { throw SubscriptionQuotaError.credentialStorage }
        auth[accountID] = data
    }
    func removeCodexAuth(accountID: String) throws { auth.removeValue(forKey: accountID) }
    func readMiniMaxKey(accountID: String) throws -> String? { readCount += 1; return minimaxKeys[accountID] }
    func saveMiniMaxKey(_ key: String, accountID: String) throws { minimaxKeys[accountID] = key }
    func removeMiniMaxKey(accountID: String) throws { minimaxKeys.removeValue(forKey: accountID) }
}

final class QuotaTestClient {
    struct GLM { let key: String; let adapter: GLMAdapterConfiguration?; let request: SubscriptionQuotaRequest; let completion: SubscriptionQuotaCompletion }
    struct Codex { let input: CodexQuotaInput; let request: SubscriptionQuotaRequest; let completion: CodexQuotaCompletion }
    struct MiniMax { let key: String; let request: SubscriptionQuotaRequest; let completion: SubscriptionQuotaCompletion }
    var glm: [GLM] = []
    var codex: [Codex] = []
    var minimax: [MiniMax] = []
    var count: Int { glm.count + codex.count + minimax.count }
    var clients: SubscriptionQuotaClients {
        SubscriptionQuotaClients(glm: { key, adapter, completion in
            let request = SubscriptionQuotaRequest()
            self.glm.append(GLM(key: key, adapter: adapter, request: request, completion: completion))
            return request
        }, codex: { input, completion in
            let request = SubscriptionQuotaRequest()
            self.codex.append(Codex(input: input, request: request, completion: completion))
            return request
        }, minimax: { key, completion in
            let request = SubscriptionQuotaRequest()
            self.minimax.append(MiniMax(key: key, request: request, completion: completion))
            return request
        })
    }
}

private final class QuotaURLProtocol: URLProtocol {
    static var response: ((URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let response = Self.response, let url = request.url else { return }
        let (status, body) = response(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension SubscriptionQuotaSnapshot {
    static func fixture(for provider: SubscriptionProvider, now: Date = Date()) -> Self {
        let plan: String
        switch provider {
        case .glm: plan = "Pro · 示例"
        case .codex: plan = "Plus · 示例"
        case .minimaxCN: plan = "M Plan · 示例"
        }
        return Self(plan: plan, windows: [
            SubscriptionQuotaWindow(id: "short", title: "5 小时", usedPercent: provider == .glm ? 32 : 68,
                resetsAt: now.addingTimeInterval(2 * 3600 + 40 * 60)),
            SubscriptionQuotaWindow(id: "weekly", title: "每周", usedPercent: provider == .glm ? 57 : 24,
                resetsAt: now.addingTimeInterval(3 * 86400 + 3600)),
        ], fetchedAt: now)
    }
}

final class QuotaTestNotifications: AppNotificationSending {
    var messages: [AppNotification] = []
    var delivered = true
    func send(_ notification: AppNotification, completion: @escaping (Bool) -> Void) {
        messages.append(notification)
        completion(delivered)
    }
}
