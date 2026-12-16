# 设计令牌的生成与源码扫描

2026-12-17。ADR-0027 把 `DESIGN.md` 定为界面风格的单一出处,文档里的数值靠一条对齐测试盯着 Swift 常量。用户问「能不能实现一个 Swift 版本、是不是需要 lint 工具」。对齐后的结论:官方的 DESIGN.md 工具是给网页项目的,不重写它;补上它没有、原生应用缺的两件——从 `DESIGN.md` 生成 Swift 常量,用 Swift 测试扫源码、抓写死的样式数值。关联:ADR-0027。

## 1. 决策(用户拍板,2026-12-17)

1. **生成与扫描都做,不重写官方命令**。官方的 `lint` / `diff` / `export` 不用 Swift 再做一遍:`lint` 查的是文档结构,`npx` 能跑,照 ADR-0027 第 1 节第 2 条,不进门禁、动了 `DESIGN.md` 在评审时手动跑。
2. **扫描用纯 Swift 测试**:用 swift-syntax 解析源码,在测试里抓写死的数值,跟着现有的 `swift test` 门禁跑。不用 ast-grep(跑门禁的机器要多装一样东西),不引入 SwiftLint。
3. **常量的形状是按组的命名空间**:`DesignTokens.Colors.amber`、`DesignTokens.Radius.md`、`DesignTokens.Typography.body`。组名与 `DESIGN.md` 的顶层键一一对应,名字由令牌名机械转来(`shade-top` → `shadeTop`)。文件名 `DesignTokens.swift` 与所在模块 StatusSurface 是 2026-12-16 定的(ADR-0027 第 3 节)。

## 2. 现状 → 改后

| | 现状(ADR-0027) | 改后 |
|---|---|---|
| 文档里的数值怎么到 Swift | 常量人手写,再手工登记进对齐测试;测试只盯登记过的常量 | `Sources/StatusSurface/DesignTokens.swift` 由 `DESIGN.md` 生成;文档改了没重新生成,测试红 |
| 新代码里写死一个 `cornerRadius: 14` | 没有东西拦,只靠评审时人读文档 | `swift test` 红,报出文件与行号 |
| 检查文档本身(结构、断引用) | 官方 `lint` 手动跑 | 不变 |

## 3. 生成(做法是执笔人拟的)

用户定了「要做」和常量的形状;下面是怎么做,实施时可以调。

- **输入**:`DESIGN.md` 文件头的令牌。解析沿用对齐测试里已有的那个(按缩进拍平键值对),从测试里的私有类型提成可复用的一小块。
- **输出**:`Sources/StatusSurface/DesignTokens.swift`,全部 `public`;文件头写明「由 DESIGN.md 生成,不要手改」。
- **映射**:

| `DESIGN.md` | Swift |
|---|---|
| `colors`(`#RRGGBB`、`rgba()`) | `enum Colors` 里的 `Color(.sRGB, red:…, green:…, blue:…, opacity:…)`;嵌套的组生成嵌套的枚举(`colors.glass.shade-top` → `DesignTokens.Colors.Glass.shadeTop`) |
| `rounded` | `enum Radius` 里的 `CGFloat` |
| `spacing` | `enum Spacing` 里的 `CGFloat` |
| `typography` | `enum Typography` 里的 `Font`;字体名带 Mono 的用 `design: .monospaced` |
| `motion` | `enum Motion` 里的 `Animation`;CSS 的缓动名对应到 SwiftUI 的 `easeInOut` / `easeOut` / `easeIn` / `linear` |
| `components` | 不生成——它是文档里的组合说明,没有独立的数值 |
| 单位 | 1px 写成 1pt |

- **颜色不丢精度**:分量写成 0–255 的整数除以 255,不再像现有的 `voiceAmber` 那样只写两位小数。
- **怎么重新生成**:带一个环境变量跑那条测试(`VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests`),它就把生成结果写进文件;不带变量时只比较。生成器放在测试目标里,不另建可执行目标。环境变量名是执笔人起的,可以改。
- **生成不了的东西**:阴影、按下时的不透明度、细边的宽度这些只写在 `DESIGN.md` 正文、令牌表里没有的值,不进生成文件;它们留在用它们的视图旁边(如 `GlassStyle.swift`),要具名。白色的不透明度不在此列——它属于扫描的三类之一,必须进 `DESIGN.md` 的令牌。
- **与对齐测试的关系**:生成落地后,「文档 ↔ 常量」由「重新生成的结果与仓库里的文件一致」保证;`DesignTokensTests` 里手工维护的对照表与待办清单,在代码对齐完成时清空、删除。

## 4. 扫描(规则是执笔人拟的)

用户定了用纯 Swift 测试做;下面是第一版规则与实测,实施时可以调。

- **规则(第一版只三样,正好是定了要收成刻度的;执笔人拟)**:
  1. 字号:`system(size: <数字>)`
  2. 圆角:`cornerRadius: <数字>`
  3. 白阶:`Color.white.opacity(<数字>)`,含 `.white.opacity(...)`

  只认直接写出的数字;三元表达式里的(如按下时的 `0.65 : 1`)先不管。唯一允许出现这些字面量的文件是 `Sources/StatusSurface/DesignTokens.swift`——不管字面量写在界面代码里,还是写在具名常量的定义里(`static let x = Color.white.opacity(0.92)`),在生成文件之外都算违规:这三类的值只能来自令牌,要加新的一档,先给 `DESIGN.md` 加令牌。
