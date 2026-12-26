import AgentCore
import Foundation
import Plugins

/// 设置页的那几个动作。改插件状态的都和 /reload 排同一队
extension PluginMounting: PluginControlling {
    nonisolated func changes() -> AsyncStream<Void> {
        shared.changes.stream()
    }

    func overview() async -> [PluginRepositoryInfo] {
        let installed = await store.installed()
        let profiles = agents.profiles()
        return PluginOverview.repositories(installed) { plugin in
            return PluginOverview.info(plugin, live(plugin, agents: PluginAgents.using(plugin.name, in: profiles)))
        }
    }

    private func live(_ plugin: InstalledPlugin, agents: [String]) -> PluginOverview.Live {
        let name = plugin.name
        let (naming, redact) = (naming(name), parts.redact)
        let unsandboxed = shared.board.withLock { $0.unsandboxed.contains { $0.plugin == name } }
        let notes = (unsandboxed ? ["没套上沙箱,照常运行:它能改 Vela 的配置,也能录音录屏"] : [])
            + (omitted[name].map { [Self.omission(name, $0)] } ?? [])
        var live = PluginOverview.Live(state: state(of: name), keychain: PluginKeychain.read(plugin, from: parts.secrets),
                                       agents: agents, notes: notes, redact: { redact(naming($0)) })
        if let permissions = parts.permissions { live.permissions = permissions.persisted }
        return live
    }

    /// 只下载、登记,不动在跑的,所以拉取不占队
    func add(_ address: String) async -> Result<PluginRepositoryChange, PluginControlError> {
        let source: PluginSource
        switch PluginSource.parse(address, home: parts.home.path) {
        case .success(let parsed): source = parsed
        case .failure(let error): return .failure(PluginControlError(message: error.message))
        }
        do {
            let report = try await store.add(source)
            await queued { await self.apply() }
            return .success(Self.change(report))
        } catch {
            return .failure(failure(error))
        }
    }

    /// 拉取要等网络(最长两分钟),不占队:期间关插件、/reload 照做;只有落地排进去
    func update(_ repository: PluginRepositoryID) async -> Result<PluginRepositoryChange, PluginControlError> {
        do {
            let fetched = try await store.fetchUpdate(Self.repository(repository))
            return await queued { await self.landing(fetched) }
        } catch {
            return .failure(failure(error))
        }
    }

    private func landing(_ fetched: PluginRepositoryUpdate) async -> Result<PluginRepositoryChange, PluginControlError> {
        let result: Result<PluginRepositoryChange, PluginControlError>
        do {
            // 换代码之前先停稳
            result = try await .success(Self.change(store.applyUpdate(fetched) { await self.halt($0) }))
        } catch {
            result = .failure(failure(error))
        }
        // 没成也要扫:停了的照原样起回来
        await apply()
        return result
    }

    func remove(_ repository: PluginRepositoryID) async -> Result<Void, PluginControlError> {
        let (result, reassigned) = await queued { await self.removing(Self.repository(repository)) }
        if reassigned { await reloadAgents() }
        return result
    }

    private func removing(_ repository: PluginRepository) async -> (Result<Void, PluginControlError>, reassigned: Bool) {
        let installed = await store.installed()
        let members = installed.filter { $0.record?.source.repository.isSame(as: repository) == true }
        guard !members.isEmpty else { return (.failure(Self.notRemovable(repository, among: installed)), false) }
        var reassigned = false
        var result: Result<Void, PluginControlError> = .success(())
        do {
            for plugin in members { try await store.setEnabled(false, for: plugin.name) }
            await apply()
            for plugin in members { try agents.assign(plugin.name, to: [], changed: &reassigned) }
            let slots = members.reduce(into: Set<ConfigSecrets.Slot>()) { $0.formUnion(PluginSaving.slots(of: $1)) }
            try parts.secrets.delete(slots)
            _ = try await store.remove(repository)
            // 用户点了移除,名下选的才全删(收紧的也删)
            members.forEach { parts.permissions?.forget(prefix: ConsentDefinitions.prefix(plugin: $0.name)) }
            members.forEach { shared.logs.forget($0.name) }
        } catch {
            result = .failure(PluginControlError(message: failure(error).message + "。插件还留着,已关闭。"))
        }
        await apply()
        return (result, reassigned)
    }

