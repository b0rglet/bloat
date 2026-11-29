import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The fcm flavour's Firebase project, from an untracked firebase.properties
// next to this project's settings (applicationId, apiKey, projectId). A build
// without it has no Firebase project and never registers. The values are
// checked here because they become Java string literals in BuildConfig.
val firebase = Properties().also { properties ->
    rootProject.file("firebase.properties").takeIf { it.isFile }?.inputStream()?.use(properties::load)
}

fun firebaseValue(key: String, pattern: String): String {
    val value = firebase.getProperty(key).orEmpty().trim()
    require(value.isEmpty() || Regex(pattern).matches(value)) { "firebase.properties: malformed $key" }
    return "\"$value\""
}

android {
    namespace = "dev.slopbot.bloat"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.slopbot.bloat"
        // Android 10: the Matrix library is linked at this API level
        // (floors.android in packages/bloat_matrix/dnix.json).
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        // The Matrix library's C ABI is 64-bit only. Other plugins ship 32-bit
        // libraries too; without this filter a 32-bit phone could install an
        // APK that cannot load Bloat. Flutter's Gradle plugin has already
        // filled in its own list, with 32-bit ARM, so replace it.
        ndk {
            abiFilters.clear()
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    // The Matrix library is stripped in its Nix build and hashed in dnix.lock.
    // Packaging must not strip it again, so the APK holds the checked bytes;
    // `dart tool/audit_android_apk.dart` compares them with the lock.
    packaging {
        jniLibs {
            keepDebugSymbols += "**/libbloat_core.so"
        }
    }

    // How background notifications arrive (docs/android-plan.md, decision 3).
    // Build, run and test with `--flavor fcm` or `--flavor unifiedpush`.
    flavorDimensions += "push"
    productFlavors {
        create("fcm") {
            dimension = "push"
            buildConfigField(
                "String",
                "FIREBASE_APPLICATION_ID",
                firebaseValue("applicationId", """1:\d+:android:[0-9a-f]+"""),
            )
            buildConfigField("String", "FIREBASE_API_KEY", firebaseValue("apiKey", """A[\w-]{38}"""))
            buildConfigField(
                "String",
                "FIREBASE_PROJECT_ID",
                firebaseValue("projectId", """[a-z][a-z0-9-]{4,28}[a-z0-9]"""),
            )
        }
        create("unifiedpush") {
            dimension = "push"
        }
    }

    testOptions {
        unitTests.all {
            it.useJUnitPlatform()
            it.testLogging {
                events("passed", "skipped", "failed")
            }
        }
    }
}

dependencies {
    // Closed-source Google libraries, in the fcm build only (decision 3).
    // Gradle checks every downloaded file against gradle/verification-metadata.xml.
    "fcmImplementation"(platform("com.google.firebase:firebase-bom:35.2.0"))
    "fcmImplementation"("com.google.firebase:firebase-messaging")
    // Already in Firebase's dependencies; named here for GoogleApiAvailability.
    "fcmImplementation"("com.google.android.gms:play-services-base:18.9.0")
    testImplementation("org.jetbrains.kotlin:kotlin-test")
    // Android's own org.json is a stub in JVM tests.
    testImplementation("org.json:json:20240303")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
