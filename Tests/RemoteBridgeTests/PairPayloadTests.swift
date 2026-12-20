import Foundation
import RemoteBridge
import Testing

/// 配对码 golden 串:两端(Mac 编码 / Android 解码)测试各持同一份字面量,
/// 改格式 = 两端测试同一个 commit 里一起红。自 herdr 的 PairPayloadTests 原样搬来。
@Suite(.timeLimit(.minutes(1)))
struct PairPayloadTests {

    static let golden = """
        {"host":"100.119.43.15","name":"测试的 Mac","port":7791,"token":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","v":1}
        """

    @Test func encodesGoldenJson() throws {
        let payload = PairPayload(
            host: "100.119.43.15",
            port: 7791,
            token: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            name: "测试的 Mac"
        )
        #expect(try payload.jsonString() == Self.golden)
    }

    /// multi-network:带全部地址的配对码。`hosts` 按优先级排,第一个就是 `host:port`。Android 的测试持同一份字面量。
    static let goldenWithHosts = """
        {"host":"192.168.56.114","hosts":["192.168.56.114:7791","172.28.96.235:7791"],"name":"测试的 Mac","port":7791,"token":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","v":1}
        """

    @Test func encodesEveryAddressInPriorityOrder() throws {
        let payload = PairPayload(
            host: "192.168.56.114",
            port: 7791,
            token: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            name: "测试的 Mac",
            hosts: ["192.168.56.114:7791", "172.28.96.235:7791"]
        )
        #expect(try payload.jsonString() == Self.goldenWithHosts)
    }

    /// 只认得 v1 老字段的解码器(忽略未知键)读带 `hosts` 的码:`host` / `port` / `token` 一个不变——
    /// 没 upgraded 的手机 app 扫新码仍连得上排第一的那个地址
    @Test func anOlderDecoderIgnoresTheExtraAddresses() throws {
        struct OlderPayload: Decodable, Equatable {
            let host: String
            let port: Int
            let token: String
        }
        let older = try JSONDecoder().decode(OlderPayload.self, from: Data(Self.goldenWithHosts.utf8))
        #expect(
            older
                == OlderPayload(
                    host: "192.168.56.114", port: 7791,
                    token: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
    }

    /// 解码结果三态:好码、不是配对码、版本太新
    @Test func parsingTellsTheThreeOutcomesApart() throws {
        guard case .ok(let payload) = parsePairPayload(Self.golden) else {
            Issue.record("golden 串应解回 ok")
            return
        }
        #expect(payload.host == "100.119.43.15" && payload.port == 7791 && payload.name == "测试的 Mac")
        #expect(parsePairPayload("hello") == .notPairCode)
        let newer = #"{"v":2,"host":"192.168.1.5","port":7791,"token":"ab"}"#
        #expect(parsePairPayload(newer) == .newerVersion)
        let missingToken = #"{"v":1,"host":"192.168.1.5","port":7791}"#
        #expect(parsePairPayload(missingToken) == .notPairCode)
    }

    /// 生成→系统解码器读回:不依赖摄像头,客观证明出码内容没坏。
    @Test func qrRoundTrips() throws {
        let image = try #require(QrCode.image(for: Self.golden))
        let decoded = try #require(QrCode.decode(image))
        #expect(decoded == Self.golden)
    }
}