    func setEnabled(_ enabled: Bool, plugin: String) async -> Result<Void, PluginControlError> {
        await queued { await self.switching(plugin, to: enabled) }
    }

    private func switching(_ name: String, to enabled: Bool) async -> Result<Void, PluginControlError> {
        guard let plugin = await installed(name) else { return .failure(Self.notInstalled(name)) }
        if enabled {
            if let problem = PluginOverview.problem(plugin) { return .failure(PluginControlError(message: problem)) }
            if PluginOverview.review(plugin) != nil {
                return .failure(PluginControlError(message: "先打开看一眼要跑的命令,再打开"))
            }
        }
        do {
            try await store.setEnabled(enabled, for: name)
        } catch {
            return .failure(failure(error))
        }
        await apply(reviving: [name])
        return .success(())
    }

    func save(_ edit: PluginEdit, plugin: String) async -> Result<Void, PluginControlError> {
        let (result, reassigned) = await queued { await self.saving(edit, plugin) }
        if reassigned { await reloadAgents() }
        return result
    }

    private func saving(_ edit: PluginEdit, _ name: String) async -> (Result<Void, PluginControlError>, reassigned: Bool) {
        guard let plugin = await installed(name) else { return (.failure(Self.notInstalled(name)), false) }
        guard let record = plugin.record, let manifest = plugin.manifest, plugin.problem == nil else {
            return (.failure(PluginControlError(message: plugin.problem ?? "清单读不出")), false)
        }
        if let seen = edit.approves {
            if let problem = PluginOverview.problem(plugin) { return (.failure(PluginControlError(message: problem)), false) }
            // 认可的是用户看到的那一份:看过之后清单又变了,不能替他认下没见过的命令
            if seen != manifest.fingerprint {
                shared.changes.send()
                return (.failure(PluginControlError(message: "要跑的命令刚变了,再看一眼")), false)
            }
        }
        if let problem = problem(in: edit, of: plugin) { return (.failure(problem), false) }
        let saving: PluginSaving
        let keychain = PluginKeychain.read(plugin, from: parts.secrets)
        switch PluginSaving.make(edit, plugin: name, manifest: manifest, record: record, keychain: keychain) {
        case .success(let made): saving = made
        case .failure(let error): return (.failure(error), false)
        }
        if let unknown = Set(edit.agents).subtracting(agents.profiles().map(\.id)).min() {
            return (.failure(PluginControlError(message: "没有叫「\(unknown)」的 agent")), false)
        }
        do {
            try await write(saving, instruction: edit.reportInstruction, approval: edit.approves, over: record, name: name)
        } catch {
            return (.failure(failure(error)), false)
        }
        parts.secrets.forget(saving.forgets)
        // 收紧的马上记;放宽的等新定义换上了,对得上用户看到的那一份才记
        tighten(edit, plugin: name)
        var result: Result<Void, PluginControlError> = .success(())
        var reassigned = false
        do {
            try agents.assign(name, to: Set(edit.agents), changed: &reassigned)
        } catch {
            result = .failure(PluginControlError(message: "参数存好了,「给谁用」没改成:\(error.message)"))
        }
        await apply(reviving: [name])
        if !loosen(edit, plugin: name) {
            result = .failure(PluginControlError(message: "参数存好了,放宽的没记:要跑的东西刚变了,关掉重新看一眼"))
        }
        return (result, reassigned)
    }

