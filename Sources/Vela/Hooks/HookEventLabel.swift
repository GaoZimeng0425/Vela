import AgentCore

/// 钩子能挂的 18 个事件给人看的名字(ADR-0028 第 12 节的表;事件名是 DSH 的写法,不自起一套)。设置页挑事件时用
enum HookEventLabel {
    static let text: [String: String] = [
        "agent/run-start": "运行开始",
        "agent/inbox/claimed": "用户的话进来时",
        "agent/pre-step": "步边界",
        "agent/pre-compaction": "压缩之前",
        "agent/observation": "取观察之后",
        "agent/request": "请求发出前",
        "agent/request-error": "请求出错后",
        "agent/reply": "回复入账前",
        "tools/plan": "调用编排",
        "tools/pre-execute": "调用执行前",
        "tools/post-execute": "工具结果入账前",
        "agent/turn-stopping": "一轮收尾",
        "agent/turn-end": "一轮结束",
        "agent/run-end": "运行结束",
        "agent/assistant-stream-start": "思考中",
        "agent/assistant-stream-chunk": "文字增量",
        "tools/executing": "执行中",
        "tools/result": "执行完",
    ]

    /// 挑选时显示的一行:中文名加事件名
    static func menuTitle(_ event: String) -> String {
        "\(text[event] ?? "循环里没有的时刻") · \(event)"
    }
}

extension HookRule {
    /// 这一条是哪一条:同一个事件上 server、tool 都相同就算重复(读的时候查),所以它能当清单里的标识
    var identity: String { "\(event) \(hookName)" }

    /// 时限换算成秒(可以带小数):写成文件、给页面显示都用它
    var timeoutSeconds: Double {
        let parts = timeout.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
