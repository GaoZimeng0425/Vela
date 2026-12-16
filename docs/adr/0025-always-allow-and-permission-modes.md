# 审批卡「始终允许」与对话窗口的权限档

2026-12-14。用户提了三件事:审批卡加一个「始终允许」、对话窗口加一个权限选项、给运行加权限是不是要配 macOS 沙箱(记得 mac 有原生沙箱)。设计当天对齐、当天实施。关联:ADR-0008(确认门控)、ADR-0011(门控是执行器中间件)、ADR-0017(无人值守三级制)、ADR-0024 4.2 第 6 条(放行挂任务卡)。

## 1. 决策(用户拍板,2026-12-14)

1. **沙箱这次不做**,先落审批与权限档;Seatbelt 留二期(调查结论见第 6 节)。
2. **「始终允许」永久落盘**,重启仍在;设置页可以逐条查看、撤销,也可以全部撤销。
3. **跑脚本的「始终允许」按命令头记**,带防拼接保护(第 3 节)。
4. **对话窗口上三档权限**:标准 / 自动放行 / 只读规划。定时、Webhook 起头的任务一律按「标准」,也不套用「始终允许」清单(第 5 节)。
5. **五类规则都给「始终允许」**:终端里回车、⌘Q、退出应用、跑快捷指令、跑脚本。(执笔时推荐排除「终端里回车」——给它始终允许等于终端里任何命令永久免审——用户选了五类都给。)
6. **每次启动回到「标准」**,档位不存。

执行中按默认处理、没有再问的几条(都在下文写明,用户看过要点):「放行」保持原来的含义(这次运行内同一条规则不再问);组合写法的命令、shell 与解释器不给「始终允许」;只读规划里跑脚本整个不可用;自动放行保留规则表的直接拒与密码框不输入;档位每次裁决现读,已经弹出的卡不自动放行。

独立评审之后补上的三条,用户已于 2026-12-14 确认照此执行(详见第 3 节与第 2 节):会去拿别的代码来跑的子命令(装包、下载下来就跑、进容器执行、改全局配置)不给「始终允许」,照旧弹审批卡;git 里丢弃未提交的改动、改写共享历史、删除引用的写法也不给;等放行的时候运行被停,用户刚点的那下不作数。

## 2. 「始终允许」记什么、怎么用

**按规则记,一条规则一个键**。键就是规则 id 的写法,清单是键的集合:

| 规则 | 键 | 「始终允许」管什么 |
|---|---|---|
| 终端里回车 | `terminal-enter` | 在终端里按回车(含往终端打带换行的字) |
| ⌘Q | `cmd-q` | 任何 ⌘Q |
| 退出应用 | `quit-app:<应用名>` | 退出这一个应用 |
| 跑快捷指令 | `run-shortcut:<名字>` | 跑这一条快捷指令 |
| 跑脚本 | `run-script:<命令头>` | 命令头对得上的命令(第 3 节) |

- **跑快捷指令的规则 id 拆开**(修正):原先所有快捷指令共用写死的 `run-shortcut`,给一条点「始终允许」等于全部放开。现在按名字记;缺名字、名字带换行或不可见字符、过长的直接拒(与退出应用同一条理由:不让用户对着看不全的名字点放行)。
- **「放行」不变**:这次运行内同一条规则不再问(`ApprovalMemory`,隔离单位是一次运行)。「始终允许」多做的事只有一件:把这一条写进全机一份的清单。
- **卡上写明范围**:审批卡(任务卡上的那一条,与恰好一件在等时状态浮窗的那一张)多一个按钮「始终允许」,按钮上方写着它管什么(「命令头「git status」」「快捷指令「倒计时」」),点之前看得到。说不清范围的规则不出这个按钮。浮窗上这个按钮不挂快捷键(回车是「放行」)。浮窗上显示的是整条命令、记住的可能只是命令头,所以范围说明单独一行、整句显示。2026-12-15 起任务卡上的放行条也是这个排法:问的话、命令块、范围说明各占一节,命令完整显示不截断,两张卡共用同一套零件(用户当天拍板)。按钮的次序两张卡一致:拒绝在最左,放行在最右,「始终允许」夹在中间(浮窗上原先叫「取消」,2026-12-15 统一成「拒绝」,与回答的三态同名)。
- **门控的顺序**(每次裁决):规则表直接拒 → 自动放行档直接过 → 对上清单直接过 → 这次运行内放行过直接过 → 问用户。三样「没问就过」在会话记录的 gate 行里各记各的(`autoApproved`、`alwaysAllowed`、`remembered`);用户点的是「始终允许」的那一笔,`approved` 行上带 `always: true`。旧记录没有这些字段,照样读。
- **等放行的时候运行被停**:记一笔「已取消」就收尾,用户刚点的那下不作数——不记进运行内记忆、不写清单。会话记录里不会出现「已始终允许」而清单里没有这一条。
- **撤销立刻生效**:设置页「始终允许」里撤销一条或全部撤销,下一次对得上的调用照旧弹审批卡。

