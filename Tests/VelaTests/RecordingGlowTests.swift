import AppKit
import Metal
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 录音时的光(DESIGN.md「录音时的光」):电平的平滑、几何的不变量、看得出在动、着色器画出来的与算出来的一致、只在屏上读电平。
/// 几何直接算 GlowField(光团在哪、多亮都在这一份 Swift 里);像素这一关对着色器:把同一帧画进一张纹理读回来,逐点对模型
@MainActor
@Suite("RecordingGlow 录音时的光", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct RecordingGlowTests {
    /// 真窗宽下输入卡片的尺寸
    private static let cardSize = CGSize(width: 520, height: 92)
    /// 每秒 30 帧看 12 秒:比最长的一轮游动还长,每团至少摆完一个来回
    private static let moments = (0..<360).map { Date(timeIntervalSinceReferenceDate: 1_000 + Double($0) / 30) }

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

    /// 一点上的不透明度;`x`、`height` 是宽、高的比例(高度从卡底往上算)
    private func opacity(x: Float, height: Float, date: Date, energy: Float, additive: Bool) -> Float {
        let size = Self.cardSize
        let point = CGPoint(x: CGFloat(x) * size.width, y: CGFloat(1 - height) * size.height)
        return GlowField.opacity(at: point, size: size, date: date, energy: energy, additive: additive)
    }

    /// 卡底一带(离卡底 0.2H)最亮处的普通混合不透明度
    private func bandPeak(at date: Date, energy: Float) -> Float {
        (0...100).map { opacity(x: Float($0) / 100, height: 0.2, date: date, energy: energy, additive: false) }.max()!
    }

    @Test("几何:字的区域说满了也染不深;没人说话时卡底一带留得住一层,说满了更亮")
    func glowKeepsTheTextClearAndRestsAtTheBottom() {
        var restingText: Float = 0 // 字的区域(0.65–0.85H,输入框那一行)最浓的一下:没人说话时、说满了时。发亮混合是最坏的情况
        var speakingText: Float = 0
        var faintestBand = Float.infinity // 没人说话时卡底一带最淡的一下;说满了比它提亮最少多少
        var smallestRise = Float.infinity
        for date in Self.moments {
            let resting = bandPeak(at: date, energy: 0)
            faintestBand = min(faintestBand, resting)
            smallestRise = min(smallestRise, bandPeak(at: date, energy: 1) - resting)
            for energy in [Float(0), 0.25, 0.6, 1] {
                let blobs = GlowField.blobs(at: date, energy: energy)
                #expect(blobs.count == SurfaceColors.recordingGlow.count, "\(blobs.count)")
                for blob in blobs {
                    #expect(SurfaceColors.recordingGlow.indices.contains(blob.ink), "\(blob)")
                    #expect(blob.opacity >= 0 && blob.opacity <= GlowField.strongest, "\(blob)")
                    #expect(blob.rx > 0 && blob.ry > 0, "\(blob)")
                    // 团心一直在卡内
                    #expect((0...1).contains(blob.x), "\(blob)")
                }
                for height in stride(from: Float(0.65), through: 0.85, by: 0.04) {
                    for x in stride(from: 0.0, through: 1, by: 0.02) {
                        let alpha = opacity(x: Float(x), height: height, date: date, energy: energy, additive: true)
                        if energy == 0 { restingText = max(restingText, alpha) }
                        if energy == 1 { speakingText = max(speakingText, alpha) }
                    }
                }
            }
        }
        // 字的那一行:没人说话时几乎不沾(12 秒里最浓的一下约 0.08),说满了也染不到四成(约 0.38)
        #expect(restingText < 0.15, "\(restingText)")
        #expect(speakingText < 0.6, "\(speakingText)")
        // 没人说话时卡底一带最亮处留得住五分之一上下(12 秒里最淡的一下约 0.25);说满了至少提亮 0.2
        #expect(faintestBand >= 0.2, "\(faintestBand)")
        #expect(smallestRise >= 0.2, "\(smallestRise)")
    }

    @Test("看得出在动:每团一轮不超过 8 秒就左右摆一个来回,最左到最右摆开不少于卡片宽的一成")
    func glowVisiblyWanders() {
        for ink in SurfaceColors.recordingGlow.indices {
            let xs = Self.moments.map { GlowField.blobs(at: $0, energy: 0)[ink].x }
            let travel = xs.max()! - xs.min()!
            #expect(travel >= 0.12, "第 \(ink) 团左右只摆了 \(travel)")
            // 相邻两个最左点之间的时间就是一轮
            let turns = (1..<(xs.count - 1)).filter { xs[$0 - 1] > xs[$0] && xs[$0] <= xs[$0 + 1] }
            #expect(!turns.isEmpty, "第 \(ink) 团 12 秒里没有摆完一个来回")
            for pair in zip(turns, turns.dropFirst()) {
                let period = Double(pair.1 - pair.0) / 30
                #expect(period <= 8, "第 \(ink) 团一轮 \(period) 秒")
            }
        }
    }

    // MARK: - 着色器

    /// 按 GlowField 的模型算一个像素(中心在 x.5、y.5)应当有的预乘颜色;`additive` 同着色器那一位
    private func modeled(x: Int, y: Int, width: Int, height: Int, frame: GlowFrame, additive: Bool) -> SIMD4<Double> {
        let pointX = (Double(x) + 0.5) / Double(width)
        let pointY = 1 - (Double(y) + 0.5) / Double(height)
        var light = SIMD3<Double>.zero
        var cover = 0.0
        for blob in GlowField.blobs(at: frame.time, energy: frame.energy) {
            let dx = (Float(pointX) - blob.x) / blob.rx
            let dy = (Float(pointY) - blob.y) / blob.ry
            let d2 = dx * dx + dy * dy
            guard d2 < 1 else { continue }
            let weight = Double(GlowField.falloff(d2.squareRoot()) * blob.opacity)
            let ink = GlowMetalState.inks[blob.ink]
            let color = SIMD3(Double(ink.x), Double(ink.y), Double(ink.z))
            if additive {
                light += color * weight
                cover += weight
            } else {
                light = light * (1 - weight) + color * weight
                cover = cover * (1 - weight) + weight
            }
        }
        return SIMD4(min(light.x, 1), min(light.y, 1), min(light.z, 1), min(cover, 1))
    }

    @Test("着色器:源码在运行时编得过;画进纹理的像素与模型逐点一致(深浅两种混合,静与满)")
    func shaderDrawsWhatTheModelComputes() throws {
        let metal = try #require(GlowMetalState(), "着色器编不出来")
        // 传参的布局:两个 4 字节 + 一个 8 字节,再两组 80 字节
        #expect(MemoryLayout<GlowUniforms>.stride == 176, "\(MemoryLayout<GlowUniforms>.stride)")
        #expect(GlowMetalState.inks.count == SurfaceColors.recordingGlow.count)
        let width = 260, height = 46 // 真窗宽下卡片的一半
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GlowMetalState.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        for additive in [true, false] {
            for energy in [Float(0), 0.5, 1] {
                let texture = try #require(metal.device.makeTexture(descriptor: descriptor))
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = texture
                let frame = GlowFrame(time: GlowField.restingMoment.addingTimeInterval(1_000_003.3), energy: energy)
                let buffer = try #require(metal.render(pass: pass, size: SIMD2(Float(width), Float(height)), frame: frame, additive: additive))
                buffer.commit()
                buffer.waitUntilCompleted() // 等待上限:画一张 260×46 的纹理是毫秒级的活,读完才能往下走
                var bytes = [UInt8](repeating: 0, count: width * height * 4)
                texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                var worst: Double = 0
                var lit = 0 // 有多少点确实被染上了(整张空白也算不一致)
                for y in stride(from: 0, to: height, by: 3) {
                    for x in stride(from: 0, to: width, by: 7) {
                        let offset = (y * width + x) * 4
                        func channel(_ index: Int) -> Double { Double(bytes[index]) / 255 }
                        // bgra8:字节依次是蓝、绿、红、透明度
                        let drawn = SIMD4(channel(offset + 2), channel(offset + 1), channel(offset), channel(offset + 3))
                        let expected = modeled(x: x, y: y, width: width, height: height, frame: frame, additive: additive)
                        if expected.w > 0.05 { lit += 1 }
                        worst = max(worst, abs(drawn.x - expected.x), abs(drawn.y - expected.y), abs(drawn.z - expected.z), abs(drawn.w - expected.w))
                    }
                }
                #expect(lit > 100, "发亮混合 \(additive)、电平 \(energy):只染上了 \(lit) 个点")
                #expect(worst <= 0.02, "发亮混合 \(additive)、电平 \(energy):最大的偏差 \(worst)")
            }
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
        // 装进一扇看得见的窗:一拍一帧,每拍都要读一次电平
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
        #expect(await TestWaits.untilOnMain(within: .seconds(2)) { reads >= 5 }, "2 秒只读了 \(reads) 次")
    }
}
