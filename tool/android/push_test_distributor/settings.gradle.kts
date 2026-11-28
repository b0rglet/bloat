// A UnifiedPush distributor for Bloat's emulator push test only; never shipped.
// Build it with the app's Gradle wrapper:
//   apps/bloat/android/gradlew -p tool/android/push_test_distributor assembleDebug
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "push_test_distributor"
