import AgentCore
import AppKit
import CommonTools
import ComputerUse
import Permissions
import Provider
import ScreenContext
import Session
import Transcriber

/// `--selftest`:不装配应用的自检。这里不许碰 `AppEnvironment.shared`:正式那份多半正开着,
/// 装配一次就会接上它的对话、清掉它的插件进程
enum Selftest {
    @MainActor
    static func start() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let args = CommandLine.arguments
        if args.contains("llm") {
            runLLM()
        } else if args.contains("asr-baseline") {
            runASRBaseline(dir: optionValue(after: "asr-baseline", in: args))
        } else if args.contains("asr-smoke") {
            runASRSmoke(dir: optionValue(after: "asr-smoke", in: args))
        } else if args.contains("thinking") {
            runThinking(scope: optionValue(after: "thinking", in: args))
        } else {
            runModules()
        }
        app.run()
    }

    /// --selftest 的子命令词表(optionValue 据此不把另一个子命令误当目录值)。
    private static let keywords: Set<String> = ["llm", "asr-baseline", "asr-smoke", "thinking"]

    /// 子命令后跟的位置参数(目录等);不以 `-` 开头且不是另一个子命令才算值。
    private static func optionValue(after keyword: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: keyword), index + 1 < args.count else { return nil }
        let next = args[index + 1]
        return next.hasPrefix("-") || keywords.contains(next) ? nil : next
    }

    /// `--selftest asr-baseline [目录]`:语料逐条跑分(工单 04)。
    @MainActor
    static func runASRBaseline(dir: String?) {
        VelaHome.prepare() // 语料在数据根目录下
        Task {
            await ASRBaselineRunner.run(dir: dir.map { URL(fileURLWithPath: $0) })
            NSApp.terminate(nil)
        }
    }

    /// `--selftest asr-smoke [目录]`:一键生成 say 合成冒烟语料(工单 04)。
    @MainActor
    static func runASRSmoke(dir: String?) {
        VelaHome.prepare() // 语料在数据根目录下
        Task {
            await ASRSmokeCorpus.generate(dir: dir.map { URL(fileURLWithPath: $0) })
            NSApp.terminate(nil)
        }
    }

    /// `--selftest m1`:不进 UI 的模块自检汇总,跑完退出(各模块现建一份,不经组装根)
    @MainActor
    static func runModules() {
        Task {
            print("== Vela M1 selftest ==")

            // 权限快照
            let reports = await PermissionCenter().snapshot()
            for r in reports { print("perm \(r.item.rawValue): \(String(describing: r.state))") }

            // 转写管道自检(合成 PCM,不占麦克风;需语音识别权限)
            await ASRSelftest.run()

            // 注入:干跑捕获(不注入文字,仅报告目标判定)
            TextInjector().captureTarget()

            // 屏幕观察:前台窗口 AX 快照(大脑每轮看到的就是这段)
            let started = ContinuousClock.now
            let snapshot = await Task.detached { await AXSnapshotter().capture() }.value
            print("snapshot: \(snapshot.elements.count) 元素 / \(snapshot.texts.count) 段文字,耗时 \(ContinuousClock.now - started)")
            print(ScreenSensor.render(snapshot).split(separator: "\n").prefix(25).joined(separator: "\n"))

            print("== selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }
}

// MARK: - `--selftest llm`:真端点冒烟(只发合成数据:不读屏、不执行任何动作)

extension Selftest {
    @MainActor
    private static func runLLM() {
        Task {
            print("== Vela LLM selftest(合成数据)==")
            let resolved = ModelKeyResolver.live().resolve(.default)
            resolved.problem.map { print("llm: \($0)") }
            guard let key = resolved.key else {
                print("llm: 智谱地址没有可用的 key(设置的「模型」页或 ZAI_API_KEY)")
                NSApp.terminate(nil)
                return
            }
            var rows = await LLMBenchmark.run(
                candidates: ["glm-5.3", "glm-5.3-flash", "glm-5.3-flashx", "glm-5-turbo"],
                effort: "low", reps: 3, tools: ToolRegistry().specs, key: key)
            rows.sort { (Double($0.correct) / Double(max($0.total, 1)), $0.medianMs ?? .infinity)
                < (Double($1.correct) / Double(max($1.total, 1)), $1.medianMs ?? .infinity)
            }
            print("== 决策模型基准(正确率优先,延迟看中位;判据见工单 10)==")
            for row in rows {
                let median = row.medianMs.map { String(format: "%.0fms", $0) } ?? "n/a"
                let detail = LLMBenchmark.scenarios
                    .map { "\($0.id)=\(row.perScenario[$0.id] ?? 0)/3" }.joined(separator: " ")
                print("llm-bench \(row.candidate): \(row.correct)/\(row.total) 正确 | 中位 \(median) | 失败 \(row.failures) | \(detail)")
            }
            // 用量与结束原因的形状(ADR-0026 第 3 节):文本模型带着工具目录发一次
            await Self.probeBrain(key: key, effort: "low")
            await Self.probeVision(key: key)
            print("== LLM selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }

    /// 文本模型 + 工具目录:验证流式文本增量与 tool_stream 分片拼接。
    private static func probeBrain(key: String, effort: String?) async {
        var config = OpenAICompatibleClient.Config(apiKey: key)
        config.reasoningEffort = effort
        let brain = OpenAICompatibleClient(config: config)
        let request = ModelRequest(
            system: "你是 macOS 语音助手的大脑,通过调用工具完成任务。每轮只调用一个工具。",
            items: [
                .user("用户说:「在搜索框里输入 hello」"),
                .observation(Observation(text: "【屏幕观察】应用:Safari\n可操作元素:\n[e1] textfield「搜索」 @(400,60)\n[e2] button「前往」 @(700,60)")),
            ],
            tools: ToolRegistry().specs)
        let started = ContinuousClock.now
        var firstDelta: Duration?
        do {
            for try await event in brain.stream(request) {
                switch event {
                case .textDelta:
                    if firstDelta == nil { firstDelta = ContinuousClock.now - started }
                // 用量与结束原因照实打印:拿它对接口回报的字段形状(ADR-0026 第 3 节)
                case .usage(let usage):
                    print("brain: usage 输入=\(usage.input) 输出=\(usage.output) 合计=\(usage.total) "
                        + "缓存输入=\(usage.cachedInput.map(String.init) ?? "没报") 思考输出=\(usage.reasoningOutput.map(String.init) ?? "没报")")
                case .finished(let reason):
                    print("brain: finish=\(reason)")
                case .done(let message):
                    print("brain(effort=\(effort ?? "默认")): 总耗时 \(ContinuousClock.now - started),首字 \(firstDelta.map { "\($0)" } ?? "无文本")")
                    print("brain: text=「\(message.text)」")
                    for call in message.calls { print("brain: call \(call.name) id=\(call.id) args=\(call.arguments.encoded())") }
                }
            }
        } catch {
            print("brain: 失败 \(error)")
        }
    }

    /// 视觉模型(look 通道):白底 800×600,红方块中心 (300,200),问坐标。
    private static func probeVision(key: String) async {
        var config = OpenAICompatibleClient.Config(apiKey: key)
        config.model = "glm-5.3-flash"
        let look = LookTool(vision: OpenAICompatibleClient(config: config), screenshot: { Self.syntheticJPEG() })
        let started = ContinuousClock.now
        let result = await look.execute(ToolCall(name: "look", args: ["question": "红色方块的中心坐标是多少?"]))
        print("vision: 耗时 \(ContinuousClock.now - started) 期望≈(300,200) → \(result)")
    }

    private static func syntheticJPEG() -> Data? {
        let width = 800, height = 600
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        // CG 原点在左下:顶部坐标 y=200 → 底部坐标 600-200
        ctx.fill(CGRect(x: 300 - 40, y: Double(height) - 200 - 40, width: 80, height: 80))
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}
