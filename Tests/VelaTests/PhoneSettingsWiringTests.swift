import AppKit
import CoreImage
import RemoteBridge
import Testing
@testable import Vela

/// 「手机」页的接线:在设置窗口里的位置,以及配对二维码出图(ADR-0036 第 3.7 节)
@MainActor
@Suite("Phone settings wiring", .timeLimit(.minutes(5)))
struct PhoneSettingsWiringTests {
    @Test("设置页:叫「手机」,排在 Webhook 与定时之后、界面预览之前")
    func page() {
        let pages = SettingsPage.allCases
        #expect(SettingsPage.phone.title == "手机")
        #expect(!SettingsPage.phone.symbol.isEmpty)
        #expect(pages.firstIndex(of: .phone) == pages.firstIndex(of: .triggers).map { $0 + 1 })
        // 手机与界面预览之间插了「日程」(ADR-0055)、「记忆」(ADR-0068)、「用量」(ADR-0071)与「路由表」(ADR-0064)
        #expect(pages.firstIndex(of: .preview) == pages.firstIndex(of: .phone).map { $0 + 5 })
    }

    @Test("配对二维码:画出来的图解得回配对码原文;大小是(模块数 + 两圈静区)× 每个模块的点数")
    func pairingImageRoundTrips() throws {
        let token = String(repeating: "ab", count: 32)
        let payload = try PairPayload(
            host: "100.119.43.15", port: 7791, token: token, name: "测试的 Mac",
            hosts: ["100.119.43.15:7791", "192.168.56.114:7791", "172.28.96.235:7791"]
        ).jsonString()
        let code = try #require(QrCode.image(for: payload))
        let modules = Int(code.extent.width)

        let image = try #require(PairingCodeImage.make(payload, scale: 2))
        // 每个模块 3 点、四周各留 4 个模块:点数与倍率无关,像素数跟着倍率走
        let side = CGFloat(modules + 2 * PairingCodeImage.quietModules) * PairingCodeImage.modulePoints
        // 这是一份三个地址的典型配对码(220 字节):一屏要放得下整张码,设置窗口默认才 460 点高
        #expect(side <= 216)
        #expect(image.size == NSSize(width: side, height: side))
        let pixels = try #require(image.representations.first)
        #expect(pixels.pixelsWide == Int(side) * 2 && pixels.pixelsHigh == Int(side) * 2)
        #expect(QrCode.decode(try bitmapOf(image)) == payload)

        // 倍率 1(非 Retina)也是同一个点数
        let at1x = try #require(PairingCodeImage.make(payload, scale: 1))
        #expect(at1x.size == NSSize(width: side, height: side))
        #expect(QrCode.decode(try bitmapOf(at1x)) == payload)
    }

    /// 跨端对账的样例(`proto/vela/remote/v1/testdata/pairing-code.json`):系统出码器给配对码出的模块图
    /// (一行一个字符串,`#` 是黑模块、`.` 是白底)与配对码原文,Android 的 `QrDecodeTest` 把它铺成亮度图来读。
    ///
    /// 为什么要跨端:系统出码器出的是混合模式的码——连续的数字、字母数字(`192.168.56.114:7791` 这种)单独成段,
    /// 其余才是字节模式。系统解码器读回自己的码读的是整段,上一条那样的自证抓不到「只读字节段」那类错;
    /// 手机端 2026-12-22 之前正是那样读的,地址清单读成两个空串,真机上「扫码没连上」。
    /// 载的原文是 `PairPayloadTests.goldenWithHosts` 同一份(两端测试各持同一份字面量),令牌里有连续的数字
    /// 是有意的。带 `VELA_WRITE_QR_FIXTURE=1` 重录;比对时只看原文、并让样例里的码读回原文——
    /// 掩膜图案出码器换系统版本可能换,那不归这条管(样例还是不是混合模式,由 Android 那边的一条测试数)
    @Test("配对二维码样例:系统出码器的模块图存进样例;样例里的码读回原文,原文与带地址清单的 golden 一致")
    func recordedCodeRoundTrips() throws {
        let payload = try PairPayload(
            host: "192.168.56.114", port: 7791, token: Self.tokenWithDigitRuns, name: "测试的 Mac",
            hosts: ["192.168.56.114:7791", "172.28.96.235:7791"]
        ).jsonString()
        let code = try #require(QrCode.image(for: payload))
        let freshRows = try Self.moduleRows(of: code)
        let fresh: [String: Any] = ["payload": payload, "modules": freshRows]

        let url = RemoteFixtureRecording.repoRoot.appendingPathComponent("proto/vela/remote/v1/testdata/pairing-code.json")
        if ProcessInfo.processInfo.environment["VELA_WRITE_QR_FIXTURE"] != nil {
            let data = try JSONSerialization.data(withJSONObject: fresh, options: [.prettyPrinted, .sortedKeys])
            try (data + Data("\n".utf8)).write(to: url)
        }
        let recorded = try #require(
            try String(contentsOf: url, encoding: .utf8),
            "样例文件还没有(pairing-code.json):带 VELA_WRITE_QR_FIXTURE=1 重跑本测试生成")
        let tree = try #require(try JSONSerialization.jsonObject(with: Data(recorded.utf8)) as? [String: Any])

        #expect(tree["payload"] as? String == payload)
        let rows = try #require(tree["modules"] as? [String])
        #expect(QrCode.decode(try Self.image(from: rows)) == payload)
    }

    /// 64 位、每 16 位里有 10 个连续数字的令牌:系统出码器会把连续的数字单独成段
    private nonisolated static let tokenWithDigitRuns = String(repeating: "0123456789abcdef", count: 4)

    /// 出码器给的图(每个模块 1 像素)读成模块图:自上而下,一行一个字符串
    private static func moduleRows(of code: CIImage) throws -> [String] {
        let side = Int(code.extent.width)
        let raw = try #require(CIContext().createCGImage(code, from: code.extent))
        let context = try Self.bitmapContext(side: side)
        // 先铺白底:出码器的图不一定带底色
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.draw(raw, in: CGRect(x: 0, y: 0, width: side, height: side))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<side).map { y in
            String((0..<side).map { x in pixels[y * side + x] < 128 ? "#" : "." })
        }
    }

    /// 模块图铺回一张图交给解码器:每个模块 8 个像素、四周留 4 个模块的静区
    private static func image(from rows: [String]) throws -> CIImage {
        let side = rows.count
        let unit = 8
        let margin = 4 * unit
        let total = (side + 8) * unit
        let context = try Self.bitmapContext(side: total)
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: total, height: total))
        context.setFillColor(CGColor.black)
        for (y, row) in rows.enumerated() {
            for (x, module) in row.enumerated() where module == "#" {
                // 位图内存的第 0 行是图的最上面一行,画的时候换算成自下而上的坐标
                context.fill(
                    CGRect(x: margin + x * unit, y: total - margin - (y + 1) * unit, width: unit, height: unit))
            }
        }
        return CIImage(cgImage: try #require(context.makeImage()))
    }

    /// 8 位灰度位图,一个像素一个字节:图里只有黑与白,读哪个像素都是亮度本身,不用管通道的先后
    private static func bitmapContext(side: Int) throws -> CGContext {
        try #require(
            CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
    }

    /// NSImage 里的位图,交给二维码解码器
    private func bitmapOf(_ image: NSImage) throws -> CIImage {
        CIImage(cgImage: try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
    }
}
