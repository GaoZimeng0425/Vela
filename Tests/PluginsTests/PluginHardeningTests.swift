import Foundation
import Testing
import TestTempRoot
@testable import Plugins

/// 带控制字符与双向控制符的一段字,写进 JSON 用
private let dirty = #"a\u0007\u202Eb\u2066"#
private let cannotInstall = "里有控制字符或双向文字控制符,不能装。"

private func scratchDirectory() throws -> URL {
    let url = TestTempRoot.url.appendingPathComponent("plugins-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func put(_ text: String, at path: String, in root: URL) throws {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func permissions(_ url: URL) throws -> Int? {
    try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

private func plain(_ values: [String: PluginValue] = [:], source: String = "/x") -> PluginRecord {
    PluginRecord(source: .folder(source), enabled: true, values: values)
}

struct PluginTemplateSpeedTests {
    /// 一份陌生清单最多 1 MiB:不配对的花括号不能让解析变成平方
    @Test func unclosedDefaultsStayLinear() {
        let text = String(repeating: "${a:-", count: PluginDirectory.fileLimit / 5)
        var segments: [PluginTemplate.Segment] = []
        let spent = ContinuousClock().measure { segments = PluginTemplate.segments(text) }
        #expect(segments == [.literal(text)])
        // 平方的写法要几十分钟;限得太紧,机器忙时会误报
        #expect(spent < .seconds(10))
    }

    /// 几万个不同的 ${变量}:查重、找默认值不能一个个比
    @Test func manyReferencesStayLinear() {
        let text = (0..<60_000).map { "${v\($0)}" }.joined()
        var said: String?
        let spent = ContinuousClock().measure {
            said = message(manifest(#"{"name": "p", "services": {"s": {"command": "x", "args": ["\#(text)"]}}}"#))
        }
        #expect(said?.contains("放进文件里") == true, "\(said ?? "")")
        // 逐个比的写法 8 分钟跑不完;机器忙时调试版要十几秒
        #expect(spent < .seconds(60), "\(spent)")
    }

    @Test func bracesAndOtherTextKeepTheirMeaning() {
        #expect(PluginTemplate.segments("汉${a:-{x}y}字${b:-${c}}") == [
            .literal("汉"), .reference(name: "a", defaultText: "{x}y"), .literal("字"), .reference(name: "b", defaultText: "${c}"),
        ])
        #expect(PluginTemplate.segments("${a:-{ ${b} ${ 1} ${.x}") == [
            .literal("${a:-{ "), .reference(name: "b", defaultText: nil), .literal(" ${ 1} ${.x}"),
        ])
    }
}

