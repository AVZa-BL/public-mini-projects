import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// Pure Kotlin: the logic ported from mt.py, tested on the JVM against meeting-transcriber/shared. No Android here.
plugins {
    alias(libs.plugins.kotlin.jvm)
}

val jvmTargetVersion = libs.versions.jvm.target.get()

java {
    sourceCompatibility = JavaVersion.toVersion(jvmTargetVersion)
    targetCompatibility = JavaVersion.toVersion(jvmTargetVersion)
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.fromTarget(jvmTargetVersion))
    }
}

dependencies {
    testImplementation(platform(libs.junit.bom))
    testImplementation(libs.junit.jupiter)
    testRuntimeOnly(libs.junit.platform.launcher)
}

// The shared files the tests read: meeting-transcriber/shared, or another folder with -Pmt.shared=<folder>.
val sharedDir: File = providers.gradleProperty("mt.shared")
    .map { File(it) }
    .getOrElse(rootDir.resolve("../shared"))
    .canonicalFile

// The app's build file pins the bundled models again (bundledModels); a test checks that model_catalogue.json agrees.
val appBuildFile: File = rootDir.resolve("app/build.gradle.kts").canonicalFile

tasks.test {
    useJUnitPlatform()
    systemProperty("mt.shared", sharedDir.path)
    systemProperty("mt.app.build", appBuildFile.path)
    inputs.files(fileTree(sharedDir) { include("*.json", "speedcheck/*") })
        .withPropertyName("sharedFiles")
        .withPathSensitivity(PathSensitivity.RELATIVE)
    inputs.file(appBuildFile).withPropertyName("appBuildFile").withPathSensitivity(PathSensitivity.NONE)
    testLogging {
        events("failed")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}
