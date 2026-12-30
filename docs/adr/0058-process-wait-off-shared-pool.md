# 子进程等待挪下共享线程池:退出通知放行等待者,管道读走事件源

2026-12-30 立。起因是当天凌晨合并全文检索(ADR-0053)时门禁连拦四次。查实的因果:libdispatch 的线程池全进程共用、上限 64 个线程(本机实验:在全局队列上用信号量占住 32 个线程,排在上面的活照常跑;占满 64 个起必超时)。`Sources/ProcessRunner/SystemProcess.swift` 的 `waitForExit()` 把读 stdout / stderr 管道、等退出信号量整段排在 `DispatchQueue.global(qos: .utility)` 上原地阻塞,每个子进程占一到两个池线程直到它退出;全量测试并行时几十个子进程同时被等,池子整轮是满的,排在池上的其他活(当时是给附件图片转码的 `.userInitiated` 块)一直轮不到,整批工具调用跟着超时。转码一侧已经自救(develop `1e102ab1`,`Sources/Vela/MainAgentNode+Attachments.swift` 的 `prepared` 自己起线程读图,不再排共享池,注释里记了这件事);本篇修源头:让等子进程与读管道不占任何线程。

同族还有两处,一并看过:`Sources/MCPServer/LoginShellPath.swift` 的登录 shell PATH 探测(utility 档阻塞读,一次性、有缓存)与 `Sources/CommonTools/ReadImageTool.swift` 的 `execute`(协作线程池上同步调 `ImageFileLoader.jpeg`,读挂了烧一条协作线程)。

## 动手前定的六条

1. **等退出不占线程:由 `terminationHandler` 恢复续体**。Foundation 的 `terminationHandler` 由系统在进程退出时调,拉起前装好、秒退不漏——现有代码已经这么装;`SystemProcess.swift:50-52` 那条「不用 `waitUntilExit`」的注释(满载并行下实测会不返回,本仓 Whois 挂死 1.5h、沙箱测试又复现)是既有结论,原样保留,新做法与它同向。`waitForExit()` 不再排池:等待者挂上续体,handler 里读退出码、把结果存住、放行所有等着的;先退出后等、并发多个等待者、handler 已经跑完才来等,都立刻拿到同一份结果。现在两个等待者并发会把两路输出读岔(隐患,没暴露过),顺带修掉。
2. **读管道走事件源,照 `PipeLines` 的先例**。本模块 `Sources/ProcessRunner/PipeLines.swift` 自 2026-12-17 起就是这么读常驻 server 的 stderr 的:`fcntl` 置 `O_NONBLOCK`,`DispatchSource.makeReadSource` 挂在每路自己的串行队列上,有数据系统叫一下、读一段,EOF(或读不出,进程退出时管道断开是常事)取消源。事件回调只在有数据时占一下线程,不占住。选这条(路 a),不选每子进程两条专用读线程(路 b,见「没选的」)。语义一条不动:两路并发读(谁都不会被另一路写满卡住)、每路只留尾部 `outputLimitBytes`、`mergeOutput` 时 stderr 并进 stdout(按写入顺序)、`waitForExit` 仍是「进程退出**且**两路都到 EOF」才回——子孙进程攥着写端不放时照旧不回,由有界等待(`output(within:)`)终止收场。
3. **补杀计时离开共享池**。`terminate()` 的「`killGrace` 后整组 SIGKILL」现在排 `DispatchQueue.global().asyncAfter`,池满时发不出去;改成一条短命的专用线程(`Thread.detachNewThread`):睡够宽限、整组 SIGKILL、线程结束(活 `killGrace` 加发信号的一瞬)。仍排在本进程里:应用退出连线程一起没了,强杀发不出去,名册(`ProcessRoster`)「超时、被取消的不出册,走干净了的下一次起命令时顺手清掉」的语义原样保住,`ProcessRoster.swift` 里那条注释照旧成立,不改。
4. **公开接口不动**。`RunningProcess.waitForExit() / terminate()`、`ProcessOutput`、`output(within:)`、`ProcessRoster` 的签名与行为约定全不变;调用面(`run_script` 前台与后台、沙箱自检、`open_app`、`mdfind`、`run_shortcut`、插件 git 拉仓库)对这次改动透明。
5. **「取消不掉的同步读盘」收成一个共用小帮手**(CommonTools):专用线程上跑、带总时限,到点由等的一方先走(活还在那条线程上跑完,结果丢弃);不给它加并发、队列、缓存。`ReadImageTool.execute` 与 `MainAgentPort.prepared` 两处换用;`prepared` 现在自起线程 + AsyncStream + 计时器那段拆掉,改成逐件带剩余时限调帮手,`AttachmentInterruptTests` 已有的两条「到点先走」用例当它的验收。
6. **回归测试先红后绿**(见验收),不直接用系统临时目录(`TestTempRoot`),每个等待都带上限。

