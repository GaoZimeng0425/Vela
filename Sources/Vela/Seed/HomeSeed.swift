import CryptoKit
import Foundation

/// 用户目录的初始化(ADR-0064):出厂内容只在这里写进 `~/.vela`,运行时只读用户目录里的文件。
///
/// 有序步骤 + 一个整数版本号,版本记在 `~/.vela/seed-version`。记下的版本比 `version` 小时按顺序跑全部步骤,
/// 每步拿到记下的版本(0 = 从没初始化过)自己决定做什么;全部成功才记新版本,有一步失败下次启动整轮重来,所以每步要能重跑
enum HomeSeed {
    struct Step: Sendable {
        let name: String
        let run: @Sendable (_ home: URL, _ recorded: Int) throws -> Void
    }

    enum Outcome: Equatable {
        /// 记下的版本已是最新(或比这个构建的新):什么都没做
        case current
        case seeded
        /// 版本没记,原因写明是哪一步
        case failed(String)
    }

    /// 出厂内容一变就加一(见 `BuiltinSkills.velaHelpHistory`)
    static let version = 1
    static let versionFile = "seed-version"

    static let steps: [Step] = [
        skill(BuiltinSkills.velaHelpName, document: BuiltinSkills.velaHelpFile, history: BuiltinSkills.velaHelpHistory),
    ]

    private struct UnreadableVersion: Error, CustomStringConvertible {
        var description: String { "\(versionFile) 读不懂,为免把删掉的东西补回来,什么都没动" }
    }

    /// 在任何读用户目录配置的组件之前调用
    @discardableResult
    static func run(home: URL, version: Int = version, steps: [Step] = steps) -> Outcome {
        var current = versionFile
        do {
            let recorded = try recordedVersion(in: home)
            guard recorded < version else { return .current }
            for step in steps {
                current = step.name
                try step.run(home, recorded)
            }
            current = versionFile
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("\(version)".utf8).write(to: home.appendingPathComponent(versionFile), options: .atomic)
            return .seeded
        } catch {
            return .failed("\(current):\(error)")
        }
    }

    private static func recordedVersion(in home: URL) throws -> Int {
        let file = home.appendingPathComponent(versionFile)
        guard exists(file) else { return 0 }
        let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let version = Int(text), version > 0 else { throw UnreadableVersion() }
        return version
    }

    /// 一篇出厂 skill:从没初始化过、盘上又没有同名的才写;之后只把没改过的旧版换新。删掉的不补回
    /// (以后版本才新增的另一篇,要按记下的版本判断是不是头一次,不能照这个用)
    static func skill(_ name: String, document: String, history: [(version: Int, hash: String)]) -> Step {
        let factory = Set(history.map(\.hash))
        return Step(name: name) { home, recorded in
            let skills = home.appendingPathComponent("skills", isDirectory: true)
            let file = skills.appendingPathComponent("\(name).md")
            if exists(file) {
                guard isRegularFile(file) else { return }
                let data = try Data(contentsOf: file)
                guard data != Data(document.utf8), factory.contains(hash(data)) else { return }
            } else {
                // 目录写法(<名字>/SKILL.md)也是同名的一篇
                guard recorded == 0, !exists(skills.appendingPathComponent("\(name)/\(SkillLibrary.openStandardFile)")) else { return }
                try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
            }
            try Data(document.utf8).write(to: file, options: .atomic)
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 不跟链接:指向不存在处的链接也算"已经有了"
    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeRegular
    }
}
