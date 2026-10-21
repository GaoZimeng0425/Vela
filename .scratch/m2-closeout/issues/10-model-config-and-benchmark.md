# 10: 模型运行时配置 + 选型基准

**What to build:** 决策、视觉、润色的模型名与思考强度可以不重新编译就切换;`--selftest llm` 变成一个小型基准,对候选模型跑固定的合成场景,报中位延迟与决策正确率;按「正确率不低于基线的前提下最快」选出默认决策模型。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 设置新增「模型」页:决策模型 / 思考强度(low·high·max)/ 多模态开关 / 视觉模型(ModelPreferences + UserDefaults,组装层读取);多模态关 → look 从工具目录摘除(纯文本决策)。改动重启生效(页脚注明)。用户点名的「可选是不是多模态模型」= 该开关
- [x] LLMBenchmark(Brain):五场景 × 3 次 × 3 候选,两轮共 90 次真调用零失败;`--selftest llm` 出分场景明细表
- [x] 只发合成数据(scenario 文本写死,无观察或合成观察)
- [x] 三候选跑齐,数字与结论进 ADR-0011;vision 探针(glm-5.3-flash 红方块坐标)保留复验
- [x] 默认改 glm-5.3-flashx(两轮合计 22/30 正确 + 中位 ~4.5s 最快;5.3 20/30 4.8s;turbo 24/30 最准但 5.2s)
- [x] judge 纯逻辑 4 例单测(BrainTests/LLMBenchmarkTests:命中/名字错/参数缺/对话两态/场景形状)
- [x] 全量测试连跑 3 轮全绿(340 tests)

2026-10-21 实现 + 实测(两轮,判据=正确率不低于基线(5.3)前提下最快):

| 候选 | 两轮合计正确 | 中位延迟 | 备注 |
|---|---|---|---|
| glm-5.3-flashx | 22/30 | ~4.4–4.7s | **新默认**:更快且更准 |
| glm-5.3 | 20/30 | ~4.6–5.1s | 原默认;press-enter 1–2/3 |
| glm-5-turbo | 24/30 | ~5.0–5.4s | 最准(press-enter 3/3 两轮)但最慢 |

已知噪音:单轮 15 样本,场景级翻转正常(press-enter 各家 1↔3 波动);chat-only 三家普遍 0–1/3(「今天天气怎么样」倾向调 look/open 天气 app)——基准 system prompt 已加「无需工具直接答」,真机 prompt 已有对应约束,该场景主要暴露过度行动倾向而非排错模型。环境变量覆盖未做(AppStorage 用户默认值已满足票面二选一)。
