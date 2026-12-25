import Testing
@testable import Plugins

private func github(_ repo: String, path: String = "", ref: String? = nil) -> PluginSource {
    .github(PluginSource.GitHub(repo: repo, path: path, ref: ref))
}

struct PluginSourceTests {
    @Test(arguments: [
        ("owner/repo", github("owner/repo")),
        ("  owner/repo.js  ", github("owner/repo.js")),
        ("owner/repo@v1.2", github("owner/repo", ref: "v1.2")),
        ("owner/repo@feature/x", github("owner/repo", ref: "feature/x")),
        ("https://github.com/owner/repo", github("owner/repo")),
        ("https://github.com/owner/repo.git/", github("owner/repo")),
        ("github.com/owner/repo", github("owner/repo")),
        ("https://github.com/owner/repo/tree/main", github("owner/repo", ref: "main")),
        ("https://github.com/o/r/tree/main/external_plugins/github", github("o/r", path: "external_plugins/github", ref: "main")),
        ("/Users/u/my plugin", PluginSource.folder("/Users/u/my plugin")),
        ("/Users/u/x/", PluginSource.folder("/Users/u/x")),
    ])
    func recognizes(input: String, expected: PluginSource) {
        #expect(PluginSource.parse(input, home: "/home/u") == .success(expected))
    }

    @Test func expandsHome() {
        #expect(PluginSource.parse("~/p", home: "/home/u") == .success(.folder("/home/u/p")))
    }

    @Test(arguments: [
        "", "repo", "a/b/c", "owner/repo@", "owner/repo@-x", "owner/repo@a..b", "owner/..", "-o/repo", "ext::sh -c id",
        "git@github.com:o/r.git", "--upload-pack=x/y", "https://github.com/owner", "https://github.com/o/r/blob/main/x",
        "https://github.com/o/r/tree/main/../..", "https://github.com/o/r?x=1", "owner/re po",
    ])
    func rejectsUnreadable(input: String) {
        #expect(PluginSource.parse(input, home: "/h") == .failure(.unreadable))
        #expect(PluginSource.AddressError.unreadable.message == "看不懂这个地址。写成 owner/repo,或贴 GitHub 上的网址。")
    }

    @Test(arguments: ["https://gitlab.com/o/r", "http://github.com/o/r", "https://github.com.evil.com/o/r", "ssh://github.com/o/r"])
    func rejectsOtherSites(input: String) {
        #expect(PluginSource.parse(input, home: "/h") == .failure(.otherSite))
        #expect(PluginSource.AddressError.otherSite.message == "只支持 github.com。别处的仓库先克隆到本机,再用「添加本机文件夹」。")
    }
}
