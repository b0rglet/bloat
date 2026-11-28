plugins {
    id("com.android.application") version "9.3.1"
}

android {
    namespace = "dev.slopbot.bloat.pushtest"
    compileSdk = 36

    defaultConfig {
        applicationId = "dev.slopbot.bloat.pushtest"
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "1"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
