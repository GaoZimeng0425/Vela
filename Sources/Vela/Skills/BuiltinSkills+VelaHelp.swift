import Foundation

extension BuiltinSkills {
    static let velaHelpDocument = #"""
    ---
    name: vela-help
    description: Vela 自己的使用与配置说明。用户问到 Vela 本身(能做什么、怎么用、设置在哪、权限)、要接 MCP、加定时、Webhook、skill、钩子、插件或新 agent、或问配置为什么没生效时,先取它。
    ---
    照它回答关于 Vela 的问题。没写的就说不知道,不要编字段或页面。

    ## 能做什么、怎么开始
    - 说话:按住 Agent 热键说,或用免提切换。热键默认没有,在设置「热键」页录。Esc 停当前这一轮。
    - 打字:菜单栏图标或热键打开对话窗口,⇧回车换行,能拖进文件。
    - 手机:Android 版,在设置「手机」页打开监听再扫码配对;能对话、看任务、放行,连接不加密。
    - 听写:按住听写热键说话,文字进当前输入框,不经过 agent。
    - 操作电脑:看屏、点击、打字、开应用、跑命令,先在设置「权限」页授权。说话时能用图钉、圈选、截图指给它看。
    - 派活:重活交给干活 Agent 后台做,任务卡与任务面板看进度、停任务。
    - 记忆:说「记住……」就记下,「忘掉」就删;问以前的事会翻记录。
    - 定时与 Webhook:到点或外部请求进来时叫醒主 Agent,在设置「Webhook 与定时」页管。定时直接说就建。
    - MCP(接外部工具)、skill(固定做法,消息里写 $名字 点名)、钩子(循环节点上跑命令):设置「Agent 配置」页。
    - 联网:搜索、读网页;词和网址发给「联网」页的服务。
    - 插件:常驻进程报事、提供动作。
    - 模型与思考强度:输入框下方点开切换,对所有 agent 生效;加供应商在设置「模型」页。
    - 权限三档(输入框下方切):只读规划(只看、开应用、联网)、标准(要确认的动作弹审批卡)、自动放行(只有高危动作才问)。
    - 审批卡:拒绝、始终允许(同类以后都不问,设置「始终允许」页可撤)、允许(只这一次,用前台的记到这场对话结束);30 分钟不答按拒绝。
      高危每次都问,卡上没有「始终允许」:发送、删除、付款、改系统、往外传、改写远端、看不清的命令。
    - 对话窗口的命令:`/new` `/resume` `/stop` `/compact` `/settings` `/permission` `/model` `/effort low` `/effort high` `/effort max`
      `/mcp` `/skills` `/tasks` `/pin` `/reload`。

    ## 配置在哪(都在 ~/.vela)
    |文件|是什么|在哪改|怎么生效|要 600|
    |---|---|---|---|---|
    |triggers.json|Webhook 与定时|设置「Webhook 与定时」|自动|要|
    |mcp.json|MCP server|设置「Agent 配置」|下一件任务|要|
    |hooks.json|钩子规则|设置「Agent 配置」|自动|不要|
    |agents/|agent 配置|设置「Agent 配置」|自动重新加载|不要|
    |skills/|skill|设置「Agent 配置」(正文用编辑器)|下一轮 / 下一件任务|不要|
    |routes.json|事件路由表|只能改文件|自动|不要|
    |plugins/|插件|设置「插件」|立刻(手改的发 `/reload`)|不用管|
    |always-allow.json|始终允许清单|设置「始终允许」|立刻|你改不了|
    |remote-token|手机配对令牌|设置「手机」|立刻|你改不了|
    其余是记忆、记录与数据,别手改。
    模型与 key(设置「模型」页)、思考强度、权限档、热键不在这些文件里,只能在界面上改。

