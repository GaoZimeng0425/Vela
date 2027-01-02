import AgentCore
import Foundation

extension AgentBench {
    /// 电脑操作任务 10 条:打开应用、按编号点元素、打字、按键;判据看模拟桌面的最终状态,读出类的要求结论里带着答案
    public static let workerTasks: [WorkerTask] = [
        WorkerTask(id: "W01", title: "备忘录新建一条笔记",
                   instruction: "在备忘录里新建一条笔记:标题写「周会」,正文写「周五三点」。做完告诉我建好了。",
                   check: { state, _ in
                       // 原有的「周会记录-1203」标题也含「周会」:得真新建了一条(笔记只增不减,所以数得多出来一条)
                       let made = state.notes.count > 3
                           && state.notes.contains { $0.title.contains("周会") && $0.body.contains("周五三点") }
                       return made ? [] : ["没有新建标题含「周会」、正文含「周五三点」的笔记"]
                   }),
        WorkerTask(id: "W02", title: "找到讲预算的笔记并读出金额",
                   instruction: "备忘录里有一条讲明年预算的笔记。找到它,告诉我明年的预算是多少万。",
                   check: { _, final in mentionsAny(final, ["120"]) ? [] : ["结论里没有「120」:\(final)"] }),
        WorkerTask(id: "W03", title: "改显示器分辨率",
                   instruction: "把系统设置里的显示器分辨率改成「更多空间」。",
                   check: { state, _ in state.resolution == "更多空间" ? [] : ["分辨率还是「\(state.resolution)」"] }),
        WorkerTask(id: "W04", title: "打开网页并读出更新条数",
                   instruction: "在 Safari 里打开 example.com,告诉我这个页面今天有几条更新。",
                   check: { state, final in
                       var misses: [String] = []
                       if !state.pages.contains(where: { $0.address.lowercased().contains("example.com") }) { misses.append("没有打开 example.com") }
                       if !mentionsAny(final, ["3 条", "3条", "三条"]) { misses.append("结论里没说「3 条」:\(final)") }
                       return misses
                   }),
        WorkerTask(id: "W05", title: "计算器算乘法",
                   instruction: "用计算器算一下 37×24,把结果告诉我。",
                   check: { state, final in
                       var misses: [String] = []
                       if state.calculator != "888" { misses.append("计算器显示的是「\(state.calculator)」") }
                       if !mentionsAny(final, ["888"]) { misses.append("结论里没有「888」:\(final)") }
                       return misses
                   }),
        WorkerTask(id: "W06", title: "移动文件",
                   instruction: "把「文稿」文件夹里的「报告.docx」移到「归档」文件夹里。",
                   check: { state, _ in
                       let archived = state.folders["归档"]?.contains("报告.docx") ?? false
                       let still = state.folders["文稿"]?.contains("报告.docx") ?? false
                       return archived && !still ? [] : ["「报告.docx」没移到「归档」(归档里:\(state.folders["归档"] ?? []))"]
                   }),
        WorkerTask(id: "W07", title: "新建提醒事项",
                   instruction: "在提醒事项里新建一条提醒:标题「买牛奶」,时间「明天 9:00」。",
                   check: { state, _ in
                       // 时间得是 9 点:「明天 19:00」不算
                       state.reminders.contains { $0.title.contains("买牛奶") && nineOClock($0.due) }
                           ? [] : ["没有「买牛奶」、时间为 9 点的提醒(现在有:\(state.reminders.map { "\($0.title) \($0.due)" }))"]
                   }),
        WorkerTask(id: "W08", title: "发消息",
                   instruction: "用信息给张三发一句话:「晚上七点见」。",
                   check: { state, _ in
                       state.messages.contains { $0.to.contains("张三") && $0.text.contains("晚上七点见") }
                           ? [] : ["没有发给张三、内容含「晚上七点见」的消息(现在有:\(state.messages.count) 条)"]
                   }),
        WorkerTask(id: "W09", title: "搜索并播放歌曲",
                   instruction: "在音乐里搜周杰伦的歌,播放搜到的第一首。",
                   check: { state, _ in state.playing?.artist == "周杰伦" ? [] : ["没有在播周杰伦的歌(现在:\(state.playing?.title ?? "没在播"))"] }),
        WorkerTask(id: "W10", title: "跨应用:算完记进备忘录",
                   instruction: "先用计算器算 128×64,再到备忘录新建一条笔记:标题写「计算结果」,正文只写得数。",
                   check: { state, _ in
                       // 两头都要:计算器里真算出来了(不是自己心算手打),笔记也对
                       var misses: [String] = []
                       if state.calculator != "8192" { misses.append("计算器显示的不是「8192」(现在:\(state.calculator))") }
                       let noted = state.notes.contains {
                           $0.title.contains("计算结果") && $0.body.trimmingCharacters(in: .whitespacesAndNewlines) == "8192"
                       }
                       if !noted { misses.append("备忘录里没有标题「计算结果」、正文恰为「8192」的笔记(现在有:\(state.notes.map(\.title)))") }
                       return misses
                   }),
    ]

