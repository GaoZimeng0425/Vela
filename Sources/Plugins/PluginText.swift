import Foundation

/// 清单里的文字怎么对待控制字符与双向文字控制符:给人看的去掉,会执行或当标识用的有就拒装
enum PluginText {
    private static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: isBidiControl(scalar)
        }
    }

    static func hasControls(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isUnsafe)
    }

    /// 单行的给人看的文字
    static func line(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isUnsafe($0) }))
    }

    /// 多行说明:只留换行
    static func block(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || !isUnsafe($0) }))
    }

    /// 会执行或当标识用的每一处;出现就拒装,不悄悄改
    static func check(
        services: [PluginProcessSpec], servers: [PluginServer], skills: [String], parameters: [PluginParameter]
    ) throws(PluginManifestError) {
        func refuse(_ texts: [String], _ place: String) throws(PluginManifestError) {
            if texts.contains(where: hasControls) { throw .controlCharacters(place) }
        }
        for service in services {
            try refuse([service.command] + service.arguments + Array(service.environment.keys), "services.\(service.name)")
        }
        for server in servers {
            let place = "服务「\(server.name)」"
            switch server.transport {
            case let .stdio(command, arguments, environment):
                try refuse([command] + arguments + Array(environment.keys), place)
            case let .http(url, headers):
                try refuse([url] + Array(headers.keys) + Array(headers.values), place)
            }
        }
        for skill in skills {
            try refuse([skill], "skill「\(skill)」")
        }
        for parameter in parameters {
            let defaults: [String] = switch parameter.defaultValue {
            case let .string(value): [value]
            case let .list(values): values
            default: []
            }
            try refuse(defaults, "参数「\(parameter.key)」的 default")
        }
    }
}
