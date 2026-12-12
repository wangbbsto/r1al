allprojects {
    repositories {
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}



// 插件（file_picker / permission_handler / shared_preferences 等）把 compileSdk 写死在 34/35，
// AGP 9 的 AAR metadata 校验会直接失败。这里统一把子工程抬到 36，避免改插件源码或升级大版本。
subprojects {
    plugins.withId("com.android.library") {
        extensions.findByName("android")?.let { ext ->
            runCatching {
                ext.javaClass.getMethod("setCompileSdk", Int::class.java).invoke(ext, 36)
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
