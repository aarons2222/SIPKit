plugins {
    id("com.android.library") version "9.4.1"
    id("maven-publish")
}

val nativeBuild = tasks.register<Exec>("nativeBuild") {
    workingDir(rootDir)
    commandLine("bash", "build-native.sh")
    inputs.files(rootProject.file("build-native.sh"), rootProject.file("native"),
        rootProject.file("../Vendor/opus-1.6.1.tar.gz"))
    listOf("SIPKit", "SIPKitMedia", "SIPKitPhone", "OpusControl").forEach {
        inputs.dir(rootProject.file("../Sources/$it"))
    }
    listOf("SWIFTC", "SWIFT_ANDROID_SDK", "ANDROID_NDK_HOME", "SIPKIT_ABIS").forEach {
        inputs.property(it, providers.environmentVariable(it).orElse(""))
    }
    inputs.files(rootProject.file("../LICENSE"), rootProject.file("../ThirdParty/Opus-LICENSE.txt"))
    outputs.dir(rootProject.layout.buildDirectory.dir("jniLibs"))
    outputs.dir(rootProject.layout.buildDirectory.dir("notices"))
}

android {
    namespace = "com.sipkit.android"
    compileSdk = 36
    ndkVersion = "30.0.16248370"
    defaultConfig {
        minSdk = 26
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    publishing { singleVariant("release") { withSourcesJar() } }
}

dependencies {
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
}

publishing {
    publications {
        register<MavenPublication>("release") {
            groupId = "com.sipkit"
            artifactId = "sipkit-swift"
            version = "0.1.0-SNAPSHOT"
            afterEvaluate { from(components["release"]) }
        }
    }
}

androidComponents.onVariants { variant ->
    variant.sources.jniLibs?.addStaticSourceDirectory("../build/jniLibs")
    variant.sources.assets?.addStaticSourceDirectory("../build/notices")
}
tasks.named("preBuild") { dependsOn(nativeBuild) }
