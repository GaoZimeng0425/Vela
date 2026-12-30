import AgentCore
import CoreGraphics
import Foundation
import ScreenContext

// MARK: - 动作工具共用的小件(ADR-0011:ref 语义定位优先,坐标兜底;各工具各占一个文件)

/// 票 C3(显示器拓扑):坐标只在采它时的显示器布局下有意义——拔/插显示器、改分辨率后,
/// 旧截图的坐标可能整体错位。能**强制**的那部分是全局并集:出了并集一定无效;
/// 并集内的错位无法免证检测,靠 look 结果的年龄标注 + 每轮重采兜底。
/// 读不到显示器信息时返回 infinite(fail-open:拦不住比全拦死好)。
/// 经工具参数注入(ClickTool/ScrollTool 的 screens),不做进程级可换状态。
enum ScreenGeometry {
    static let liveUnion: @Sendable () -> CGRect = {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return .infinite }
        return ids.prefix(Int(count)).reduce(CGRect.null) { $0.union(CGDisplayBounds($1)) }
    }
}

/// 用户物理输入竞争检测(票 A-3,Peekaboo 同思路):比对动作前后 HID 状态的
/// 鼠标事件计数,减去我们自己投递的事件数——余量为正 = 执行期间有真人鼠标输入。
/// 经工具参数注入(ClickTool 的 physical),不做进程级可换状态。
enum PhysicalInput {
    /// 真实现:mouseMoved + 左/右 mouseDown 计数之和(与用户物理输入同源的状态)
    static let liveCounter: @Sendable () -> Int64 = {
        [.mouseMoved, .leftMouseDown, .rightMouseDown].reduce(Int64(0)) {
            $0 + Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
    }
}

// MARK: - 共用

func nonEmpty(_ s: String?) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
    return s
}

/// ref 查不到 = 屏幕已变、快照已换代(未投递,换法重试安全)。
/// 补一句自救的路(ADR-0057,DashScope 同款「错误消息里写清下一步」):用选择器重新指一次就能拿到新 ref
func staleRef(_ ref: String) -> ToolResult {
    ToolResult(effect: .rejected, detail: "\(ref) 已失效(屏幕已变),请按最新屏幕观察里的编号重试,或用选择器对着它重新指一次")
}

/// 成功回执的标注(ADR-0057 决定 3):句柄是按特征重找到的(ref 改绑过)时追加,
/// 让模型知道这个 ref 已接回新元素。失败的回执不标注(没执行成功)
func notingRefound(_ result: ToolResult, handle: (any UIElementHandle)?) -> ToolResult {
    guard let handle, handle.refoundByFingerprint, result.ok else { return result }
    return ToolResult(ok: result.ok, detail: result.detail + "(按特征重找到)", image: result.image, effect: result.effect)
}
