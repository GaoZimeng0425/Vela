import Foundation
import RemoteBridge
import Testing

/// whois 对端校验与令牌——自 herdr 的 GuardTests 移植(fake tailscale 当场写进临时目录),
/// 另加 Vela 补的两条:whois 子进程超时、replaceToken。
@Suite(.timeLimit(.minutes(1)))
struct GuardTests {

    private func makeWhoisScript() throws -> (dir: URL, path: String) {
        let dir = try TestSupport.makeTempDir()
        let path = try TestSupport.writeScript(TestSupport.whoisOutputScript, in: dir)
        return (dir, path)
    }

    @Test func loopbackPassesWithoutWhois() async throws {
        let fixture = try makeWhoisScript()
        defer { TestSupport.cleanup(fixture.dir) }
        let verify = WhoisVerifier(command: ["/bin/zsh", fixture.path])
        #expect(try await verify.verify(ip: "127.0.0.1"))
        #expect(try await verify.verify(ip: "::1"))
        #expect(try await verify.verify(ip: "::ffff:127.0.0.1"))
    }

    @Test func whoisParsesUserAndExpectedUserMustMatch() async throws {
        let fixture = try makeWhoisScript()
        defer { TestSupport.cleanup(fixture.dir) }
        let verify = WhoisVerifier(command: ["/bin/zsh", fixture.path])
        #expect(try await verify.verify(ip: "100.119.43.15"))  // fake 输出 gaozimeng0425@gmail.com
        let strict = WhoisVerifier(command: ["/bin/zsh", fixture.path], expectedUser: "gaozimeng0425@gmail.com")
        #expect(try await strict.verify(ip: "100.119.43.15"))
        let wrong = WhoisVerifier(command: ["/bin/zsh", fixture.path], expectedUser: "other@x.com")
        #expect(!(try await wrong.verify(ip: "100.119.43.15")))
    }

    @Test func whoisDenyThrows() async throws {
        let fixture = try makeWhoisScript()
        defer { TestSupport.cleanup(fixture.dir) }
        let verify = WhoisVerifier(command: ["/bin/zsh", fixture.path, "--deny"])
        await #expect(throws: (any Error).self) {
            _ = try await verify.verify(ip: "100.1.2.3")
        }
    }

    /// Vela 补:whois 子进程挂住,到注入的超时就杀掉、按失败处理,绝不挂死那次调用。
    /// fake 脚本用 exec 让进程本体就是 sleep,看门狗能直接杀掉它;时限注入 200ms,断言 5 秒内出结果。
    @Test func whoisHangsAndTimesOutFast() async throws {
        let dir = try TestSupport.makeTempDir()
        defer { TestSupport.cleanup(dir) }
        let path = try TestSupport.hangingWhoisScript(seconds: 30, in: dir)
        let verify = WhoisVerifier(command: ["/bin/zsh", path], timeout: .milliseconds(200))
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            _ = try await verify.verify(ip: "100.1.2.3")
        }
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(5))
    }

    @Test func ensureTokenGeneratesOnceWith600Perms() throws {
        let dir = try TestSupport.makeTempDir()
        defer { TestSupport.cleanup(dir) }
        let path = dir.appendingPathComponent("token")

        let first = try TokenStore.ensureToken(at: path)
        #expect(first.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil)
        let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uint16Value == 0o600)
        #expect(try TokenStore.ensureToken(at: path) == first)
    }

    /// Vela 补:换令牌生成新的覆盖写入,旧的作废,权限仍是 0600
    @Test func replaceTokenOverwritesWithANewOne() throws {
        let dir = try TestSupport.makeTempDir()
        defer { TestSupport.cleanup(dir) }
        let path = dir.appendingPathComponent("nested/token")

        let old = try TokenStore.ensureToken(at: path)
        let new = try TokenStore.replaceToken(at: path)
        #expect(new != old)
        #expect(new.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil)
        #expect(try readTokenFile(at: path) == new)
        let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uint16Value == 0o600)
    }
}
