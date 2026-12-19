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

## 装机

```sh
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## proto

契约不在本目录：gradle 的 `sourceSets` 直接指向仓库根的 `proto/`（Mac 端共用同一份），
构建时由 protobuf 插件生成 Java 消息、Kotlin DSL 与 gRPC 桩。改 proto 后重新 assemble 即可。
