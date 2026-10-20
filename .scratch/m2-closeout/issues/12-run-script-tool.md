# 12: run_script 工具

**What to build:** Agent 可以用 run_script 在用户的 shell 里执行命令并读回输出。每条命令执行前状态浮窗显示完整命令、等用户放行,同一条命令本会话放行一次后不再问;超时终止;打断 Agent 时终止正在跑的脚本;输出只回读尾部。

**Blocked by:** 20

**Status:** resolved

- [x] 进程执行藏在新的 ScriptRunning 协议后(照 ShortcutsRunning 的模式)
- [x] 工作目录为用户主目录;stdout/stderr 合并;回喂尾部 ≤2K 字符 + 退出码
- [x] 超时默认 30s、上限 120s,超时终止并以失败结果回喂
- [x] 工具可打断:会话取消时终止子进程
- [x] 门控规则:每条命令都要放行,放行记忆按命令文本区分;放行面板显示完整命令
- [x] 工具与门控单测(假 ScriptRunning):截断、超时、退出码、打断终止、同命令记忆 / 换命令重问
- [x] ADR-0011 工具清单更新为 7 个动作工具 + look
- [x] 全量测试连跑 3 轮全绿

## Comments

实现(2026-10-20):
- `RunScriptTool` + `ScriptRunning` / `ShellScriptRunner`(Tools):`$SHELL -l -c`,工作目录主目录,stdin 空设备,stdout / stderr 合并;回读尾部 2000 字 + 退出码;跑完即算成功(grep 没匹配退出 1 不该播错误音),失败只指超时 / shell 起不来 / 被打断;超时默认 30s,模型可要 1…120s。
- 子进程走 ProcessRunner(工单 20):超时 / 会话取消立即返回,终止发给整个进程组,1s 后整组 SIGKILL;每路输出只留尾部 1MB。
- 门控规则 5:每条命令 confirm,放行记忆按命令(去首尾空白);面板显示「执行命令?」+ 完整命令。新增 `Verdict.reject`:空 / 超 400 字或 10 行 / 含不可见或双向控制字符的命令直接拒绝,不让用户对着看不全的命令点放行。
- 工具注册表:run_script 与 run_shortcut 标为可打断(顺带补上工单 20 的漏洞:之前 run_shortcut 在注册表里不可打断,打断后还会跑到 30s 超时);AgentLoop 在工具返回后认取消(最后一步被打断不再照常收口播报)。
- 系统提示词:命令行的事用 run_script,不要在终端里打字 + 回车代替。
- 单测:工具(假 ScriptRunning)截断 / 超时与上限 / 非零退出码 / 空命令;门控(放行 / 记忆 / 重问 / 拒绝 / 去空白);注册表打断;AgentLoop 最后一步被打断;真子进程(工作目录、合并输出、整组强杀、输出尾部、stdin 空设备、真 shell)。
- 已知:终端回车(terminal-enter)与 run_shortcut 的放行是整会话通放,比 run_script 的逐条放行宽(ADR-0008 既有策略,未动)。

