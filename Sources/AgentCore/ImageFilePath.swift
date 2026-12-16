import Foundation

/// read_image 的图片路径:门控(按文件夹放行)与工具共用一套解析,两处各解析一次、规则相同。
/// 两次之间有人换掉符号链接,读到的可能不是放行卡上那个文件夹里的(要先经放行跑命令才造得出,风险低)。
/// 只收绝对路径或 ~ 开头的;解析过符号链接(真实路径),文件不存在、是文件夹的如实说明。
public enum ImageFilePath {
    public enum Resolution: Sendable, Equatable {
        /// 真实路径(符号链接已解析)
        case file(URL)
        /// 收不了的原因(原样作为失败回喂)
        case invalid(String)
    }

    public static func resolve(_ raw: String?) -> Resolution {
        let path = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !path.isEmpty else { return .invalid("read_image 缺少图片文件路径 file") }
        guard path.hasPrefix("/") || path.hasPrefix("~") else {
            return .invalid("图片路径要写绝对路径或以 ~ 开头(如 ~/Desktop/a.png),收到的是「\(path)」")
        }
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return .invalid("路径里的 ~ 展开不了:「\(path)」") }
        guard let real = realPath(expanded) else { return .invalid("图片文件不存在:\(path)") }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .invalid("这是文件夹,不是图片文件:\(path)")
        }
        return .file(URL(fileURLWithPath: real))
    }

    /// 符号链接全部解析后的真实路径(文件不存在 = nil)。不用 URL.resolvingSymlinksInPath:它会把 /private 前缀剥掉
    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
