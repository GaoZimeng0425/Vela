import Foundation
import Testing
import TestTempRoot
@testable import Memory

/// 长期记忆的两个文件(ADR-0068):盯会丢记忆、会混进密钥的
@Suite("长期记忆", .timeLimit(.minutes(5)))
struct LongTermMemoryTests {
    private func make() -> LongTermMemory {
        LongTermMemory(directory: TestTempRoot.url.appendingPathComponent("longterm-\(UUID().uuidString)"), now: { at() })
    }

    @Test("记一条、改口换掉那一行、删掉;退回到改口之前,两个文件都回到那时的样子,退回本身也退得掉")
    func editsAndRestores() throws {
        let memory = make()
        #expect(memory.render().isEmpty)
        try memory.update(note: { $0 }) { try $0.add("- 查 CPU 先用 pulse,不用 ps (2020-01-01)", to: .user) }
        #expect(try memory.draft().texts[.user] == "- 查 CPU 先用 pulse,不用 ps(2026-12-12)\n")
        try memory.update(note: { _ in "改口" }) { _ = try $0.change("pulse", to: "查 CPU 先用 btop", in: .user) }
        try memory.update(note: { $0 }) { try $0.add("公司在上海张江", to: .general) }
        #expect(memory.render().contains("btop") && !memory.render().contains("pulse") && memory.render().contains("张江"))

        let changed = try #require(memory.versions().first { $0.note == "改口" })
        try memory.restore(changed.id)
        #expect(memory.render().contains("pulse") && !memory.render().contains("btop") && !memory.render().contains("张江"))
        try memory.restore(try #require(memory.versions().first).id)
        #expect(memory.render().contains("btop") && memory.render().contains("张江"))
        try memory.update(note: { $0 }) { try $0.remove("btop", from: .user) }
        #expect(try memory.draft().entries(of: .user).isEmpty)
    }

    @Test("认不准是哪一行、带密钥、写满了:都不改,也不留旧版")
    func rejects() throws {
        let memory = make()
        try memory.update(note: { _ in "" }) { draft in
            _ = try draft.add("周报用中文写", to: .user)
            _ = try draft.add("周报周五交", to: .user)
        }
        let before = try memory.draft()
        #expect(throws: LongTermRejected.self) { try memory.update(note: { $0 }) { try $0.remove("周报", from: .user) } }
        #expect(throws: LongTermRejected.self) { try memory.update(note: { $0 }) { try $0.remove("月报", from: .user) } }
        #expect(throws: LongTermRejected.self) { try memory.update(note: { $0 }) { try $0.add("password: Hunter22abc", to: .user) } }
        #expect(throws: LongTermRejected.self) {
            try memory.update(note: { $0 }) { try $0.add(String(repeating: "长", count: LongTermMemory.limit), to: .user) }
        }
        #expect(try memory.draft() == before && memory.versions().count == 1)
    }

    @Test("文件在却读不出:不拿空的盖掉它")
    func unreadableFileIsKept() throws {
        let memory = make()
        try memory.createIfMissing(.user)
        let broken = Data([0xFF, 0xFE, 0xC3, 0x28])
        try broken.write(to: memory.url(of: .user))
        #expect(throws: (any Error).self) { try memory.update(note: { $0 }) { try $0.add("周报用中文写", to: .user) } }
        #expect(try Data(contentsOf: memory.url(of: .user)) == broken)
    }
}
