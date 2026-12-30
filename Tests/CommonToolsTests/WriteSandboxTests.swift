import CoreGraphics
import Darwin
import Foundation
import ProcessRunner
import Testing
import TestTempRoot
@testable import CommonTools

/// 插件进程的沙箱拦录音、摄像头、录屏(子进程沿用 Vela 的授权,只能靠沙箱拦)。
/// 这里不录音、不开摄像头、不弹授权框:录音与摄像头只用 sandbox_check 问;录屏最多截 1×1,当场删
@Suite(.timeLimit(.minutes(5)))
struct WriteSandboxTests {
    private let home = TestTempRoot.url.appendingPathComponent("vela-capture-\(UUID().uuidString)", isDirectory: true)

    @Test("套上的进程:麦克风与摄像头都不许")
    func devicesDenied() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: WriteSandbox.executable)
        // 打出一行才算规则已经套上;自己 600 秒后退
        process.arguments = ["-p", WriteSandbox.profile(home: home), "/bin/sh", "-c", "echo ready; exec /bin/sleep 600"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { process.terminate() }
        try #require(!output.fileHandleForReading.availableData.isEmpty)
        for operation in ["device-microphone", "device-camera"] {
            #expect(try denied(operation, of: process.processIdentifier), "\(operation)")
            #expect(try !denied(operation, of: getpid()), "对照:测试进程自己没套沙箱")
        }
    }

    @Test("套上的进程截不了屏", .enabled(if: CGPreflightScreenCaptureAccess(), "测试进程没有录屏授权,不试(试了会弹框)"))
    func screenCaptureFails() async throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let picture = home.appendingPathComponent("pixel.png")
        let process = try SystemProcess(
            executable: WriteSandbox.executable,
            arguments: ["-p", WriteSandbox.profile(home: home), "/usr/sbin/screencapture", "-x", "-R0,0,1,1", picture.path],
            mergeOutput: true)
        let output = try await process.output(within: .seconds(60))
        #expect(output.exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: picture.path))
    }

    @Test("封住的目录:上层改名、换掉路上的链接都不行,上层里别的照常写")
    func stepsToDeniedStay() async throws {
        let files = FileManager.default
        let outer = home.appendingPathComponent("outer")
        let repository = outer.appendingPathComponent("repo")
        try files.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        // 登记的是 link,它指到 middle,middle 再指到真目录
        let middle = home.appendingPathComponent("middle"), link = home.appendingPathComponent("link")
        try files.createSymbolicLink(at: middle, withDestinationURL: repository)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "middle")
        let script = """
        mv outer moved; rm link; rm middle; echo x > link/run.sh; echo x > outer/repo/run.sh
        echo x > outer/beside; mkdir outer/more; echo done > done
        """
        let process = try SystemProcess(
            executable: WriteSandbox.executable,
            arguments: ["-p", WriteSandbox.profile(home: home.appendingPathComponent("user"), denying: [link]),
                        "/bin/sh", "-c", "cd '\(home.path)' && { \(script); }"],
            mergeOutput: true)
        let output = try await process.output(within: .seconds(60))
        let left = Set(try files.subpathsOfDirectory(atPath: home.path))
        #expect(left == ["outer", "outer/repo", "outer/beside", "outer/more", "middle", "link", "done"], "\(output)")
    }

    private func denied(_ operation: String, of pid: pid_t) throws -> Bool {
        typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
        // RTLD_DEFAULT
        let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check"))
        return unsafeBitCast(symbol, to: Check.self)(pid, operation, 0) == 1
    }
}
