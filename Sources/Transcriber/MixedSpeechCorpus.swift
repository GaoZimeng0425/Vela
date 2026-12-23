/// 中英混说对照实验的句子(ADR-0005「中英混说」一节)。音频不进仓库,跑分时用 `say` 现合成。
///
/// 混合句的两组在第一次跑分之前定好:一组的英文词都在 `EnglishVocabulary` 里,另一组的都不在
/// (有测试对账)。改词表或改句子都要保持这条,否则「给词表」的对照数字没有意义。
enum MixedSpeechCorpus {
    enum Group: String, CaseIterable, Sendable {
        case mixedInVocabulary = "混合·词在表里"
        case mixedOutOfVocabulary = "混合·词不在表里"
        case chinese = "纯中文"
        case english = "纯英文"
    }

    /// 混合句里英文词的类别(一句只放同一类)
    enum WordClass: String, CaseIterable, Sendable {
        case product = "常见产品名"
        case term = "编程术语"
        case abbreviation = "缩写逐字母念"
        case phrase = "普通英文短语"
        case number = "数字与单位"
    }

    struct Sentence: Sendable, Equatable {
        let id: String
        let text: String
        let group: Group
        /// 纯中文、纯英文为 nil
        let wordClass: WordClass?

        /// 句中连续的英文段(含数字):「先 commit 再 push」→ commit、push;「内存涨到 16 GB 了」→ 16 GB
        var englishRuns: [String] {
            text.split { !($0 == " " || $0.isASCII && ($0.isLetter || $0.isNumber)) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
    }

    static let sentences: [Sentence] =
        make("in-product", .mixedInVocabulary, .product, [
            "打开 Xcode 看一下报错", "把这个页面用 SwiftUI 重写", "去 GitHub 上看看有没有新的问题",
            "用 Docker 起一个 PostgreSQL", "在 Figma 里把按钮改成圆角", "把会议记录同步到 Notion",
            "在 Slack 上回复他一下", "让 Claude 总结一下这篇文章", "用 Chrome 打开这个链接",
            "Android 那边也要一起改", "把缓存换成 Redis 试试", "问一下 ChatGPT 这句话怎么翻译"
        ])
        + make("in-term", .mixedInVocabulary, .term, [
            "先 commit 再 push", "这个 bug 昨天就修好了", "帮我写一段 Python 脚本",
            "把这个分支 merge 到主线", "新开一个 worktree 来改", "这个 token 已经过期了",
            "把 prompt 写得再短一点", "让另一个 agent 去查资料", "先清一下 cache 再重启",
            "晚上把新版本 deploy 上去", "这段逻辑要加一个 callback", "帮我 review 一下这个 branch"
        ])
        + make("in-abbr", .mixedInVocabulary, .abbreviation, [
            "这个 API 返回的数据不对", "帮我提一个 PR", "等 CI 跑完再合并",
            "这个 UI 看起来太挤了", "把 URL 复制给我", "写一条 SQL 查一下订单",
            "现在 CPU 占用太高了", "把这份 PDF 发给我", "用 SSH 连到那台机器",
            "新版 SDK 什么时候发布", "先把 VPN 打开", "这个 GPU 跑不动大模型"
        ])
        + make("out-product", .mixedOutOfVocabulary, .product, [
            "用 Photoshop 把背景去掉", "把数据导出到 Excel", "在 Firefox 里也试一遍",
            "在 Grafana 上看一下曲线", "把文件传到 Dropbox", "用 Outlook 发一封邮件",
            "晚上在 Netflix 看个电影"
        ])
        + make("out-term", .mixedOutOfVocabulary, .term, [
            "这个 component 拆得太碎了", "给这张表加一个 index", "主 thread 不能卡住",
            "把 timeout 调长一点", "这个 function 太长了", "中间加一层 middleware",
            "每天存一份 snapshot"
        ])
        + make("out-abbr", .mixedOutOfVocabulary, .abbreviation, [
            "这个季度的 KPI 定好了吗", "把静态文件放到 CDN 上", "帮我写一份 FAQ",
            "找 HR 问一下假期", "把 CRM 里的客户导出来", "下周要交 OKR"
        ])
        + make("out-phrase", .mixedOutOfVocabulary, .phrase, [
            "这个方案 make sense 吗", "我们下午 double check 一下", "这件事 by the way 提一句",
            "会议改时间了 let me know", "这个功能只是 nice to have", "周五之前 follow up 一下",
            "先做一个 quick fix 顶着", "这次 good job 大家辛苦了"
        ])
        + make("out-number", .mixedOutOfVocabulary, .number, [
            "内存涨到 16 GB 了", "图片不要超过 200 KB", "这块硬盘有 2 TB",
            "上下文有 128 K", "视频是 60 FPS 的", "安装包有 80 MB",
            "换一台 4K 的显示器", "手机只有 5G 信号"
        ])
        + make("zh", .chinese, nil, [
            "打开备忘录新建一条笔记", "把这段代码重构一下", "明天上午提醒我开会", "帮我把窗口移到左边",
            "今天北京的天气怎么样", "这个按钮的颜色太深了", "先不要提交等我看完再说", "把刚才那句话删掉",
            "声音太小了调大一点", "帮我查一下附近的咖啡馆", "这个文件放错目录了", "测试没有通过再检查一遍",
            "给妈妈发消息说我晚点到家", "把表格按照日期重新排序", "这篇文章写得太啰嗦了", "关掉屏幕右边的通知",
            "数据库连接又断开了", "请把会议纪要整理成表格", "网络不稳定下载总是失败", "把音乐暂停一下我要接电话"
        ])
        + make("en", .english, nil, [
            "open the notes app and create a new file", "refactor this module and run the tests",
            "what is the weather like tomorrow", "send the report to my manager",
            "turn off the lights in the living room", "remind me to call the dentist",
            "close all the windows on this screen", "the build failed again last night",
            "please summarize this article for me", "move this file to the desktop",
            "play some quiet music while I work", "find the email from my landlord",
            "add a button to the settings page", "translate this sentence into Chinese",
            "the network is really slow today", "save the document and close it",
            "how long does it take to get there", "show me the photos from last summer",
            "I will be late for the meeting", "check the spelling in this paragraph"
        ])

    private static func make(_ prefix: String, _ group: Group, _ wordClass: WordClass?, _ texts: [String]) -> [Sentence] {
        texts.enumerated().map { index, text in
            Sentence(id: "\(prefix)-\(index < 9 ? "0" : "")\(index + 1)", text: text, group: group, wordClass: wordClass)
        }
    }
}
