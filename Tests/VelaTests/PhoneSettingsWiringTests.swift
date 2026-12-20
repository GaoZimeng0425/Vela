import AppKit
import CoreImage
import RemoteBridge
import Testing
@testable import Vela

/// 「手机」页的接线:在设置窗口里的位置,以及配对二维码出图(ADR-0036 第 3.7 节)
@MainActor
@Suite("Phone settings wiring", .timeLimit(.minutes(1)))
struct PhoneSettingsWiringTests {

    @Test("设置页:叫「手机」,排在 Webhook 与定时之后、界面预览之前")
    func page() {
        let pages = SettingsPage.allCases
        #expect(SettingsPage.phone.title == "手机")
        #expect(!SettingsPage.phone.symbol.isEmpty)
        #expect(pages.firstIndex(of: .phone) == pages.firstIndex(of: .triggers).map { $0 + 1 })
        #expect(pages.firstIndex(of: .preview) == pages.firstIndex(of: .phone).map { $0 + 1 })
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

    /// NSImage 里的位图,交给二维码解码器
    private func bitmapOf(_ image: NSImage) throws -> CIImage {
        CIImage(cgImage: try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
    }
}
