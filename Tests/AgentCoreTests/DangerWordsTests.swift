import Testing
@testable import AgentCore

/// 高危控件词表与名字清洗、聊天软件与浏览器认定(ADR-0025 第 9 节第 6 条)
@Suite("DangerWords", .timeLimit(.minutes(1)))
struct DangerWordsTests {
    @Test("发消息", arguments: [
        "发送", "发送(S)", "发 送", "发\n送", "发\u{200B}送", "确认发布", "发表评论", "立即提交", "群发消息", "保存并发布", "发送消息", "提交订单",
        "Send", "SEND…", "Ｓｅｎｄ", "Post", "Publish now", "Submit", "Confirm send", "Yes, send",
    ])
    func send(_ label: String) {
        #expect(DangerWords.kind(of: label) == .send)
    }

    @Test("删除", arguments: [
        "删除", "删除 (3)", "移除", "清除", "仍要删除", "仍然删除", "现在清空", "继续删除", "确认并删除", "Remove", "Clear all", "Empty Bin", "删除好友", "删除聊天记录",
        "删除会话", "删除内容", "清空历史记录", "永久删除", "确认彻底删除", "一键清空", "抹掉",
        "移到废纸篓", "不保存", "不存储", "放弃更改", "删除选中", "Delete", "Delete (12)", "Permanently delete",
        "Erase...", "Discard", "Don’t Save", "Don't Save", "Empty Trash", "Move to Trash", "Move to Bin",
    ])
    func delete(_ label: String) {
        #expect(DangerWords.kind(of: label) == .delete)
    }

    @Test("付款", arguments: [
        "付款", "立即支付", "马上支付", "同意并支付", "支付宝支付", "使用支付宝付款", "Place your order", "Complete purchase", "立即购买", "去支付", "确认购买", "下单",
        "转账", "订阅", "Pay", "Buy now", "Purchase", "Checkout",
        "Subscribe", "Transfer", "Place Order",
    ])
    func pay(_ label: String) {
        #expect(DangerWords.kind(of: label) == .pay)
    }

    @Test("不算", arguments: [
        "已发送", "已删除", "发送中…", "发送记录", "付款历史", "发送设置", "发送时间", "发布者", "支付宝", "订阅号",
        "删除线", "最近删除", "取消", "确定", "好", "", "发送这条消息之后对方将会立刻收到提醒通知",
        "Sender", "Send history", "Send settings", "Send to Back", "Payment failed", "Pay status", "Deleted",
        "Recently Deleted", "Do not send", "Cancel", "Posts",
        "发布会邀请", "发布说明", "订阅内容", "购买须知", "支付方式", "提交代码规范", "删除缓存的方法", "发布会",
    ])
    func none(_ label: String) {
        #expect(DangerWords.kind(of: label) == nil)
    }

    @Test("上卡的名字:一行、「」换掉、过长截断并注明")
    func display() {
        #expect(DangerWords.display(" 删除\n「全部」\u{202E} ") == "删除 『全部』")
        #expect(DangerWords.display("Send") == "Send")
        let long = String(repeating: "长", count: 41)
        #expect(DangerWords.display(long) == String(repeating: "长", count: 40) + "(名字过长,只显示前 40 字)")
    }

    @Test("聊天软件与浏览器按 bundle id 认", arguments: [
        "com.tencent.xinWeChat", "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.tencent.WeWorkMac",
        "com.tencent.qq", "com.alibaba.DingTalkMac", "com.electron.lark", "com.larksuite.larkApp",
        "ru.keepcoder.Telegram", "com.tdesktop.Telegram", "com.hnc.Discord", "net.whatsapp.WhatsApp",
        "com.microsoft.teams2", "com.microsoft.teams", "org.whispersystems.signal-desktop",
    ])
    func chat(_ bundleID: String) {
        #expect(ChatApps.isChat(bundleID))
        #expect(!ChatApps.isBrowser(bundleID))
    }

    @Test("浏览器", arguments: ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox"])
    func browser(_ bundleID: String) {
        #expect(ChatApps.isBrowser(bundleID))
        #expect(!ChatApps.isChat(bundleID))
    }

    @Test("表外的两样都不是")
    func unknown() {
        #expect(!ChatApps.isChat("com.apple.finder"))
        #expect(!ChatApps.isBrowser("com.apple.finder"))
    }
}
