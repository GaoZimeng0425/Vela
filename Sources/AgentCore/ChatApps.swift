/// 聊天软件与浏览器按 bundle id 认(ADR-0025 第 9 节第 6 条):只收查得到出处的,表外的当普通应用。
/// 出处两种:「本机」= 装着的应用用 mdls 读的;「cask X」= Homebrew/homebrew-cask 里 X.rb 的卸载与清理条目
public enum ChatApps {
    private static let chat: Set<String> = [
        "com.tencent.xinWeChat", // 微信,本机
        "com.tinyspeck.slackmacgap", // Slack,本机
        "com.apple.MobileSMS", // 信息,本机(系统应用)
        "com.tencent.WeWorkMac", // 企业微信,cask wechatwork
        "com.tencent.qq", // QQ,cask qq
        "com.alibaba.DingTalkMac", // 钉钉,cask dingtalk
        "com.electron.lark", // 飞书,cask feishu
        "com.larksuite.larkApp", // Lark,cask lark
        "ru.keepcoder.Telegram", // Telegram,cask telegram
        "com.tdesktop.Telegram", // Telegram Desktop,cask telegram-desktop
        "com.hnc.Discord", // Discord,cask discord
        "net.whatsapp.WhatsApp", // WhatsApp,cask whatsapp
        "com.microsoft.teams2", // Teams,cask microsoft-teams
        "com.microsoft.teams", // 旧版 Teams,cask microsoft-teams
        "org.whispersystems.signal-desktop", // Signal,cask signal
    ]

    private static let browsers: Set<String> = [
        "com.apple.Safari", // 本机
        "com.apple.SafariTechnologyPreview", // cask safari-technology-preview
        "com.google.Chrome", // cask google-chrome
        "com.google.Chrome.beta", // cask google-chrome@beta
        "com.google.Chrome.dev", // cask google-chrome@dev
        "com.google.Chrome.canary", // cask google-chrome@canary
        "org.chromium.Chromium", // cask chromium
        "com.microsoft.edgemac", // cask microsoft-edge
        "org.mozilla.firefox", // cask firefox
        "org.mozilla.firefoxdeveloperedition", // cask firefox@developer-edition
        "org.mozilla.nightly", // cask firefox@nightly
        "com.brave.Browser", // cask brave-browser
        "company.thebrowser.Browser", // Arc,cask arc
        "company.thebrowser.dia", // Dia,本机
        "com.vivaldi.Vivaldi", // cask vivaldi
        "com.operasoftware.Opera", // cask opera
        "app.zen-browser.zen", // cask zen
        "com.kagi.kagimacOS", // Orion,cask orion
        "com.citrolabs.ego.lite", // 本机
    ]

    public static func isChat(_ bundleID: String) -> Bool { chat.contains(bundleID) }

    public static func isBrowser(_ bundleID: String) -> Bool { browsers.contains(bundleID) }
}
