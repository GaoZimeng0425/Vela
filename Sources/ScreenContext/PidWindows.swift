import CoreGraphics
import Foundation

/// 「这个进程有没有普通窗口盖住这个点」:后台动作只认目标应用自己的窗口,不管它在不在最上层、
/// 别的应用或 Vela 的窗口盖没盖着(ADR-0015 第 6 条)
public enum PidWindows {
    public static func covers(pid: pid_t, point: CGPoint) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return false }
        return covers(pid: pid, point: point, in: windows)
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
