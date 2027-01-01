import StatusSurface
import SwiftUI
import WebAccess

/// 联网页(ADR-0048):搜索与读网页各选一家,下面每家一行填 key 或地址、测试
struct WebSettingsPage: View {
    @AppStorage(WebUse.search.rawValue) private var search = WebService.parallel
    @AppStorage(WebUse.fetch.rawValue) private var fetch = WebService.parallel

    var body: some View {
        Form {
            Section {
                picker("搜索", $search)
                picker("读网页", $fetch)
            } footer: {
                SectionFooter("搜索词与要读的网址会发给选中的服务。")
            }
            Section("服务") {
                ForEach(WebService.allCases) { WebServiceRow(service: $0) }
            }
        }
        .formStyle(.grouped)
    }

    private func picker(_ title: String, _ choice: Binding<WebService>) -> some View {
        Picker(title, selection: choice) {
            ForEach(WebService.allCases) { Text($0.name).tag($0) }
        }
    }
}

struct WebServiceRow: View {
    let service: WebService
    var settings = WebSettings()
    @AppStorage(WebSettings.addressKey) private var address = ""
    @State private var key = ""
    @State private var hasKey = false
    @State private var result: String?
    @State private var isConfirmingRemoval = false

    var body: some View {
        LabeledContent {
            HStack {
                if service == .rustxng {
                    TextField("服务地址", text: $address, prompt: Text(WebService.rustxngAddress))
                } else {
                    SecureField("API key", text: $key, prompt: Text(hasKey ? "key 已保存" : service.needsKey ? "填 key" : "key,可以不填"))
                }
                if hasKey { Button("删除…", role: .destructive) { isConfirmingRemoval = true }.accessibilityLabel("删除 \(service.name) 的 key") }
                Button(key.isEmpty ? "测试" : "保存并测试") {
                    if !key.isEmpty { guard save(key) else { return } }
                    Task { await test() }
                }
            }
            .labelsHidden()
        } label: {
            if let page = URL(string: service.homepage) { Link(service.name, destination: page) }
            if let result { Text(result) }
        }
        .onAppear { hasKey = settings.key(of: service) != nil }
        .confirmationDialog("删除 \(service.name) 的 key?", isPresented: $isConfirmingRemoval, titleVisibility: .visible) {
            Button("删除", role: .destructive) { save(nil) }
        } message: {
            Text("从钥匙串里删掉,要再用得重新填。")
        }
    }

    @discardableResult
    private func save(_ new: String?) -> Bool {
        do {
            try settings.save(key: new, of: service)
            (key, hasKey, result) = ("", new != nil, nil)
            return true
        } catch {
            result = ModelKeyError.describe(error)
            return false
        }
    }

    private func test() async {
        guard let provider = settings.provider(of: service) else { return result = "先填 key" }
        result = "正在测试…"
        do {
            _ = try await provider.search("Swift")
            _ = try await provider.fetch("https://example.com")
            result = "搜索、读网页都通了"
        } catch {
            result = error.localizedDescription
        }
    }
}
