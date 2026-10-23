# M1: 事件地基(EventCore + 会话入口 + 令牌保险丝)

Status: ready-for-agent
来源:spec `.scratch/event-driven-agents/spec.md` 里程碑 M1 + 两轮实现细节修订(ADR-0015)。

## 范围

- **EventCore 新模块**:`VelaEvent`(id/source/type/fact/occurredAt/conversationID,Codable)、`EventSource` 协议(id/start(emitting:)/stop)、`EventHub`(actor:注册源、去重、无人认领**只记录不唤醒**、按订阅分发)、`EventLog`(JSONL 追加+读回,10MB 轮转,坏行跳过,写失败静默)。
- **会话协调器长出事件会话入口**:热键路径一行不动;事件会话=低优先级入口,语音按下即打断(现有 previous.cancel 机制,LoopAborted 配对语义复用)。
- **HandToken 最小令牌**(保险丝):actor,互斥+可取消等待+语音优先插队;M1 只交付组件+单测,接线 CGEventPoster 留 M2。
- **接线**:AppEnvironment 起 EventHub/EventLog(~/Library/Application Support/Vela/events.jsonl);`VELA_EVENT_DEMO=1` 注册 demo 源(启动数秒后发一个 tick,无人认领只记录——验证日志管道)。
- **准入标准**(ADR-0015.4b)落实为源设计约束:EventHub 不做运行时准入检查,「能直接唤醒 agent 才进」体现在源的选择。

## 验收

- [x] VelaEvent Codable 往返
- [x] EventHub:订阅匹配者收到;同 id 去重只发一次;无人认领=routedTo 空、不唤醒、已记录
- [x] EventLog:追加/读回一致;超阈值轮转(改名 .1);坏行跳过不崩
- [x] HandToken:互斥(一持有者);等待可取消不留僵尸;语音优先级插队最前
- [x] 事件会话可起,语音按下时它被取消(收尾配对完整)
- [x] 热键路径零改动(git diff 不触 HotkeyCenter/语音开麦链路)
- [x] VELA_EVENT_DEMO 跑一次,events.jsonl 出现记录
- [x] 全量测试连跑 3 轮全绿
