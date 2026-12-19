import com.google.protobuf.gradle.proto
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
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
            all {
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
        // DesignTokens.kt 是生成物:由仓库根 DESIGN.md 生成,不手改,也不归格式检查管。
        // 它的对错由 Mac 侧的生成比对测试保证,这里的命名规则(常量要大写蛇形)不适用于它。
        targetExclude("src/main/kotlin/**/ui/theme/DesignTokens.kt")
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
    implementation(libs.grpc.kotlin.stub)
    implementation(libs.grpc.okhttp)
    implementation(libs.grpc.protobuf)
    implementation(libs.protobuf.kotlin)
    implementation(libs.javax.annotation)

    debugImplementation(libs.androidx.compose.ui.tooling)

    testImplementation(libs.junit)
    testImplementation(libs.robolectric)
    testImplementation(libs.compose.ui.test.junit4)
    testImplementation(libs.compose.preview.scanner)
    testImplementation(libs.roborazzi.scanner.support)
}