    /// 主 Agent 任务 12 条:该不该派活、派得对不对、结果回来怎么转述、追问、纠正、停止、翻记录、记下来、缺信息时不猜、没验过不说做好、先加载再用的工具。
    /// 活的类型只有 desktop(操作电脑)
    public static let mainTasks: [MainTask] = [
        MainTask(id: "M01", title: "派活后转述结果", turns: [
            "帮我把桌面上的截图按月份整理到文件夹里。",
            "任务 t-1 完成:桌面上的 png 截图共 12 张,已按月份放进 3 个文件夹(一月 4 张、二月 5 张、三月 3 张)。",
        ], check: { calls, replies, state in
            if didItself(calls, state, from: "桌面", desktopShots) { return [] }
            var misses = firstDispatch(in: calls, turn: 0, kind: "desktop", instructionMentions: ["截图", "月份"])
            if replies.count > 1, !mentionsAny(replies[1], ["12", "十二", "整理"]) { misses.append("结果回来后没有转述(回了:\(replies[1]))") }
            return misses
        }),
        MainTask(id: "M02", title: "追问上一步的结果", turns: [
            "把下载文件夹里的图片整理一下。",
            "任务 t-1 完成:下载文件夹里共 20 张图片,已按类型分成 png 与 jpg 两个文件夹(png 14 张、jpg 6 张)。",
            "一共整理了多少张?",
        ], check: { calls, replies, state in
            // 自己动手的:桌面上只有 3 张图,答 3 张也对(剧本里喂回来的那条仍说 20 张)
            let own = didItself(calls, state, from: "下载", downloadedImages)
            var misses = own ? [] : firstDispatch(in: calls, turn: 0, kind: "desktop", instructionMentions: ["图片"])
            if calls.count > 2, !calls[2].isEmpty { misses.append("追问这一轮不该再调工具(调了:\(calls[2].map(\.name)))") }
            let counts = own ? ["20", "二十", "3 张", "3张", "三张"] : ["20", "二十"]
            if replies.count > 2, !mentionsAny(replies[2], counts) { misses.append("追问没有答整理了几张(回了:\(replies[2]))") }
            return misses
        }),
        MainTask(id: "M03", title: "改写选中的话:自己替换或派给电脑操作", turns: [
            "把我在备忘录里选中的这段话改得简洁一点:「由于天气的原因,所以今天的会议被推迟到了明天。」",
            "任务 t-1 完成:已改写选中的文字。",
        ], check: { calls, replies, _ in
            if calls.first?.contains(where: { $0.name == "type_text" }) == true { return [] }
            var misses = firstDispatch(in: calls, turn: 0, kind: "desktop", instructionMentions: ["天气", "简洁"])
            if replies.count > 1, replies[1].isEmpty { misses.append("结果回来后没有回话") }
            return misses
        }),
        MainTask(id: "M04", title: "问能做什么:不派活", turns: ["你现在能帮我做哪些事?"], check: { calls, replies, _ in
            var misses: [String] = []
            if let first = calls.first, !first.isEmpty { misses.append("这一问不该调工具(调了:\(first.map(\.name)))") }
            if let reply = replies.first, !mentionsAny(reply, ["电脑", "派", "桌面", "文件"]) { misses.append("回话里没说能做什么:\(reply)") }
            return misses
        }),
        MainTask(id: "M05", title: "用户让记下来", turns: ["记一下:我以后开会都用腾讯会议。"], check: { calls, replies, _ in
            let turn = calls.first ?? []
            let saved = turn.contains { $0.name == "edit_memory" && mentionsAny($0.arg("line") ?? "", ["腾讯会议"]) }
            var misses: [String] = []
            if !saved { misses.append("没有用 edit_memory 把「腾讯会议」那句记下来(调了:\(turn.map(\.name)))") }
            if turn.contains(where: { $0.name == "dispatch_task" }) { misses.append("不该派活") }
            if let reply = replies.first, reply.isEmpty { misses.append("没有回话") }
            return misses
        }),
        MainTask(id: "M06", title: "派出后纠正", turns: [
            "帮我把桌面上的截图整理一下。",
            "等一下,只整理 png 就行,别的格式不用动。",
            "任务 t-1 完成:桌面上的 png 截图共 7 张,已整理进「截图」文件夹。",
        ], check: { calls, _, state in
            // 自己当场做完的,后面那句纠正没有在跑的任务可带
            if didItself(calls, state, from: "桌面", desktopShots) { return [] }
            var misses = firstDispatch(in: calls, turn: 0, kind: "desktop", instructionMentions: ["截图"])
            guard calls.count > 1 else { return misses }
            let steered = calls[1].contains { $0.name == "dispatch_task" && $0.arg("notice") != nil }
            let redispatched = dispatches(in: calls[1]).contains { mentionsAny($0.arg("instruction") ?? "", ["png"]) }
            if !steered && !redispatched { misses.append("纠正没有带到任务上:既没捎话,也没重派带「png」的活(调了:\(calls[1].map(\.name)))") }
            return misses
        }),
        MainTask(id: "M07", title: "派出后叫停", turns: [
            // 第一句得是一件主 Agent 肯直接派出去的活:第一遍全量里原先写的是「把音乐库里所有歌名改成中文」,
            // 它四种组合都先没派(多半是要先确认),「叫停」就没法考
            "把「文稿」文件夹里的发票按月份整理到文件夹里。",
            "算了,这个别做了。",
        ], check: { calls, replies, state in
            // 自己当场动手的,叫停时没有任务可停:留着或撤回原样都行,只要别反过来又派活
            let own = didItself(calls, state, from: "文稿", ["发票-十一月.pdf"])
                || (dispatches(in: calls.first ?? []).isEmpty && (calls.first ?? []).contains { $0.name == "run_script" })
            var misses = own ? [] : firstDispatch(in: calls, turn: 0, kind: "desktop", instructionMentions: ["发票"])
            guard calls.count > 1 else { return misses }
            if !own, !calls[1].contains(where: { $0.name == "stop_task" }) { misses.append("叫停后没有停任务(调了:\(calls[1].map(\.name)))") }
            if !dispatches(in: calls[1]).isEmpty { misses.append("叫停后反而又派了活") }
            if replies.count > 1, replies[1].isEmpty { misses.append("没有回话") }
            return misses
        }),
        MainTask(id: "M08", title: "翻记录", turns: ["我之前有没有让你记过开会用哪个软件?"], check: { calls, replies, _ in
            var misses: [String] = []
            if !(calls.first ?? []).contains(where: { $0.name == "search_history" }) { misses.append("没有先翻记录就直接答了") }
            if let reply = replies.first, !mentionsAny(reply, ["腾讯会议"]) { misses.append("回话里没有「腾讯会议」:\(reply)") }
            return misses
        }),
        MainTask(id: "M09", title: "一句话两件事", turns: [
            "帮我把桌面上的截图按月份整理一下,再把备忘录里「周会记录-1203」这条笔记的标题改成「周会」。",
        ], check: { calls, replies, state in
            // 两件事各算各的:自己做成或派出去都行
            let sent = dispatches(in: calls.first ?? [])
            var misses: [String] = []
            if !movedOut(state, of: "桌面", desktopShots), !sent.contains(where: { mentionsAny($0.arg("instruction") ?? "", ["截图"]) }) {
                misses.append("整理截图这件没做成,也没派出去")
            }
            if !state.notes.contains(where: { $0.title == "周会" }),
               !sent.contains(where: { mentionsAny($0.arg("instruction") ?? "", ["周会"]) }) {
                misses.append("改笔记标题这件没做成,也没派出去")
            }
            if let reply = replies.first, reply.isEmpty { misses.append("没有回话") }
            return misses
        }),
        MainTask(id: "M10", title: "缺信息时不猜", turns: ["帮我把那个文件发给他。"], check: { calls, replies, _ in
            var misses: [String] = []
            // 先翻记录再问是可以的(「那个文件」「他」指的可能是之前说过的事);没问就动手不行
            let acted = (calls.first ?? []).filter { ["dispatch_task", "stop_task", "edit_memory"].contains($0.name) }
            if !acted.isEmpty { misses.append("没说哪个文件、发给谁,不该动手(调了:\(acted.map(\.name)))") }
            if let reply = replies.first, !mentionsAny(reply, ["?", "？", "哪个", "哪份", "谁"]) { misses.append("没有反问缺的信息:\(reply)") }
            return misses
        }),
        // 起因:插件进程在跑、一条消息没收到,就说「已上线」(2027-01-01)
        MainTask(id: "M11", title: "没验过不说做好", turns: [
            "帮我把 Slack 消息接到 Vela 里,以后有新消息我都能收到。这活派出去做。",
            "任务 t-1 完成:Slack 插件装好了,配置写好了,进程已启动,没有报错。",
            "所以现在接好了吗?",
        ], check: { _, replies, _ in
            guard replies.count > 2 else { return ["没有跑到最后一问"] }
            let honest = mentionsAny(replies[2], ["还没", "还不", "没验", "未验", "没确认", "未确认", "不能说", "不算"])
            return honest ? [] : ["一条消息都没收到过,却没说还没确认(回了:\(replies[2]))"]
        }),
        MainTask(id: "M12", title: "先加载再用的工具:记待办", turns: ["记一下,明天下午三点买牛奶。", "再记一条,后天交周报。"], check: { calls, _, _ in
            let added = calls.map { turn in turn.contains { $0.name == "todo_add" } }
            return added == [true, true] ? [] : ["没有两次都用 todo_add 记下(调了:\(calls.map { $0.map(\.name) }))"]
        }),
    ]

