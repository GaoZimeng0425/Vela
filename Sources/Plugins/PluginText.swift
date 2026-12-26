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

    static func hasControls(_ text: String, allowing: Set<Unicode.Scalar> = []) -> Bool {
        text.unicodeScalars.contains { isUnsafe($0) && !allowing.contains($0) }
    }

    /// 单行的给人看的文字
    static func line(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isUnsafe($0) }))
    }

    /// 多行说明:只留换行;制表符换成空格,删掉会把前后的字粘在一起
    static func block(_ text: String) -> String {
        let spaced = text.unicodeScalars.map { $0 == "\t" ? " " : $0 }
        return String(String.UnicodeScalarView(spaced.filter { $0 == "\n" || !isUnsafe($0) }))
    }

    /// 屏幕上看不见的:零宽、软连字符、标签字符、变体选择符一类。只用在命令上,说明文字里的 emoji 靠它们拼起来
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint
    }

    /// 给人看的命令:换行显示成 ⏎、制表符成 ⇥,别的看不见的成 U+FFFD,不让它比实际短。
    /// 连着 4 个以上的空白收成「␣×个数」(里面有换行的前面带 ⏎):不让一长串把后面的命令顶出视野
    static func commandLine(_ command: String, _ arguments: [String]) -> String {
        var shown = String.UnicodeScalarView()
        var blanks: [Unicode.Scalar] = []
        func flush() {
            if blanks.count < 4 {
                shown.append(contentsOf: blanks.map(visible))
            } else {
                shown.append(contentsOf: ((blanks.contains("\n") ? "⏎" : "") + "␣×\(blanks.count)").unicodeScalars)
            }
            blanks = []
        }
        for scalar in ([command] + arguments).joined(separator: " ").unicodeScalars {
            if scalar.properties.isWhitespace || visible(scalar) == "\u{FFFD}" {
                blanks.append(scalar)
            } else {
                flush()
                shown.append(scalar)
            }
        }
        flush()
        return String(shown)
    }

    private static func visible(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar {
        case "\n": "⏎"
        case "\t": "⇥"
        // 盲文空白不算空白字符,也不算零宽,可画出来什么都没有
        case "\u{2800}": "\u{FFFD}"
        default: isUnsafe(scalar) || isInvisible(scalar) ? "\u{FFFD}" : scalar
        }
    }

    /// 会执行或当标识用的每一处;出现就拒装,不悄悄改
    static func check(
        services: [PluginProcessSpec], servers: [PluginServer], skills: [String], parameters: [PluginParameter]
    ) throws(PluginManifestError) {
        func refuse(_ texts: [String], _ place: String, allowing: Set<Unicode.Scalar> = []) throws(PluginManifestError) {
            if texts.contains(where: { hasControls($0, allowing: allowing) }) { throw .controlCharacters(place) }
        }
        // 只有参数可以带换行和制表符:python -c、sh -c 的多行脚本
        let inScripts: Set<Unicode.Scalar> = ["\n", "\t"]
        for service in services {
            let place = "services.\(service.name)"
            try refuse([service.command] + Array(service.environment.keys), place)
            try refuse(service.arguments, place, allowing: inScripts)
        }
        for server in servers {
            let place = "服务「\(server.name)」"
            switch server.transport {
            case let .stdio(command, arguments, environment):
                try refuse([command] + Array(environment.keys), place)
                try refuse(arguments, place, allowing: inScripts)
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
