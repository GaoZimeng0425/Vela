# 20: 快捷指令超时与打断真正生效

**What to build:** run_shortcut 和列出快捷指令到了超时时间,或者 Agent 被打断时,立即以失败结束并终止 `shortcuts` 子进程,不再等它自己退出。现状:超时用任务组竞赛,而任务组退出前必须等所有子任务结束;执行器阻塞在等待进程退出上,不响应取消。于是 `shortcuts` 卡住时超时形同虚设,Agent 会话一直挂着,打断也停不下来。这和 98a0bb0 修的 ASR 收尾卡死是同一类问题。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 超时到点立即返回「超时」失败(run 30s / list 10s 不变),不依赖子进程退出
- [x] 超时或会话取消时终止子进程
- [x] Agent 被打断时 run_shortcut 立即结束
- [x] 单测(假执行器永不返回、且不响应取消):超时按时返回;取消立即返回;终止子进程被调用
- [x] 这套「超时 + 打断 + 终止子进程」做成 12 run_script 可直接复用的形状
- [x] 全量测试连跑 3 轮全绿

## Comments

来源:98a0bb0 卡死诊断时发现同形写法(快捷指令桥的超时竞赛)。12 照快捷指令的模式实现,先做本票,以免照搬这个坑。

实现(2026-10-20):新模块 ProcessRunner——`RunningProcess` 协议 + `output(within:)` 有界等待(先到先赢的续体竞赛,超时 / 调用方取消都立即返回并终止子进程,不用 TaskGroup)+ `SystemProcess`(Foundation.Process,stdout / stderr 并发读,SIGTERM 1s 后补 SIGKILL)。快捷指令桥改为注入「启动子进程」闭包,超时映射 timedOut / listFailed。单测:假子进程(永不退出、不理取消)的超时 / 取消 / 正常退出;真子进程 /bin/echo、/bin/sh、/bin/sleep(超时后进程确实不在);桥的超时 <1s、打断立即结束。全量 293 测试连跑 3 轮全绿。12 run_script 直接用 ProcessRunner。

