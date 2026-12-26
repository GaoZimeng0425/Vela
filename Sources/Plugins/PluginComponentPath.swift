import Foundation

/// 清单里指向插件内文件的路径:要 ./ 开头、不许 ..(设计 b.4 第 7 条)
enum PluginComponentPath {
    /// 返回去掉 ./ 之后的相对路径;插件根是空字符串
    static func relative(_ path: String) throws(PluginManifestError) -> String {
        if path == "." { return "" }
        // 按标量切:「/」后面跟组合字符时,按字形看就不是分隔符了
        let parts = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true).map { String($0) }
        if path.unicodeScalars.first == "/" || parts.contains("..") { throw .pathOutside(path) }
        guard path.unicodeScalars.starts(with: "./".unicodeScalars) else { throw .pathNotRelative(path) }
        return parts.filter { $0 != "." }.joined(separator: "/")
    }
}

/// skill:默认的 skills/ 加上清单里另写的,每个是一个带 SKILL.md 的目录
enum PluginSkillParser {
    static func skills(_ value: Any?, files: PluginFiles) throws(PluginManifestError) -> [String] {
        let extra = if let one = value as? String { [one] } else { try PluginJSON.strings(value, place: "skills") }
        var found: [String] = []
        let roots = ["skills"] + (try extra.map { path throws(PluginManifestError) in try PluginComponentPath.relative(path) })
        for root in roots {
            let prefix = root.isEmpty ? "" : root + "/"
            let children = (files.list(root) ?? []).map { prefix + $0 }.filter { files.read($0 + "/SKILL.md") != nil }
            // 写的就是一个 skill 目录本身
            let own = !root.isEmpty && files.read(prefix + "SKILL.md") != nil ? [root] : []
            found += (own + children).filter { !found.contains($0) }
        }
        return found
    }
}
