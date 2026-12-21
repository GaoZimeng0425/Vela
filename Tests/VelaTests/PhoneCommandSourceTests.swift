import Foundation
import AgentCore
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import Session
import TestWaits
import Testing
@testable import Vela

/// 手机端命令的数据源(ADR-0036 第 6 节第 7 步):主 Agent 四个命令的结果枚举换算、旧对话的四个字段、
/// 权限档与思考强度的换算(与 Mac 同一份)、skill 候选的三态与只读一趟;装配(`PhoneCommandSource.wired`)
/// 返回的服务清单。命令入口用假闭包(运行器在装配测试里给真的)
@MainActor
@Suite("PhoneCommandSource", .timeLimit(.minutes(1)))
struct PhoneCommandSourceTests {

    // MARK: - 造件

    /// 读的次数(@Sendable 闭包里加,锁保护)
    final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// 命令入口的假件:各结局可摆,调用记下
    @MainActor
    final class FakeCommands {
        var startOverOutcome: MainAgentRunner.StartOverOutcome = .done
        var resumeOutcome: MainAgentRunner.ResumeOutcome = .done
        var compactOutcome: MainAgentRunner.CompactOutcome = .done
        var resumables: [ResumableConversation] = []
        var summary = "已重新加载"
        private(set) var resumeIDs: [String] = []
        private(set) var efforts: [String] = []

        func startOver() async -> MainAgentRunner.StartOverOutcome { startOverOutcome }
        func resume(_ id: String) async -> MainAgentRunner.ResumeOutcome {
            resumeIDs.append(id)
            return resumeOutcome
        }
        func compact() async -> MainAgentRunner.CompactOutcome { compactOutcome }
        func resumableConversations() async -> [ResumableConversation] { resumables }
        func reload() async -> String { summary }
        func setEffort(_ level: String) { efforts.append(level) }
    }

    @MainActor
    final class Rig {
        let fake = FakeCommands()
        let permissions = PermissionState()
        let gate = Latch()
        let reads = ReadCounter()
        let source: PhoneCommandSource

        init(loaded: SkillLibrary.Loaded? = nil) {
            let fake = self.fake
            let gate = self.gate
            let counted = self.reads
            let result = loaded ?? SkillLibrary.Loaded(skills: [
                Skill(name: "daily-report", description: "写日报", body: "做法", file: URL(fileURLWithPath: "/tmp/daily-report.md")),
            ])
            source = PhoneCommandSource(
                startOver: { await fake.startOver() },
                resume: { await fake.resume($0) },
                compact: { await fake.compact() },
                resumableConversations: { await fake.resumableConversations() },
                reload: { await fake.reload() },
                permissions: permissions,
                loadSkills: {
                    counted.increment()
                    await gate.waitIgnoringCancellation()  // 让测试控制「还在读」
                    return result
                },
                setEffort: { fake.setEffort($0) })
        }
    }

    /// 等读的这一趟真的跑起来(触发后马上等,别让后面的断言赶在计数之前)
    private func waitReads(_ rig: Rig, atLeast count: Int) async -> Bool {
        await TestWaits.untilOnMain { rig.reads.value >= count }
    }

    // MARK: - 结果枚举换算

    @Test("重新开始的三种结局换算;切回的四种;压缩的五种(失败带原因)")
    func outcomeConversion() async throws {
        let rig = Rig()

        for outcome in [MainAgentRunner.StartOverOutcome.done, .busy, .notSaved] {
            rig.fake.startOverOutcome = outcome
            let remote = await rig.source.startOver()
            switch (outcome, remote) {
            case (.done, .done), (.busy, .busy), (.notSaved, .notSaved):
                break
            default:
                Issue.record("重新开始的结局对不上:\(outcome) → \(remote)")
            }
        }

        for outcome in [MainAgentRunner.ResumeOutcome.done, .busy, .notFound, .notSaved] {
            rig.fake.resumeOutcome = outcome
            let remote = await rig.source.resume(id: "20261219-140300-aaaaaa")
            switch (outcome, remote) {
            case (.done, .done), (.busy, .busy), (.notFound, .notFound), (.notSaved, .notSaved):
                break
            default:
                Issue.record("切回的结局对不上:\(outcome) → \(remote)")
            }
        }
        #expect(rig.fake.resumeIDs == Array(repeating: "20261219-140300-aaaaaa", count: 4))

        let compactCases: [(MainAgentRunner.CompactOutcome, RemoteCompactOutcome)] = [
            (.done, .done), (.nothingToCompact, .nothingToCompact), (.cancelled, .cancelled),
            (.busy, .busy), (.failed("检查点不比被压的原文小"), .failed("检查点不比被压的原文小")),
        ]
        for (outcome, expected) in compactCases {
            rig.fake.compactOutcome = outcome
            #expect(await rig.source.compact() == expected)
        }
    }