- **不扫的**:间距与留白(刻度只作参照)、控件的宽高、描边宽度、投影——`DESIGN.md` 里没有对应的令牌,或者只作参照。以后要拦,先给 `DESIGN.md` 加令牌,再扩规则。
- **实测(2026-12-17,在仓库外的临时包里,只带 swift-syntax 604.0.0 的测试目标,按上面三条规则扫 `Sources/` 全部文件)**:
  - 解析 214 个 Swift 文件,解析错误 0 处,约 3.4 秒。
  - 字号字面量 56 处(8 个文件),刻度外 10 处;圆角 12 处(5 个文件),刻度外 6 处;白阶 29 处(8 个文件),刻度外 22 处。
  - swift-syntax 冷构建约 20 秒(两次完整计时 19 秒、20 秒;依赖已在缓存里,第一次联网拉包另加 36 秒),之后每次扫描 3–5 秒。
  - 验证时踩到的接口细节,留给实施者:要三个产品 `SwiftSyntax`、`SwiftParser`、`SwiftParserDiagnostics`(解析诊断在最后这个里);解析树的根是 `SourceFileSyntax`;`SyntaxVisitor` 要用 `init(viewMode: .sourceAccurate)`;取诊断是静态方法 `ParseDiagnosticsGenerator.diagnostics(for:)`;`while let … as? … where` 连写解析不了,条件分开写。
- **落地顺序(执笔人建议)**:扫描与「代码对齐 `DESIGN.md`」(ADR-0027 第 5 节)同一批做——对齐做完的标志就是扫描全绿。先单独上扫描的话,门禁会因为这几十处字面量直接红。

## 5. 交给 Claude Code 的范围

2026-12-17 已实施(由 ZCode 做,见第 6 节)。

1. 给 `VelaTests` 加 `apple/swift-syntax` 依赖(604.0.0,与工具链 Swift 6.4.4 同一版;工具链升级时一起升),只给测试目标。
2. 生成器、生成的 `DesignTokens.swift`、「没重新生成就红」的测试。
3. 扫描测试(测试文件的名字由实施者定)。
4. 与 ADR-0027 第 5 节的界面统一同一批:界面代码改用 `DesignTokens.*`;旧的常量(`ChatStyle`、`voiceAmber` 这一类)有令牌对应的换掉,没有的留在原地具名。
5. AGENTS.md 里那一条要跟着改:把「由测试对齐、待办清单」改成「改了 `DESIGN.md` 的数值要重新生成 `DesignTokens.swift`」,并写上命令。它是文档,按 ADR-0027 的分工由 ZCode 改;时机是这批合并之后——命令名定了才写得准。
6. 不能松的测试:同 ADR-0027 第 5 节第 8 条。

## 6. 实施记录(2026-12-17)

第 5 节已实施,与 ADR-0027 第 5 节的界面统一同一批落地(谁做的见 ADR-0027 第 7 节)。与第 3、4 节写得不一样或没写到的:

1. **生成器多给两样**:每个字号令牌另出一个 `<名字>Size: CGFloat`(给吃数字、拿不到 `Font` 的地方,如回复里 markdown 主题的代码块字号);每个动效令牌另出一个 `<名字>Duration: TimeInterval`(给 AppKit 那边自己起动画的地方,如 `PanelKit.fadeOut`)。
2. **图标字号的令牌是这次补的**:`DESIGN.md` 正文早就写了图标只用 10、12、15、18 四档,令牌表里却没有;扫描一禁字号字面量,图标就没处取值。加了 `typography.icon-xs`、`icon-sm`、`icon-md`、`icon-lg`,字重(10 与 12 半粗、15 与 18 中等)是实施时按现有图标的字重定的,没有逐项给用户确认。
3. **扫描是第 4 节的三条规则,加上同一类数值的别的写法**:字号另有 AppKit 的 `systemFont(ofSize:)` 与 markdown 主题的 `FontSize(12)`,圆角另有给图层赋值的 `layer?.cornerRadius = 8`,白阶另有 `Color(white: …)`。三元表达式照第 4 节说的先不管,已知的两处(放行按钮按下时的不透明度、打点动画的相位)记在 ADR-0027 第 7 节。另外把解析不了的源码文件单独报出来(有解析错误时扫描结果不可信,不让它悄悄吞掉命中)。基线 97 处(字号 56、圆角 12、白阶 29),与第 4 节在仓库外量的一致;界面统一做完后是 0。
4. **旧的对齐测试删掉了**:第 3 节末尾说手工维护的对照表与待办清单「在代码对齐完成时清空、删除」,实际是随生成文件一落地就删了——生成文件一在,它就没有可盯的常量。`DesignTokensTests` 现在是四条:文档读得出来、生成器抽查、生成器撞上不认识的写法要报出是哪个令牌、生成文件没过期。
5. **嵌套的颜色组生成成嵌套的枚举**(`DesignTokens.Colors.Glass.shadeTop`),不是第 3 节原先写的拼进名字(`glassShadeTop`):第 1 节第 3 条用户认可的例子是 `shade-top` → `shadeTop`。第 3 节的表已按实现改过来。
6. 第 5 节第 5 条(AGENTS.md 那一句)没有等合并之后,跟着这批一起改了:命令名在写生成器时就定了。

## Consequences

- 包里多一个大依赖,只在测试目标里。门禁在新的 worktree 里冷构建,每次多花约 20 秒(第 4 节的实测,在只带 swift-syntax 的临时包里量的)。
- `DesignTokens.swift` 不能手改;要加一档,先改 `DESIGN.md`。
- 间距、宽高、投影这类写死的数值不会被拦。
- 官方格式还是 alpha,变了生成器要跟着改;解析器只认这份文件用到的写法,加列表之类的写法前先改它。
- ast-grep 那条路实测也走得通(同一批源码里字号字面量 56 处、圆角 12 处,与 swift-syntax 的数字一致;不透明度漏了一些链式写法),而且不进包依赖。用户选了纯 Swift 测试,理由是新机器不用多装工具、跟着现有门禁走。
