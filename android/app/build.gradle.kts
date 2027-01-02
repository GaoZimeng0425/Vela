import com.google.protobuf.gradle.proto
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.spotless)
    alias(libs.plugins.roborazzi)
    alias(libs.plugins.protobuf)
}

// 契约单一源：仓库根的 proto/（android/ 的上一级），Mac 端与手机端共用（ADR-0036 第 3.8 节）。
// 不用符号链接，直接把它加进 main 的 proto 源；目录还不存在时生成任务没有输入，照常构建。
val sharedProtoDir = rootDir.parentFile.resolve("proto")

android {
    namespace = "com.gaozimeng.vela.android"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.gaozimeng.vela.android"
        minSdk = 29
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }

    sourceSets {
        getByName("main") {
            proto {
                srcDir(sharedProtoDir)
            }
        }
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
            // 连接层与视图模型的诊断日志走 android.util.Log;JVM 单元测试没有框架,
            // 让未 mock 的 android.* 调用安全地回默认值(不抛「not mocked」)。
            // 这里的测试不依赖 android.* 的返回值,风险只在「漏 mock 却没被发现」,现有测试不受影响。
            isReturnDefaultValues = true
            all {
                // Robolectric、Compose 与进程内的 gRPC 假服务端在同一个 JVM 里,默认的堆不够
                it.maxHeapSize = "2g"
                it.systemProperties["robolectric.pixelCopyRenderMode"] = "hardware"
                // 截图回归守门：默认 verify（基线不符即红）。重录基线 = 删旧 png 后跑 recordRoborazziDebug。
                // 规则从 roborazzi.output.dir 找基线（roborazzi{} 的 outputDir 只作用于
                // record/verify 两个 task，不注入单测 JVM——漏了这条守门会静默变假绿）
                it.systemProperties["roborazzi.test.verify"] = "true"
                it.systemProperties["roborazzi.output.dir"] =
                    project.layout.projectDirectory
                        .dir("src/test/resources/roborazzi")
                        .asFile.absolutePath
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // 只装在自己的手机上,不上架:用本机的调试签名,与现在装着的同一把,覆盖安装数据还在
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

// grpc-kotlin 桩生成：java 消息 + kotlin DSL + gRPC 双桩。
// protoc 与 grpc 插件 jar 由 protobuf 插件从 maven 拉，改 proto 后直接 assemble 即重生成。
protobuf {
    protoc {
        artifact = "com.google.protobuf:protoc:${libs.versions.protobuf.get()}"
    }
    plugins {
        // java 服务端点 stub（挂起扩展由 grpc-kotlin 提供）
        create("grpc") {
            artifact = "io.grpc:protoc-gen-grpc-java:${libs.versions.grpc.get()}"
        }
        create("grpckt") {
            artifact = "io.grpc:protoc-gen-grpc-kotlin:${libs.versions.grpcKotlin.get()}:jdk8@jar"
        }
    }
    generateProtoTasks {
        all().forEach { task ->
            task.builtins {
                create("java")
                create("kotlin")
            }
            task.plugins {
                create("grpc")
                create("grpckt")
            }
        }
    }
}

roborazzi {
    // 基线提交进仓（verify/record 共用同一目录；重录=删对应 png 再 recordRoborazziDebug）
    outputDir.set(layout.projectDirectory.dir("src/test/resources/roborazzi"))
    generateComposePreviewRobolectricTests {
        enable = true
        packages = listOf("com.gaozimeng.vela.android")
    }
}

spotless {
    kotlin {
        ktlint().editorConfigOverride(
            // Compose 组件用 PascalCase
            mapOf("ktlint_standard_function-naming" to "disabled"),
        )
        target("src/**/*.kt")
        // DesignTokens.kt 与 MaterialSymbols.kt 是生成物:前者由仓库根 DESIGN.md 生成,后者由
        // android/scripts/export_material_symbols.py 生成,都不手改,也不归格式检查管。
        // DesignTokens.kt 的对错由 Mac 侧的生成比对测试保证,这里的命名规则(常量要大写蛇形)不适用于它。
        targetExclude("src/main/kotlin/**/ui/theme/DesignTokens.kt", "src/main/kotlin/**/ui/icons/MaterialSymbols.kt")
    }
    kotlinGradle {
        ktlint()
    }
}

dependencies {
    val composeBom = platform(libs.androidx.compose.bom)
    implementation(composeBom)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    // 配对令牌与地址存在 DataStore(应用私有目录,清单里关了备份)
    implementation(libs.androidx.datastore.preferences)
    // 配对码是一行 JSON
    implementation(libs.kotlinx.serialization.json)
    // 扫码配对:CameraX 取帧,zxing 解码(自 herdr 的安卓端搬来)
    implementation(libs.androidx.camera.camera2)
    implementation(libs.androidx.camera.lifecycle)
    implementation(libs.androidx.camera.view)
    implementation(libs.zxing.core)
    implementation(libs.haze)
    // 回复正文是 markdown:commonmark 同步解析,渲染自己写最小集(结构借 herdr 的 ui/markdown,不整份搬)
    implementation(libs.commonmark)
    implementation(libs.commonmark.tables)
    implementation(libs.commonmark.strikethrough)
    implementation(libs.grpc.kotlin.stub)
    implementation(libs.grpc.okhttp)
    implementation(libs.grpc.protobuf)
    implementation(libs.protobuf.kotlin)
    implementation(libs.javax.annotation)

    debugImplementation(libs.androidx.compose.ui.tooling)
    // Compose 的界面测试要一个承载它的空 Activity:这个包里带着(声明在它自己的清单里,只进测试用的那份),版本跟 BOM
    debugImplementation(libs.androidx.compose.ui.test.manifest)

    testImplementation(libs.junit)
    testImplementation(libs.robolectric)
    testImplementation(libs.compose.ui.test.junit4)
    testImplementation(libs.compose.preview.scanner)
    testImplementation(libs.roborazzi.scanner.support)
    // 网络层的测试拿进程内的 gRPC 服务端当 Mac,不碰真网络:这组类在 grpc 1.57 里随 grpc-core 一起来,不另加依赖
    testImplementation(libs.kotlinx.coroutines.test)
}
