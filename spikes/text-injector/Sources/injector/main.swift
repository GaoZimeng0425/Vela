// PROTOTYPE(票 06 文本注入 spike)——throwaway,回答:
// 1. NSPasteboard + Concealed/Transient 标记 + CGEvent 合成 Cmd+V 在真机是否可靠
// 2. 中文/CJK 结尾在终端要不要补尾空格(原版经验)
// 3. 注入器适配器接口长什么样
import AppKit
@preconcurrency import ApplicationServices
import Foundation

// MARK: - 剪贴板(带隐私标记)

enum PasteboardInjector {
    static func write(_ text: String, conceal: Bool = true) {
        let pb = NSPasteboard.general
        pb.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.string]
        if conceal {
            // nspasteboard.org 约定:剪贴板管理器(Paste/Maccy/Alfred 等)见此标记跳过记录
            types += [
                NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
                NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
            ]
        }
        pb.declareTypes(types, owner: nil)
        pb.setString(text, forType: .string)
        for t in types.dropFirst() { pb.setString("", forType: t) }
    }

    static func verify() -> (text: String?, markers: [String]) {
        let pb = NSPasteboard.general
        let text = pb.string(forType: .string)
        let present = pb.types?.map(\.rawValue).filter { $0.contains("nspasteboard") } ?? []
        return (text, present)
    }
}

// MARK: - CGEvent 合成

@MainActor enum KeyEvent {
    static let keycodes: [String: CGKeyCode] = {
        var map: [String: CGKeyCode] = [
            "enter": 36, "return": 36, "esc": 53, "escape": 53, "tab": 48,
            "delete": 51, "backspace": 51, "fwddelete": 117, "space": 49,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "v": 9, "a": 0, "c": 8, "x": 7, "z": 6, "q": 12, "w": 13,
        ]
        let letters = "abcdefghijklmnopqrstuvwxyz"
        for (i, ch) in letters.enumerated() { map[String(ch)] = CGKeyCode(i) }
        let digitCodes: [CGKeyCode] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        for (i, d) in "0123456789".enumerated() { map[String(d)] = digitCodes[i] }
        return map
    }()

    /// 组合键字符串 → (flags, keycode),如 "cmd+v"、"enter"
    static func parse(_ combo: String) -> (flags: CGEventFlags, code: CGKeyCode)? {
        var flags: CGEventFlags = []
        var code: CGKeyCode?
        for part in combo.lowercased().split(separator: "+") {
            switch part {
            case "cmd", "command": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default:
                if let k = keycodes[String(part)] { code = k } else { return nil }
            }
        }
        guard let code else { return nil }
        return (flags, code)
    }

    static func post(_ combo: String, hidSource: Bool = false) -> Bool {
        guard let (flags, code) = parse(combo) else { return false }
        let source = CGEventSource(stateID: hidSource ? .hidSystemState : .combinedSessionState)
        // 合成事件走 session tap(HID tap 对用户态合成事件在部分上下文会被过滤)
        let tap = CGEventTapLocation.cgSessionEventTap
        let modifierCode: CGKeyCode? = {
            if flags.contains(.maskCommand) { return 55 }      // 左 cmd
            if flags.contains(.maskControl) { return 59 }      // 左 ctrl
            if flags.contains(.maskAlternate) { return 58 }    // 左 opt
            if flags.contains(.maskShift) { return 56 }        // 左 shift
            return nil
        }()

        // 显式修饰键按下 → 按键 → 释放 → 修饰键释放
        // 关键:修饰键必须是 flagsChanged 类型事件,keyDown 类型的修饰键码系统不认
        if let mod = modifierCode {
            let modDown = CGEvent(keyboardEventSource: source, virtualKey: mod, keyDown: true)
            modDown?.type = .flagsChanged
            modDown?.flags = flags
            modDown?.post(tap: tap)
            usleep(20_000)
        }
        let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.post(tap: tap)
        usleep(25_000)
        let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.post(tap: tap)
        if let mod = modifierCode {
            usleep(20_000)
            let modUp = CGEvent(keyboardEventSource: source, virtualKey: mod, keyDown: false)
            modUp?.type = .flagsChanged
            modUp?.flags = []
            modUp?.post(tap: tap)
        }
        return true
    }