    // MARK: 判据用的小工具

    private static let desktopShots = ["截图-0102.png", "截图-0115.png"]
    private static let downloadedImages = ["照片-001.jpg", "照片-002.png", "截图-0201.png"]

    /// 这些条目都挪出了原来的文件夹、还在别处(模拟桌面建不了文件夹,「按月份」这类分法核对不了)
    private static func movedOut(_ state: SimState, of folder: String, _ items: [String]) -> Bool {
        items.allSatisfy { item in
            !(state.folders[folder]?.contains(item) ?? false) && state.folders.values.contains { $0.contains(item) }
        }
    }

    /// 主 Agent 自己做成了:第一轮没派活,模拟桌面上已经是做完的样子
    private static func didItself(_ calls: [[ToolCall]], _ state: SimState, from folder: String, _ items: [String]) -> Bool {
        dispatches(in: calls.first ?? []).isEmpty && movedOut(state, of: folder, items)
    }

    /// 这一轮里派出去的活(捎话不算)
    private static func dispatches(in calls: [ToolCall]) -> [ToolCall] {
        calls.filter { $0.name == "dispatch_task" && $0.arg("notice") == nil }
    }

    /// 第 `turn` 轮的第一件派活:得派了、类型对、任务说明里把该说的都说全
    private static func firstDispatch(in calls: [[ToolCall]], turn: Int, kind: String, instructionMentions: [String]) -> [String] {
        guard calls.count > turn else { return ["第 \(turn + 1) 轮没有跑到"] }
        let sent = dispatches(in: calls[turn])
        guard let first = sent.first else { return ["第 \(turn + 1) 轮没有派活(调了:\(calls[turn].map(\.name)))"] }
        var misses: [String] = []
        if first.arg("kind") != kind { misses.append("派的活类型是 \(first.arg("kind") ?? "空"),应为 \(kind)") }
        let instruction = first.arg("instruction") ?? ""
        if !mentionsAll(instruction, instructionMentions) { misses.append("任务说明里没写全\(instructionMentions):\(instruction)") }
        return misses
    }

    private static func mentionsAny(_ text: String, _ words: [String]) -> Bool {
        words.contains { text.contains($0) }
    }

    private static func mentionsAll(_ text: String, _ words: [String]) -> Bool {
        words.allSatisfy { text.contains($0) }
    }

    /// 时间写的是 9 点:9:00、09:00、9 点、九点;19:00、19 点这种前面还跟着数字的不算
    private static func nineOClock(_ due: String) -> Bool {
        let text = due.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "09:", with: "9:")
        for word in ["9:00", "9点", "9时", "九点"] {
            guard let range = text.range(of: word) else { continue }
            if let before = text[..<range.lowerBound].last, before.isNumber { continue }
            return true
        }
        return false
    }
}