## 3. 命令头(跑脚本的「始终允许」按什么记)

一条命令先切成词。**不是「一条简单命令」的没有命令头**——不套用清单,也不给「始终允许」:拆开、转写之后就是另一条命令,面板上看到的管不住它。不算简单命令的有:管道与串联(`|` `&` `;` 换行)、重定向、各种展开(`$`、反引号、反斜杠、`*` `?` `[ ]` `{ }` `~`、命令替换)、括号、注释、排在最前面的变量赋值;引号里只许字面内容:单引号里全是字面;双引号里 shell 还会再解释 `$`、反引号、反斜杠、`!`,带这些的不算(登录 shell 实测 ``echo "A[`whoami`]"`` 会执行——评审抓到的漏洞:只拦 `$` 的时候,`git status "`…`"` 会被当成命令头 `git status`)。词里不经引号也照字面算的只有文字、数字与 `-._/,:@+=`,别的(`%` `!` `^` `#`……)一律当作 shell 会再解释——宁可少给,不可错给。

命令头怎么取:

- **多词命令**(git、gh、brew、npm、pnpm、yarn、cargo、go、pip、pip3、gem、composer、dotnet、docker、podman、kubectl、helm、swift、hub、svn、hg):程序名 + 紧跟其后的子命令;子命令之后的参数与选项不进命令头。`git status -s` 记成 `git status`。选项排在子命令前面的(`git -C dir status`)没有命令头。`uv`、`rustup` 不算多词命令:它们的 `run` 后面跟的是任意命令(`uv run python x.py`),按整条命令记。
- **跑东西的子命令带上被跑的那一个词**:`npm run build`、`docker run ubuntu` 各记成自己——别的脚本、别的镜像不算,带路径的不算,带 `@` 的也不算(`go run 模块@版本` 是从网上下载下来再跑)。
- **再分一层的带上第三层**:`swift package build`、`docker compose up`、`dotnet tool list`,各子命令各记各的。
- **其余程序**:整条命令(词与词之间压成一个空格)就是命令头。「允许一次 rm」不能变成「任何 rm 都不问」:`rm -rf build` 只管它自己。
- **程序名带路径**(`./x.sh`、`/bin/bash`)没有命令头。
- **本身就去执行别的代码或程序的不给**:shell(bash、zsh……)、解释器(python 按前缀认、node、perl、ruby、php、lua、osascript……)、再起别的程序的包装(env、xargs、eval、exec、nohup、time、nice、sudo、doas、open、launchctl……)、脚本宿主(shortcuts、automator)、下载下来就跑的包运行器(npx、uvx、pipx、bunx)。
- **子命令本身就是去执行别的代码的也不给**(评审后补,用户 2026-12-14 确认):命令头一旦免问,它后面的参数就没人看了。
  - 解释器与再起别的程序的:`docker exec`、`kubectl exec`、`pnpm node`、`brew ruby`,以及以别的程序的子命令出现的`dotnet fsi`、`brew irb`、`swift repl`、`docker attach`、`kubectl debug`;
  - 下载下来就跑的(与 npx 同一件事)、调插件的:`npm x`、`npm exec`、`pnpm dlx`、`npm explore`、`swift package plugin`;
  - 包管理器里装包、拉更新、改配置的:`npm install`、`npm i`、`pnpm add`、`yarn add`、`brew install`、`brew upgrade`、`cargo add`、`go install`、`pip install`、`gem install`、`composer require`、`npm init`、`npm config`、`npm pkg`、`pnpm up`——装什么由参数定,装的东西当场跑安装脚本;改了配置或清单(`npm config set script-shell`、`npm pkg set scripts.preinstall=…`),之后别的命令也照着跑;
  - 起服务、开监听口的:`git daemon`、`kubectl proxy`、`gem server`;
  - 这一层只是前缀、后面还能跟别的子命令的:`pnpm recursive`(别名 `multi`)、`yarn workspace`、`yarn global`、`composer global`;`pip wheel`(当场构建远程地址上的包);
  - 再分一层里面再起命令、装东西的:`docker compose exec`、`docker compose run`、`dotnet tool install`、`gh extension install`;
  - 各家族自己划出去的:`git config`(改了 `core.fsmonitor`、`core.pager`,之后每条 git 命令都照着跑)、`git remote`(`ext::` 传输)、`git bisect`、`git submodule`、`git filter-branch`、`git instaweb`;`gh workflow`(免审触发远端流程)、`gh api`(拿着用户的令牌发任意请求);`go env`。

  这张表是整套启发式里最要维护的一处:划窄了会漏掉能起命令的子命令,划宽了只是让一些常用命令点不了「始终允许」(照旧弹审批卡),所以拿不准的往里划。`git add`、`git init`、`git push`、`kubectl create`、`helm install` 不在里面。
