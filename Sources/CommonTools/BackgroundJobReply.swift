import AgentCore
import Foundation

/// wait_script 与 stop_script 共用的取参与说法:同一种情形,两边回给模型的话一样。
enum BackgroundJobReply {
    /// 任务号:去首尾空白;没写、只有空白都算缺
    static func job(in call: ToolCall) -> String? {
        guard let job = call.string("job")?.trimmingCharacters(in: .whitespacesAndNewlines), !job.isEmpty else { return nil }
        return job
    }

    /// 命令跑了一段才断:可能已做事 → uncertain(与前台超时同一个口径)
    static func broken(_ reason: String) -> ToolResult {
        ToolResult(ok: false, detail: reason, effect: .uncertain)
    }

    static func unknown(_ job: String) -> ToolResult {
        ToolResult(effect: .rejected, detail: "没有 \(job) 这条后台命令:任务号照 run_script 放后台时返回的写")
    }

    /// 跑了多久,给模型看的写法:只留最大的两级单位(「3 分 5 秒」「2 小时 5 分」)
    static func spelled(_ duration: Duration) -> String {
        let seconds = duration.components.seconds
        switch seconds {
        case ..<1: return "不到 1 秒"
        case ..<60: return "\(seconds) 秒"
        case ..<3_600: return "\(seconds / 60) 分 \(seconds % 60) 秒"
        default: return "\(seconds / 3_600) 小时 \(seconds % 3_600 / 60) 分"
        }
    }
}