    /// 注入文本。粘贴通道多选,默认 axFirst(NemoNoise 生产验证的优先级链)
    enum PasteRoute: String, CaseIterable {
        case axFirst      // AX 直写(kAXSelectedText→kAXValue)优先,失败回落 NemoNoise 配方 ⌘V
        case pasteNemo    // NemoNoise 配方:hidSystemState 源 + cghidEventTap,单事件 Cmd flags
        case menu         // AX 按菜单栏「粘贴」
        case keyCombined  // 会话源 + session tap(本机已证失败,留作对照)
        case keyHID       // 硬件源 + session tap(对照)
    }

    static func injectText(_ text: String, conceal: Bool = true, cjkPad: Bool, route: PasteRoute = .axFirst) {
        var payload = text
        if cjkPad && needsCJKPad(text) { payload += " " }
        switch route {
        case .axFirst:
            if AXWriter.insert(payload) { return }
            PasteboardInjector.write(payload, conceal: conceal)
            usleep(80_000)
            pasteCmdV()
        case .pasteNemo:
            PasteboardInjector.write(payload, conceal: conceal)
            usleep(80_000)
            pasteCmdV()
        case .menu:
            PasteboardInjector.write(payload, conceal: conceal)
            usleep(80_000)
            _ = AXMenu.pressPaste()
        case .keyCombined:
            PasteboardInjector.write(payload, conceal: conceal)
            usleep(80_000)
            post("cmd+v")
        case .keyHID:
            PasteboardInjector.write(payload, conceal: conceal)
            usleep(80_000)
            post("cmd+v", hidSource: true)
        }
    }

    /// NemoNoise 生产配方(本机验证):.hidSystemState 源 + .cghidEventTap,
    /// 单事件带 .maskCommand(down/up 同 flags),不发 flagsChanged
    static func pasteCmdV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let vKey: CGKeyCode = 9
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        usleep(2_500)
        up.post(tap: .cghidEventTap)
    }

    /// CJK 结尾补空格判定:终端里中文字符后直接回车会被输入法吞,原版 text-injector 的经验
    static func needsCJKPad(_ text: String) -> Bool {
        guard let last = text.unicodeScalars.last else { return false }
        let v = last.value
        let cjkRanges: [ClosedRange<UInt32>] = [
            0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3000...0x303F, 0xFF00...0xFFEF, 0x2018...0x201D,
        ]
        return cjkRanges.contains { $0.contains(v) }
    }

    static func frontmostIsTerminal() -> Bool {
        let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let terminalIds = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
                           "com.todesktop.230313mzl4w4u92", "com.mitchellh.ghostty", "com.exafunction.warp"]
        return terminalIds.contains(bundleId)
    }
}

// MARK: - AX 读取(验证注入结果 + 演示读屏能力)

@MainActor enum AXReader {
    static func trusted(prompt: Bool) -> Bool {
        if AXIsProcessTrusted() { return true }
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        return false
    }

    static func focusedElementInfo() -> (role: String?, value: String?) {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let app = appRef else { return (nil, nil) }
        var elRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app as! AXUIElement, kAXFocusedUIElementAttribute as CFString, &elRef) == .success,
              let el = elRef else { return (nil, nil) }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el as! AXUIElement, kAXRoleAttribute as CFString, &roleRef)
        var valueRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el as! AXUIElement, kAXValueAttribute as CFString, &valueRef)
        return (roleRef as? String, valueRef as? String)
    }

    static func focusedElementText() -> String? {
        focusedElementInfo().value
    }

    static func selectedText() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let app = appRef else { return nil }
        var elRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app as! AXUIElement, kAXFocusedUIElementAttribute as CFString, &elRef) == .success,
              let el = elRef else { return nil }
        var selRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXSelectedTextAttribute as CFString, &selRef) == .success else { return nil }
        return selRef as? String
    }
}

// MARK: - AX 直写(NemoNoise 验证的主路线)

