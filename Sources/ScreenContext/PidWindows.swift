import AgentCore
import CoreGraphics
import Foundation

/// 某一点最上面的那扇窗口
public struct TopWindow: Sendable, Equatable {
    public let pid: pid_t
    public let layer: Int
    public let ownerName: String?

    public init(pid: pid_t, layer: Int = 0, ownerName: String? = nil) {
        self.pid = pid
        self.layer = layer
        self.ownerName = ownerName
    }

    /// 系统菜单栏:属主和层级两个都对上才算。它归 Window Server,前台是谁它就是谁的
    public var isMenuBar: Bool {
        ownerName == "Window Server" && layer == Int(CGWindowLevelForKey(.mainMenuWindow))
    }

    /// 已经把 target 切到前台时,真鼠标能不能点在这扇窗口上。自家的窗口哪一层都不行
    public func admitsClick(for target: pid_t) -> Bool {
        !OwnProcess.owns(pid) && (pid == target || isMenuBar)
    }
}

/// 「这个进程有没有普通窗口盖住这个点」:后台动作只认目标应用自己的窗口,不管它在不在最上层、
/// 别的应用或 Vela 的窗口盖没盖着(ADR-0015 第 6 条)
public enum PidWindows {
    public static func covers(pid: pid_t, point: CGPoint) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return false }
        return covers(pid: pid, point: point, in: windows)
    }

    /// 真鼠标点在这里会落到谁身上:最上层盖住该点的看得见的窗口,不限层级,Vela 自己的浮窗也算;
    /// 只越过点击穿过的自家窗口(指点覆盖窗)
    public static func topOwner(at point: CGPoint) -> TopWindow? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        return topOwner(at: point, in: windows, clickThrough: ClickThroughWindows.current)
    }

    static func topOwner(at point: CGPoint, in windows: [[String: Any]], clickThrough: Set<CGWindowID>) -> TopWindow? {
        let top = windows.first { window in // 前到后
            guard (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point)
            else { return false }
            let number = (window[kCGWindowNumber as String] as? NSNumber).map { CGWindowID($0.uint32Value) }
            return number.map { !clickThrough.contains($0) } ?? true
        }
        guard let top, let pid = top[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        return TopWindow(pid: pid, layer: top[kCGWindowLayer as String] as? Int ?? 0,
                         ownerName: top[kCGWindowOwnerName as String] as? String)
    }

    /// 纯函数(测试喂合成的窗口清单):层 0、看得见、属于这个进程、盖住该点
    static func covers(pid: pid_t, point: CGPoint, in windows: [[String: Any]]) -> Bool {
        windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds)
            else { return false }
            return rect.contains(point)
        }
    }
}