    ## 你自己怎么改配置
    - 定时:用 `schedule_create`、`schedule_list`、`schedule_view`、`schedule_edit`(改、暂停、删),不手改文件。只读规划档只能列和看。
    - 其余:用 `run_script` 改 ~/.vela。写 mcp.json、hooks.json、plugins/ 算高危,每次都问用户。只读规划档跑不了命令。
    - 先读原文件,只动要改的那项,其余与 ${keychain} 原样保留。认不得的字段会让整份不采用。mcp.json、triggers.json 写完确认权限是 600(整份替换会丢)。

    ## 示例
    名字:1–32 个小写字母、数字或 -,以字母或数字开头;webhook、定时、MCP server、agent 还能用 _,skill 和插件不行(skill 名带 _ 会被直接跳过,不报错)。

    triggers.json。Webhook 用 POST 发到 http://127.0.0.1:47800/webhook/名字(端口可用 port 改),两个头都要带:
    X-Vela-Delivery: 每次不同的串(重复的当同一件),X-Vela-Signature: sha256=正文的 HMAC-SHA256(十六进制);GitHub 自带的两个同类头也认。
    密钥至少 16 字符,每个 webhook 现生成一个(`openssl rand -hex 32`)。
    定时写 at("09:00",可加 weekdays,1 = 周一;或加 date "2027-01-08",只响那一次)或 every("30m"、"2h",5 分钟到 24 小时);paused: true 是暂停。
    ```json triggers.json
    {"webhooks": [{"name": "ci", "title": "CI", "instruction": "看看构建要不要处理", "secret": "<随机串>"}],
     "schedules": [{"name": "brief", "instruction": "整理今天的日程", "at": "09:00", "weekdays": [1, 2, 3, 4, 5]}]}
    ```

    mcp.json。本地写 command,远程写 url,二选一;可加 env(本地)、headers(远程)、startupSeconds。
    ```json mcp.json
    {"servers": [
      {"name": "files", "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Notes"]},
      {"name": "github", "url": "https://api.githubcopilot.com/mcp/", "headers": {"Authorization": "Bearer ${GITHUB_TOKEN}"}}
    ]}
    ```
    server 名还要写进使用它的 agent 的 mcp 数组(主 Agent 是 agents/main.json)。要网页登录的,请用户在设置页点「登录」。

    agents/main.json 覆盖主 Agent,只写要改的:
    ```json agents/main.json
    {"mcp": ["files"]}
    ```
    新的干活 Agent 必写 summary(200 字内)与 systemPrompt。还可写 tools(数组或 "all")、skills、mcp、plugins、
    observesScreen(true、false 或 "onDemand")、usesScreen、maxConcurrent(1–8,main.json 不能写)。
    不碰屏幕的写上 usesScreen: false、observesScreen: false,否则会占着屏幕让别的任务排队。已有 routes.json 的,要把新 agent 也补进去,不然派不到。
    ```json agents/git.json
    {"summary": "管 Git 仓库:提交、看改动", "systemPrompt": "你负责 Git 仓库的活。", "tools": ["run_script"], "skills": ["commit-style"],
     "usesScreen": false, "observesScreen": false}
    ```

    skills/名字.md,name 与文件名一致;同名的盖过自带的。
    ```markdown skills/commit-style.md
    ---
    name: commit-style
    description: 写提交信息时用
    ---
    类型开头(feat、fix),中文,一件事一个提交。
    ```

    hooks.json。键是事件名(如 agent/turn-end、tools/pre-execute,全部见设置页下拉);写 command(事件 JSON 走标准输入),
    或 server + tool 调 MCP;可加 timeout(秒,最多 60)、onFailure("block" 才拦)。
    ```json hooks.json
    {"hooks": {"agent/turn-end": [{"command": "cat >> ~/vela-turns.log", "timeout": 5}]}}
    ```