    // MARK: - 旧对话候选

    @Test("能切回的旧对话折成契约的消息:四个字段都在,先后次序照传进来的")
    func resumableConversationFields() async throws {
        let rig = Rig()
        let late = Date(timeIntervalSince1970: 1_800_000_000)
        let earlier = late.addingTimeInterval(-86_400)
        rig.fake.resumables = [
            ResumableConversation(id: "20261219-140300-aaaaaa", lastAt: late, firstSaid: "第一句\n第二行", messageCount: 7),
            ResumableConversation(id: "20261201-090000-bbbbbb", lastAt: earlier, firstSaid: nil, messageCount: 2),
        ]

        let list = await rig.source.listResumable()
        #expect(list.map(\.id) == ["20261219-140300-aaaaaa", "20261201-090000-bbbbbb"])  // 最近用过的在前(运行器排好的,原样)
        let first = list[0]
        #expect(first.lastAtMs == Int64((late.timeIntervalSince1970 * 1000).rounded()))
        #expect(first.timeLabel == MainAgentRunner.resumeTime(late))  // 时刻文案用 Mac 写好的同一份
        #expect(first.firstSaid == "第一句\n第二行")  // 原话原样给(可多行,显示取第一行是手机的事)
        #expect(first.messageCount == 7)
        #expect(list[1].firstSaid.isEmpty)  // 没有用户的话 = 空
        #expect(list[1].messageCount == 2)
    }

    // MARK: - 重读

    @Test("重读配置:摘要原样回")
    func reloadEchoesSummary() async throws {
        let rig = Rig()
        rig.fake.summary = "已重新加载:skill 3 个、MCP 2 个"
        #expect(await rig.source.reload() == "已重新加载:skill 3 个、MCP 2 个")
    }

    // MARK: - 权限档与思考强度

    @Test("切权限档:契约的取值换算成 Mac 的再写,三档全对(换算与 Mac 下发共用一份)")
    func setPermissionMode() async throws {
        let rig = Rig()
        #expect(rig.permissions.mode == .standard)  // 启动即「标准」
        for (proto, mac) in [(Vela_Remote_V1_PermissionMode.autoApprove, PermissionMode.autoApprove),
                             (.readOnly, PermissionMode.readOnly),
                             (.standard, PermissionMode.standard)] {
            await rig.source.setPermissionMode(proto)
            #expect(rig.permissions.mode == mac)
        }
        // 换算本身与 Mac 下发同一份:三档来回一致
        for mode in PermissionMode.allCases {
            #expect(PhoneOptionMapping.mac(PhoneOptionMapping.proto(mode)) == mode)
        }
    }

    @Test("切思考强度:契约的取值换算成 low | high | max 再写,与设置页同一个键")
    func setEffort() async throws {
        let rig = Rig()
        for (proto, level) in [(Vela_Remote_V1_Effort.low, "low"), (.high, "high"), (.max, "max")] {
            await rig.source.setEffort(proto)
            #expect(PhoneOptionMapping.mac(proto) == level)
        }
        #expect(rig.fake.efforts == ["low", "high", "max"])
        #expect(PhoneOptionMapping.proto("high") == .high && PhoneOptionMapping.proto("max") == .max)
        #expect(PhoneOptionMapping.proto("low") == .low)
        for effort in [Vela_Remote_V1_Effort.low, .high, .max] {
            #expect(PhoneOptionMapping.proto(PhoneOptionMapping.mac(effort)) == effort)
        }
    }

    // MARK: - skill 候选