@MainActor enum AXWriter {
    private static func stringValue(_ element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let app = appRef as! AXUIElement? else { return nil }
        var elRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &elRef) == .success else { return nil }
        return elRef as! AXUIElement?
    }

    /// 路径 A:kAXSelectedText(替换选区/光标处插入)→ before/after 校验防「假成功」;
    /// 路径 B:字段为空时 kAXValue 全量写。返回 false = 没落地,调用方回落 paste。
    static func insert(_ text: String) -> Bool {
        guard let element = focusedElement() else { return false }

        let before = stringValue(element)
        if AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
            usleep(150_000)
            let after = stringValue(element)
            if let before, let after { return before != after }
            if before == nil && after == nil { return true }  // 读不到值,信任 success
        }

        if let current = stringValue(element), current.isEmpty {
            if AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success {
                usleep(150_000)
                if let after = stringValue(element), !after.isEmpty { return true }
            }
        }
        return false
    }
}

// MARK: - AX 菜单按压(绕开键盘合成的粘贴通道)

@MainActor enum AXMenu {
    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success,
              let list = ref as? [AXUIElement] else { return [] }
        return list
    }

    private static func title(_ element: AXUIElement) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &ref) == .success else { return "" }
        return ref as? String ?? ""
    }

    /// 前台 app 菜单栏:遍历所有菜单找「粘贴/Paste」项并 AXPress。
    /// 结构:menuBar → 顶层菜单项(AXMenuItem)→ 子菜单(AXMenu)→ 菜单项(AXMenuItem)
    static func pressPaste() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let app = appRef as! AXUIElement? else { return false }
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef as! AXUIElement? else { return false }
        for topLevel in children(menuBar) {
            for subMenu in children(topLevel) {
                // subMenu 是 AXMenu,其 children 才是真正的菜单项
                for item in children(subMenu) {
                    let t = title(item)
                    if t.contains("粘贴") || t.contains("Paste") {
                        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                    }
                }
            }
        }
        return false
    }
}

// MARK: - CLI