- **git 里丢弃未提交的改动、改写共享历史、删除引用的写法也不给**(用户 2026-12-14 拍板):这些事撤销不回来(reflog 里没有),清单里有了命令头也不该免问。
  - 强推与强取:`git push --force`、`-f`、`--force-with-lease`、`+分支`、`--mirror`,以及推送里的 `--prune`;
  - 删除引用:`git push --delete`、`git branch -d` / `-D`、`git tag -d`、`:分支` 删远端的写法;`git fetch -P`(`--prune-tags`)删本地标签;
  - 强行移动分支:`git branch -M` / `-B` / `-C`(强行改名、重置、覆盖着复制);
  - 丢弃未提交的改动:`git reset --hard`、`git clean`、`git restore`、`git checkout -- 文件`、`git checkout .`、`git checkout -f`、`git switch --discard-changes`、`git stash drop` / `clear`、`git apply -R`(`--reverse`,等于撤掉刚打上的改动);
  - 连 reflog 能找回的也清掉:`git prune`、`git gc --prune=now`;
  - `git filter-repo`(改写历史的工具;不靠它自带的 `--force` 才拦)。

  短选项连写也算(`git branch -Dv`、`git push -fv`,本机 git 实测生效)。**`git checkout` 只有带 `-b` 建分支时才有命令头**(独立评审抓到的漏洞):分支名和文件名在词面上分不开——`git checkout Makefile` 既是合法的分支名,也会丢掉 Makefile 未提交的改动(实测),而头的粒度只到 `git checkout`,对着切分支点过一次「始终允许」,取文件就也不问了。所以切分支、游离、回到上一个分支、取文件都照旧问,要免问切分支用 `git switch`(它不接受路径);`-B` 是强行重置已有的分支,不算建分支。同一个字母在别的命令里意思不同的按命令分开:`git diff -M`(检测重命名)、`git log -p`(看补丁)、`git diff -R`(把差异倒着显示)照常有命令头。其余照常有命令头的:`git push origin main`、`git fetch --prune` / `-p`(只清过时的远端跟踪引用)、`git reset`、`git stash` / `pop`、`git gc`、`git apply --check`。只管 git:别的工具的删除命令(`kubectl delete`、`docker rm`)本来就是各自独立的命令头。
- **带已知能把只读子命令变成执行命令、写文件的选项的没有命令头**:`--upload-pack`、`--receive-pack`、`--output`、`--open-files-in-pager`、`--ext-diff`、`--textconv`、`--exec`、`--execdir`、`-exec`、`-execdir`、`--extcmd`、`--call`、`-x`、`-toolexec`、`-delete`、`-ok`、`-okdir`、`-fprint` 系(多词命令的命令头不含选项,所以单独拦)。

匹配的时候从**这次要执行的命令**重新取命令头再比,不存命令正文、不做前缀字符串匹配:`git status; rm -rf ~`、`git status > ~/.zshrc` 都不是简单命令,清单里有 `git status` 也不放。

这是一套启发式:多词命令表、不给的子命令表与危险选项表要维护;表里没有的多词命令按整条命令记(偏严)。它挡的是拼接与转写,不是完整的 shell 语义分析——真正的边界要等沙箱(第 6 节)。