## 现状 → 改后

| | 现状 | 改后 |
|---|---|---|
| 等一个子进程退出 | 排 utility 池,阻塞等信号量;每子进程占 1–2 个池线程直到退出 | `terminationHandler` 恢复续体;等待者不占任何线程,多等待者、先退后等拿同一份结果 |
| 读 stdout / stderr | 池线程上 `availableData` 循环阻塞到 EOF | DispatchSource 读源 + 非阻塞描述符,有数据读一段,EOF 收;不占住线程 |
| 池满(64 线程全占)时 | 新的等待排不上,排池的活(转码等)饿死;补杀计时发不出 | 等待与读不排池;补杀走专用线程,照发 |
| `terminate()` 补杀计时 | `global().asyncAfter` 排共享池 | 短命专用线程睡够再发,仍在本进程内(名册语义不变) |
| 两个等待者并发等 | 输出被两处读岔 | 一份结果,人人同一份 |
| `LoginShellPath` | utility 池阻塞读(一次性、有缓存) | 不动(见「没做的」) |
| `ReadImageTool.execute` / `prepared` | 协作线程上同步读盘 / 自起线程 + AsyncStream | 都走共用小帮手:专用线程、总时限、到点等的一方先走 |

## 对照

- **DSH 怎么做**(只取结论,不照搬机制):Bun / Node 的事件循环让「读管道」天生不占线程——`packages/subprocess/subprocess-local/src/spawn.ts:296` 对每路输出 `stream.on('data', …)` 收进 `OutputCollector`(`packages/subprocess/subprocess-local/src/output.ts:122-170`,内存只留尾部 `maxBytes`,超出丢头,可选落盘溢出文件),与 Vela「只留尾部 `outputLimitBytes`」同一语义;等退出是 `child.once('exit', …)`(`spawn.ts:196`),每路流 end / close / error 各自 settle(`spawn.ts:306-312`),「退出 + 流读完才算完」与 `waitForExit` 的约定一致;终止是先 TERM 后 KILL 的阶梯,宽限用事件循环计时器,整组发 `process.kill(-pid, sig)`(`spawn.ts` 的 `killGroup`),全程没有一处阻塞等。Vela 取它「事件驱动读 + 尾部上限 + TERM/KILL 阶梯 + 退出加流读完才算完」这四条,机制换成 DispatchSource(它靠 libuv 轮询,Vela 靠线程池读源)。
- **系统自带**:
  - **Swift `Subprocess`(SE-0388)**:本机工具链 Apple Swift 6.4.4 与 macOS SDK 里都没有这个模块(`swift -e 'import Subprocess'` 报 no such module;工具链与 SDK 目录下也无 swiftmodule)。Apple 平台上它是独立 SwiftPM 包 swiftlang/swift-subprocess(Swift 6.2 起,官方版本仍是 0.x,已有 macOS 26 运行期问题在案,swiftlang/swift-subprocess#192)。就算引入,整组发信号与进程号重用判定(`ProcessGroup`)、只留尾部 N 字节、名册收尾、「退出且 EOF 才算完」这些还得自己写——它的 `.collect` 是整份收进内存,没有尾部上限,整组合并输出也没有现成的;换来的只是 `run()` 那一层。Vela 部署目标 macOS 14,依赖一个 0.x 包去换一层已经能跑的胶水,不值。等包到 1.0、语义长齐了再评估把 `SystemProcess` 换到它上面。
  - **Foundation `Process` + `Pipe` + `readabilityHandler`**:handler 由 Foundation 的内部队列投递,也不占池线程,但 EOF 时会被空数据反复叫、要自己摘 handler,与「读到 EOF 收摊」的状态机揉在一起不如 DispatchSource 直白;`PipeLines` 已是本仓能跑的先例,不引第二套读法。
- **别家**:这次没有专门对照别家样板。这条路上能对照的就是 DSH(上文),它本身就是宿主运行时(Node)的事件模型;没见到更简单的做法可搬。

## 没选的

- **每子进程两条专用读线程**(路 b):实现最直白,但子孙进程攥着写端不放时(放后台的服务、不理 TERM 的),两条线程永远挂着;全量测试几十个子进程并行就是几十条空等线程——与池满同一量级的浪费,只是上限从 64 变成「不限」。事件源 EOF 即止,一个线程都不留。
- **引入 Swift `Subprocess` 包**:见对照。
- **`readabilityHandler`**:见对照。
- **`waitForExit` 改协作轮询**(像 `StdioServerProcess.waitForExit(for:)` 每 25ms 看一眼):不占线程是真的,但退出延迟平添几十毫秒、白白空转;`terminationHandler` 是系统现成的推模型,不必自己造。

## 验收(先红后绿,全部真子进程)

1. **池占满时排池的活仍能跑**(回归核心,改前必红):同时起 70 个 `/bin/sleep`(`mergeOutput` 关,每个 `waitForExit` 占两条池线程),全部调 `waitForExit()` 挂住;往全局队列排一个 `.userInitiated` 块,几秒内要跑到。收尾整组终止、kqueue 等退出(照 `SystemProcessTests` 现成的等法),等待全带上限。
2. **多个等待者**:同一个子进程并发三个 `waitForExit()`,三处拿到同一份退出码与输出;进程退出之后再等,也立刻拿到。
3. **子孙攥着管道时行为不变**:shell 起一个不理 TERM 的子孙握住写端后自己退出,`waitForExit` 在上限内不返回(退出但两路没到 EOF 不算完);整组终止后等待收场,不留进程。
4. **池被占满时补杀计时仍发出**:用带上限的占法占满全局池(到点放行),对一条 `/bin/sleep` 调 `terminate()`,宽限之后进程消失(kqueue 等退出,上限内)。
5. **共用帮手**:到点等的一方先走、慢的那件不拖累后面的件;`ReadImageTool` 读不出时照旧报错、到点报「读得太久」;`prepared` 的既有测试(`AttachmentInterruptTests`)原样绿。

## 没做的与已知限制

- **`LoginShellPath` 不动**:它把 stderr 送进空设备、stdout 单独读;`SystemProcess` 现在只有 `mergeOutput`(stderr 并进 stdout)一种 stderr 去向,改过去登录脚本的警告会混进 PATH 解析(该警告真实存在:登录启动脚本常往 stderr 吐通知)。要改得先给 `SystemProcess` 加「stderr 丢弃」一类的参数,为一个一次性、有缓存、带 5 秒上限与取消即整组杀的调用扩公共 API 不值;它每个进程生命周期最多占一条池线程 5 秒,不是池满事件的成员。以后 `SystemProcess` 语义长齐(或换 `Subprocess`)再回头。
- `StdioServerProcess` 不在改动范围:核实过它不占池线程(stderr 走 `PipeLines` 事件源,stdout / stdin 交给 SDK 的异步传输,等待是协作轮询),长驻服务没有这个毛病。
- 没人等时不收集输出(与现状一致:`waitForExit` 是唯一出口);现有调用面全部走 `output(within:)`,起来就有人等,管道写满挡住子进程的情形由超时终止兜底。
- 线程池上限 64 是本机实测的当前值,系统没文档化;改后 Vela 不再依赖这个数(等待、读、补杀都不排池),它再变也不影响。
- 转码自救(`1e102ab1`)不回退:`prepared` 换帮手后行为不变,仍是专用线程 + 总时限,只是收进共用的一处。

## 估算

产品代码约 140 行(净):

| 文件 | 量 |
|---|---|
| `Sources/ProcessRunner/SystemProcess.swift` | 净约 +75(读源管理、EOF 计数、结果存放与等待者表约 +90;删池上阻塞读约 -15;`terminate()` 补杀改专用线程约 +6,含在内) |
| `Sources/ProcessRunner/PipeLines.swift` | 约 +30(裸字节的尾部收集变体入口,复用现有读源骨架) |
| `Sources/CommonTools/`(新文件,共用帮手) | 约 40 |
| `Sources/CommonTools/ReadImageTool.swift` | 约 +8(`execute` 换帮手调用与到点报错) |
| `Sources/Vela/MainAgentNode+Attachments.swift` | 净约 -15(`prepared` 拆自起线程与 AsyncStream,换帮手) |
| `Sources/MCPServer/LoginShellPath.swift` | 0(不动) |

测试约 210 行:`Tests/ProcessRunnerTests/SystemProcessTests.swift` 四条子进程回归约 +150;`Tests/CommonToolsTests/` 帮手用例约 +60;`Tests/VelaTests/AttachmentInterruptTests.swift` 不动。

## 实施记录

2026-12-30 落地(分支 `feature/process-wait-off-pool`)。先红后绿:验收 1 的用例在产品代码未动时跑到 5 秒上限报红,原文「Expectation failed: await TestWaits.until(within: .seconds(5), every: .milliseconds(50)) { ran.withLock { $0 } }——全局队列上的排活没跑到:等待把池占满了」(SystemProcessTests.swift:153);改实现后同一条 2.2 秒跑完。验收 4 改前同样红(补杀计时排在池上发不出,不理 TERM 的进程 10 秒上限内不消失)。`git feat-test` 牵连到 548 条测试、11 个模块,全部通过(ProcessRunnerTests 21、CommonToolsTests 108、VelaTests 292 含附件备料的既有用例)。

与方案的出入(五处,口径没动):

1. **SystemProcess 的状态机收进一个私有的 `Shared` 类**(Mutex + ExitMark):Synchronization 的 Mutex 不可复制,不能当参数递给退出通知与读源收摊的回调;包成类正好让回调只攥它、不攥 self,顺带把「self 没了也照立退出记号」做实——名册里的 ProcessGroup 还要靠它认进程号重用,`ProcessRoster.swift` 里那条注释原样成立。
2. **读源骨架抽成基类 `PipeReader`**(fcntl 置非阻塞、挂一条自己的串行队列、读到 EOF 或读不出取消源收摊,读错误分支共用),`PipeLines` 变成按行读的子类,新增 `PipeTail` 只留尾部字节:没有复制第二份读源状态机。行数比方案估的 +30 多(+59),多的是基类化挪动的行,不是第二份实现。
3. **验收 4 的被杀对象包了一层不理 TERM 的 shell**(`trap '' TERM; sleep 600`):方案写「对一条 /bin/sleep 调 terminate()」,但 sleep 对 TERM 认账,TERM 就能杀掉它,补杀计时发不发得出去测不出来;包一层才真正走到宽限后的 SIGKILL,池满时改前这条也红。
4. **`ReadImageTool` 的 init 加了带默认值的 `loadLimit` 参数**(默认 30 秒):方案定的「到点报读得太久」要有用例走到,30 秒在测试里等不起,得可注入;默认值保持原行为。
5. **`MainAgentNode+Attachments.swift` 净 +5 行**(方案估 -15):拆掉的自起线程 + AsyncStream + 计时器约 14 行,换进来的逐件剩余时限与取消路由约 19 行;行为一条没动,`AttachmentInterruptTests`、`AttachmentReviewTests` 的既有用例原样绿。

另有一条测试方法的发现:**占满 libdispatch 池的用例,要先等占稳再排块**。验收 1 初跑没有红——70 个等待还没真挂上、池还没占住,排在全局队列的 `.userInitiated` 块凭优先级先抢到线程就跑了;挂上等待后先等 2 秒(与 `imageLoadSurvivesExhaustedGlobalPool` 的占法同理)才红得出来。

行数实况:产品代码净 +179(方案估约 +140):SystemProcess.swift 117→185、PipeLines.swift 90→149、OwnThread.swift 新 36、ReadImageTool.swift 129→140、MainAgentNode+Attachments.swift 96→101、LoginShellPath.swift 不动;测试净 +155:SystemProcessTests.swift 128→224、OwnThreadTests.swift 新 44、ReadImageToolTests.swift 117→132。

同日评审加固五项(必须修为零,以下为顺手的便宜加固):

1. **验收 1 换成确定性的占池写法**:先照验收 4 的占法把池占满(`exhaustGlobalPool`),70 个等待挂上、整组终止后,断言「等待在池被占满的情况下自行收尾」。原想保留「排上全局队列的 `.userInitiated` 块要跑到」当判据,一次性探针实测:池被 64 个占块挂住时,userInitiated 块 3 秒内也拿不到线程——池块的命运只取决于池是否占满,与等待怎么实现无关,那条断言在两种实现下都必红。改成以等待本身判:旧实现的读与等待都排在池上、排在占块后面,一个都动不了,必红;新实现挂续体,全收尾。把实现退回旧写法实测确认红(「70 个等待没全部收尾」,SystemProcessTests.swift:160),还原后跑绿;不再依赖睡 2 秒等占位。
2. **失败路径兜底**:验收 1 与 3 的用例里 `defer` 对已起的进程逐个终止(`terminate()` 幂等),`#require` 中途断掉、中途起不来都不留人。
3. **OwnThread 的线程有名有档**:名字 `vela.own-thread`、`.userInitiated`(承接改动前读图线程的待遇;`Thread.detachNewThread` 设不了 name / QoS);文档注明一次 `run` 只能有一个调用方等(`FirstOutcome.attach` 对重复 attach 会覆盖前一个续体)。
4. **宽限后强制结束的计时加单次闸**(`Atomic(Bool)`):反复调 `terminate()` 每次照发 SIGTERM,但不堆一串等宽限的线程。
