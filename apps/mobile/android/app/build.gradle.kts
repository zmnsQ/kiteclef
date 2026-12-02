plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

val signingVariables = listOf(
    "ANDROID_KEYSTORE_PATH",
    "ANDROID_STORE_PASSWORD",
    "ANDROID_KEY_ALIAS",
    "ANDROID_KEY_PASSWORD",
)
val releaseSigning = signingVariables.associateWith { providers.environmentVariable(it) }
val missingSigningVariables = signingVariables.filter { releaseSigning.getValue(it).orNull.isNullOrBlank() }

val requireReleaseSigning = tasks.register("requireReleaseSigning") {
    doLast {
        if (missingSigningVariables.isNotEmpty()) {
            throw GradleException(
                "A release build requires signing credentials. Set " +
                    missingSigningVariables.joinToString(", ") + " in the build environment."
            )
        }
    }
}
tasks.matching { it.name == "preReleaseBuild" || it.name == "validateSigningRelease" }
    .configureEach { dependsOn(requireReleaseSigning) }

android {
    namespace = "tech.zmns.kiteclef"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "tech.zmns.kiteclef"
        minSdk = maxOf(24, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("distribution") {
            storeFile = releaseSigning.getValue("ANDROID_KEYSTORE_PATH").orNull
                ?.takeIf { it.isNotBlank() }?.let { file(it) }
            storePassword = releaseSigning.getValue("ANDROID_STORE_PASSWORD").orNull
            keyAlias = releaseSigning.getValue("ANDROID_KEY_ALIAS").orNull
            keyPassword = releaseSigning.getValue("ANDROID_KEY_PASSWORD").orNull
            enableV2Signing = true
            enableV3Signing = true
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("distribution")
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
