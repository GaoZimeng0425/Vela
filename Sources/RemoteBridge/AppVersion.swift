import Foundation

/// 回给手机的应用版本(`MetaService.GetVersion`):与业务无关,数据源全没接上时也能答。
/// `contract` 与 `contractRevision` 由这里定死,组装根只给前两项
public struct AppVersion: Sendable, Equatable {
    /// Vela 的 CFBundleShortVersionString
    public var version: String
    /// Vela 的 CFBundleVersion
    public var build: String

    public init(version: String, build: String) {
        self.version = version
        self.build = build
    }

    /// 契约名,固定
    public static let contract = "vela.remote.v1"

    /// v1 内只加不改的修订号,从 1 起;改了契约、加了新字段就加一,客户端据此判断服务端认不认某个新字段。
    /// 2 = 附件与行上的时刻;3 = 推送服务(ADR-0061)
    public static let contractRevision = 3

    /// 从运行中的 app 读(`Info.plist`);测试进程里没有 app 包,两项都是空的
    public static var runningApp: AppVersion {
        let info = Bundle.main.infoDictionary ?? [:]
        return AppVersion(
            version: info["CFBundleShortVersionString"] as? String ?? "",
            build: info["CFBundleVersion"] as? String ?? "")
    }
}
