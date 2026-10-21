# 19: 语音引擎预热

**What to build:** 冷启动后第一次按热键,一开口就能录上。现状:每个会话都在按下后才查语言支持、建分析器、问最佳音频格式,冷启动首个会话要约 350ms 才开麦(真机:17:39:17.5 按下 → 17.885 开麦),这段时间说的话录不到;松键早于开麦时整句为空(98a0bb0 修的卡死就由此触发)。改为 App 启动后在后台把这些一次性准备提前做完,会话按下即开麦。

**Blocked by:** None (can start immediately)

**Status:** ready-for-human

- [x] 启动后台预热:`makeModule()`(语言支持+模块构造)→ `SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime)` + `prepareToAnalyze(in: bestAvailableAudioFormat)`;持有 retentionAnalyzer 保常驻;不开麦
- [x] 预热在后台 Task;失败静默(catch 空处理),会话照旧自建 analyzer 现做
- [x] 竞态无害:会话自建 analyzer,预热只影响模型是否已在内存;prewarm 幂等(prewarmTask 守卫)
- [x] mic 会话记「会话就绪 Xms(第 N 次按下)」`[vela-asr]`(VELA_DEBUG_EVENTS=1);冷/热按会话序号可辨
- [ ] 真机:预热后首个会话的「按下 → 开麦」与之后的会话相当,测量写进 Comments
- [x] 预热复用 makeModule(),自动随 moduleKind(.generic/.dictation)
- [x] 全量测试连跑 3 轮全绿(335 tests);prewarm 协议要求化(扩展方法静态分派假件收不到——红测试实证)

## Comments

来源:98a0bb0 卡死诊断。修复后冷启动短按不再卡死,但开麦前的话仍录不到,本票解决这部分。

2026-10-21 实现:`RealtimeTranscribingEngine` 增 `prewarm()` 协议要求(默认空实现,注:必须做成要求才有动态分派,协议扩展方法会被静态派到默认——红测试抓的);`HybridTranscriber.prewarm()` 透传;AppEnvironment 启动后台调。**坑**:协议扩展方法的分派语义。真机「按下→开麦」冷/热实测待用户(VELA_DEBUG_EVENTS=1 看 `[vela-asr] 会话就绪`)。
