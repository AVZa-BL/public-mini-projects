// AGP 9 compiles Kotlin itself (built-in Kotlin): org.jetbrains.kotlin.android is not applied. The compose and jvm
// plugins declared here align the Kotlin Gradle plugin to their version.
plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.jvm) apply false
    alias(libs.plugins.kotlin.compose) apply false
}
