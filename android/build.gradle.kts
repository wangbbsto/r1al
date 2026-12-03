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


// 统一第三方插件 compileSdk（file_picker 默认 34，Flutter 插件要求 >=35）
subprojects {
    afterEvaluate {
        val lib = project.extensions.findByName("android") as? com.android.build.api.dsl.LibraryExtension
        if (lib != null) {
            val cur = lib.compileSdk
            if (cur == null || cur < 36) lib.compileSdk = 36
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
