import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// 票 C(旧账批)ScreenContext 侧:黑帧检测 / 进程代 token(PID 回收防护)。
@Suite("帧契约与进程代", .timeLimit(.minutes(1)))
struct FrameContractTests {
    // MARK: - C1 黑帧/纯色帧

    private static func solidImage(_ gray: UInt8, size: Int = 64) -> CGImage? {
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        context?.setFillColor(gray: CGFloat(gray) / 255, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context?.makeImage()
    }

    @Test("纯色帧判无效:全黑/全白/中灰都是「无有效画面」")
    func uniformFramesRejected() throws {
        for level in [UInt8(0), 128, 255] {
            let image = try #require(Self.solidImage(level))
            #expect(FrameVitality.isUniformFrame(image), "灰度 \(level) 的纯色帧应判无效")
        }
    }

    @Test("有内容的帧放行:半黑半白")
    func contentFramesPass() throws {
        let half = try #require(Self.solidImage(0))
        // 半黑半白:左半盖白
        let context = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        context?.draw(half, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        context?.setFillColor(gray: 1, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
        let halfAndHalf = try #require(context?.makeImage())
        #expect(!FrameVitality.isUniformFrame(halfAndHalf))
    }

    // MARK: - C5 进程代 token

    @Test("ProcessIdentity:自身进程有稳定启动代;不存在的 pid 读不到")
    func processTokenBasics() {
        let own = ProcessInfo.processInfo.processIdentifier
        let first = ProcessIdentity.startToken(pid: own)
        #expect(first != nil)
        #expect(ProcessIdentity.startToken(pid: own) == first)  // 稳定
        #expect(ProcessIdentity.startToken(pid: 999_996) == nil)  // 幽灵 pid
    }

    @Test("前台存储:pid 被回收(同 pid 换代)→ 不认;pid 已死 → 旧语义照常返回")
    func frontmostStoreRejectsRecycledPID() {
        // 可变假身份表:pid → 当前的启动代(nil = 该 pid 无进程)
        final class FakeIdentity: @unchecked Sendable {
            private let lock = NSLock()
            private var table: [pid_t: UInt64?] = [:]
            func set(_ pid: pid_t, _ token: UInt64?) { lock.withLock { table[pid] = token } }
            func callAsFunction(_ pid: pid_t) -> UInt64? {
                lock.withLock { table[pid] ?? nil }
            }
        }
        let identity = FakeIdentity()
        let app = FrontmostApp(pid: 500, localizedName: "A", bundleID: "a.app")
        let store = ForeignFrontmostStore(ownPID: 1, identity: identity.callAsFunction)

        identity.set(500, 101)
        store.noteActivation(app)
        #expect(store.effective() == app)  // 同代:认

        identity.set(500, nil)
        #expect(store.effective() == app)  // pid 已死:旧语义(AX 自己优雅失败)

        identity.set(500, 202)
        #expect(store.effective() == nil)  // pid 被回收:不认,等下一次激活
    }

    @Test("前台存储:激活时进程已死(代记为空),pid 之后被回收复活 → 不认(评审 P1-1)")
    func frontmostStoreDeadThenRecycled() {
        final class FakeIdentity: @unchecked Sendable {
            private let lock = NSLock()
            private var table: [pid_t: UInt64?] = [:]
            func set(_ pid: pid_t, _ token: UInt64?) { lock.withLock { table[pid] = token } }
            func callAsFunction(_ pid: pid_t) -> UInt64? {
                lock.withLock { table[pid] ?? nil }
            }
        }
        let identity = FakeIdentity()
        let app = FrontmostApp(pid: 501, localizedName: "B", bundleID: "b.app")
        let store = ForeignFrontmostStore(ownPID: 1, identity: identity.callAsFunction)

        identity.set(501, nil)  // 激活通知与读代之间进程退出:代记为空
        store.noteActivation(app)
        #expect(store.effective() == app)  // pid 仍无人用:旧语义

        identity.set(501, 303)  // 该 pid 被新进程回收
        #expect(store.effective() == nil)  // 复活换代:不认(此前是粘滞漏洞)
    }

    @Test("primedPIDs:pid 被回收 → 重新 prime 新进程;同代只 prime 一次")
    func primedPIDsRespectGeneration() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { lock.withLock { value } }
            func bump() { lock.withLock { value += 1 } }
        }
        final class TokenTable: @unchecked Sendable {
            private let lock = NSLock()
            private var table: [pid_t: UInt64?] = [:]
            func set(_ pid: pid_t, _ token: UInt64?) { lock.withLock { table[pid] = token } }
            func callAsFunction(_ pid: pid_t) -> UInt64? {
                lock.withLock { table[pid] ?? nil }
            }
        }
        let counter = Counter()
        let tokens = TokenTable()
        let foreign = FrontmostApp(pid: 999_995, localizedName: "幽灵应用", bundleID: "ghost.app")
        let snapshotter = AXSnapshotter(
            frontmost: { foreign },
            reader: { _ in (AXNodeInfo(role: ""), []) },
            chromiumPrimer: { _ in counter.bump(); return true },
            processToken: tokens.callAsFunction)

        tokens.set(999_995, 1)
        _ = await snapshotter.capture()
        _ = await snapshotter.capture()
        #expect(counter.count == 1)  // 同一代:一次

        tokens.set(999_995, 2)  // pid 回收:新进程
        _ = await snapshotter.capture()
        #expect(counter.count == 2)  // 重新 prime

        tokens.set(999_995, nil)  // pid 已死:保持旧语义
        _ = await snapshotter.capture()
        #expect(counter.count == 2)
    }
}