func usage() -> Never {
    print("""
    injector —— 票 06 文本注入 spike(throwaway)

      injector pasteboard-check                 剪贴板写入/读回/隐私标记验证(无需权限)
      injector paste <文本> [选项]              写剪贴板 + 合成 Cmd+V(注入到当前焦点)
          --no-conceal  不打隐私标记
          --cjk-pad     强制 CJK 结尾补空格(默认仅前台是终端时自动)
          --delay N     延迟 N 毫秒再注入(默认 0,留时间切目标窗口)
      injector key <组合键> [--delay N]          合成按键,如 enter / cmd+a / ctrl+c
      injector read-focused                      AX 读焦点元素文本 + 选中文本(验证注入用)
      injector selftest [--delay N]              端到端:开 TextEdit → 注入 → AX 读回断言
    """)
    exit(0)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let sub = args.first else { usage() }
args.removeFirst()

@MainActor func intValue(_ flag: String, default def: Int) -> Int {
    if let i = args.firstIndex(of: flag), i + 1 < args.count, let v = Int(args[i + 1]) {
        args.removeSubrange(i...i + 1)
        return v
    }
    return def
}

@MainActor func hasFlag(_ flag: String) -> Bool {
    if let i = args.firstIndex(of: flag) { args.remove(at: i); return true }
    return false
}

let delay = intValue("--delay", default: 0)

switch sub {
case "pasteboard-check":
    let marker = "spike-剪贴板-🎤-\(Int(Date().timeIntervalSince1970))"
    PasteboardInjector.write(marker, conceal: true)
    usleep(100_000)
    let result = PasteboardInjector.verify()
    print("写入: \(marker)")
    print("读回: \(result.text ?? "(空)")")
    print("隐私标记: \(result.markers.isEmpty ? "❌ 缺失" : "✓ \(result.markers.joined(separator: ", "))")")
    print(result.text == marker && !result.markers.isEmpty ? "✅ PASS" : "❌ FAIL")

case "paste":
    // 先解析标志再拼正文,避免标志被当成文本
    let conceal = !hasFlag("--no-conceal")
    let forcePad = hasFlag("--cjk-pad")
    let text = args.joined(separator: " ")
    guard !text.isEmpty else { print("缺少文本"); exit(1) }
    if delay > 0 { print("\(delay)ms 后注入,请切到目标窗口…"); usleep(useconds_t(delay) * 1000) }
    let pad = forcePad || KeyEvent.frontmostIsTerminal()
    KeyEvent.injectText(text, conceal: conceal, cjkPad: pad)
    print("已注入\(pad && KeyEvent.needsCJKPad(text) ? "(CJK 补空格)" : ""): \(text)")

case "key":
    guard let combo = args.first else { print("缺少组合键"); exit(1) }
    if delay > 0 { print("\(delay)ms 后按键…"); usleep(useconds_t(delay) * 1000) }
    if KeyEvent.post(combo) { print("已合成: \(combo)") } else { print("不认识的组合键: \(combo)"); exit(1) }

case "read-focused":
    guard AXReader.trusted(prompt: true) else {
        print("❌ 需要辅助功能权限(系统设置 → 隐私与安全性 → 辅助功能,勾选运行本命令的终端 app)"); exit(3)
    }
    print("焦点元素文本: \n---\n\(AXReader.focusedElementText() ?? "(取不到)")\n---")
    print("选中文本: \(AXReader.selectedText() ?? "(无)")")

case "selftest":
    guard AXReader.trusted(prompt: true) else {
        print("❌ 需要辅助功能权限;系统弹窗应已出现,勾选后重跑本命令"); exit(3)
    }
    let marker = "VoiceOS注入spike-中文段落🎤-确认✓-\(Int(Date().timeIntervalSince1970))"
    print("① 打开 TextEdit 并建新文档…")
    // NSWorkspace.openApplication 在部分执行环境(沙箱宿主)发不出;走 open 命令 + AppleScript 最稳
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-a", "TextEdit"]
    try? open.run(); open.waitUntilExit()
    usleep(600_000)
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"TextEdit\" to activate", "-e", "tell application \"TextEdit\" to make new document"]
    try? osa.run(); osa.waitUntilExit()
    let wait = max(delay, 1500)
    print("   等 \(wait)ms 让 TextEdit 前台+文本区成为第一响应者…")
    usleep(useconds_t(wait) * 1000)
    print("②a 裸键送达探测(return 键 → 文档应出现换行)…")
    KeyEvent.post("return")
    usleep(400_000)
    let probe = AXReader.focusedElementInfo()
    let bareKeyOK = (probe.value ?? "").contains("\n")
    print("   return 送达: \(bareKeyOK ? "✓" : "✗(裸键都没送达 → 事件通道问题,非修饰键问题)")")
    print("②b 五通道注入测试(axFirst=AX直写链 / pasteNemo=NemoNoise⌘V配方 / menu=AX菜单 / keyCombined|keyHID=对照)…")
    var workingRoutes: [String] = []
    for route in KeyEvent.PasteRoute.allCases {
        let tag = "MK-\(route.rawValue)-🎤-\(Int(Date().timeIntervalSince1970))"
        KeyEvent.injectText(tag, conceal: true, cjkPad: false, route: route)
        usleep(700_000)
        let value = AXReader.focusedElementInfo().value ?? ""
        let hit = value.contains(tag)
        print("   \(route.rawValue.padding(toLength: 12, withPad: " ", startingAt: 0)): \(hit ? "✓ 注入成功" : "✗")")
        if hit { workingRoutes.append(route.rawValue) }
    }
    let ok = !workingRoutes.isEmpty
    print(ok ? "✅ SELFTEST PASS(可用通道:\(workingRoutes.joined(separator: ", ")))" : "❌ SELFTEST FAIL(三通道全部未送达)")
    print("\n手工补测(终端场景):在你的终端里跑")
    print("  swift run injector paste 'echo 中文结尾' --cjk-pad")
    print("  观察粘贴后光标处是否有补尾空格(防输入法吞回车)。")
    exit(ok ? 0 : 4)

default:
    usage()
}