    private func problem(in edit: PluginEdit, of plugin: InstalledPlugin) -> PluginControlError? {
        let actions = Set((plugin.manifest?.services ?? []).flatMap(\.actions).map(\.name))
        if let unknown = Set(edit.permissions.keys).subtracting(actions).min() {
            return PluginControlError(message: "没有叫「\(unknown)」的动作")
        }
        if edit.loosens, edit.definition != ConsentDefinitions.fingerprint(of: plugin) {
            shared.changes.send()
            return PluginControlError(message: "要跑的东西刚变了,关掉重新看一眼")
        }
        return nil
    }

    private func tighten(_ edit: PluginEdit, plugin: String) {
        for (action, permission) in edit.permissions where !permission.loosens {
            parts.permissions?.choose(permission, for: PluginPermissions.key(plugin: plugin, action: action))
        }
    }

    /// false = 有放宽的没记:弹窗里看到的那一份定义已经不是现在的,或者还没起来、没重扫过
    private func loosen(_ edit: PluginEdit, plugin: String) -> Bool {
        guard edit.loosens, let state = parts.permissions else { return true }
        guard started else { return false }
        let seen = (prefix: ConsentDefinitions.prefix(plugin: plugin), fingerprint: edit.definition)
        return edit.permissions.filter(\.value.loosens).allSatisfy { action, permission in
            state.choose(permission, for: PluginPermissions.key(plugin: plugin, action: action), definedAs: seen)
        }
    }

    /// 钥匙串先写、读回来对过,再写 state.json;哪一步没成都放回原样
    private func write(_ saving: PluginSaving, instruction: String?, approval: String?, over record: PluginRecord,
                       name: String) async throws {
        let store = store
        let text = instruction.flatMap { $0.isEmpty ? nil : $0 }
        try await parts.secrets.storing(saving.stores) {
            do {
                try await store.setValues(saving.values, for: name)
                try await store.setReportInstruction(text, for: name)
                if let approval { try await store.approve(approval, for: name) }
            } catch {
                try? await store.setValues(record.values, for: name)
                try? await store.setReportInstruction(record.reportInstruction, for: name)
                throw error
            }
        }
    }

    func restart(_ plugin: String) async {
        await queued { await self.restarting(plugin) }
    }

    // MARK: -

    private func installed(_ name: String) async -> InstalledPlugin? {
        await store.installed().first { $0.name == name }
    }

    private func failure(_ error: any Error) -> PluginControlError {
        let message = switch error {
        case let error as PluginStoreError: error.message
        case let error as PluginControlError: error.message
        case let error as ConfigFileSaveError: error.texts.joined(separator: ";")
        default: error.localizedDescription
        }
        return PluginControlError(message: parts.redact(message))
    }

    private static func notInstalled(_ name: String) -> PluginControlError {
        PluginControlError(message: PluginStoreError.notInstalled(name).message)
    }

    /// 登记读不出的那种(列表里按它自己的目录单独成组)不知道是从哪来的,移除不了,让人自己删
    private static func notRemovable(_ repository: PluginRepository, among installed: [InstalledPlugin]) -> PluginControlError {
        if case .folder(let path) = repository, installed.contains(where: {
            $0.record == nil && $0.dataDirectory.deletingLastPathComponent().path == path
        }) {
            return PluginControlError(message: "它的登记读不出,到访达里删掉 \(path)")
        }
        return PluginControlError(message: "没有添加过这个仓库。")
    }

    private static func repository(_ id: PluginRepositoryID) -> PluginRepository {
        switch id {
        case .github(let repo): .github(repo)
        case .folder(let path): .folder(path)
        }
    }

    private static func change(_ report: PluginRepositoryReport) -> PluginRepositoryChange {
        let id: PluginRepositoryID = switch report.repository {
        case .github(let repo): .github(repo)
        case .folder(let path): .folder(path)
        }
        return PluginRepositoryChange(id: id, added: report.added, missing: report.missing, skipped: report.skipped,
                                      paused: report.paused, alreadyLatest: report.alreadyLatest)
    }
}
