// Android part of bloat_matrix: starts the TLS verifier the Rust library needs
// (see ../rust/src/android.rs) and compiles the verifier's vendored Kotlin
// component. The Rust library itself reaches the APK through Flutter's native
// assets, verified against dnix.lock by the build hook.
group = "dev.slopbot.bloat_matrix"
version = "1.0-SNAPSHOT"

buildscript {
    val kotlinVersion = "2.4.20"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:9.3.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

android {
    namespace = "dev.slopbot.bloat_matrix"

    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            // The vendored module stays byte for byte as upstream ships it
            // (vendor/README.md). Only its main sources and resources are
            // used; its own Gradle files, ProGuard rules and tests are not.
            java.srcDirs(
                "src/main/kotlin",
                "vendor/rustls-platform-verifier/src/main/java",
            )
            res.srcDirs("vendor/rustls-platform-verifier/src/main/res")
        }
    }

    defaultConfig {
        minSdk = 29
        consumerProguardFiles("consumer-rules.pro")
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}
