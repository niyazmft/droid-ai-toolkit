import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// Release signing is opt-in and off-tree. With no keystore.properties the release build is
// UNSIGNED, which is what F-Droid's buildserver expects: it runs `assembleRelease` itself and
// signs the result with its own key. A local developer who wants a signed artifact writes
// keystore.properties (gitignored) and gets app-release.apk instead of app-release-unsigned.apk.
val releaseKeystore: Properties? =
    rootProject
        .file("keystore.properties")
        .takeIf { it.exists() }
        ?.let { f -> Properties().apply { f.inputStream().use { load(it) } } }

android {
    namespace = "dev.droidai.launcher"
    compileSdk = 34

    defaultConfig {
        applicationId = "dev.droidai.launcher"
        minSdk = 28
        targetSdk = 34
        versionCode = 4
        versionName = "0.1.3"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    signingConfigs {
        if (releaseKeystore != null) {
            create("release") {
                storeFile = rootProject.file(releaseKeystore.getProperty("storeFile"))
                storePassword = releaseKeystore.getProperty("storePassword")
                keyAlias = releaseKeystore.getProperty("keyAlias")
                keyPassword = releaseKeystore.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // The "lightweight" claim has to survive a real build: R8 shrinks the Compose
            // runtime and keeps only the handful of icons actually referenced.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            // null when there is no keystore.properties: the APK is left unsigned for
            // whoever distributes it to sign (F-Droid does). Do not point this back at the
            // debug key — a debug-signed release is not a release.
            signingConfig = signingConfigs.findByName("release")
        }
    }
    composeOptions { kotlinCompilerExtensionVersion = "1.5.14" }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.activity:activity-compose:1.9.0")
    implementation(platform("androidx.compose:compose-bom:2024.06.00"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    // State holder (D13) and lifecycle-aware collection (E4). lifecycle-runtime-compose is
    // what makes collectAsStateWithLifecycle() available: without it a collector keeps
    // running while the screen is stopped, which is the cost the supervisor exists to avoid.
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.3")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.3")
    // Core icon set only (~40 glyphs). R8 keeps the ones referenced; extended is 2-4 MB
    // of icons we would never draw.
    implementation("androidx.compose.material:material-icons-core")
    debugImplementation("androidx.compose.ui:ui-tooling")

    testImplementation("junit:junit:4.13.2")
    // android.jar ships stubbed org.json methods that throw at runtime, so the wire-format
    // parser is only testable with a real implementation on the test classpath.
    testImplementation("org.json:json:20240303")
}
