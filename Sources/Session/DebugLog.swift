import Foundation

/// 调试打点(`VELA_DEBUG_EVENTS=1` 时写 stderr)。全仓共用这一份,别再造副本。
/// nonisolated:落盘等后台路径也要打点(FileHandle.stderr 写是线程安全的)。
public enum DebugLog {
    public static func write(_ message: String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write(Data("[vela-agent] \(message)\n".utf8))
        }
    }
}
