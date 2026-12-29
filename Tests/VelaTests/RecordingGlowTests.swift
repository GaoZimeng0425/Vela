import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 录音时的光(DESIGN.md「录音时的光」):电平的平滑、几何的不变量、离屏出图的暖与净、只在屏上读电平。
/// 几何直接算 GlowField;「光不淹到字」两道都守:几何那条不变量(55% 高以上不透明度小于 0.04)与像素
@MainActor
@Suite("RecordingGlow 录音时的光", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct RecordingGlowTests {
    /// 真窗宽下输入卡片的尺寸
    private static let cardSize = CGSize(width: 520, height: 92)

    // MARK: - 电平

    @Test("电平平滑:起得快、落得慢,夹在 0…1;时间没往前就不动")
    func energyAttacksFastAndReleasesSlow() {
        var energy = VoiceEnergy()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        // 头一拍直接对到当前电平
        #expect(energy.step(at: t0, toward: 0) == 0)
        // 一跳到 1:约 60ms 到 63% 上下(起的时间常数 60ms)
        let attack = energy.step(at: t0.addingTimeInterval(0.06), toward: 1)
        #expect(abs(attack - 0.632) < 0.05, "\(attack)")
        var level: Float = 0
        for step in 2...10 { level = energy.step(at: t0.addingTimeInterval(0.06 * Double(step)), toward: 1) }
        #expect(level > 0.99, "\(level)")
        // 从 1 跳回 0:200ms 后还在 50% 以上,1 秒后低于 10%(落的时间常数 350ms)
        let after200 = energy.step(at: t0.addingTimeInterval(0.80), toward: 0)
        #expect(after200 > 0.5, "\(after200)")
        let after1000 = energy.step(at: t0.addingTimeInterval(1.60), toward: 0)
        #expect(after1000 < 0.1, "\(after1000)")
        // 时间没往前(同一拍又来一次、或倒退)就不动
        #expect(energy.step(at: t0.addingTimeInterval(1.60), toward: 1) == after1000)
        #expect(energy.step(at: t0.addingTimeInterval(1), toward: 1) == after1000)
        // 出界的电平也夹在 0…1
        _ = energy.step(at: t0.addingTimeInterval(1.70), toward: 5)
        let capped = energy.step(at: t0.addingTimeInterval(1.80), toward: 5)
        #expect(capped <= 1, "\(capped)")
        let floored = energy.step(at: t0.addingTimeInterval(9), toward: -3)
        #expect(floored >= 0, "\(floored)")
    }

    // MARK: - 几何

    @Test("几何:最亮时 55% 高及以上没有光;没人说话时卡底正中留得住基础的一层")
    func glowStaysInTheLowerHalfAndRestsAtTheBottom() {
        let size = Self.cardSize
        // 时间铺满最长的一轮游动(17 秒),电平从静到满
        let dates = (0..<40).map { Date(timeIntervalSinceReferenceDate: 1_000 + Double($0) * 0.53) }
        var brightest: (alpha: Float, point: CGPoint, date: Date, energy: Float)?
        for date in dates {
            for energy in [Float(0), 0.25, 0.6, 1] {
                let blobs = GlowField.blobs(at: date, energy: energy)
                #expect(blobs.count == 4, "\(blobs.count)")
                for blob in blobs {
                    #expect(blob.opacity >= 0 && blob.opacity <= GlowField.peakOpacity, "\(blob)")
                    let center = CGFloat(blob.x) * size.width
                    #expect(center >= 0 && center <= size.width, "\(blob)")
                }
                for fraction in stride(from: Float(0.55), through: 1, by: 0.05) {
                    for x in stride(from: 0.0, through: size.width, by: 4) {
                        let point = CGPoint(x: x, y: (1 - CGFloat(fraction)) * size.height)
                        let alpha = GlowField.opacity(at: point, size: size, date: date, energy: energy)
                        if brightest == nil || alpha > brightest!.alpha { brightest = (alpha, point, date, energy) }
                    }
                }
            }
        }
        // 光升到卡片一半就没了:55% 高及以上的任何一点,叠出来的不透明度在最亮时也小于 0.04
        #expect(brightest!.alpha < 0.04, "\(brightest!)")
        // 没人说话:卡底正中一带(0.04H 高)叠出来的不小于 0.12
        var faintest: Float = .infinity
        for date in dates {
            for fraction: Float in [0.44, 0.48, 0.50, 0.52, 0.56] {
                let point = CGPoint(x: CGFloat(fraction) * size.width, y: 0.96 * size.height)
                faintest = min(faintest, GlowField.opacity(at: point, size: size, date: date, energy: 0))
            }
        }
        #expect(faintest >= 0.12, "\(faintest)")
    }

    // MARK: - 像素

    /// 离屏出图:光垫在一块已知的平色底上(深色、浅色各一种玻璃的近似),没有光的那张作底。
    /// 用 ImageRenderer,画的是屏上那张画布(RecordingGlowCanvas)本身;不带 glassEffect,它离屏画不出
    private func render(_ energy: Float?, ground: CGFloat) throws -> NSBitmapImageRep {
        let size = Self.cardSize
        let view = ZStack {
            Rectangle().fill(Color(white: ground))
            if let energy {
                RecordingGlowCanvas(time: GlowField.restingMoment, energy: energy).frame(width: size.width, height: size.height)
            }
        }
        .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        return try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
    }

    /// 一点上的通道(0–255);`point` 用卡片坐标,y 从卡顶往下(位图的行也从上往下数)
    private func channels(_ rep: NSBitmapImageRep, at point: CGPoint) throws -> (r: Double, g: Double, b: Double) {
        let color = try #require(rep.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &alpha)
        return (Double(r) * 255, Double(g) * 255, Double(b) * 255)
    }

    @Test("像素:卡底正中变暖,说满了更暖;字那一行(上面 45% 高)不被染到")
    func glowWarmAtTheBottomAndClearAtTheText() throws {
        // 琥珀压在深、浅两种底上都要看得出,又不漫到字上
        for ground in [0.16, 0.86] {
            let plain = try render(nil, ground: ground)
            let resting = try render(0, ground: ground)
            let speaking = try render(1, ground: ground)
            // 卡底正中(离卡底 0.04H):基础比没有光暖 12,说满了比基础再暖 10
            let bottom = CGPoint(x: Self.cardSize.width / 2, y: 0.96 * Self.cardSize.height)
            func warmth(_ rep: NSBitmapImageRep) throws -> Double {
                let channels = try channels(rep, at: bottom)
                return channels.r - channels.b
            }
            let plainWarm = try warmth(plain), restWarm = try warmth(resting), peakWarm = try warmth(speaking)
            #expect(restWarm - plainWarm >= 12, "\(restWarm) − \(plainWarm)")
            #expect(peakWarm - restWarm >= 10, "\(peakWarm) − \(restWarm)")
            // 上面 45% 高的那一带:说满了时平均每个通道与没有光时相差不超过 6
            func band(_ rep: NSBitmapImageRep) throws -> (r: Double, g: Double, b: Double) {
                var sums = (r: 0.0, g: 0.0, b: 0.0)
                var count = 0.0
                for y in stride(from: 0.0, to: 0.45 * Self.cardSize.height, by: 2) {
                    for x in stride(from: 0.0, to: Self.cardSize.width, by: 8) {
                        let channels = try channels(rep, at: CGPoint(x: x, y: y))
                        sums.r += channels.r
                        sums.g += channels.g
                        sums.b += channels.b
                        count += 1
                    }
                }
                return (sums.r / count, sums.g / count, sums.b / count)
            }
            let quiet = try band(plain), lit = try band(speaking)
            let drift = max(abs(lit.r - quiet.r), abs(lit.g - quiet.g), abs(lit.b - quiet.b))
            #expect(drift <= 6, "\(quiet) → \(lit)")
        }
    }

    // MARK: - 只在屏上走

    /// 遮挡状态由测试说了算的窗(照 OnScreenTimelineTests 的 StagedWindow)
    private final class StagedWindow: NSWindow {
        var isSeen = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }

        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    @Test("只在屏上走:没装进层级不读电平;装进看得见的窗才读,2 秒内读多次")
    func readsLevelOnlyWhileOnScreen() async throws {
        _ = NSApplication.shared
        var reads = 0
        // 没装进任何层级:节拍器不跑(它要等窗口报「看得见」),电平一次都不读
        let loose = NSHostingView(rootView: RecordingGlow(level: { reads += 1; return 0.4 }).frame(width: 200, height: 60))
        loose.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(0.3)) // 等待上限:离屏要是也接着走,这 0.3 秒里等得到
        #expect(reads == 0, "没装进层级就读了 \(reads) 次电平")
        // 装进一扇看得见的窗:OnScreenTimeline 一拍一张画布,每拍都要读一次电平
        let host = NSHostingView(rootView: RecordingGlow(level: { reads += 1; return 0.4 }).frame(width: 200, height: 60))
        let window = StagedWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 200, height: 60)),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        window.isSeen = true
        #expect(await TestWaits.untilOnMain(within: .seconds(2)) { reads >= 5 }, "0.5 秒只读了 \(reads) 次")
    }
}
