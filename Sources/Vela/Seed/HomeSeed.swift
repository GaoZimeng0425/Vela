import CryptoKit
import Foundation

/// 用户目录的初始化(ADR-0064):出厂内容只在这里写进 `~/.vela`,运行时只读用户目录里的文件。
///
/// 有序步骤 + 一个整数版本号,版本记在 `~/.vela/seed-version`。记下的版本比 `version` 小时按顺序跑全部步骤,
/// 每步拿到记下的版本(0 = 从没初始化过)自己决定做什么。全部成功就只记新版本;有一步失败,别的步骤照跑,
/// 做成了的逐个记在文件的后几行(「步骤名 版本」),下次启动只重来没做成的——做成过的步骤,用户之后删掉的不会补回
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
    static let version = 6
    static let versionFile = "seed-version"

    /// 这次启动的初始化没做完的原因:那时界面还没起来,组装根接上提示之后再说
    @MainActor static var startupFailure: String?

    static let steps: [Step] = [
        skill(BuiltinSkills.velaHelpName, document: BuiltinSkills.velaHelpFile, history: BuiltinSkills.velaHelpHistory),
    ] + identitySteps + [routes]

    /// `seed-version` 的内容:整轮做完的版本,加上版本没记时各个已经做成的步骤
    private struct Record {
        var done = 0
        var steps: [String: Int] = [:]

        var text: String {
            (["\(done)"] + steps.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }).joined(separator: "\n")
        }
    }

    private struct UnreadableVersion: Error, CustomStringConvertible {
        var description: String { "\(versionFile) 读不懂,为免把删掉的东西补回来,什么都没动" }
    }

    /// 在任何读用户目录配置的组件之前调用
    @discardableResult
    static func run(home: URL, version: Int = version, steps: [Step] = steps) -> Outcome {
        do {
            var record = try record(in: home)
            guard record.done < version else { return .current }
            var failures: [String] = []
            for step in steps {
                let recorded = max(record.done, record.steps[step.name] ?? 0)
                guard recorded < version else { continue }
                do {
                    try step.run(home, recorded)
                    record.steps[step.name] = version
                } catch {
                    failures.append("\(step.name):\(error)")
                }
            }
            if failures.isEmpty { record = Record(done: version) }
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data(record.text.utf8).write(to: home.appendingPathComponent(versionFile), options: .atomic)
            return failures.isEmpty ? .seeded : .failed(failures.joined(separator: ";"))
        } catch {
            return .failed("\(versionFile):\(error)")
        }
    }

    private static func record(in home: URL) throws -> Record {
        let file = home.appendingPathComponent(versionFile)
        guard exists(file) else { return Record() }
        let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = text.split(separator: "\n").map { $0.split(separator: " ") }
        guard let first = lines.first, first.count == 1, let done = Int(first[0]), done >= 0 else { throw UnreadableVersion() }
        lines.removeFirst()
        var record = Record(done: done)
        for line in lines {
            guard line.count == 2, let version = Int(line[1]) else { throw UnreadableVersion() }
            record.steps[String(line[0])] = version
        }
        return record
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
    static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeRegular
    }
}