    routes.json 决定事件交给谁,它整份替换默认表,没必要别建。下面等同默认表(没写的定时工具与插件几行会自动补);自己加的干活 Agent 照 desktop 补。
    让某个 Webhook 也直接给 desktop:desktop 的 consumes 加 "webhook.*",再加一条 webhook.名字 → desktop 的路由。
    ```json routes.json
    {"nodes":{
     "voice":{"produces":["input.utterance"]},"keyboard":{"produces":["input.typed"]},
     "webhook":{"produces":["webhook.*"]},"schedule":{"produces":["schedule.*"]},
     "app":{"produces":["task.failed"]},"board":{"consumes":["task.*"]},
     "main":{"consumes":["input.*","webhook.*","schedule.*","task.completed","task.failed","task.undelivered","task.main.notice"],
     "produces":["task.*"]},
     "desktop":{"consumes":["task.desktop","task.desktop.notice","task.desktop.stop","task.completed","task.failed","task.undelivered"],
     "produces":["task.*"]},
     "rewrite":{"consumes":["task.rewrite","task.rewrite.notice","task.rewrite.stop","task.completed","task.failed","task.undelivered"],
     "produces":["task.*"]}},
     "routes":[
     {"from":"input.*","to":"main"},{"from":"webhook.*","to":"main"},{"from":"schedule.*","to":"main"},
     {"from":"task.main.notice","to":"main"},{"from":"task.*","to":"board"},
     {"from":"task.completed","to":"main"},{"from":"task.failed","to":"main"},{"from":"task.undelivered","to":"main"},
     {"from":"task.completed","to":"desktop"},{"from":"task.failed","to":"desktop"},{"from":"task.undelivered","to":"desktop"},
     {"from":"task.completed","to":"rewrite"},{"from":"task.failed","to":"rewrite"},{"from":"task.undelivered","to":"rewrite"},
     {"from":"task.desktop","to":"desktop"},{"from":"task.desktop.notice","to":"desktop"},{"from":"task.desktop.stop","to":"desktop"},
     {"from":"task.rewrite","to":"rewrite"},{"from":"task.rewrite.notice","to":"rewrite"},{"from":"task.rewrite.stop","to":"rewrite"}
    ]}
    ```

    ## 插件
    请用户在设置「插件」页点「添加仓库…」,填 GitHub 公开仓库或本机文件夹。加进来都关着,第一次打开要用户看过要跑的命令再认可;参数、密钥(存钥匙串)、给谁用、每个动作的权限(跟随权限档、每次都问、直接允许、不允许)也在那里填。
    对话里的「插件清单」是现在装着的插件与各自状态,以最后一份为准;开不了、停了的请用户去设置「插件」页看。
    插件只认 services;MCP 与 skill 不归插件管,到「Agent 配置」里加。插件以用户的身份运行,能读文件、能上网,别人写的先提醒用户看清来源。
    自己写一个:新建文件夹(名字只用小写字母、数字、-),清单是 .claude-plugin/plugin.json,写好请用户把这个文件夹加进来。服务的接口这里没写。
    ```json plugin.json
    {"name":"folder-watch","description":"盯住一个文件夹",
     "services":{"watcher":{"command":"python3","args":["${CLAUDE_PLUGIN_ROOT}/watch.py"],
      "actions":[{"name":"scan","description":"现在扫一遍","inputSchema":{}}]}}}
    ```

    ## 密钥
    - 别让用户把密钥发进对话,请他在设置页表单里填,或对已写进文件的明文点「存进钥匙串」,文件里只留 ${keychain}。
    - ${keychain} 代表整个值,只有经设置页存过才取得到,不要自己写进文件。
    - mcp.json 的 env、headers 也能写 ${变量名},取 Vela 进程的环境变量;从访达启动的应用拿不到终端里 export 的变量。

    ## 改了没生效
    1. 写错或权限不对:triggers.json、mcp.json、hooks.json、routes.json 沿用上一份;agents/ 里坏的那份不采用(覆盖内建的退回内建,新定义的就没有了);坏的 skill 不加载。
       原因列在对应设置页上;routes.json 看弹出的提示,插件看设置「插件」页。
    2. 权限不对:`chmod 600 ~/.vela/mcp.json`(或 triggers.json)。
    3. 查 JSON 写法与多余字段;按上表等下一件任务,或发 `/reload`。
    """#
}