    @Test("ListSkills 三态:第一次还在读(true、候选空);读完有候选;读完确实没有")
    func listSkillsThreeStates() async throws {
        let rig = Rig()
        // 还在读:触发第一次读,答「还在读」
        let loading = await rig.source.listSkills()
        #expect(loading.loading && loading.candidates.isEmpty)
        #expect(await waitReads(rig, atLeast: 1))
        rig.gate.open()

        // 读完:候选换算成契约的消息(名字与一行说明)
        #expect(await TestWaits.untilOnMain { rig.source.skillsLoaded })
        let loaded = await rig.source.listSkills()
        #expect(!loaded.loading)
        #expect(loaded.candidates.map(\.name) == ["daily-report"])
        #expect(loaded.candidates.map(\.description_p) == ["写日报"])

        // 读完确实没有:空表不算「还在读」
        let empty = Rig(loaded: SkillLibrary.Loaded())
        _ = await empty.source.listSkills()
        empty.gate.open()
        #expect(await TestWaits.untilOnMain { empty.source.skillsLoaded })
        let none = await empty.source.listSkills()
        #expect(!none.loading && none.candidates.isEmpty)
    }

    @Test("还在读时不另起一趟:几次调用只有一次读;读完再用缓存不再读;/reload 作废候选,下次现读")
    func singleLoadWhilePending() async throws {
        let rig = Rig()
        _ = await rig.source.listSkills()
        #expect(await waitReads(rig, atLeast: 1))  // 这一趟真的在读了
        _ = await rig.source.listSkills()
        _ = await rig.source.listSkills()

        rig.gate.open()
        #expect(await TestWaits.untilOnMain { rig.source.skillsLoaded })
        let listing = await rig.source.listSkills()
        #expect(!listing.loading)
        #expect(rig.reads.value == 1)  // 全程只有最初那一趟:开着门之后若另起过一趟,这里就是 2

        // /reload 在 Mac 上连 skill 一起重扫:候选作废,下一次现读(答「还在读」,读完了换上新的)
        _ = await rig.source.reload()
        #expect(!rig.source.skillsLoaded)
        let after = await rig.source.listSkills()
        #expect(after.loading && after.candidates.isEmpty)
        rig.gate.open()
        #expect(await waitReads(rig, atLeast: 2))
        #expect(await TestWaits.untilOnMain { rig.source.skillsLoaded })
        #expect(!(await rig.source.listSkills()).loading)
    }

    // MARK: - 装配

    @Test("装配:服务清单里是同一个命令服务实例,命令接的是注入的运行器与闭包")
    func wiring() async throws {
        let panel = AgentCommandsTests.Panel()
        let main = MainAgentRunner(model: WorkerAgentPoolTests.Model([WorkerAgentPoolTests.say("好")]),
                                   tools: WorkerAgentPoolTests.Tools(), status: panel)
        let permissions = PermissionState()
        let wired = PhoneCommandSource.wired(
            main: main, permissions: permissions,
            reload: { "已重新加载" },
            loadSkills: { SkillLibrary.Loaded() },
            setEffort: { _ in })
        let first = wired.services()
        let second = wired.services()
        #expect(first.count == 1 && second.count == 1)
        #expect(try #require(first.first as? RemoteCommandService) === wired.service)
        #expect(second.first as? RemoteCommandService === wired.service)  // 每次起服务端算一遍,拿到的都是同一份
        #expect(first.first is any RegistrableRPCService)
        #expect(first.first is Vela_Remote_V1_CommandService.SimpleServiceProtocol)

        // 运行器与权限档接在同一个实例上:空闲的运行器重新开始做成,切权限档落在注入的那份上
        let outcome = await wired.source.startOver()
        #expect(outcome == .done)
        await wired.source.setPermissionMode(.readOnly)
        #expect(permissions.mode == .readOnly)
        #expect(await wired.source.reload() == "已重新加载")
    }

    @Test("装配:思考强度的缺省写入口与设置页同一个键(写了要还原,别脏了别的测试)")
    func wiredDefaultEffortWrite() async throws {
        let panel = AgentCommandsTests.Panel()
        let main = MainAgentRunner(model: WorkerAgentPoolTests.Model([WorkerAgentPoolTests.say("好")]),
                                   tools: WorkerAgentPoolTests.Tools(), status: panel)
        let wired = PhoneCommandSource.wired(
            main: main, permissions: PermissionState(),
            reload: { "" }, loadSkills: { SkillLibrary.Loaded() })
        let before = UserDefaults.standard.string(forKey: ModelPreferences.effortKey)
        await wired.source.setEffort(.high)
        #expect(UserDefaults.standard.string(forKey: ModelPreferences.effortKey) == "high")
        UserDefaults.standard.set(before, forKey: ModelPreferences.effortKey)  // 还原
    }
}
