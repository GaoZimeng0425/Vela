import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// 用户目录的初始化(ADR-0064):出厂内容只写一次,用户动过的(改、删)不被盖回去
@Suite("HomeSeed", .timeLimit(.minutes(5)))
struct HomeSeedTests {
    private let home = TestTempRoot.url.appendingPathComponent("vela-seed-\(UUID().uuidString)")
    private var help: URL { home.appendingPathComponent("skills/vela-help.md") }
    private var marker: URL { home.appendingPathComponent(HomeSeed.versionFile) }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    private func write(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    @Test("空目录:写出 vela-help,skill 库读得到,记下版本")
    func seedsEmptyHome() {
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(text(help) == BuiltinSkills.velaHelpFile)
        #expect(SkillLibrary.load(from: home.appendingPathComponent("skills")).skills.map(\.name) == ["vela-help"])
        #expect(text(marker) == "\(HomeSeed.version)")
    }

    @Test("已有同名的(单个文件,或目录写法)不动,也不再添一份")
    func keepsExisting() throws {
        try write("我的", to: help)
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(text(help) == "我的")

        try FileManager.default.removeItem(at: help)
        try FileManager.default.removeItem(at: marker)
        try write("目录写法", to: home.appendingPathComponent("skills/vela-help/SKILL.md"))
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(text(help) == nil)
    }

    @Test("版本记下后删掉的,这一版和以后的版本都不补回")
    func deletionSticks() throws {
        HomeSeed.run(home: home)
        try FileManager.default.removeItem(at: help)
        #expect(HomeSeed.run(home: home) == .current)
        #expect(HomeSeed.run(home: home, version: HomeSeed.version + 1) == .seeded)
        #expect(text(help) == nil)
    }

    @Test("有一步写不进:不记版本,修好后下次启动补上")
    func failureKeepsVersionUnrecorded() throws {
        let blocker = home.appendingPathComponent("skills")
        try write("占了目录的位置", to: blocker)
        guard case .failed = HomeSeed.run(home: home) else {
            Issue.record("应当报失败")
            return
        }
        #expect(text(marker) != "\(HomeSeed.version)")
        try FileManager.default.removeItem(at: blocker)
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(text(help) != nil)
    }

    @Test("版本标记读不懂:什么都不动")
    func unreadableMarker() throws {
        try write("?", to: marker)
        guard case .failed = HomeSeed.run(home: home) else {
            Issue.record("应当报失败")
            return
        }
        #expect(text(help) == nil)
        #expect(text(marker) == "?")
    }

    @Test("升级:没改过的换成新版,改过的保留")
    func upgrade() throws {
        let history = [(version: 1, hash: HomeSeed.hash(Data("旧版".utf8))),
                       (version: 2, hash: HomeSeed.hash(Data("新版".utf8)))]
        let steps = [HomeSeed.skill("vela-help", document: "新版", history: history)]
        for (onDisk, expected) in [("旧版", "新版"), ("旧版,我改过", "旧版,我改过")] {
            try write(onDisk, to: help)
            try write("1", to: marker)
            #expect(HomeSeed.run(home: home, version: 2, steps: steps) == .seeded)
            #expect(text(help) == expected)
            #expect(text(marker) == "2")
        }
    }
}