## 4. 清单的落盘与校验

- **文件**:`~/.vela/always-allow.json`(`{"version": 1, "rules": […]}`),app 自己写,原子替换,权限 600。只在启动时读一次;运行中文件被改不生效,下一次 app 自己写清单时按内存里的整份覆盖回去。
- **读的时候两道关**:
  1. 文件那一道,口径同 `triggers.json`:打开后对同一个 fd 查——普通文件、属主是自己、权限只有自己能读写(mode & 077 == 0)、不超过大小上限——再从这个 fd 读。
  2. **指纹**:每次写完把文件内容的 SHA-256 记进 UserDefaults(键 `vela.alwaysAllow.fingerprint`,和清单不在一处)。启动时对不上、或根本没有指纹的,整份不加载、原文件改名成 `always-allow.rejected-<毫秒时间>-<随机后缀>.json` 留着、提示用户(提示里带新文件名);留底最多留 5 份,多的删最旧的。
- **有问题就是空清单 + 提示**,不拿半份。分两种收法:**读得了但不采用的**(指纹对不上、格式读不出)原文件改名留着,只提示这一次——不留在原处等下一次写盘悄悄盖掉;**不敢读的**(读不出、权限过宽、属主不对、不是普通文件、太大)不碰文件,每次启动都提示,到用户处理为止。
- **存不了盘**:这次运行内照常生效,提示用户重启后会丢。
- **落盘不在主线程**:写文件带 fsync,挪到后台排成一条队;后一次写排在后一次之后,最后落盘的是最后的状态。
- **入口只有一个**:规则只能从审批卡上点「始终允许」进来(对着那一次动作点,看得到范围);设置页只读、只能撤销。

**已知局限**:没有沙箱,一条 `run_script` 就改得了这个文件;同一个用户身份下的进程知道这个做法的话,清单和指纹都能伪造(`defaults write`)。这道关挡的是手改与不懂行的注入,不是安全边界。

## 5. 权限档

| 档 | 效果 |
|---|---|
| 标准 | 现状:规则表要确认的弹审批卡,其余直通;再叠上「始终允许」清单 |
| 自动放行 | 规则表要确认的也不问。规则表直接拒的照旧拒(乱码、超长、带不可见字符的命令),密码框照旧不输入 |
| 只读规划 | 只留只看不动的工具(看屏 `look`、查控件 `find_control`、查应用 `list_apps`、打开应用 `open_app`);其余连目录里都不出现,模型硬调以失败回喂 |

- **只管当面来的任务**。一件任务是谁起的,看它那条事件链的**根事件**:打字、语音 → 当面;Webhook、定时,以及认不出的 → 无人值守。无人值守的一律按「标准」、不套清单、卡上也不出「始终允许」。认不出的从严:根事件查不到(日志库出错)按无人值守;干活 Agent 池开工前查一次,调用运行器时不给来源的默认也是无人值守。
- **每次裁决现读**。切档对之后的动作立刻生效;已经弹出的卡不动,照旧等用户点或超时。任务跑着的时候切档,它的下一次裁决就按新档。
- **只读规划不跑脚本**:没有沙箱,保证不了一条命令只读,`run_script` 整个不可用;等二期沙箱落地再放开只读命令。改写选区(只有 `type_text` 的干活 Agent)在这一档也做不了。
- **只读规划包在门控外面**:被它挡下的调用到不了门控,不会为一个做不了的动作弹审批。
- **主 Agent 知道现在的档**:不是标准档时,请求尾部(在途任务表之后)多带一句 `<vela:permission>`——只读规划时告诉它别派执行类的活(派了也做不了)、先出方案;自动放行时告诉它不必让用户准备确认。标准档什么都不带,请求尾部与以前逐字相同。
- **档位不存**:每次启动是「标准」。合并部署每次自动重启,不会悄悄留在「自动放行」。
- **对话窗口上怎么选(2026-12-16 用户定,样子照 ZCode 的模式菜单)**:输入框下方一粒胶囊(当前档的图标与名字),点开一张自绘的下拉单,不再用系统菜单——系统菜单半透明,会把后面暖色的卡片透上来。下拉单的底不透明(中性深灰加一圈细边),每档一行:图标、档名、一句说明,选中的那行右侧打勾。开着时 Esc 收起、上下键移动高亮、回车选中高亮的那一档;点别处、窗口失去键盘焦点也收起。原先写在系统菜单脚注里的两句(定时与 Webhook 起头的任务始终按标准、每次启动回标准)挪到胶囊的悬停提示里。

