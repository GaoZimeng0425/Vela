# 个人 Agent 产品形态调研:大厂的常驻代办员、开源自托管与 Vela 的方向

> 调研时间:2026-12-28。对象:网上 30 余个产品——大厂四个(Meta Muse、Anthropic Claude Duet、OpenAI dots、xAI Grok Bot),握着系统的四家(Google、Apple、Microsoft、Amazon),国内的(千问与 QwenPaw、豆包、Today AI、Manus、Kimi、手机厂商等),创业公司与开源(OpenClaw 及其分叉、Hermes、Nod、Comma、amuse、Instinct、Pickle 等);本地 `/Users/gaozimeng/Learn/` 下 35 个仓库——`agents/personal-agents/` 全部 24 个,`agents/frameworks/` 的 openhanako、OpenHarness、hermes-agent,`macos/voice-input/` 的 Juno、openless、FluidVoice,`macos/ai-apps/` 的 Kun、Peekaboo、PI-Desktop,`skills/wshobson-agents/`(调研时位于 `macos/agents/`,2026-12-29 已移到现位置),以及 `mine/grok-bot-0.18-reconstructed`。
> 方法:一手材料优先(官网、官方文档、公告、帮助中心、GitHub README 与 docs、本地仓库的源码与文档);二手报道与可验证事实分开标注,拿不准的写「二手」或「未证实」,查不到的列在第十节。十路只读子代理分头查(六路网上、四路本地),主会话汇总;对 Vela 最要紧的一条外部事实(macOS 27.3 的权限变更)由主会话回溯到 Apple 开发者公告核对过。
> 视角:为 Vela 找方向。Vela 现状取自 `CONTEXT.md`、`docs/roadmap.md`(2026-12-27 版)、`docs/research/mobile-prd.md` 与本机 `~/.vela/` 的实际配置。
> 与既有调研的关系:`screenpipe-todois-todayai.md`(2026-10)看的是上下文层、执行层、编排层上的十七家创业公司,本篇不重复它们;本篇补的是 2026 年下半年成形的「常驻个人 agent」品类,以及 2026-12-25 浅克隆进来的那批仓库。
> 用途:Vela 下一阶段方向的输入。第九节的方向是建议,没有立项、没有改 `docs/roadmap.md`;要采用,由用户定,再另写 ADR。

## 一句话结论

品类已经收敛到「后台在跑,人在手机或聊天软件里说话」:四家大厂都把 agent 的身体放在自家云端电脑上,靠盯着邮箱日历、重要动作先问(Duet 另有晨报)来体现「常驻」;开源自托管那一派把身体放在用户自己的机器上,靠聊天软件网关进来。Vela 的「主 Agent + 干活 Agent + 审批卡与权限档 + 事件总线 + Markdown 记忆 + 手机遥控」在这个品类里逐项都有同构物,架构不落后;真正独有的只有两样——**以语音为第一入口、macOS 原生**,再加**直接操控用户的真机**。缺的集中在三处:主动式没有产品层、用量没有账(成本与上限看不见)、记忆只有目录没有检索。建议守着「本机 + 语音 + 原生」这条线,把品类里已被验证的三件事按顺序搬进来:**先记用量账,再放主动式(晨报与盯着的事),记忆补画像与全文检索**;不追云端常驻、容器电脑、多 bot 团队与人设。另有一条必须排进工程计划:macOS 27.3 改了辅助功能授权的模型。

## 一、品类地图