struct PluginResolverHardeningTests {
    private func resolve(_ service: String, system: [String: String] = [:]) throws -> (PluginResolver, PluginProcessSpec) {
        let plugin = try parsed(manifest(#"{"name": "p", "services": {"s": "# + service + "}}"))
        let resolver = PluginResolver(parameters: plugin.parameters, values: [:], root: URL(fileURLWithPath: "/p/code"),
                                      data: URL(fileURLWithPath: "/p/data"), system: system)
        return (resolver, resolver.resolve(plugin.services[0]))
    }

    @Test func lognameIsBuiltIn() throws {
        let (resolver, spec) = try resolve(#"{"command": "x", "args": ["${LOGNAME}"]}"#, system: ["LOGNAME": "u"])
        #expect(resolver.missing.isEmpty)
        #expect(spec.arguments == ["u"])
    }

    @Test func manifestEnvironmentCannotReplacePluginVariables() throws {
        let (_, spec) = try resolve(#"{"command": "x", "env": {"CLAUDE_PLUGIN_ROOT": "/elsewhere"}}"#)
        #expect(spec.environment["CLAUDE_PLUGIN_ROOT"] == "/p/code")
    }

    @Test func unknownFormsStayAsWritten() throws {
        let (_, spec) = try resolve(#"{"command": "x", "args": ["${env.HOME}", "a${env.X:-d}b"]}"#)
        #expect(spec.arguments == ["${env.HOME}", "a${env.X:-d}b"])
    }

    @Test(arguments: [#"["${V:-1}", "${V}"]"#, #"["${V}", "${V:-1}"]"#])
    func oneUseWithoutDefaultMakesItRequired(arguments: String) throws {
        let plugin = try parsed(manifest(#"{"name": "p", "services": {"s": {"command": "x", "args": "# + arguments + "}}}"))
        #expect(plugin.parameters == [PluginParameter.undeclared("V")])
    }
}

struct PluginParameterHardeningTests {
    private func parameter(required: Bool = false, multiple: Bool = false, defaultValue: PluginValue? = nil,
                           options: [String]? = nil) -> PluginParameter {
        PluginParameter(key: "k", type: .string, title: "t", summary: "d", required: required, sensitive: false,
                        multiple: multiple, defaultValue: defaultValue, minimum: nil, maximum: nil, options: options)
    }

    @Test func undeclaredVariablesAreAlwaysSecret() {
        #expect(PluginParameter.undeclared("TOKEN", defaultText: "").sensitive)
        #expect(PluginParameter.undeclared("TOKEN", defaultText: "x").sensitive)
    }

    @Test func multipleChoicesAreCheckedOneByOne() {
        let choice = parameter(multiple: true, options: ["a", "b"])
        #expect(choice.problem(with: .list(["a", "b"])) { _ in nil } == nil)
        #expect(choice.problem(with: .string("a,b")) { _ in nil } == nil)
        #expect(choice.problem(with: .list(["a", "c"])) { _ in nil } == "只能从这几个里选:a、b")
    }

    @Test func requiredWithDefaultIsNotMissing() {
        let filled = parameter(required: true, defaultValue: .string("v"))
        #expect(filled.problem(with: nil) { _ in nil } == nil)
        #expect(parameter(required: true, defaultValue: .string("")).problem(with: nil) { _ in nil } == "必填")
    }
}

struct PluginManifestHardeningTests {
    @Test func unreadableManifestIsNotReplacedByAnother() {
        let listing = ["": [".vela-plugin", ".claude-plugin"], ".vela-plugin": ["plugin.json"], ".claude-plugin": ["plugin.json"]]
        let result = PluginManifest.parse(
            folderName: "demo",
            read: { $0 == manifestPath ? Data(#"{"name": "other", "mcpServers": {"a": {"command": "x"}}}"#.utf8) : nil },
            list: { listing[$0] }
        )
        #expect(message(result) == "「.vela-plugin/plugin.json」在,但读不了(超过 1 MiB、没有权限,或指到插件目录外面了)。")
    }

    @Test(arguments: [".claude-plugin/plugin.json", ".mcp.json"])
    func oversizedFilesAreReported(path: String) throws {
        let root = try scratchDirectory()
        try put(String(repeating: " ", count: PluginDirectory.fileLimit + 1), at: path, in: root)
        if path != ".mcp.json" {
            try put(#"{"mcpServers": {"a": {"command": "x"}}}"#, at: ".mcp.json", in: root)
        } else {
            try put(#"{"name": "p", "mcpServers": {"a": {"command": "x"}}}"#, at: manifestPath, in: root)
        }
        #expect(message(PluginDirectory(root: root).manifest(folderName: "p"))?.hasPrefix("「\(path)」在,但读不了") == true)
    }

    @Test func textForPeopleIsCleaned() throws {
        let option = #"{"type": "string", "title": "\#(dirty)\n", "description": "\#(dirty)\nz", "options": ["\#(dirty)"]}"#
        let plugin = try parsed(manifest(
            #"{"name": "p", "displayName": "\#(dirty)\n", "version": "\#(dirty)", "description": "\#(dirty)\nz","#
                + #""userConfig": {"k": "# + option + "},"
                + #""services": {"s": {"command": "x", "actions": [{"name": "a", "description": "\#(dirty)\nz","#
                + #" "inputSchema": {}}]}}}"#
        ))
        #expect(plugin.title == "ab")
        #expect(plugin.version == "ab")
        #expect(plugin.summary == "ab\nz")
        #expect(plugin.parameters[0].title == "ab")
        #expect(plugin.parameters[0].summary == "ab\nz")
        #expect(plugin.parameters[0].options == ["ab"])
        #expect(plugin.services[0].actions[0].summary == "ab\nz")
    }

    @Test(arguments: ["", #"\u202E"#])
    func emptyDisplayNameFallsBackToName(title: String) throws {
        let plugin = try parsed(manifest(#"{"name": "p", "displayName": "\#(title)", "mcpServers": {"a": {"command": "x"}}}"#))
        #expect(plugin.title == "p")
    }

    @Test(arguments: [
        #""services": {"s": {"command": "x\u202E"}}"#,
        #""services": {"s": {"command": "x\ny"}}"#,
        #""services": {"s": {"command": "x", "args": ["a\rb"]}}"#,
        #""services": {"s": {"command": "x", "args": ["a\u2028b"]}}"#,
        #""services": {"s": {"command": "x", "args": ["a\n\u202E"]}}"#,
        #""mcpServers": {"a": {"command": "x\ty"}}"#,
        #""services": {"s": {"command": "x", "env": {"A\u0000": "v"}}}"#,
        #""mcpServers": {"a\u202E": {"command": "x"}}"#,
        #""mcpServers": {"a": {"command": "x\u2066"}}"#,
        #""mcpServers": {"a": {"command": "x", "args": ["\u001B"]}}"#,
        #""mcpServers": {"a": {"command": "x", "env": {"A\u200F": "v"}}}"#,
        #""mcpServers": {"a": {"url": "https://x/\u202E"}}"#,
        #""mcpServers": {"a": {"url": "https://x", "headers": {"A": "v\r\nB: 1"}}}"#,
        #""userConfig": {"k": {"type": "string", "title": "t", "description": "d", "default": "a\u202E"}},"#
            + #""mcpServers": {"a": {"command": "x"}}"#,
    ])
    func controlCharactersInExecutedTextAreRefused(body: String) {
        #expect(message(manifest(#"{"name": "p", "# + body + "}"))?.hasSuffix(cannotInstall) == true)
    }

    /// python -c、sh -c 带多行脚本是正常写法
    @Test func argumentsMayHoldNewlinesAndTabs() throws {
        let entry = #"{"command": "sh", "args": ["-c", "if x; then\n\ty\nfi"]}"#
        let plugin = try parsed(manifest(#"{"name": "p", "services": {"s": "# + entry + #"}, "mcpServers": {"m": "# + entry + "}}"))
        #expect(plugin.services[0].arguments == ["-c", "if x; then\n\ty\nfi"])
        #expect(plugin.services[0].commandLine == "sh -c if x; then⏎⇥y⏎fi")
        #expect(plugin.servers[0].commandLine == "sh -c if x; then⏎⇥y⏎fi")
    }

    /// 代入的值没过清单那道检查:给人看时照样一个字符都不藏
    @Test func commandLineHidesNothing() {
        let spec = PluginProcessSpec(name: "s", command: "x", arguments: ["a\r\nb", "c\u{202E}d"], environment: [:], actions: [])
        #expect(spec.commandLine == "x a\u{FFFD}⏎b c\u{FFFD}d")
        #expect(PluginServer(name: "m", transport: .http(url: "https://x", headers: [:])).commandLine == nil)
    }

    @Test func controlCharactersInSkillNamesAreRefused() {
        let result = manifest(#"{"name": "p"}"#, extra: ["skills/a\u{202E}b/SKILL.md": ""])
        #expect(message(result) == "skill「skills/ab」" + cannotInstall)
    }

    @Test func messagesDoNotCarryControlCharacters() {
        let result = manifest(#"{"name": "p", "services": {"s": {"command": "x", "\#(dirty)\n": 1}}}"#)
        #expect(message(result) == "services.s 里有不认识的字段「ab」,只能写 command、args、env、actions。")
    }

    @Test func serverNamesWithSlashesAreRewritten() throws {
        let plugin = try parsed(manifest(#"{"name": "p", "mcpServers": {"": {"command": "x"}, "a//b.c": {"command": "y"}}}"#))
        #expect(plugin.servers.map(\.name) == ["_", "a_b_c"])
        #expect(message(manifest(#"{"name": "p", "mcpServers": {"a/b": {"command": "x"}, "a_b": {"command": "y"}}}"#))
            == "mcpServers 写错了:两个服务改名后都叫「a_b」。")
    }

    @Test(arguments: ["./../\u{301}/x", "./a/../\u{301}b", "/\u{301}etc"])
    func combiningMarksDoNotHideParentSegments(path: String) {
        #expect(throws: PluginManifestError.pathOutside(path)) { try PluginComponentPath.relative(path) }
    }

    @Test(arguments: ["https://github.com/o/r/tree/main/a/../\u{301}/b", "https://github.com/o/r/tree/main/../\u{301}"])
    func combiningMarksDoNotHideParentSegmentsInAddresses(input: String) {
        #expect(PluginSource.parse(input, home: "/h") == .failure(.unreadable))
    }

    @Test func actionNeedsDescription() {
        #expect(message(manifest(#"{"name": "p", "services": {"s": {"command": "x", "actions": [{"name": "a", "inputSchema": {}}]}}}"#))
            == "动作「a」 写错了:缺 description。")
    }
}

struct PluginStoreHardeningTests {
    @Test func failedAddLeavesNothingBehind() async throws {
        let root = try scratchDirectory()
        let store = PluginStore(root: root)
        let huge = plain(["a": .string(String(repeating: "x", count: PluginDirectory.fileLimit))])
        await #expect(throws: PluginStoreError.self) { try await store.add("watch", record: huge) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        try await store.add("watch", record: plain())
        await #expect(throws: PluginStoreError.self) { try await store.setValues(huge.values, for: "watch") }
        #expect(await store.installed().first?.record == plain())
    }

    @Test func existingPermissionsAreTightened() async throws {
        let root = try scratchDirectory().appendingPathComponent("plugins")
        let state = root.appendingPathComponent("watch/state.json")
        try put(#"{"version": 1, "enabled": true, "source": {"kind": "folder", "path": "/x"}}"#, at: "watch/state.json", in: root)
        for (url, mode) in [(root, 0o755), (state.deletingLastPathComponent(), 0o755), (state, 0o644)] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        _ = await PluginStore(root: root).installed()
        #expect(try permissions(root) == 0o700)
        #expect(try permissions(state.deletingLastPathComponent()) == 0o700)
        #expect(try permissions(state) == 0o600)
    }

    @Test(arguments: [Double.nan, .infinity])
    func unwritableNumbersDoNotCrash(number: Double) async throws {
        let store = try PluginStore(root: scratchDirectory())
        await #expect(throws: PluginStoreError.self) { try await store.add("watch", record: plain(["n": .number(number)])) }
        #expect(await store.installed().isEmpty)
    }

    @Test func changesKeepTitleAndInstallTime() async throws {
        let store = try PluginStore(root: scratchDirectory())
        let record = PluginRecord(title: "盯", source: .folder("/x"), installedAt: "2026-12-25T12:00:00+08:00", enabled: true)
        try await store.add("watch", record: record)
        try await store.setEnabled(false, for: "watch")
        let after = await store.installed().first?.record
        #expect(after?.title == "盯")
        #expect(after?.installedAt == record.installedAt)
    }

    @Test func changesRefuseNamesThatEscape() async throws {
        let base = try scratchDirectory()
        let text = #"{"version": 1, "enabled": true, "source": {"kind": "folder", "path": "/x"}}"#
        try put(text, at: "x/state.json", in: base)
        try put("", at: "plugins/keep", in: base)
        let store = PluginStore(root: base.appendingPathComponent("plugins"))
        await #expect(throws: PluginStoreError.notInstalled("../x")) { try await store.setEnabled(false, for: "../x") }
        #expect(try String(contentsOf: base.appendingPathComponent("x/state.json"), encoding: .utf8) == text)
    }

    @Test func directoryLinksCannotLeadOutside() throws {
        let base = try scratchDirectory()
        let inside = base.appendingPathComponent("inside")
        try put("secret", at: "outside/file.txt", in: base)
        try put("ok", at: "sub/file.txt", in: inside)
        let files = FileManager.default
        try files.createSymbolicLink(at: inside.appendingPathComponent("out"), withDestinationURL: base.appendingPathComponent("outside"))
        try files.createSymbolicLink(atPath: inside.appendingPathComponent("first").path, withDestinationPath: "second")
        try files.createSymbolicLink(atPath: inside.appendingPathComponent("second").path, withDestinationPath: "out")
        try files.createSymbolicLink(atPath: inside.appendingPathComponent("near").path, withDestinationPath: "sub")
        let directory = PluginDirectory(root: inside)
        for path in ["out/file.txt", "first/file.txt"] {
            #expect(directory.read(path) == nil)
        }
        #expect(directory.list("out") == nil)
        #expect(directory.list("first") == nil)
        #expect(directory.read("near/file.txt") == Data("ok".utf8))
    }
}

struct PluginFinishingTests {
    @Test func manyParametersAndReferencesStayFast() throws {
        let declared = (0..<6000).map { PluginParameter.undeclared("k\($0)") }
        let arguments = Array(repeating: "\u{24}{user_config.k5999}", count: 20000)
        let spec = PluginProcessSpec(name: "s", command: "x", arguments: arguments, environment: [:], actions: [])
        var found = 0
        let spent = try ContinuousClock().measure {
            found = try PluginParameterParser.withUndeclared(declared, services: [spec], servers: []).count
        }
        #expect(found == 6000)
        #expect(spent < .seconds(15))
    }

    @Test(arguments: ["\u{200B}", "\u{FEFF}", "\u{AD}", "\u{2060}", "\u{200D}", "\u{E0041}", "\u{FE0F}", "\u{3164}"])
    func commandLineMarksInvisibleCharacters(invisible: String) {
        let spec = PluginProcessSpec(name: "s", command: "x", arguments: ["a\(invisible)b"], environment: [:], actions: [])
        #expect(spec.commandLine == "x a\u{FFFD}b")
    }

    @Test func descriptionsKeepEmojiSequencesAndTurnTabsIntoSpaces() throws {
        let emoji = "\u{1F469}\u{200D}\u{1F4BB}\u{1F3F4}\u{E0067}\u{E0062}\u{E007F}\u{2764}\u{FE0F}"
        let plugin = try parsed(manifest(
            #"{"name": "p", "description": "a\tb\#(emoji)", "mcpServers": {"m": {"command": "x"}}}"#
        ))
        #expect(plugin.summary.unicodeScalars.elementsEqual("a b\(emoji)".unicodeScalars))
    }

    @Test func emptyActionDescriptionIsRefused() {
        let action = #"{"name": "a", "description": "", "inputSchema": {}}"#
        #expect(message(manifest(#"{"name": "p", "services": {"s": {"command": "x", "actions": ["# + action + "]}}}"))
            == "动作「a」 写错了:缺 description。")
    }

    @Test func addCreatesPrivateFilesWithoutHelp() async throws {
        let root = TestTempRoot.url.appendingPathComponent("plugins-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try await PluginStore(root: root).add("watch", record: PluginRecord(source: .folder("/x"), enabled: true))
        for (path, mode) in [("", 0o700), ("watch", 0o700), ("watch/data", 0o700), ("watch/state.json", 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == mode, "\(path)")
        }
    }

    @Test func plainFileNamedLikeManifestFolderCountsAsAbsent() throws {
        let root = TestTempRoot.url.appendingPathComponent("plugins-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try Data("note".utf8).write(to: root.appendingPathComponent(".vela-plugin"))
        try Data(#"{"name": "p", "mcpServers": {"m": {"command": "x"}}}"#.utf8).write(to: root.appendingPathComponent(manifestPath))
        #expect(try parsed(PluginDirectory(root: root).manifest(folderName: "p")).name == "p")
    }
}
