plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.kotlin.compose) apply false
    alias(libs.plugins.spotless)
    alias(libs.plugins.roborazzi) apply false
    alias(libs.plugins.protobuf) apply false
}

// 根工程只管自己目录下的构建脚本（build.gradle.kts、settings.gradle.kts）；
// :app 的源码与 app/build.gradle.kts 由 app 里那段 spotless 管。
spotless {
    kotlinGradle {
        target("*.gradle.kts")
        ktlint()
    }
}
