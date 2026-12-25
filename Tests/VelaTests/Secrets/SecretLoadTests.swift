import EventCore
import Foundation
import Memory
import SecretVault
import Synchronization
import Testing
@testable import Vela

/// 认密钥这一层被外来的大段文字压着时:别人不等,结果不变
@Suite("认密钥的耗时与并发", .timeLimit(.minutes(1)))
struct SecretLoadTests {
    /// 改写前的写法,留着对账:每换一处从头再找
    private static func fromStart(_ value: String, in text: String) -> String {
        var current = text
        while let head = current.range(of: String(value.prefix(20)), options: .literal) {
            let length = zip(current[head.lowerBound...], value).prefix { $0 == $1 }.count
            current.replaceSubrange(head.lowerBound..<current.index(head.lowerBound, offsetBy: length), with: SecretRedactor.placeholder)
        }
        while let tail = current.range(of: String(value.suffix(20)), options: .literal) {
            let length = zip(current[..<tail.upperBound].reversed(), value.reversed()).prefix { $0 == $1 }.count
            current.replaceSubrange(current.index(tail.upperBound, offsetBy: -length)..<tail.upperBound, with: SecretRedactor.placeholder)
        }
        return current
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return state >> 11
        }
    }

    @Test("截短的密钥:换法与从头找逐字一致(固定种子的随机对账)")
    func fragmentsMatchReference() {
        var random = Seeded(state: 20_261_225)
        // 一条头尾各不相同的,一条自己重复自己的
        for value in ["Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4z", String(repeating: "Ab3x", count: 10)] {
            for _ in 0..<400 {
                let pieces = (0..<Int.random(in: 1...8, using: &random)).map { _ -> String in
                    switch Int.random(in: 0...5, using: &random) {
                    case 0: String(value.prefix(Int.random(in: 1...value.count, using: &random)))
                    case 1: String(value.suffix(Int.random(in: 1...value.count, using: &random)))
                    case 2: value
                    case 3: "中文 é\u{301}\r\n"
                    case 4: SecretRedactor.placeholder
                    default: String(value.dropFirst(Int.random(in: 0...8, using: &random)).prefix(24))
                    }
                }
                let text = pieces.joined(separator: ["", " ", "A"].randomElement(using: &random) ?? "")
                let expected = Self.fromStart(value, in: text)
                #expect(KnownSecrets.replaceFragments(of: value, in: text) == expected, "\(text)")
            }
        }
    }

    @Test("截短的密钥后面、前面紧贴组合符、零宽连接符、变体选择符:照样换掉,不越界")
    func fragmentsNextToCombiningMarks() {
        let value = "sk-Abc123def456ghi789jklXYZ"
        for mark in ["\u{301}", "\u{200D}", "\u{FE0F}", "\u{20E3}"] {
            for piece in [String(value.dropFirst(3)), String(value.dropLast(3)), value] {
                for text in [piece + mark, mark + piece, "e" + mark + piece + mark + "e"] {
                    let result = KnownSecrets.replaceFragments(of: value, in: text)
                    #expect(result.unicodeScalars.elementsEqual(
                        text.replacingOccurrences(of: piece, with: SecretRedactor.placeholder, options: .literal).unicodeScalars))
                }
            }
        }
        // 密钥里带着占位符的字(从头再找的那条路)也一样
        let odd = "抹掉的Abc123def456ghi789密钥jklXYZ"
        #expect(!KnownSecrets.replaceFragments(of: odd, in: String(odd.dropFirst(3)) + "\u{301}").contains("def456ghi789"))
    }

    @Test("几万处截短的密钥:一遍走完")
    func manyFragments() {
        let value = "Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4z"
        let text = String(repeating: String(value.prefix(24)) + " ", count: 30_000)
        let started = ContinuousClock.now
        let result = KnownSecrets.replaceFragments(of: value, in: text)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(!result.contains(value.prefix(20)))
    }

    @Test("名单记满、正文被引用切成几千小段:每段里没有的密钥直接跳过")
    func manySegments() {
        let values = (0..<200).map { "K\($0)dEf6hIj9kLm2nOp5qRs8tUv1wXy\($0)z" }
        let known = values.enumerated().reduce(KnownSecrets()) { $0.adding($1.element, SecretRef(id: $1.offset + 1)!) }
        let text = values.joined(separator: "\n") + String(repeating: "token=⟦secret:7⟧ ", count: 12_000)
        let started = ContinuousClock.now
        let result = known.replacingBare(in: text)
        // 不筛的写法平时就要近 40 秒;筛过的 3 秒,留足机器忙的余地
        #expect(ContinuousClock.now - started < .seconds(25))
        #expect(result == (1...200).map { "⟦secret:\($0)⟧" }.joined(separator: "\n") + String(repeating: "token=⟦secret:7⟧ ", count: 12_000))
    }

    /// 头一次扫到带 `marker` 的字时停住,等测试放行(最多 5 秒)
    private final class Stall: Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let armed = Mutex(true)

        func hasEntered() -> Bool { entered.wait(timeout: .now() + 5) == .success }

        func pass(_ text: String) {
            guard text.contains("marker"), armed.withLock({ armed in
                defer { armed = false }
                return armed
            }) else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
    }

    @Test("一段正在扫:别的照常认;扫到一半认出了新密钥,这段也抹掉,缓存里不留原文")
    func scansOutsideAndRechecks() async throws {
        let stall = Stall()
        let masker = SecretMasker(vault: InMemoryVault(), onScan: stall.pass)
        let text = "marker 回显 Zx81-real-pw-new"
        let slow = Task { await masker.mask(text) }
        #expect(await Task.detached { stall.hasEntered() }.value)
        let started = ContinuousClock.now
        #expect(await masker.mask("password=Zx81-real-pw-new") == "password=⟦secret:1⟧")
        #expect(ContinuousClock.now - started < .seconds(3))
        stall.release.signal()
        #expect(await slow.value == "marker 回显 ⟦secret:1⟧")
        #expect(await masker.mask(text) == "marker 回显 ⟦secret:1⟧")
    }

    @Test("扫一遍就又认出一条新的:重扫有上限,最后那遍照样抹干净")
    func rescanIsBounded() async {
        let box = Mutex<SecretMasker?>(nil)
        let scans = Mutex(0)
        let masker = SecretMasker(vault: InMemoryVault(), onScan: { _ in
            let count = scans.withLock { count in
                count += 1
                return count
            }
            if count < 20 { box.withLock { $0 }?.watch("Qz7watched-token-\(count)") }
        })
        box.withLock { $0 = masker }
        let result = await masker.mask("password=Tr0ub4dor-3x")
        #expect(result == "password=⟦secret:1⟧")
        #expect(scans.withLock { $0 } < 20)
    }

    @Test("用户一次贴一把密钥,外来事件挤不掉", arguments: ["input.typed", "input.utterance", "schedule.daily"])
    func pastedByUser(type: String) async {
        let masker = SecretMasker(vault: InMemoryVault())
        let secrets = (0..<8).map { "Own7-secret-\($0)x" }
        _ = await masker.mask(SourceEvent(id: "a", type: type, body: .string(secrets.map { "password=\($0)" }.joined(separator: "\n"))))
        for round in 0..<5 {
            let strings = (0..<50).map { JSON.string("password=Zx81-real-pw\(round)x\($0)") }
            _ = await masker.mask(SourceEvent(id: "\(round)", type: "plugin.a", body: .array(strings)))
        }
        for secret in secrets {
            #expect(await !masker.mask("echo: \(secret)").contains(secret))
        }
    }

    @Test("键名里的密钥(含被方向控制符拆开的)在事件那层认出、算成批", arguments: ["password=", "pass\u{200E}word="])
    func secretsInKeys(prefix: String) async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=Tr0ub4dor-3x")
        for round in 0..<40 {
            let fields = Dictionary(uniqueKeysWithValues: (0..<5).map { ("\(prefix)Zx81-real-pw\(round)x\($0)", JSON.null) })
            let masked = await masker.mask(SourceEvent(id: "\(round)", type: "webhook.a", body: .object(fields)))
            let encoded = String(decoding: try JSONEncoder().encode(masked.body), as: UTF8.self)
            #expect(!encoded.contains("Zx81-real-pw"))
        }
        #expect(await masker.mask("echo: Tr0ub4dor-3x") == "echo: ⟦secret:1⟧")
    }
}
