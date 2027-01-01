import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("com.google.gms.google-services")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val isCiBuild = System.getenv("CI")?.equals("true", ignoreCase = true) == true
// The release workflow explicitly enables this only in the signed-release job.
// Do not infer the variant from Gradle task names: Flutter can invoke Gradle indirectly.
val isCiReleaseBuild = isCiBuild &&
    System.getenv("FAST_CI_RELEASE_SIGNING")?.equals("true", ignoreCase = true) == true

logger.lifecycle("FAST Android CI release signing enabled: $isCiReleaseBuild")
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")

if (keystorePropertiesFile.exists()) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

val cmKeystorePath = System.getenv("CM_KEYSTORE_PATH")
val cmKeystorePassword = System.getenv("CM_KEYSTORE_PASSWORD")
val cmKeyAlias = System.getenv("CM_KEY_ALIAS")
val cmKeyPassword = System.getenv("CM_KEY_PASSWORD")

if (isCiReleaseBuild) {
    val missingSigningVariables = listOf(
        "CM_KEYSTORE_PATH" to cmKeystorePath,
        "CM_KEYSTORE_PASSWORD" to cmKeystorePassword,
        "CM_KEY_ALIAS" to cmKeyAlias,
        "CM_KEY_PASSWORD" to cmKeyPassword
    ).filter { (_, value) -> value.isNullOrBlank() }.map { it.first }

    if (missingSigningVariables.isNotEmpty()) {
        throw GradleException(
            "Android release signing is not configured in Codemagic. Missing: " +
                missingSigningVariables.joinToString(", ") +
                ". Add the Android keystore under environment.android_signing in codemagic.yaml."
        )
    }
}

android {
    namespace = "com.maeen.fast_delivery"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    // إيقاف فحص الـ Lint لتجنب أخطاء الحزم القديمة أثناء بناء النسخة النهائية
    lint {
        checkReleaseBuilds = false
        abortOnError = false
    }

    defaultConfig {
        applicationId = "com.maeen.fast_delivery"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            if (isCiReleaseBuild) {
                // Codemagic injects these values from Code signing identities.
                storeFile = file(requireNotNull(cmKeystorePath))
                storePassword = requireNotNull(cmKeystorePassword)
                keyAlias = requireNotNull(cmKeyAlias)
                keyPassword = requireNotNull(cmKeyPassword)
            } else if (keystorePropertiesFile.exists()) {
                // Local release builds use a private, untracked android/key.properties file.
                keyAlias = keystoreProperties.getProperty("keyAlias")
                    ?: throw GradleException("Missing keyAlias in android/key.properties")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                    ?: throw GradleException("Missing keyPassword in android/key.properties")
                val storeFilePath = keystoreProperties.getProperty("storeFile")
                    ?: throw GradleException("Missing storeFile in android/key.properties")
                storeFile = file(storeFilePath)
                storePassword = keystoreProperties.getProperty("storePassword")
                    ?: throw GradleException("Missing storePassword in android/key.properties")
            } else {
                logger.lifecycle(
                    "Release signing is not configured locally. Debug builds remain available; " +
                        "add your private android/key.properties before building a local release."
                )
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
            isMinifyEnabled = false
            isShrinkResources = false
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

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
