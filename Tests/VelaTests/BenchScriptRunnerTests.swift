import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// 对照测试里模型写的命令没有人审批:在临时目录里照常做事,真的主目录读不到也写不进
@Test("模拟桌面的命令只碰得到自己的临时目录")
func benchCommandsStayInside() async throws {
    let home = TestTempRoot.url.appendingPathComponent("bench-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home.appendingPathComponent("Desktop"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let runner = BenchScriptRunner(home: home)
    let real = FileManager.default.homeDirectoryForCurrentUser.path

    let inside = try await runner.run(command: "mkdir -p ~/Desktop/一月 && date > ~/Desktop/一月/a.txt && ls ~/Desktop", timeout: .seconds(20))
    #expect(inside.exitCode == 0)
    #expect(inside.output.contains("一月"))

    #expect(try await runner.run(command: "ls '\(real)'", timeout: .seconds(20)).exitCode != 0)
    #expect(try await runner.run(command: "touch /tmp/vela-bench-\(UUID().uuidString)", timeout: .seconds(20)).exitCode != 0)
    #expect(try await runner.run(command: "kill -0 \(getppid())", timeout: .seconds(20)).exitCode != 0)
}