## 6. 沙箱:这次为什么不做,二期怎么做

macOS 的「原生沙箱」有三种,对 Vela 的适用度完全不同:

| 方案 | 本质 | 适合 Vela 吗 | 关键限制 |
|---|---|---|---|
| App Sandbox | Mac App Store 那套 entitlement,锁整个 app | 不适合 | 按规定拿不到辅助功能,桌面操控(读 AX、合成键鼠)会废掉;也没法按次给子命令划目录。未在 Vela 上实测 |
| Seatbelt(`/usr/bin/sandbox-exec`) | 内核 MACF 沙箱,按单个子进程套规则(App Sandbox 底层也是它) | 适合包 `run_script` 的子进程 | 官方手册标 DEPRECATED(本机 macOS 27.2.1 实测可用;Codex 本地仓 `codex-rs/sandboxing/seatbelt_base_policy.sbpl` 在用)。规则要调通登录 shell、Homebrew、osascript 这些,太紧会把常用命令拦死 |
| Apple Containerization | 轻量 Linux 虚拟机 | 不适合 | 里面是 Linux,调不到本机的应用、快捷指令与工具链 |

结论与边界:

- 审批卡与权限档是应用层的「执行前问不问」,沙箱是内核层的「跑起来后拦不拦」。不做沙箱也能先落前者,这是这次的决定。
- 沙箱只管得住 `run_script` 这类子进程,管不住 `click`、`type_text`、`press_key` 这些桌面操控——那部分靠门控规则表与密码框检测,沙箱落地后也一样。
- 二期:给 `run_script` 的子进程套 `/usr/bin/sandbox-exec`(写目录限工作区、封 `~/.ssh` `~/.vela` 等敏感路径、默认断网)。它同时解决本 ADR 的两个已知局限:清单文件被同用户进程伪造(第 4 节)、只读规划不能跑只读命令(第 5 节)。

## 7. 对既有决策的修订

- **ADR-0008(确认门控)**:放行多一个「始终允许」;规则 id 新增两条按对象记(`run-shortcut:<名字>` 是把原先写死的拆开)。放行记忆的单位仍是 ADR-0024 定的一次运行。
- **ADR-0017(无人值守三级制)**:三级制仍未实施。本 ADR 先定了它的一条边界:无人值守(Webhook、定时)起头的任务不因对话窗口上的档位而放宽,也不套用「始终允许」清单。「高危绝对禁」那一层待三级制实施时另定。
- **ADR-0024 4.2 第 6 条**:放行的回答从两态变三态(拒绝 / 放行 / 始终允许),其余不变(等待时限 30 分钟、多件各等各的、拒绝与超时即任务失败)。

## Consequences

- 正面:重复性的审批不再打断;放宽是用户当场选的、看得见范围、随时能撤;后台任务与清单文件各有一道校验。
- 负面:多一份要维护的表(多词命令、不给的子命令、危险选项、git 的破坏性写法);清单文件是新的信任面(第 4 节的局限);主 Agent 请求尾部在非标准档多一段。
- 实现落点:`AgentCore`——`Gate.swift`(`Approval` 三态、`GateDecision` 新结局、`GatedExecutor` 的档位与清单、`RuleTableGateKeeper` 的规则 id 与 `alwaysRule` / `alwaysMatch`)、`ScriptHead.swift`(命令头)、`PermissionState.swift`(档位与清单)、`AlwaysRule.swift`;`Session`——`TaskCardApprover`(三态、卡上的范围说明)、`WorkerAgentRunner`(`TaskOrigin`、`PlanningLimitedTools`、执行器链接线)、`AgentProfile.planningTools`;`StatusSurface`——`GateAlwaysOption`(`onGateAlways`:范围说明与回调)、放行卡上的范围说明与第三个按钮;`Vela`——`PermissionOptions.swift`(`AlwaysAllowStore` 落盘与指纹、对话窗口与设置页共用的模型)、`Chat/PermissionOptionsMenu.swift`、`Settings/AlwaysAllowSettingsPage.swift`、`WorkerAgentPool` 认来源、`PermissionAwareContext`、`AppEnvironment` 接线。
