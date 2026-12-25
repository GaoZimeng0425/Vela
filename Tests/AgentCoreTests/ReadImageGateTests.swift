import Foundation
import Testing
import TestTempRoot
@testable import AgentCore

/// 门控规则 7(2026-12-16):read_image 把图片发给视觉模型前要放行,按图片所在文件夹(真实路径)记。
@Suite("门控:读图按文件夹放行", .timeLimit(.minutes(1)))
struct ReadImageGateTests {
    let keeper = RuleProbe()

    private func verdict(_ file: String) -> Verdict {
        keeper.verdict(for: ToolCall(name: "read_image", args: ["file": file]), frontmostBundleID: nil)
    }

    /// 临时文件夹(真实路径,/var → /private/var 已解析)里放一个文件
    private func tempFolder() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: realpath(dir.path, nil).map { p in defer { free(p) }; return String(cString: p) }!)
    }

    @Test("文件夹里的图片:要放行,规则 id 是文件夹,卡上是完整路径;同一文件夹的另一张同一规则")
    func confirmsByFolder() throws {
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["a.png", "b.png"] { FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data([1])) }
        guard case .confirm(let ruleA, let reason) = verdict(dir.appendingPathComponent("a.png").path),
              case .confirm(let ruleB, _) = verdict(dir.appendingPathComponent("b.png").path) else {
            Issue.record("没要放行"); return
        }
        #expect(ruleA == "read-image:\(dir.path)")
        #expect(ruleA == ruleB)
        #expect(reason.contains(dir.appendingPathComponent("a.png").path))
    }

    @Test("符号链接:按解析后的真实文件夹记")
    func resolvesSymlink() throws {
        let real = try tempFolder()
        let other = try tempFolder()
        defer { try? FileManager.default.removeItem(at: real); try? FileManager.default.removeItem(at: other) }
        let target = real.appendingPathComponent("a.png")
        FileManager.default.createFile(atPath: target.path, contents: Data([1]))
        let link = other.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        guard case .confirm(let rule, _) = verdict(link.path) else { Issue.record("没要放行"); return }
        #expect(rule == "read-image:\(real.path)")
    }

    @Test("不收的路径直接拒:相对路径、缺路径、不存在、文件夹、带不可见字符")
    func rejects() throws {
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hidden = dir.appendingPathComponent("a\u{200B}.png")
        FileManager.default.createFile(atPath: hidden.path, contents: Data([1]))
        for (file, needle) in [("a.png", "绝对路径"), ("", "缺少"), (dir.appendingPathComponent("无.png").path, "不存在"),
                               (dir.path, "文件夹"), (hidden.path, "不可见字符")] {
            guard case .reject(let reason) = verdict(file) else { Issue.record("没拒:\(file)"); continue }
            #expect(reason.contains(needle), "\(file) → \(reason)")
        }
    }

    @Test("路径上限是 400 字,不跟着命令的上限涨:刚好 400 的要放行,401 的直接拒")
    func pathLimit() throws {
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent(String(repeating: "d", count: 200))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func image(pathLength: Int) throws -> String {
            let nameLength = pathLength - folder.path.count - 1
            try #require((5...255).contains(nameLength), "临时目录太长或太短,凑不出这个长度")
            let url = folder.appendingPathComponent(String(repeating: "a", count: nameLength - 4) + ".png")
            #expect(FileManager.default.createFile(atPath: url.path, contents: Data([1])))
            return url.path
        }
        guard case .confirm = try verdict(image(pathLength: 400)) else { Issue.record("400 字的路径应弹放行"); return }
        guard case .reject(let reason) = try verdict(image(pathLength: 401)) else { Issue.record("401 字的路径应直接拒"); return }
        #expect(reason.contains("401 字,上限 400"))
    }

    @Test("~ 开头的路径展开到家目录")
    func tildeExpands() {
        guard case .invalid(let reason) = ImageFilePath.resolve("~/vela-不存在-\(UUID().uuidString).png") else {
            Issue.record("不该存在"); return
        }
        #expect(reason.contains("不存在"))
    }

    @Test("始终允许:按文件夹记,范围说明是「读图文件夹「…」」;本次一直同意则不分文件夹")
    func alwaysRule() throws {
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("a.png").path
        FileManager.default.createFile(atPath: path, contents: Data([1]))
        let ask = try #require(keeper.asks(ToolCall(name: "read_image", args: ["file": path])).first)
        let key = "read-image:\(dir.path)"
        #expect(ask.always == AlwaysRule(key: key, scope: "读图文件夹「\(dir.path)」"))
        #expect(ask.kind.key == "read-image")
        #expect(AlwaysConfirm().alwaysMatch(ask, allowed: [key]) != nil)
        #expect(AlwaysConfirm().alwaysMatch(ask, allowed: ["read-image:/Users/x/别处"]) == nil)
        #expect(AlwaysRuleLabel.describe(key) == AlwaysRuleLabel(kind: "读图文件夹", target: dir.path))
    }
}
