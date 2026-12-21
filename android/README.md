# Vela (Android)

Vela 的手机端：Kotlin + Jetpack Compose。决策见仓库根 `docs/adr/0036-remote-bridge.md`。

## 构建与测试

命令行跑 gradle 前要指 JDK 与 SDK（本机 Homebrew 的 JDK 没进系统 java_home）：

```sh
export JAVA_HOME=/opt/homebrew/opt/openjdk@17
export ANDROID_HOME=~/Library/Android/sdk
./gradlew :app:assembleDebug
./gradlew :app:testDebugUnitTest      # 单元测试 + 截图回归（默认校验基线）
./gradlew spotlessCheck               # 格式检查；spotlessApply 自动修
```

截图基线在 `app/src/test/resources/roborazzi`，随仓库提交。界面改了要重录：删掉对应 png，跑
`./gradlew :app:recordRoborazziDebug`，再跑 `testDebugUnitTest` 确认是绿的。
校验失败后，先清掉基线目录里的 `*_actual.png` 与 `*_compare.png` 两类文件（失败时生成的实际图与对比图）再重录。
预览写在 `ui/Screenshots.kt`(每个页面各几种状态,时间之类会变的东西在那里定死),预览函数改名或改名里的名字,基线文件名跟着变。

编码期间只跑手头这一块的测试,用 `--tests` 定位:

```sh
./gradlew :app:testDebugUnitTest --tests 'com.gaozimeng.vela.android.net.*'
```

## 装机

```sh
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## 代码怎么分

都在 `app/src/main/kotlin/com/gaozimeng/vela/android/` 下：

- `data/`:配对(`Pairing`)、配对码怎么解(`PairPayload`)、配对存在哪(`PairingStore`,实现在 DataStore Preferences)。
- `net/`:到 Mac 的连接(`RemoteLink` 与它的实现 `GrpcRemoteLink`,状态是 `LinkState`)、通道与令牌 metadata(`Transport`)、二维码解码(`QrDecode`)。
- `ui/`:开始、扫码配对、连接状态三个页面,把连接状态翻成话的 `LinkLabel`,`Screenshots.kt` 是给截图回归用的预览。
  - `theme/`:`DesignTokens.kt` 是仓库根 `DESIGN.md` 生成的,不手改;`VelaTheme.kt` 包在它外面,界面只从这里取颜色、字号、间距与动效。
  - `components/`:胶囊按钮、图标按钮、状态点、玻璃卡、按下反馈。
  - `icons/`:Material Symbols 导出的图标与帆形标记。
  - `scan/`:CameraX 取帧认二维码。
- `AppViewModel.kt`:在哪个页面、扫到的码怎么处置、回到前台就连、退到后台就停。
- `VelaApplication.kt`:配对存储、连接、应用级的协程作用域,各一份。

## 图标

手机不打包图标字体。图标是 Material Symbols Rounded 导出的 `ImageVector`,由脚本生成 `ui/icons/MaterialSymbols.kt`(不要手改)。要新图标:在 `scripts/export_material_symbols.py` 的 `ICONS` 里加一行(符号名、字重、用它的图标档),再跑

```sh
python3 scripts/export_material_symbols.py
```

(要联网,从 jsDelivr 取 `@material-symbols/svg-<字重>` 的 SVG。)字重跟图标档走:`icon-xs` / `icon-sm` 用 600,`icon-md` / `icon-lg` 用 500。

启动器上的应用图标是另一套东西——自适应图标(minSdk 29,只放 `res/mipmap-anydpi-v26/`,没有各密度的 png):背景 `res/drawable/ic_launcher_background.xml`(108dp 矢量,线性渐变 `#25282F → #0A0B0E`,左上到右下,同 Mac 应用图标 `icon.json` 的 fill),前景 `res/drawable/ic_launcher_foreground.xml`(108dp 矢量:帆居中,缩放 46 / 530 ≈ 0.087,对角落在中心 66dp 安全圆里)。帆的路径四处手抄互认:Mac 应用图标 `Resources/AppIcon.icon/Assets/mark.svg`、菜单栏 `Sources/StatusSurface/MenuBarSail.swift`、应用内 `ui/icons/SailMark.kt`(白色)、图标前景(琥珀渐变)——改一处要同步其余三处;前景文件头注释里写明互认与几何。启动器图标的构图守在截图回归里(`ui/Screenshots.kt` 的 `LauncherIconPreview`,套圆形 mask);真机桌面上的样子(mask 由启动器套)没验。

## 调试用钩子

debug 包里多一个 `DebugPairActivity`(`app/src/debug/`,release 包没有):不经相机把一份配对直接存下来,再进主界面。手机对着屏幕扫码不方便时用它验连接:

```sh
adb shell am start -n com.gaozimeng.vela.android/.DebugPairActivity \
  --es token <配对令牌> --es host <地址> --ei port 7791 --es name "机器名"
# 多个地址用 --es hosts "a:7791,b:7791"(给了 hosts 就不看 host / port)
```

Mac 端只在回环地址上听时,先 `adb reverse tcp:7791 tcp:7791`,地址给 `127.0.0.1`。验完
`adb shell pm clear com.gaozimeng.vela.android` 清掉应用数据(配对一并清掉)。

## proto

契约不在本目录：gradle 的 `sourceSets` 直接指向仓库根的 `proto/`（Mac 端共用同一份），
构建时由 protobuf 插件生成 Java 消息、Kotlin DSL 与 gRPC 桩。改 proto 后重新 assemble 即可。
