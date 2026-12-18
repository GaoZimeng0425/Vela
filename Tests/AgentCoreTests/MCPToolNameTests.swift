import Foundation
import Testing
@testable import AgentCore

/// MCP 工具名的拼法(ADR-0018 第 3 条,写法 2026-12-17 定):`mcp__<server>__<tool>`,只含模型接口认的字符、不超 64 字。
@Suite("MCP 工具名", .timeLimit(.minutes(1)))
struct MCPToolNameTests {
    @Test("server 加工具,两个下划线分隔")
    func basic() {
        #expect(MCPToolName.make(server: "github", tool: "create_issue") == "mcp__github__create_issue")
        #expect(MCPToolName.split("mcp__github__create_issue")?.server == "github")
        #expect(MCPToolName.split("mcp__github__create_issue")?.tool == "create_issue")
    }

    @Test("工具名里的其他字符换成下划线;换完成空串的叫 tool")
    func sanitizes() {
        #expect(MCPToolName.make(server: "fs", tool: "list.files/2024") == "mcp__fs__list_files_2024")
        #expect(MCPToolName.make(server: "fs", tool: "查询") == "mcp__fs____")
        #expect(MCPToolName.make(server: "fs", tool: "///") == "mcp__fs_____")  // 两个分隔 + 三个换成的下划线
        #expect(MCPToolName.make(server: "fs", tool: "") == "mcp__fs__tool")
        #expect(MCPToolName.make(server: "fs", tool: "a-b_c9") == "mcp__fs__a-b_c9")
    }

    @Test("名字里的字母、数字、下划线、连字符和长度都满足模型接口对函数名的限制")
    func wireSafe() {
        let long = String(repeating: "tool-name-", count: 12)
        let name = MCPToolName.make(server: "a-server_1", tool: long)
        #expect(name.count <= MCPToolName.maxLength)
        #expect(name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        #expect(name.hasPrefix("mcp__a-server_1__tool-name-to"))
    }

    @Test("超长截短后补短哈希:不同的工具还分得开,同一个工具每次拼出来都一样")
    func longNamesStayDistinct() {
        let a = MCPToolName.make(server: "s", tool: String(repeating: "x", count: 60) + "-a")
        let b = MCPToolName.make(server: "s", tool: String(repeating: "x", count: 60) + "-b")
        #expect(a != b)
        #expect(a == MCPToolName.make(server: "s", tool: String(repeating: "x", count: 60) + "-a"))
        #expect(a.count <= MCPToolName.maxLength && b.count <= MCPToolName.maxLength)
        // 截短只动工具名那一段:server 读回来还是原样
        #expect(MCPToolName.split(a)?.server == "s")
        // 同名不同 server 也不撞
        #expect(MCPToolName.make(server: "s", tool: String(repeating: "x", count: 60) + "-a")
            != MCPToolName.make(server: "t", tool: String(repeating: "x", count: 60) + "-a"))
    }

    @Test("工具名自己带下划线分隔:按第一处分,工具里剩下的原样读回")
    func splitsAtFirstSeparator() {
        let parts = MCPToolName.split("mcp__srv__a__b")
        #expect(parts?.server == "srv")
        #expect(parts?.tool == "a__b")
    }

    @Test("一个 server 的全部工具一起拼:清洗后撞名的(「a b」「a.b」「a/b」)后到的尾部补原名的短哈希,互不相同、都合规范")
    func uniquePerServer() {
        let names = MCPToolName.make(server: "fs", tools: ["a b", "a.b", "a/b", "c"])
        #expect(names[0] == "mcp__fs__a_b")
        #expect(names[1] == "mcp__fs__a_b-" + MCPToolName.shortHash(server: "fs", tool: "a.b"))
        #expect(names[2] == "mcp__fs__a_b-" + MCPToolName.shortHash(server: "fs", tool: "a/b"))
        #expect(names[3] == "mcp__fs__c")
        #expect(Set(names.compactMap { $0 }).count == 4)
        #expect(names.compactMap { $0 }.allSatisfy { name in
            name.count <= MCPToolName.maxLength
                && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
                && MCPToolName.split(name)?.server == "fs"
        })
        // server 名很长、工具名又撞名:补了哈希也不能超长
        let longServer = String(repeating: "s", count: 32)
        let squeezed = MCPToolName.make(server: longServer, tools: ["x y", "x.y"])
        #expect(squeezed[0] != squeezed[1])
        #expect(squeezed.compactMap { $0 }.allSatisfy { $0.count <= MCPToolName.maxLength })
    }

    @Test("不是 MCP 工具、或拼不出 server 与工具的:split 给 nil")
    func notMCP() {
        #expect(MCPToolName.split("run_script") == nil)
        #expect(MCPToolName.split("mcp_") == nil)
        #expect(MCPToolName.split("mcp__") == nil)
        #expect(MCPToolName.split("mcp__server") == nil)
        #expect(MCPToolName.split("mcp__server__") == nil)
        #expect(MCPToolName.split("mcp____tool") == nil)  // 分隔符前没有 server 名
        #expect(MCPToolName.isMCP("mcp__a__b"))
        #expect(!MCPToolName.isMCP("mcp_a__b"))
    }
}
