plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.real.tsl"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    // 用 resValue 生成 app_name（AGP 8 默认关闭该特性）
    buildFeatures {
        resValues = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // 包名 com.real.tsl（用户指定 real）
        applicationId = "com.real.tsl"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // 安装后显示的应用名（flutter build 时按 flavor 覆盖）
        resValue("string", "app_name", "R1al")
        // 交付口径：只出 arm64（用户明确 apk 只要 arm64）
        ndk {
            abiFilters.clear()
            abiFilters.add("arm64-v8a")
        }
    }

    // 两套界面名：满血版 R1al / 精简版 TSL模块
    flavorDimensions += "mode"
    productFlavors {
        create("full") {
            dimension = "mode"
            // 版本号统一由 pubspec.yaml 提供（旧实现硬编码 1.84 会覆盖 pubspec）
            versionName = flutter.versionName
        }
        create("lite") {
            dimension = "mode"
            applicationId = "com.tslmodule"
            versionName = "2.3.7"
            resValue("string", "app_name", "Tsl模块")
        }
        create("control") {
            dimension = "mode"
            applicationId = "com.tslcontrol"
            versionName = "2.3.7"
            resValue("string", "app_name", "Tsl控制")
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
