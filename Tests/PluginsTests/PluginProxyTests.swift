import Foundation
import Testing
@testable import Plugins

struct PluginProxyTests {
    private func environment(system: (host: String, port: Int)?) -> [String] {
        var git = PluginGit()
        git.systemProxy = { system.map { PluginGit.Proxy(host: $0.host, port: $0.port) } }
        git.inherited = { ["https_proxy": "http://env:1", "HTTPS_PROXY": "http://env:2", "no_proxy": "local", "SECRET": "s"] }
        return git.environment(URL(fileURLWithPath: "/scratch")).filter { $0.lowercased().contains("proxy") }
    }

    @Test func speaksHTTP1() {
        #expect(PluginGit.settings("https").contains("http.version=HTTP/1.1"))
    }

    @Test func systemProxyWins() {
        #expect(environment(system: ("127.0.0.1", 7890)) == ["https_proxy=http://127.0.0.1:7890", "no_proxy=local"])
        #expect(environment(system: ("::1", 80)).first == "https_proxy=http://[::1]:80")
    }

    @Test func otherwiseTheEnvironments() {
        #expect(environment(system: nil) == ["HTTPS_PROXY=http://env:2", "https_proxy=http://env:1", "no_proxy=local"])
    }

    @Test(arguments: [
        (["HTTPSEnable": 1, "HTTPSProxy": "p", "HTTPSPort": 8080], PluginGit.Proxy(host: "p", port: 8080)),
        (["HTTPSEnable": 0, "HTTPSProxy": "p", "HTTPSPort": 8080], nil),
        (["HTTPSEnable": 1, "HTTPSProxy": "", "HTTPSPort": 8080], nil),
        (["HTTPSEnable": 1, "HTTPSProxy": "p"], nil),
    ] as [([String: any Sendable], PluginGit.Proxy?)])
    func readsSystemSettings(settings: [String: any Sendable], expected: PluginGit.Proxy?) {
        #expect(PluginGit.proxy(from: settings) == expected)
    }
}