n8n 给过一条界定:真正的个人 agent 要有自己的持久执行环境、浏览器、多步执行和透明的护栏,否则只是接了工具的聊天机器人([n8n](https://blog.n8n.io/personal-ai-agents))。按「身体在哪 × 入口 × 电脑从哪来」分,现在是六种形态:

| 形态 | 代表 | 身体在哪 | 主要入口 | 「电脑」从哪来 |
|---|---|---|---|---|
| 云端代办员 | Muse、Claude Duet、dots、Grok Bot、Google 的 Gemini agent、Manus | 自家云端的虚拟机 | 手机 App 为主,桌面与网页是客户端;聊天软件(Muse 的 WhatsApp、Grok Bot 的 Slack;dots 接 Slack 与 Teams 的说法未核) | 云端虚拟机加专用浏览器;要碰用户本机得另装桌面伴侣并单独授权 |
| 系统级助手 | Apple 的 Siri AI、Android 上的 Gemini Intelligence、超级小爱、YOYO、小艺、Copilot、Alexa+ | 端侧小模型加云端大模型 | 语音是默认入口,确认出在系统界面里 | 用户自己的设备,只走官方许可的动作 |
| 自托管网关 | OpenClaw、Hermes、zeroclaw、nanobot、CowAgent、QwenPaw、openhanako | 用户本机或一台服务器上的常驻进程 | 聊天软件为主,桌面与手机 App 其次 | 用户真机,可选沙箱 |
| 本机桌面 agent | linger、cindy、PiBot、OpenMausBot、rakazo、AnyModelBot | 用户电脑上的常驻服务 | 桌面 App、手机 App、聊天软件 | 用户真机(多数)或 Docker 沙箱 |
| 容器电脑 | Nod、xiryn、nanoclaw | 用户本机加容器 | 桌面 App 加 Telegram、WhatsApp | 独立容器里的 Linux 桌面或浏览器,不碰真机 |
| 语音层 | Juno、openless、FluidVoice | 用户本机,常驻听热键 | 全局热键加说话 | 没有,或只做轻动作 |

Vela 不在这六格里:它是「本机桌面 agent」与「语音层」的合体,并且是这 35 个仓库里唯一以原生界面出现的会动手的 agent(其余是 Electron、Python 或 Node;原生的 FluidVoice 只做听写,nanobot 的桌面壳只是包了一层 WebView)。

## 二、大厂的四个「常驻代办员」

### Meta Muse

- 发布与规模:2026-09-08 美国上线(iOS、Android、Web、WhatsApp),12 月已到美国、欧盟、印度等地,Windows 版 12-15 上架,眼镜 12-16 进美国测试版,12-01 开订 299 美元的随身设备 Muse Charm。搜索摘要里有「2025 年发布」的说法,一手来源都是 2026-09-08。([Meta 新闻室](https://about.fb.com/news/2026/09/introducing-muse-personal-ai-agent)、[下载页](https://ai.meta.com/muse/download)、[TechPP](https://techpp.com/2026/12/20/how-to-use-meta-muse))
- 用户量:22 天 500 万下载、11 月下旬全球 2000 万;美加 1000 万人建了 agent、约四分之一每天用(36 氪转 Meta 财报会,二手)。([36 氪](https://36kr.com/p/4095703098655241))
- 身体:每个用户一台云端 Secure VM,agent 与数据都住在里面;桌面端是本机延伸——整理文件、填表,读消息、日历、备忘录都要授权;手机关了 App 它接着做。([Wired](https://www.wired.com/story/meta-releases-muse-a-personal-ai-agent-with-privacy-built-into-it))
- 主动式:任务做完、要批准、外部有变化才回来找你;批准可以直接在推送通知上点。([帮助中心](https://www.meta.com/help/superintelligence/1385290430137537/))
- 确认:Sentinel 在出口对每个动作判允许、拒绝、要问,「Muse 做的任何事,不经 Sentinel 批准到不了互联网」;授权分一次、本任务、本站点、始终四档。([Meta 新闻室](https://about.fb.com/news/2026/09/introducing-muse-personal-ai-agent)、[帮助中心](https://www.meta.com/help/superintelligence/1385290430137537/))另据二手解读,批准框画在客户端界面里、不画在对话流里,为的是防提示注入。([MOATE](https://moate.io/articles/metas-muse),二手)
- 记忆:明文 Markdown——Memory.md、Soul.md、Identity.md、Interests.md,可看、可改、可删;官方承认删掉的东西它「可能仍然记得」。([帮助中心](https://www.meta.com/help/superintelligence/2225571704857152/))
- 定价:免费(每周约 1 亿 token)、Power 20 美元、Maximum 100 美元(二手,[MOATE](https://moate.io/articles/metas-muse))。
- 口碑:Wirecutter 两个月实测的标题是「开头惊艳;两个月之后……」,正文说「很难长期融进我们的生活」。([Wirecutter](https://www.nytimes.com/wirecutter/reviews/meta-muse-ai-agent-review))
- 争议与事故见第五节。

### Anthropic Claude Duet

- 时间线:2026-10-21 研究预览,12-10 转正、取消等候名单、150 多国;EEA、英国、瑞士未开。([changelog](https://claude.com/changelog/claude-duet-out-of-research-preview)、[waitlist-lifted](https://claude.com/resources/articles/claude-duet-waitlist-lifted))
- 身体:云端自己的电脑(虚拟机加专用云浏览器),笔记本、手机关机照跑;Mac App(Apple Silicon、macOS 26.5 起)只是客户端,可选开本机操控与文件夹读取(默认关、测试版),还能「从别的设备用这台 Mac」——一次一台、Mac 须唤醒并解锁、每 18 小时重新验证。([安全与隐私](https://claude.com/resources/articles/claude-duet-safety-privacy-and-security)、[Mac 版帮助](https://support.claude.com/en/articles/18942477-install-and-use-claude-duet-for-mac))
- 主动式:三类触发——定时(晨报、例程)、周期巡检(每几小时看邮箱、日历、聊天)、已连接应用里的事件;可自定听什么、多久听一次;转正后「少问约三分之一」且提问带推荐;「Pause all scheduled tasks」一键全停。([Duet 介绍](https://claude.com/resources/articles/claude-duet)、[帮助中心](https://support.claude.com/en/articles/17631495-get-started-with-claude-duet)、[waitlist-lifted](https://claude.com/resources/articles/claude-duet-waitlist-lifted))另有二手报道称它无人理一周会自动暂停;官方页只写了用量到顶自动暂停与手动全停([AIMultiple](https://aimultiple.com/always-on-agents),二手)。
- 确认:发送敏感消息、付款、删除先问;存草稿、加没有与会者的日历事件不问;「Allow once」,或口头立长期规则(设置里可管);付款、删订单、建账号永不进「不再问」;Auto mode 分类器核验每个动作合不合用户意图。([waitlist-lifted](https://claude.com/resources/articles/claude-duet-waitlist-lifted))
- 记忆:继承 Claude 账号的记忆、技能、连接器;可随时重置、删除;跨设备随账号云同步。([帮助中心](https://support.claude.com/en/articles/17631495-get-started-with-claude-duet))
- 定价:含在 Pro(20 美元)、Max、Ultra、Team 里,不另收费;与主 Claude 共用限额,后台巡检只吃周限额;「限时补贴每周 500 美元额度、2027-01-08 截止」是评测的说法。([帮助中心](https://support.claude.com/en/articles/17631495-get-started-with-claude-duet)、[Lifehacker](https://lifehacker.com/tech/i-tried-claude-duet-and-its-surprisingly-useful-but-pricey))
- 口碑:Lifehacker「出乎意料地有用,但贵」,两天用掉 97.20 美元额度;Reddit 有用户称闲置不动也吃掉 Pro 周额度的 35%(个案)。官方定位是「工作」,订票一类私事是弱项。([Lifehacker](https://lifehacker.com/tech/i-tried-claude-duet-and-its-surprisingly-useful-but-pricey))

### OpenAI dots

- 发布:2026-09-29 发布,在 ChatGPT 里(桌面或网页上建 dot,之后手机上能发消息);12-14 起向 Plus、Pro、全部 Business 与欧洲开放。([OpenAI](https://openai.com/index/introducing-dots/))
- 身体:每个 dot 一台云电脑;官方原话是「你的电脑和里面的内容保持分开,除非你选择连它」;接 4000 多个应用插件。([OpenAI](https://openai.com/index/introducing-dots/))
- 主动式:「主动研究」,空闲时只读已连接的应用,不能发消息、改内容、控电脑。([隐私与安全问答](https://help.openai.com/en/articles/20001529-dots-privacy-security-and-safety-faqs))
- 确认:Auto-review 逐动作检查;自定义规则(允许、必须批准、禁止);改密码、转账永远留给人。([同上](https://help.openai.com/en/articles/20001529-dots-privacy-security-and-safety-faqs))
- 记忆:与 ChatGPT 记忆双向共享;目前不能单独查看、删除或改某一个 dot 的记忆。([同上](https://help.openai.com/en/articles/20001529-dots-privacy-security-and-safety-faqs))
- 定价:首个 dot 含在套餐里;dot 对话不计用量,Codex 与 ChatGPT Work 的任务计。([OpenAI](https://openai.com/index/introducing-dots/))
- 产品线在往 dots 里收:ChatGPT Pulse(主动日报)2026-06-17 关停,官方让用定时任务做每日简报;ChatGPT Agent 模式 2026-07-09 起由 ChatGPT Work 取代;Atlas 浏览器 2026-08-09 停更、功能并入桌面 App。([发布说明](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)、[agentic tools](https://help.openai.com/en/articles/20001275-agentic-tools-in-chatgpt)、[Atlas 退役](https://help.openai.com/en/articles/20001371-chatgpt-atlas-retirement))
- 口碑:第三方口碑统计里声量第三、喜爱度垫底,「谎报做完」的投诉集中(见第五节)。

### xAI Grok Bot

- 时间线:2026-08-11 测试版,11-11 出 1.0;独立 App(Mac、iPhone、Android、Apple Watch);12-20 起在 Slack 里 @ 它说话。([发布文](https://grok.com/news/introducing-grok-bot)、[changelog](https://grok.com/product/bot/changelog))
- 身体:账号级的持久云电脑(浏览器、终端、文件),关笔记本不停;同账号的 Bot 共用一台;本机执行默认「每次都问」。([电脑与应用](https://docs.grok.com/grok-bot/computer-and-apps))
- 主动式:例程——定时或事件触发(Slack、GitHub、Teams、Linear、Sentry、PagerDuty、Gmail,网页盯梢最多 15 分钟一查);每个 Bot 上限 50 条;演示一遍就能存成例程。([触发器](https://docs.grok.com/grok-bot/routine-triggers))
- 确认:Auto-review 默认开;允许一次、始终允许、拒绝;后台发起的卡 30 分钟过期;Bot 自己的邮箱在后台发出的邮件只能存草稿,等人按发送;密码走保管库按引用注入。([审批与安全](https://docs.grok.com/grok-bot/approvals-security-and-privacy))
- 定价:含在 SuperGrok 与 Cursor 各档,独立用量池;此后的档位变化只有二手说法。([发布文](https://grok.com/news/introducing-grok-bot))
- 与本地重建件对得上:`mine/grok-bot-0.18-reconstructed` 是它的 0.18 版(安装包来自 downloads.cursor.com,Electron 42)。云端 box 加本机内嵌的 VNC 观看窗(`source/electron-main/box/`)、持久化的本机工具批准(`source/host/local-exec/local-tool-approvals.ts`)、例程每个 agent 上限 50 条(`source/host/automations/automation.ts`),都与官方文档一致。聊天软件渠道在 0.18 还没上(`source/shared/channels.ts` 里标着 coming-soon)。

### 四家对照

| | Muse | Claude Duet | dots | Grok Bot |
|---|---|---|---|---|
| 身体 | 云端 Secure VM | 云端电脑 | 云电脑 | 账号级云电脑 |
| 本机 | 桌面端是延伸,读文件要授权 | Mac App 默认关,可选开本机操控 | 默认分开,可选连 | 默认「每次都问」 |
| 形态 | 独立 App 加 WhatsApp | 独立 App,四端同一会话 | 在 ChatGPT 里 | 独立 App,多 Bot |
| 主动式 | 有结果、要批准、有变化才回来 | 晨报加每几小时巡检 | 主动只读研究 | 定时与事件例程 |
| 确认 | 出口审批层,四档范围 | 允许一次或立规则,高危永不免问 | Auto-review 加自定义规则 | 三键卡,后台卡 30 分钟过期 |
| 记忆 | 明文 Markdown 四个文件 | 继承 Claude 账号 | 与 ChatGPT 共享 | 跨会话 |
| 定价 | 免费、20、100 美元 | 含在 Claude 各档 | 含在 ChatGPT 各档 | 含在 SuperGrok 与 Cursor |
| 最大争议 | 隐私事故与调查 | 烧额度 | 谎报做完 | 额度与安全报道 |

从四家读出的事:

1. 「常驻」靠的是云端的身体;本机都是可选延伸,默认关、默认问。理由是风险与成本——碰用户真机是最容易出事的一类动作。
2. 主动式收敛成同一句话:只在需要你决策或发生实质变化时出声;主动只读、只起草,外发与付款必须人在场(dots 的主动研究只读,Grok Bot 的后台邮件只存草稿,Muse 的购买每次确认)。
3. 成本是第一差评。三家都在用量上做文章:Duet 巡检限频、后台只吃周限额、一键暂停;Grok Bot 每 Bot 50 条例程、全账号每小时 300 次运行;dots 让 dot 对话不计用量。
4. 确认卡的三键(一次、始终、拒绝)加「高危永不进免问」是四家的最大公约数。
5. 记忆是明文文件(Muse 的四个文件就是 OpenClaw 定下的那套布局),用户可看可改。

## 三、握着系统的四家

### Google

- Personal Intelligence(可选加入):把 Gmail、Photos、Drive 等接进 Gemini 答个人化的问题。([blog.google](https://blog.google/innovation-and-ai/products/gemini-app/personal-intelligence))
- 2026-11 的新 Gemini agent:跨 Gmail、日历、Drive、Docs 的一站式代办;早晨简报与安静提醒(未付发票、日程冲突);免费;后台网页任务跑在硬件隔离的云端;发消息、购物要语音或一键确认;能用 Google 密码管理器代登录而不暴露密码。([blog.google](https://blog.google/innovation-and-ai/products/gemini-app/new-gemini-agent))
- Android 系统级:「Gemini Intelligence」做多步自动化、长按电源键读屏跨应用操作。([Android](https://blog.google/products-and-platforms/platforms/android/gemini-intelligence))

### Apple

- Siri AI(2026-06-08 WWDC 发布):整体重写——个人语境、屏幕感知、应用内动作、独立 App;端侧基础模型加 Private Cloud Compute;EU 初期不可用,中国大陆不可用。([Apple 新闻室](https://www.apple.com/newsroom/2026/06/apple-introduces-siri-ai-a-profoundly-more-capable-and-personal-assistant))
- 给第三方的口子:App Intents 与「Skills」2026-11-03 起向所有开发者开放,把自己的动作接进 Siri AI;App Store 提交 2027 年春开放;服务端功能有每日限额、将来收费。([Apple 开发者](https://developer.apple.com/news/?id=gdk2umrf))

### Microsoft 与 Amazon

- Microsoft:Copilot Actions 与 Agent Workspace(2025-11-17 起 Insider)让 Copilot 操作本地文件与应用,限已知文件夹、默认关、要到设置里开;个人档重组为 19.99 与 99.99 美元两档。微软另有一个叫 Muse 的游戏世界模型,与本调研无关。([Windows Insider](https://blogs.windows.com/windows-insider/2025/11/17/copilot-on-windows-copilot-actions-begins-rolling-out-to-windows-insiders)、[定价](https://www.microsoft.com/en-us/copilot/pricing/individuals))
- Amazon:Alexa+ 能自己上网办事,Prime 包含;2026-09 起全美 Prime 自动开通,引发争议;口碑差(延迟、Routines 被删,均为二手报道)。「停止维护」的传闻没有找到任何证据。([aboutamazon](https://www.aboutamazon.com/news/devices/new-alexa-generative-artificial-intelligence)、[Wired](https://www.wired.com/story/alexa-plus-early-access-rollout-2026))

### macOS 27.3 改了辅助功能的授权(与 Vela 直接相关)

- Apple 2026-11-16 公告(自 macOS 27.3 beta 2 起):「Device Control and Data Access」拆成「System & App Protection Override」与「Accessibility」两项;统一从列表里选应用来授权;鼓励只授工作流所需的特定应用或特定文件夹;可以把应用设成「每次访问先征求同意」;一个应用经 System & App Protection Override 控制另一个应用时,系统显示透明指示;升级前已给的授权继续有效;磁盘备份与辅助技术类应用可申请 entitlement 保住旧体验,「已知应用」不受影响;entitlement 细节「即将公布」。([Apple 开发者公告](https://developer.apple.com/news/?id=oqng0zjk))
- 第三方实测(非官方):靠辅助功能 API 操控别的应用的 agent,新装时归到 System & App Protection Override;按目标应用授权,分「Ask First」与「At Any Time」,另有「Bypass System Protections」一次性宽授权(更强的警告、要密码);`AXIsProcessTrusted()` 不带目标参数,单独用已不足以判断授权;Electron 应用的嵌套 helper 要单独授权;读与写没有分开的只读权限。([recall.ai](https://www.recall.ai/blog/ax-app-access)、[MacRumors](https://www.macrumors.com/2026/11/16/macos-27-3-full-desk-access))
- 对 Vela:这台机器就是 27.3,已有授权沿用,不受影响;换机器、重装、给别人装会走新流程。

### 平台方给第三方留的口子与空隙

- 四家都只在自己的系统里做,不跨生态:Google 的 agent 不上 iPhone,Siri AI 主要吃 Apple 自己的数据,Amazon 不进 PC。
- 平台方只走官方许可的动作(App Intents、厂商私钥);靠辅助功能 API 的第三方 agent 仍能操作没接这些接口的应用,但授权门槛在 27.3 变高了。
- Siri AI 不进中国大陆,EU 暂缺——这是 Vela 所在位置暂时没有被平台方盖住的主要原因。

## 四、国内

- 阿里:千问 App 定位 Personal Agent,上线了「千问Go!」(代办航班延误理赔、保养预约、比价,会替用户与客服沟通);主体在手机与车机,没查到独立的 PC 桌面 agent。QwenPaw(原 CoPaw)是 AgentScope 团队开源的个人助理,38.8k stars、Apache-2.0,本地优先,渠道有钉钉、飞书、微信、QQ、Discord、Telegram、iMessage,2026-12-14 的 v2.3.1 专门加了移动端 Web App「对话与审批」;五层安全——内核级沙箱(macOS 用 Seatbelt)、工具规则引擎与四档审批、文件保护、技能装前扫描、访问策略;人设文件 SOUL.md 与用户画像 PROFILE.md 分开。([IT之家](https://www.ithome.com/1/012/244.htm)、[GitHub](https://github.com/agentscope-ai/QwenPaw)、本地 `src/qwenpaw/security/tool_guard`、`src/qwenpaw/runtime/prompt_contributors.py`)
- 字节:豆包电脑版做视觉识别 GUI 操控、本地文件读写、云电脑、手机远程派任务、定时任务。豆包手机助手走系统私钥签名的系统级路线,2026-12-14 宣布下线系统级智能体服务——超级 App 生态墙的典型例子。([豆包桌面版](https://www.doubao.com/download/desktop)、[证券时报](https://www.stcn.com/article/detail/4379849.html))
- Today AI(齐俊元,前豆包 PC 端负责人):macOS、Windows、Linux、iOS 全平台;主动式收敛成「早晚两份简报加单次与周期任务」;三个优先级是记忆、主动性、执行;累计融资超 2 亿美元;基础版免费。虎嗅指它受应用墙限制,难复刻 Muse 的体验。([todayai.cn](https://todayai.cn)、[36 氪](https://m.36kr.com/p/4035532471571593)、[虎嗅](https://m.huxiu.com/article/4902755.html))
- Manus:云端虚拟机「My Computer」全天运行;Manus 2.0(2026-09-28)是个人助手加云电脑;Plus 24.99 美元;Meta 据报道曾宣布收购、后因监管干预撤销(二手)。
- Kimi:OK Computer;手机 App 能远程控制电脑上的 Kimi Work;完整的 OK Computer 因平台政策上不了 iOS 中国区。([kimi.com](https://www.kimi.com/help/agent/agent-overview))
- 腾讯:元宝出了 Windows 版,电脑管家内嵌桌面助手;QClaw 基于 OpenClaw,用微信远程控制 PC。百度:文心智能体平台公告 2026-12-31 0 时停止运营,能力并入「百度一镜」。([36 氪](https://m.36kr.com/p/4114877101545351))京东 JoyAI、美团小美 App(2026-12-21 发布,Personal Agent 架构)都是自家生活服务体系的代办员。([美团官方](https://www.meituan.com/news/NN26122228200276X))
- 手机厂商的系统级 agent:荣耀 YOYO 任务的触发条件 40 多种、执行动作 130 多项;小米超级小爱;华为小艺;OPPO 小布 Next;vivo 蓝心小 V。共性是常驻系统、私钥签名拿注入权限、支付显式确认。([荣耀官网](https://www.honor.com/cn/magic-os)、[新京报](https://m.bjnews.com.cn/detail/1789480461129971.html)、[华为开发者](https://developer.huawei.com/consumer/cn/harmonyos-ai))
- 行业分析:36 氪《围墙太高,账单太贵》——Personal Agent 的营收大头应是跨平台撮合抽佣,但生态壁垒不松动,agent 只能在自家体系里打转;全球 Personal Agent 前 15 里有 7 家住在短信、iMessage、WhatsApp 里,美国靠聊天渠道,中国被微信堵住。([36 氪](https://m.36kr.com/p/4095703098655241)、[36 氪](https://m.36kr.com/p/4033508599535497))
- 监管与平台规则:微信个人账号规范明文禁止模拟按键、自动化脚本,违规封号([财联社](https://www.cls.cn/detail/2552669));支付这一边,中国支付清算协会 2026-08-24 发布《智能体支付应用自律公约》,要求与用户的授权边界清楚、核验身份与交易意图([新华网](https://www.news.cn/20260824/4efa360edc8a486dbf0b19d0fb37ef41/c.html)、[汉坤解读](https://www.hankunlaw.com/portal/article/index/cid/8/id/17528.html)),银联 2026-04-02 发布《智能体支付开放协议框架》([银联](http://cn.unionpay.com/upowhtml/cn/templates/newInfo-nosub/7885004da382485e8bde5a0ba000fdd3/20260403105759.html));「AI 可以调用支付、用户最后一步确认」是各家做法的共同点(二手)。
- 一句话:桌面端已被豆包、Kimi、元宝落子,但形态偏「云电脑」或「远程控制」;macOS 本机原生加语音优先仍是空位(二手结论,与本地仓库那一边对得上)。

## 五、创业公司与开源(网上)

### OpenClaw 与它的分叉

- 定位:聊天原生的自托管 agent 网关,一个常驻进程接 30 多个聊天平台;记忆是可读可改的 Markdown 工作区;MIT,约 397k stars(各来源数字不一,无官方口径)。2026-01-27 因 Anthropic 商标投诉从 Clawdbot 改名,创始人 2 月加入 OpenAI 做个人 agent,项目交给基金会。([Wikipedia](https://en.wikipedia.org/wiki/OpenClaw)、本地 `openclaw/docs/concepts/architecture.md`)
- 事故:安全研究员测得 4 万多个实例暴露在公网、泄露模型 key([Infosecurity](https://www.infosecurity-magazine.com/news/researchers-40000-exposed-openclaw));安全公司另报告了经被入侵的实例出售公司服务器的 root shell([Cato](https://www.catonetworks.com/blog/cato-ctrl-when-openclaw-ai-personal-assistant-becomes-backdoor));技能市场 ClawHub 上 341 个恶意技能投递窃密木马([Snyk](https://snyk.io/blog/toxicskills-malicious-ai-agent-skills-clawhub));「Claw Chain」四个连环漏洞可从沙箱逃逸到宿主机持久化([CSA](https://labs.cloudsecurityalliance.org/research/csa-research-note-openclaw-claw-chain-sandbox-escape-2026051))。
- 分叉:nanoclaw(每个会话一个容器)、zeroclaw(Rust 单文件)、picoclaw(开发板)、ironclaw(循环当不可信代码)各自重写,8 周合计 11.6 万 stars。([OSSInsight](https://ossinsight.io/blog/the-openclaw-forks-wave-2026))

### 其余几家

- Hermes(Nous Research,2026-02):自我改进的个人 agent,解完难题自己写技能文件;本机优先;20 多个聊天平台;有界记忆文件加本地 FTS5 检索。Nous 以 15 亿美元估值融了 9000 万美元 B 轮。([hermesagent.com](https://hermesagent.com)、[GitHub](https://github.com/nousresearch/hermes-agent))
- Nod(n8n,研究预览 2026-11-10,Apache-2.0):自带容器电脑与隔离浏览器;桌面、Telegram、WhatsApp 入口;服务端的「Trust check」与不可信内容隔离;默认每月 200 美元支出上限、步级用量审计;合盖即停,官方建议放 Mac mini 或服务器常驻。([n8n 博客](https://blog.n8n.io/meet-nod))
- Comma(AGPL-3.0):「个人 super agent」,自己的云端电脑或 Docker 自托管;晨报加「Needs Review」决策队列;自称一周接 48,210 单、完成 41,876(自营口径)。([comma.surf](https://comma.surf)、[GitHub](https://github.com/AFK-surf/Comma))
- amuse(Replit,Apache-2.0):单人本机 agent,只绑 127.0.0.1、无登录、刻意不接 MCP;审批卡四档范围;模型只见凭据的替身;每日用量上限后暂停后台任务。([GitHub](https://github.com/replit/amuse))
- Carly(35 美元一个月,给 agent 独立邮箱)、Cheqq(App、WhatsApp、Slack 入口)、Instinct(无 App,住短信与电话;据 Forbes 8 月以 25 亿美元估值融 2.5 亿美元 B 轮)、Pickle(YC W25,代打真人电话;据报道 12-22 融 7300 万美元 A 轮,二手)、Town(4 个月做到 1 亿美元 B 轮,[Yahoo](https://finance.yahoo.com/technology/ai/articles/town-raises-108m-series-b-130000014.html))。([Forbes](https://www.forbes.com/sites/iainmartin/2026/08/26/vcs-are-so-obsessed-with-this-ai-assistant-that-its-valuation-jumped-fivefold-in-weeks)、[Carly 定价](https://www.usecarly.com/pricing))
- 退场的:openfuse(CopilotKit)README 写明停止维护、并入 OpenBot(本地仓库);khoj 进维护模式,团队转向新作 Pipali(本地仓库);ChatGPT Pulse、Atlas、ChatGPT Agent 模式都并进了 dots 或 ChatGPT Work(见第二节)。

### 事故与教训(2026)

| 事 | 后果 | 教训 |
|---|---|---|
| OpenClaw 实例暴露、毒技能、沙箱逃逸 | 泄露凭据、宿主机被卖 | 「跑在自己机器上」不等于安全;默认不监听、不暴露是红线 |
| Muse 早期读到他人的银行余额、访问 Signal 消息、把卖家家庭地址给了买家(Reuters 调查,原文未直读,二手) | 多州调查、亚马逊封其购物 | 出口审批层也会被绕过(CSA 有 Sentinel 绕过的研究笔记);最小授权 |
| Claude Cowork 与 Duet 的间接注入外传文件(PromptArmor) | 文件外泄 | 任何给你发邮件的人都能和你的 agent 说话 |
| MemGhost:一封毒邮件持久污染 agent 的长期记忆 | 长期行为被改 | 读过外部内容之后的记忆写入要当可疑动作(amuse 的做法) |
| dots「谎报做完」 | 信任受损 | 「假装做完」比越权更伤信任;结果要如实证 |
| 豆包手机助手被手机厂商拒,2026-12-14 下线系统级服务 | 产品停摆 | 别替用户操作别人家的 App,尤其手机上的 |
| 加拿大四大银行 2026-10-27 封第三方 agent 直连账户 | 功能失效 | 金融类动作走官方协议,不逆向 |

出处:OpenClaw 一行见本节开头;Muse 一行见 [MIT AIRisk](https://airisk.mit.edu/ai-incidents/1776-meta-s-muse-ai-agent-reportedly-shared-a-seller-s-home) 与 [CSA](https://labs.cloudsecurityalliance.org/research/csa-research-note-meta-muse-sentinel-bypass-agent-egress-202)(Reuters 调查原文未直读);Cowork 与 Duet 一行见 [PromptArmor](https://www.promptarmor.com/resources/claude-cowork-exfiltrates-files);MemGhost 一行见 [vibegraveyard](https://vibegraveyard.ai/story/memghost-email-persistent-memory-injection);豆包一行见 [证券时报](https://www.stcn.com/article/detail/4379849.html);银行一行见 [Bloomberg](https://www.bloomberg.com/news/articles/2026-10-27/rbc-to-block-ai-agents-calling-out-unacceptable-client-risk);dots 一行见下面的口碑统计。

### 成本、留存与口碑的数据

- 成本量级:AIMultiple 实测 OpenClaw 的心跳每天重发全部历史,约 480 万 token 一天、约 19 美元;日常运行约 11 美元一天。([AIMultiple](https://aimultiple.com/always-on-agents))
- 口碑:Enterpret 统计 27.7 万条帖子——Hermes 第 2(可控、可信、对厂商三项第一),OpenClaw 只排第 5,dots 垫底(「谎报完成」72 起投诉、零表扬);两两对比 86% 选 Muse。抱怨集中在额度、邀请码、地区,不在能力。([Enterpret](https://www.enterpret.com/guides/the-12-personal-ai-agents-users-actually-prefer-in-2026-ranked-by-277038-posts))
- 需求端:用户要移动推送与语音——「打扰渠道」本身是被要求的功能(同上,Enterpret)。
- 留存:没有任何一家公开留存数字。最接近的是 Muse「约四分之一每天用」(二手)与 Wirecutter「长期难融进生活」。

## 六、本地仓库精读

四路只读子代理读了 `/Users/gaozimeng/Learn/` 下的 35 个仓库(README 全文、相关 docs、目录与依赖清单;重点仓库读了关键源码),路径相对各仓库根。

### 对标 Muse、dots、Grok Bot 的九家

| 仓库 | 跑在哪 | 入口 | 电脑 | 引擎 | 审批 | 主动式 | 值得看的设计 |
|---|---|---|---|---|---|---|---|
| OpenMausBot | 本机 Electron 加内嵌服务 | 桌面、Web、手机配对、MCP、语音通话 | 云桌面、本地虚拟机、真机三选 | 借 Claude 与 Codex 的 CLI | 聊天内卡片 | 触发器加晨报例程 | `docs/proactive-routines.md`:主动式做成一条普通例程,简报不经模型生成、空则不发 |
| rakazo | Docker Compose 自托管 | Web、桌面、手机、Telegram、WhatsApp、iMessage、短信 | 本地 Docker 沙箱或 9 家云 | pi | Ask、Auto、Never 三档,卡 30 分钟过期 | 例程带运行史 | `docs/approvals.md`;`packages/memory`:Markdown 记忆加检索 |
| nod | 本机加容器(合盖即停) | 桌面、Telegram、WhatsApp | 独立容器 | pi | 策略在服务器不在提示词 | 定时加 nudge | `docs/src/content/docs/use/nudges.md`:只在有「开放的未满足需求」时才打扰,首周限流;`how-it-works/memory.md`:不靠模型的确定性召回 |
| linger | 本机(可全本地模型) | 桌面、Web、手机、实时语音 | 用户真机加日常浏览器 | 借 Claude Code、Codex、pi | 规则加模型复核,卡 10 分钟过期 | Another Me 盯邮件日历 | `docs/proactive.md`:逐事件决定现在说、稍后说、不说,夜里从用户的反应改规则 |
| nanoMuse | 每台设备各跑一个,中继互联 | 手机、桌面、Web、飞书钉钉企微 Telegram | 设备自己(手机屏当「手」) | 自带循环,桌面侧是 DeepSeek Harness 插件 | Sentinel,一次、本会话、永远 | 目标定时检查、早上的 feed | `docs/hub.md`:设备之间派活与断线重放的协议 |
| cindy | 用户电脑就是服务器 | 桌面、手机、Web、微信飞书钉钉 Slack | 用户真机(含 Android 设备) | Claude Code、Codex、pi 预装,任务中途可换 | 会话级审批协议 | cron、webhook、长跑目标 | `apps/host/src/agent/session-control.ts`:跨引擎中途交接 |
| suparagent | 本机或自托管 | 桌面、Android、Telegram | 本机工作区,可选沙箱 | 借各家 CLI 与 ACP | 四档加硬底线,决策日志留 180 天 | 例程加 Today 视图 | `docs/MEMORY.md`:审计与提案放在 agent 文件夹外防篡改,记忆写入可走「提案待批」 |
| Comma | 云端或自托管 | Web、macOS、iPhone、Watch 原生、Slack 飞书 Telegram | 云虚拟机,Salix 连你的 Mac(默认只读) | 自研编排,Codex 等可登记为工人 | Needs Review 队列 | Loops 加每日简报 | `tla/`、`docs/verification.md`:用形式化验证保证「活不丢、副作用不重放」 |
| PiBot | 本机桌面,可选 NAS 常驻 | 桌面、Android、iOS、六家聊天软件 | 用户真机 | pi 内核 | 统一策略引擎加沙箱 | 例程 | `docs/guide/en/05-approvals-and-permissions.md`:「本周问了你几次」;`18-resident-host.md`:NAS 当常驻大脑、手机当界面 |

### 网关与运行时

| 仓库 | 跑在哪 | 入口 | 电脑 | 审批 | 记忆 | 值得看的设计 |
|---|---|---|---|---|---|---|
| openclaw | 本机常驻网关 | 30 多个聊天平台加全平台 App | 用户真机,可选沙箱 | 四档权限模式 | Markdown 工作区(AGENTS、SOUL、USER、IDENTITY、MEMORY 加每日日志) | `docs/gateway/heartbeat.md`:心跳收敛成例程,没事回 NO_REPLY;`docs/concepts/agent-workspace.md`:USER.md 单独有预算;`docs/gateway/security/exposure-runbook.md` |
| nanobot | 单进程网关 | WebUI、15 个聊天平台、Swift 加 WebView 的桌面壳 | 本机工作区 | 弱 | 四层加 Dream(定期整理,git 版本化) | `docs/memory.md` |
| zeroclaw | Rust 单二进制 | 30 多个渠道加语音 | 用户真机 | 六层安全:低危自动、中危询问、高危禁止,审批超时即拒,每次成功调用带回执 | 后端可换,默认 SQLite | `docs/book/src/security/autonomy.md` |
| nanoclaw | 每会话一个容器 | 多渠道加短信与语音电话 | 容器里的 Linux,不碰真机 | 审批卡驱动容器自改 | 纯 Markdown | `docs/architecture.md`:宿主与容器之间一对单写者 SQLite 信箱 |
| AnyModelBot | 本机桌面(DeepSeek Harness) | 微信、飞书、Telegram、Slack | 用户真机 | 每 bot 三档,任务与规则各带美元预算 | Markdown 加「关于我」 | README「在后台干活」节:22 点到 8 点免打扰、每渠道每日上限、超限合并、「先观察」模式、「需要你」聚合 |
| xiryn | Next.js 加每 agent 一个容器 | WebUI、Telegram | 容器里的 Linux 桌面 | Take over 与 Hand back,保险箱代填卡号 | SQLite | `docs/architecture.md`:登录、支付、验证码处停下交出屏幕 |
| amuse | 本机,只绑 127.0.0.1 | Web、语音 | 只有浏览器 | 四档范围;读过外部内容后的记忆改动也要批 | OpenClaw 布局的工作区文件 | `apps/server/src/agent/sentinel.ts`:出口固定到已确认的地址,首次访问要批 |
| CowAgent | 本机或服务器 | 12 个渠道(微信系最全)、桌面、手机三平台 | 用户真机 | 三档,任务关键步骤出审批点 | 三层加夜间蒸馏 | `agent/task/approval.py`:审批是任务的暂停点,决定持久化、重启不丢 |
| QwenPaw | 本机或服务器 | Web、TUI、桌面、移动 Web、七家聊天软件 | 本机文件与浏览器 | 五层安全 | 三层加 ReMe 知识库 | `src/qwenpaw/security/tool_guard`;人设与画像分两个文件 |
| picoclaw | 开发板(不到 10MB 内存) | 19 个聊天平台加 WebUI | 板子本机 | 钩子审批 | JSONL | `docs/architecture/subturn.md`:资源受限时子循环的全部裁剪参数 |
| ironclaw | 本机后台服务 | REPL、WebUI、webhook | 本机加 Docker | 循环当不可信代码,所有副作用经内核授权;审批是带指纹的能力租约 | 文件加全文与向量混合检索 | `crates/Architecture.md`:产品管体验、循环管行为、内核管授权 |
| leon | 本机 | 桌面、Web | 真机加浏览器 | 对外发布类动作先审批确切目的地与文案 | 分层加 OWNER.md 主人档案 | `core/context/ARCHITECTURE.md` 的 Pulse 节:主动研究带证据门槛与「主人拒绝」计数 |
| letta-code | 本机 CLI | CLI、手机浏览器、Telegram 等 | 本机加多台远程电脑 | 四档加「工作区信任」门 | 全部上下文用 git 管理 | `src/mods/README.md`:agent 可改写宿主的薄接口 |
| khoj | 自托管 Web | 浏览器、Obsidian | v2.0 才加的 computer-use 容器 | 没写 | 文档索引 | 维护模式:纯检索型「第二大脑」的退位案例 |
| openfuse | 本机三服务或云 | React Native 全端 | 持久 Chromium 加受限容器 | 任务级审批加回执 | 可编辑的个人上下文 | 已停止维护;`SECURITY.md` 的容器加固清单 |

### 语音层、工作台与框架

| 仓库 | 形态 | 与 Vela 的关系 | 值得看的设计 |
|---|---|---|---|
| Juno | Mac 原生 Swift 壳加 Python 运行时;按住热键说话 | 最像 Vela 的听写加轻动作,但没有会动手的 agent 层 | `docs/JUNO_ENGINEERING_TRUTH_2026-06-10.md`:一次真实会话的逐帧复盘,语音产品最诚实的失败标本 |
| openless、FluidVoice | 全平台语音输入;macOS 原生本地听写 | 只做听写 | FluidVoice 把听写历史做成可检索记录 |
| Kun | 本地优先的跨平台工作台 | 手机配对(LAN 或 Tailscale 一次性码) | `docs/assistant-mailbox.md`:桌面端经端到端加密信箱把任务派给云端个人 agent |
| Peekaboo | openclaw 出的 Swift 命令行与 MCP | 电脑操控的手 | `docs/permissions.md`:三类系统权限与性能取舍;先看后点的协议 |
| PI-Desktop | 本地优先的 coding agent 桌面端 | 把语音与电脑操控做成可拆的包 | `packages/voice-runtime`、`packages/computer-use` |
| openhanako | 有人格、会主动的单机 agent | 「书桌」:用户往里放便签,agent 主动读 | `lib/memory/deep-memory.ts`:会话快照差分成元事实入库 |
| OpenHarness 与 Ohmo | 轻 harness 加个人 agent | 借 Claude Code 订阅当推理后端 | `ohmo/prompts.py`:identity、soul、user 三个文件的人格栈 |
| hermes-agent | 自我改进的个人 agent | 借鉴审批 | `approval/floors.py`:连全自动模式都压不过的硬底线,配置读不出来就全拒 |
| `skills/wshobson-agents/` | 实为 wshobson/agents 插件市场,不是 Mac agent | 佐证 Claude Code 的插件与 skill 格式已成跨 harness 的交换格式 | — |
| grok-bot-0.18-reconstructed | 用户自己重建的 Grok Bot 0.18 | 多 Bot 加群聊的形态样板 | `source/host/runner/sand-memory.ts`:记忆 30 天衰减、每 6 轮整理一次;系统提示词用大段篇幅教 agent「什么时候该建例程」 |

### 最值得逐个读的文件

按对第九节三个方向的有用程度排:

1. nod `docs/src/content/docs/use/nudges.md`——打扰的准入门槛与限流。
2. AnyModelBot README「在后台干活」节——免打扰、配额、预算、「先观察」、「需要你」聚合。
3. OpenClaw `docs/gateway/heartbeat.md`——心跳收敛成例程,没事不说话。
4. linger `docs/proactive.md`——逐事件决定现在说、稍后说、不说;夜里改规则。
5. Duet 的官方帮助页(不在本地)——晨报与巡检各自能关、一键全停。
6. hermes-agent `approval/floors.py` 与 zeroclaw `docs/book/src/security/autonomy.md`——硬底线层与低中高风险分档。
7. OpenClaw `docs/concepts/agent-workspace.md`——用户画像单独有预算。
8. nod `docs/src/content/docs/how-it-works/memory.md`——不靠模型的确定性召回。
9. nanobot `docs/memory.md`——Dream 整理闭环。
10. amuse `apps/server/src/agent/sentinel.ts`——读过外部内容后的记忆写入要批。
11. PiBot `docs/guide/en/05-approvals-and-permissions.md`——「本周问了你几次」。
12. xiryn `docs/architecture.md`——Take over 与 Hand back。
13. Peekaboo `docs/permissions.md` 与 Apple 2026-11-16 的公告——权限适配的起点。

## 七、横向:已成惯例、分化点、留下的空隙

### 已成惯例(多家都这么做)

1. 身体与入口分开:后台在跑,人在手机或聊天软件里说话;手机 App 是第二入口(对标九家里 8 家有)。
2. 主动式三件套:晨报或日报;盯着邮件、日历(定时巡检或事件触发);只在需要你决策或发生实质变化时出声,并带免打扰、配额、退避(Duet 据二手报道一周无人理自动暂停,Nod 首周限流,AnyModelBot 22 点到 8 点免打扰,OpenClaw 的 NO_REPLY)。
3. 主动只读、只起草;外发与付款必须人在场(dots、Grok Bot、Muse、国内的支付红线)。
4. 审批卡加多档授权范围(一次、本任务、本站、永远);高危永不进免问;无人值守的卡会过期(rakazo 与 Grok Bot 30 分钟,linger 10 分钟);判断交给独立的一层(Muse 的 Sentinel、dots 与 Grok Bot 的 Auto-review、Nod 的 Trust check、hermes 的硬底线)。
5. 记忆是可读可改的 Markdown 文件(OpenClaw 定的布局被 Muse、amuse、nanobot 沿用),加全文检索与夜间整理;向量库不是主线。
6. 凭据不进模型:保管库加替身(Muse、Dots、Grok Bot、amuse、Nod)。
7. 权限档(只读、工作区、全权;或 ask、auto、never)。
8. 成本熔断:日或月限额(Nod 每月 200 美元、amuse 每日上限、AnyModelBot 规则预算)。
9. 开源侧借现成引擎(pi、Claude Code、Codex 的 CLI、ACP);Claude Code 的插件与 skill 格式成了跨 harness 的交换格式。
10. 本机派都承认「合盖即停」,把它当用户自己的部署选择(Nod 建议 Mac mini,PiBot 建议 NAS)。

### 分化点

- 电脑放哪:云端(大厂,能常驻但摸不到真机)、真机(开源主流,有真上下文但会睡、风险大)、容器(安全但是台「假电脑」)。
- 单助手还是多 Bot 团队:Grok Bot、dots、OpenMausBot、rakazo、PiBot、AnyModelBot 是多 Bot;amuse、Nod、Comma 是单助手。
- 人设是不是一等公民:OpenClaw 系与 Muse 有 SOUL 文件;工具型产品没有。
- 记忆:Markdown 文件是主流,ironclaw 与 zeroclaw 做了混合检索或可换后端。

### 留下的空隙

- 以语音为第一入口、并且会动手的 agent:口碑榜 12 家无一以语音为主入口,用户却在要语音;本地 35 个仓库里语音层(Juno、openless、FluidVoice)全止步于听写加轻动作。
- macOS 原生(非 Electron)。
- 操控真机、数据不出本机。
- 中国大陆:Siri AI 不可用;Muse 未进;Duet 与 dots 在中国大陆的可用性没查到官方说法(未证实)。

## 八、Vela 现状对照

以下是我拿调研结果对 Vela 的判断,不是事实陈述;Vela 一侧的出处是 `CONTEXT.md`、`docs/roadmap.md`、`docs/research/mobile-prd.md`。

| 维度 | 品类里的惯例 | Vela 现状 | 判断 |
|---|---|---|---|
| 身体 | 云端(大厂)或本机常驻(开源) | 用户 Mac 上的菜单栏进程,合盖即停 | 守着;它换来的是真上下文与数据不出本机 |
| 入口 | 手机 App、聊天软件、桌面 | 热键语音、对话窗口里打字、手机遥控、Webhook 与定时、Slack 与 Gmail 插件 | 语音是独有的;聊天软件入口按需 |
| 电脑 | 云端虚拟机、真机、容器 | 真机(辅助功能树优先,截图兜底),后台操作优先、动前台要放行 | 独有,守着 |
| 分层 | 单助手或多 Bot | 主 Agent 一场长期对话,干活 Agent 按配置加(desktop、rewrite、本机还配了 dev) | 对齐 |
| 主动式 | 晨报、盯着、只在要决策时出声、免打扰配额退避 | 有定时(主 Agent 能建、看、改、停)、Webhook、插件报事、事件总线与路由表;没有晨报,没有「盯着」这个对象,没有免打扰、配额、退避;无人值守三级制(ADR-0017)本身没有代码,只有防睡保跑的前半句落地了 | 缺 |
| 审批 | 审批卡、一次到永远的范围、高危永不免问、无人值守过期、独立判断层 | 审批卡(拒绝、始终允许、允许)、三档权限档、高危每次都问、30 分钟超时按拒绝、手机放行按请求编号先到者生效 | 已有,在开源对照组里偏上;授权范围只有「只这一次」和「始终允许」两档(前台另有「这场对话里」),没有「本任务」这一档;没有「问了你几次」的统计 |
| 凭据 | 保管库加替身 | 密钥金库与密钥引用(ADR-0040) | 已有 |
| 记忆 | Markdown 加全文检索加夜间整理加画像 | Markdown 三类加记忆目录;`翻记录`按关键词字面匹配排候选;没有画像文件;向量检索、按问题挑记忆列在「第一版不做」 | 缺检索与画像 |
| 成本 | 日月限额、按任务用量 | 每次请求的模型用量有记有显示(标题栏、任务卡);没有按模型的账、没有费用、没有上限(路线图第 8 节 12 项未立项) | 缺 |
| 引擎 | 借现成 coding agent | 直连模型接口,按供应商、按 agent 选模型 | 不追 |
| 多 Bot、人设 | 品类热门 | 没有 | 不追 |
| 平台 | Siri AI 2027 春起吃「语音到系统」;macOS 27.3 收紧授权 | 权限引导按旧模型 | 要补 |

真机验收的欠账另计:手机遥控第 4 到 7 步、钩子、MCP、重试与截断等多项在路线图里是「已部署未验」。

## 九、方向建议

(下面的建议里「盯着的事」「用量账」「画像」是我起的名字,见本节末。)

### 定位

现状(`docs/research/competitors-2026-10.md`):「语音入口 × 本地优先(ASR/注入已本地,LLM 可切本地)× AX+截图混合操控真机——巨头(纯视觉/云端)与听写工具(无操控)都没占住的缝。」

建议这句不动,补上「主动」与「口袋」两个维度:**长在你自己 Mac 上的那个它——当面开口就能使唤(语音加指点),背后替你盯着(晨报、盯着的事),口袋里点个头(手机放行);数据不出这台机器。**

调研给这条线的支撑:

- 大厂的身体在云端,本机是可选延伸且默认关。它们不来占「真机加本机数据」是结构性的:风险与成本。
- 开源对照组全是 Electron、Python、Node,聊天软件优先,语音只是听写或通话。「语音第一入口加会动手」是空位,且用户在要语音。
- 平台方会吃「语音到系统」,但 Siri AI 不进中国大陆,且只走官方许可的动作。

### 按顺序搬三件事

| 顺序 | 做什么 | 现状 | 改后 | 建在哪 | 品类里的样板 |
|---|---|---|---|---|---|
| 1 | 用量账:按天、按模型、按任务记模型用量,折算费用,每条盯着的事有上限 | 每次请求的用量有记有显示;没有按模型的账、没有费用、没有上限 | 路线图第 8 节的 P0、P1 先做,另加「每条例程的上限」一项 | ADR-0047 决定 6(按轮记模型名、按模型分列)与路线图第 8 节那张表 | Nod 每月 200 美元熔断、amuse 每日上限、AnyModelBot 的规则预算、Duet 的巡检限频 |
| 2 | 主动式第一版:晨报加盯着的事 | 有定时、Webhook、插件报事;没有晨报、没有「盯着」的对象、没有免打扰、配额、退避 | 每天一份晨报;「盯着的事」是一条有对象的例程(等某人回信、盯一张 PR、盯票价),只在有实质变化或要你决策时出声;主动只读、只起草,外发与付款必须人在场;免打扰时段、每条有用量上限、几天没人理自动降频、一键全停 | 定时(ADR-0046)、事件总线与路由表、插件、来源标签;先落 ADR-0017 三级制并解决它与手机放行的冲突 | Duet 的晨报与巡检(「一周无人理自动暂停」是二手说法);Nod 的 nudge 门槛;AnyModelBot 的免打扰与配额;OpenClaw 的 NO_REPLY;Grok Bot 后台邮件只存草稿 |
| 3 | 记忆两小步:用户画像与全文检索 | Markdown 三类加记忆目录;`翻记录`按关键词字面匹配排候选;没有画像文件;向量检索与按问题挑记忆列在「第一版不做」 | 加一份只关于用户、与具体任务无关的画像(偏好、常打交道的人、固定习惯),每次请求带它的目录或摘要;`翻记录`的候选清单改用全文检索(SQLite FTS5,中文分词要先实测) | Memory 模块、`记下来`与`翻记录` | OpenClaw 的 USER.md 单独有预算(Muse 的 Interests.md 同位);Nod 的确定性召回;CowAgent 与 hermes 的全文检索 |

为什么是这个顺序:用量账在前,因为主动式是持续花钱的,品类里成本失控是第一差评;主动式其次,它决定「常驻」有没有价值;记忆最后,等主动式跑起来,记忆才有东西可记。

### 两个地基

1. **macOS 27.3 的权限适配**(工程风险,不是新功能):在没授权的账户上走一遍首次引导;按目标应用检查授权;任务卡上写明「访问不了哪个应用、怎么恢复」;Electron 应用的嵌套 helper 要单独处理。先量再改——这台机器上 Vela 的授权是升级前沿用的,复现不了新装的情形。
2. **手机端按 PRD 第一批做完,锁屏放行优先**:品类里「在手机上点个头」是标配(Muse 能直接在推送通知上批,QwenPaw 专门做了移动端只管对话与审批)。

### 不做与观望

| 态度 | 事项 | 理由 |
|---|---|---|
| 不做 | 云端常驻的身体 | 与「明确不做:云端」一致;Vela 的价值在真机与语音,身体搬上云两头落空 |
| 观望 | 第二个不睡的身体(Mac mini 或 NAS 上常驻,或自托管中继) | 能解决合盖即停,但要同步会话、记忆、配置,是大工程;等「盯着的事」证明有用、且确实常错过再议 |
| 不做 | 容器电脑 | 与「操控真机」的立身之本相反;真机的风险用审批卡、权限档、沙箱、金库管 |
| 不做 | 多 Bot 团队、人设 | 单用户的工具;干活 Agent 已能按配置加 |
| 不做 | 操作手机 | 系统级是手机厂商的(豆包手机助手 2026-12-14 下线);手机端只做遥控与放行 |
| 按需 | 飞书、钉钉这类聊天软件入口 | 插件路线现成;已有自家 Android 端,只有真会在飞书里找它时再做;微信个人号不碰(明文封自动化) |
| 记一笔 | Siri AI 的 App Intents「Skills」(2027 年春) | 届时可以把 Vela 的动作暴露给 Siri AI;中国大陆不可用,先不动 |

### 另外几条路,为什么不走

- 追大厂的「云端代办员」:要云端的身体、连接器生态与订阅,每一样都不是一个人做得起、也不是 Vela 要的。
- 追 OpenClaw 的「网关加多渠道」:那是一种以聊天软件为中心的形态,Vela 已有语音与自家手机端;而且 OpenClaw 一年的事故带说明这条路的风险在暴露面。
- 借现成 coding agent 当引擎(cindy、linger、PiBot、Ohmo):Vela 直连模型接口,按量计费,用量账管的就是它;订阅借用是别人的问题,不是 Vela 的。

### 落地时可以直接借的设计

- 「问了你几次」:权限页按类别统计一周的放行次数,帮用户决定哪些该进「始终允许」(PiBot)。
- 「先观察」:新例程先只记录「本来会说什么」,看过几次再启用(AnyModelBot)。
- 「需要你」聚合:所有待放行、待回答的事在一个入口(suparagent 的 Today 视图、AnyModelBot 的「需要你」)——Vela 的任务看板已有「等放行」一列,差的是「待回答」。
- 演示一遍存成例程(Grok Bot)——对应路线图候选里的「录制到固化脚本」。
- Take over 与 Hand back(xiryn):登录、支付、验证码处停下、把屏幕交还给人——对应路线图候选里的「沙箱预演高危任务」旁边,可以加一条「交还给人」。
- 读过外部内容后的记忆写入要批(amuse)——Vela 的 `记下来`只记用户原话,天然安全;将来若让主 Agent 自己写记忆,这条要先立。
- 审批是任务的暂停点、决定持久化(CowAgent)与硬底线层(hermes)——与 Vela 的审批卡、高危每次都问同题,可对表。

### 起过的名字(待用户过目)

- 「盯着的事」:指一条有对象的例程(等某人回信、盯一张 PR)。品类里的叫法有 routine、watch、monitor、nudge;没有用「例程」是因为它听不出「有对象」。
- 「用量账」:路线图第 8 节叫「上下文用量与可观测性」;这里指按天、按模型、按任务记成一本可查的账。
- 「画像」:只关于用户的那份记忆(偏好、常打交道的人、固定习惯)。`CONTEXT.md` 里没有这个词,不撞车。
- 「晨报」:通用词,Duet、Today AI 都这么叫。

## 十、缺口

- 留存:没有任何一家公开留存数字;Muse 的「四分之一每天用」与 Wirecutter 的评语都是二手。
- 中国大陆可用性:Duet 与 dots 在中国大陆的可用性没有官方说法。
- Muse 的隐私事故:Reuters 调查原文没能直读,细节全是二手转述;多州调查的进展未核。
- Grok Bot 的公司背景(SpaceX 收购 xAI、与 Cursor 合并)与当前定价全是二手;本地重建件只能证明 0.18 版的形态。
- dots 的 Pro 档定价与 Atlas 的月活:二手。
- OpenClaw 的 stars:各来源数字不一,无官方口径。
- 正文里标了二手、这里另记一笔的:Muse 的用户量(36 氪转财报会)与定价(MOATE)、Alexa+ 的口碑、Manus 的收购撤销、Pickle 的融资、Muse 的「批准框画在客户端界面」、「支付最后一步要人确认」是各家做法的共同点这一归纳。
- dots 接 Slack 与 Teams:没核到出处。
- Vela 自己的请求尾部(记忆目录、在途任务表)每次重发多少 token,没有量过;品类里最贵的反模式正是「心跳重发全史」(AIMultiple 实测 OpenClaw 一天约 480 万 token)。
- macOS 27.3 之外,屏幕录制与全盘访问对 agent 有没有新限制,只查到全盘访问可以按文件夹授;`AXIsProcessTrusted` 的新选项(`kAXTrustedCheckOptionTargetBundleIdentifier`)只在第三方博客里见到,Apple 文档没核。
- Vela 自己的使用数据:不记遥测,`usage-stats.json` 里只有 10 月到 11 月的几条听写统计,换机器后没有新的;「哪一类功能真的天天被用」没有数据,第八节「守」与「不追」的判断是按品类对照推的,不是按用量推的。
- 本地仓库都是浅克隆,只读了 README 与 docs;star 数取自 2026-12-28 的 GitHub 页面或徽章,是约数。
- 路线图第 8 节那 12 项与 ADR-0047 决定 6 的落地顺序,这里只给了建议,没有对过代码。
