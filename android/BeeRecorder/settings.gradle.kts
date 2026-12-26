pluginManagement {
    val useCnMirror = System.getenv("OPENBEE_USE_CN_MIRROR")?.equals("true", ignoreCase = true) == true
    repositories {
        if (useCnMirror) {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
        }
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    val useCnMirror = System.getenv("OPENBEE_USE_CN_MIRROR")?.equals("true", ignoreCase = true) == true
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        if (useCnMirror) {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
        }
        google()
        mavenCentral()
    }
}

rootProject.name = "BeeRecorder"
include(":app")
