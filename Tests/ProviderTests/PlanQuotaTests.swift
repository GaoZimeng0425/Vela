import Foundation
import Testing
@testable import Provider

@Suite("Coding Plan 的额度", .timeLimit(.minutes(5)))
struct PlanQuotaTests {
    private func fetch(_ body: String, from address: String = "https://open.bigmodel.cn/api/coding/paas/v4") async throws -> PlanQuota? {
        try await PlanQuota.fetch(endpoint: ModelEndpoint.parse(address).get(), apiKey: "sk-quota") { request in
            #expect(request.url?.absoluteString == "https://open.bigmodel.cn/api/monitor/usage/quota/limit")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-quota")
            return (Data(body.utf8), 200)
        }
    }

    @Test("旧版套餐只有 5 小时一个窗口;联网工具的月额度另算(2027-01-01 真实返回的样子)")
    func legacyPlan() async throws {
        let quota = try await fetch("""
        {"code":200,"msg":"操作成功","success":true,"data":{"level":"pro","limits":[
          {"type":"TIME_LIMIT","unit":5,"number":1,"usage":1000,"currentValue":334,"percentage":33,"nextResetTime":1801101113981},
          {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":50,"nextResetTime":1798790424000}]}}
        """)
        #expect(quota == PlanQuota(windows: [
            .init(span: .fiveHours, usedPercent: 50, resetsAt: Date(timeIntervalSince1970: 1_798_790_424)),
        ], tools: .init(used: 334, limit: 1_000, resetsAt: Date(timeIntervalSince1970: 1_801_101_113.981)), level: "pro"))
    }

    @Test("积分套餐有两个窗口;还没开始用的没有重置时间")
    func creditPlan() async throws {
        let quota = try await fetch("""
        {"code":200,"success":true,"data":{"limits":[
          {"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":100,"nextResetTime":1798790424000},
          {"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":0}]}}
        """)
        #expect(quota?.windows.map(\.span) == [.fiveHours, .week])
        #expect(quota?.windows.map(\.isUsedUp) == [false, true])
        #expect(quota?.windows.first?.resetsAt == nil)
    }

    @Test("出错、没有套餐、空的都算查不到,不当成用了 0%", arguments: [
        #"{"code":1001,"msg":"无法进行身份验证","success":false}"#, #"{"code":500,"msg":"当前用户不存在coding plan","success":false}"#,
        #"{"code":200,"success":true,"data":{}}"#, "<html>",
    ])
    func unavailable(body: String) async throws {
        #expect(try await fetch(body) == nil)
    }

    @Test("不是 Coding Plan 的接口不发请求", arguments: ["https://open.bigmodel.cn/api/paas/v4", "https://api.example.com/api/coding/paas/v4"])
    func otherEndpoints(address: String) async throws {
        let quota = try await PlanQuota.fetch(endpoint: ModelEndpoint.parse(address).get(), apiKey: "k") { _ in
            Issue.record("不该发请求")
            throw URLError(.badURL)
        }
        #expect(quota == nil)
    }
}
