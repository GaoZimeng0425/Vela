import Foundation
import Testing
@testable import Plugins

private func parameter(_ type: PluginParameter.Kind, required: Bool = false, multiple: Bool = false,
                       min: Double? = nil, max: Double? = nil, options: [String]? = nil) -> PluginParameter {
    PluginParameter(key: "k", type: type, title: "t", summary: "d", required: required, sensitive: false,
                    multiple: multiple, defaultValue: nil, minimum: min, maximum: max, options: options)
}

private func check(_ parameter: PluginParameter, _ value: PluginValue?, kind: PluginFileKind? = nil) -> String? {
    parameter.problem(with: value) { _ in kind }
}

struct PluginParameterTests {
    @Test func requiredAndOptional() {
        #expect(check(parameter(.string, required: true), nil) == "必填")
        #expect(check(parameter(.string, required: true), .string("")) == "必填")
        #expect(check(parameter(.string), nil) == nil)
    }

    @Test func numbers() {
        let interval = parameter(.number, min: 5, max: 3600)
        #expect(check(interval, .number(15)) == nil)
        #expect(check(interval, .string("15")) == nil)
        #expect(check(interval, .number(4)) == "要填 5 到 3600 之间的数")
        #expect(check(interval, .string("abc")) == "要填 5 到 3600 之间的数")
        #expect(check(parameter(.number, min: 1), .number(0)) == "要填不小于 1 的数")
        #expect(check(parameter(.number, max: 2.5), .number(3)) == "要填不大于 2.5 的数")
        #expect(check(parameter(.number), .bool(true)) == "要填一个数")
    }

    @Test func foldersAndFiles() {
        #expect(check(parameter(.directory), .string("/x")) == "这个文件夹不存在")
        #expect(check(parameter(.directory), .string("/x"), kind: .file) == "这个文件夹不存在")
        #expect(check(parameter(.directory), .string("/x"), kind: .directory) == nil)
        #expect(check(parameter(.file), .string("/x")) == "这个文件不存在")
    }

    @Test func otherKinds() {
        #expect(check(parameter(.boolean), .string("yes")) == "只能是开或关")
        #expect(check(parameter(.string, options: ["a", "b"]), .string("c")) == "只能从这几个里选:a、b")
        #expect(check(parameter(.string), .list(["a"])) == "只能填一个值")
        #expect(check(parameter(.string, multiple: true), .list(["a,b"])) == "单个值里不能有逗号")
        #expect(check(parameter(.string, multiple: true), .list(["a", "b"])) == nil)
        #expect(check(parameter(.string, required: true, multiple: true), .list([])) == "必填")
    }

    @Test func textForm() {
        #expect(PluginValue.number(15).text == "15")
        #expect(PluginValue.number(2.5).text == "2.5")
        #expect(PluginValue.bool(true).text == "true")
        #expect(PluginValue.list(["a", "b"]).text == "a,b")
    }
}
