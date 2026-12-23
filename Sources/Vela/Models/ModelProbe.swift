import AgentCore
import AppKit
import Foundation
import Provider

/// 设置页的「测试」:发一条很小的对话,能看图时带一张空白小图
enum ModelProbe {
    enum Outcome: Equatable {
        case passed(seconds: Double)
        case failed(String)
    }

    static func run(_ target: ModelTarget, seesImages: Bool, limit: Duration = .seconds(30),
                    transport: @escaping OpenAICompatibleClient.Transporting) async -> Outcome {
        await withTaskGroup(of: Outcome.self) { group in
            group.addTask { await send(target, seesImages: seesImages, transport: transport) }
            group.addTask {
                try? await Task.sleep(for: limit)
                return .failed(timedOut)
            }
            defer { group.cancelAll() }
            return await group.next() ?? .failed(timedOut)
        }
    }

    private static let timedOut = "等了 30 秒没有回应"

    private static func send(_ target: ModelTarget, seesImages: Bool,
                             transport: @escaping OpenAICompatibleClient.Transporting) async -> Outcome {
        let image = seesImages ? blankImage : nil
        let item: ConversationItem = image.map { .observation(Observation(text: "回一个字:好", imageJPEG: $0)) }
            ?? .user("回一个字:好")
        let started = ContinuousClock.now
        func seconds() -> Double { (ContinuousClock.now - started) / .seconds(1) }
        do {
            _ = try await ModelPlan.probeClient(target, transport: transport)
                .complete(ModelRequest(system: "你在做连通测试。", items: [item]))
            return .passed(seconds: seconds())
        } catch let error as ModelError {
            return outcome(of: error, sentImage: image != nil, seconds: seconds())
        } catch {
            return .failed("没测成:\(error.localizedDescription)")
        }
    }

    static func outcome(of error: ModelError, sentImage: Bool, seconds: Double) -> Outcome {
        switch error {
        // 思考把很小的输出上限用光时回的是空的:接口、key、模型名都对了
        case .emptyReply: return .passed(seconds: seconds)
        case .http(401, _, _), .http(403, _, _): return .failed("key 不对,或没有权限")
        case .http(400, let body, _) where sentImage:
            return .failed("接口返回 HTTP 400:\(ModelError.excerpt(body))。也可能是不收图,可以关掉「能看图」再试")
        case .http(let code, let body, _): return .failed("接口返回 HTTP \(code):\(ModelError.excerpt(body))")
        case .timedOut: return .failed(timedOut)
        case .transportFailed(let why): return .failed("连不上:\(ModelError.excerpt(why))")
        case .noAPIKey, .badResponse: return .failed(error.description)
        }
    }

    /// 64×64 的白图
    private static var blankImage: Data? {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                            samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let pixels = bitmap.bitmapData else { return nil }
        memset(pixels, 0xFF, bitmap.bytesPerRow * bitmap.pixelsHigh)
        return bitmap.representation(using: .jpeg, properties: [:])
    }
}
