# 04: 中英混合基线 selftest

**What to build:** 开发者用一条 selftest 命令,对本机一组中英混合录音(每条配参考文本)跑系统识别,得到每条与汇总的字错率、首字延迟、终稿延迟,并标明所用转写模块。附带一个用系统合成语音生成的冒烟语料,不需要真人录音就能验证工具本身。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 语料格式明确(录音 + 同名参考文本),放在本机数据目录,不进代码仓库;格式说明在 selftest 的帮助输出里
- [x] 输出每条结果与汇总:字错率(中文按字、英文按词的混合口径,口径写明,忽略标点)、首字延迟、终稿延迟
- [x] 结果标明所用转写模块;06 加入第二种模块后,同一命令即可对比(Module 抽象 + modules 参数)
- [x] 合成冒烟语料可一键生成(系统合成语音),用它跑通全流程
- [x] 字错率计算是纯逻辑,单测覆盖(含中英混合、标点忽略)
- [x] 全量测试连跑 3 轮全绿(329 tests,三轮零失败)

2026-10-20 实现(工单 05 已可开工):
- 新增(Transcriber):`MixedTextMetric`(中英混合字错率,token = CJK 单字 / 连续拉丁数字词,标点与空白分隔、大小写不敏感;编辑距离两行 DP;参考为空口径失效返回 nil)、`BaselineCorpus`(同名 wav+txt 配对、孤立文件报告、非 UTF-8 参考如实抛错;默认目录 `~/Library/Application Support/Vela/asr-corpus`)、`ASRBaselineRunner`(`--selftest asr-baseline [目录]`,每条 + 汇总,汇总写明计入条数与参考为空条数)、`ASRSmokeCorpus`(`--selftest asr-smoke [目录]`,`/usr/bin/say` 合成,Tingting 缺失回落默认语音)。
- 延迟口径与 `--selftest asr` 一致:首字自 begin() **调用**起(含其耗时)、终稿为 endAndFinalize 往返;wav 快喂,模块间可比、非真机绝对值。
- 本机冒烟验证:6/6 生成、6/6 跑通零失败。中文句错率 0%,英文/混合差(zh-CN 引擎特性——喂给 06 与「句中语种切换」);首字中位 ~45ms、终稿中位 ~41ms(目标 ≤300ms/≤1s,宽裕;首条 ~190ms 为引擎预热,呼应工单 19)。
- 评审(双轴)后修正:首字口径注释、txt 读失败不再静默、endAndFinalize 抛错时 consumer 兜底 cancel(旧 `Selftest.swift` 同款泄漏留档不动)、optionValue 不把相邻子命令当目录值。
- 已知债务(留档):`measure()` 与 `ASRSelftest.run()` 的 begin→消费→finalize 骨架重复,合并要动 M1 自测,另立另议;`Module`/`modules` 参数是工单 06 的既定需要,非投机。
