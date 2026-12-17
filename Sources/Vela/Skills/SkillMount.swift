import Foundation
import Session

/// 组装根里 skill 这一路的接线(ADR-0016 第 3 条):每件任务开工时现读 ~/.vela/skills,把 agent 引用的几篇拼成一段进系统提示词
/// (改了下一件任务就生效,所以不设监视器)。读不出的 skill、agent 引用了却没加载成的,记日志并提示,同一批问题只报一次
final class SkillMount: @unchecked Sendable {
    private let directory: URL
    private let notice: @Sendable (String) -> Void
    private let lock = NSLock()
    /// 上次报过的问题(同一批不重复报)
    private var reported: [String] = []

    /// `notice`:一条给人看的说明(有 skill 文件读不出时调)
    init(directory: URL, notice: @escaping @Sendable (String) -> Void) {
        self.directory = directory
        self.notice = notice
    }

    /// 主 Agent 用同一个目录(ADR-0030)
    var mainAgent: MainAgentSkills { MainAgentSkills(directory: directory) }

    /// `names`:agent 配置里引用的 skill 名。没引用就直接回空,不读目录
    func prompt(named names: [String]) async -> String {
        guard !names.isEmpty else { return "" }
        let loaded = SkillLibrary.load(from: directory)
        // 文件本身有问题的,与 agent 引用了却没加载成的(目录里没有、文件坏了),一起报
        let missing = names.filter { loaded.skill(named: $0) == nil }.map { loaded.problem(for: $0) ?? "\($0):目录里没有" }
        report(loaded.problems + missing)
        return SkillLibrary.promptSection(named: names, from: loaded)
    }

    private func report(_ problems: [String]) {
        let fresh: Bool = lock.withLock {
            defer { reported = problems }
            return !problems.isEmpty && reported != problems
        }
        guard fresh else { return }
        problems.forEach { DebugLog.write("Skill 没加载成:\($0)") }
        let rest = problems.count > 1 ? "(另有 \(problems.count - 1) 处,见日志)" : ""
        notice("skill 没加载成:\(problems[0])\(rest)")
    }
}
