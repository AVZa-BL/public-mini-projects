import com.android.build.api.variant.HasHostTestsBuilder
import com.android.build.api.variant.HostTestBuilder
import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.security.MessageDigest
import javax.inject.Inject

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

// Release signing: a keystore from the environment (CI decodes the MT_ANDROID_KEYSTORE secret to MT_KS), used only when
// all four variables are set. Otherwise the release APK is signed with the debug key and the build says so.
val signingEnv = listOf("MT_KS", "MT_KS_PASS", "MT_KEY_ALIAS", "MT_KEY_PASS")
    .associateWith { providers.environmentVariable(it).orNull?.takeIf(String::isNotEmpty) }
val releaseKey = signingEnv.values.all { it != null }

// The models inside the APK, pinned by Hugging Face revision and sha256 (spec 1.7.3):
// repo | revision | file | bytes | sha256. They land in the assets under models/.
val bundledModels = listOf(
    "ggerganov/whisper.cpp|5359861c739e955e79d9a303bcbc70fb988958b1|ggml-tiny-q5_1.bin|32152673|" +
        "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7",
    "ggml-org/whisper-vad|9ffd54a1e1ee413ddf265af9913beaf518d1639b|ggml-silero-v6.2.0.bin|885098|" +
        "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987",
)

// The shared files the app reads (assets/shared/), and those only its emulator tests read.
val appSharedFiles = listOf("made_up.json", "languages.json", "speed_contract.json", "speedcheck/clip.wav", "speedcheck/clip.txt")
val testSharedFiles = listOf("made_up_vectors.json", "core_vectors.json")

val productVersion = providers.fileContents(rootProject.layout.projectDirectory.file("../VERSION")).asText.get().trim()
val buildNumber = providers.environmentVariable("MT_VERSION_CODE").orElse("1").get().toInt()

android {
    namespace = "com.github.avza_bl.meetingtranscriber"
    compileSdk = libs.versions.compile.sdk.get().toInt()
    ndkVersion = libs.versions.ndk.get()

    defaultConfig {
        applicationId = "com.github.avza_bl.meetingtranscriber"
        minSdk = libs.versions.min.sdk.get().toInt()
        targetSdk = libs.versions.target.sdk.get().toInt()
        versionCode = buildNumber
        versionName = productVersion
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        externalNativeBuild {
            cmake {
                // One shared C++ runtime for libwhisper, libggml* and libmt_jni. Native code is optimised in every
                // build type, so the emulator's debug build runs whisper at a usable speed.
                arguments += listOf("-DANDROID_STL=c++_shared", "-DCMAKE_BUILD_TYPE=Release")
            }
        }
    }

    flavorDimensions += "abi"
    productFlavors {
        create("arm") {
            dimension = "abi"
            isDefault = true
            ndk { abiFilters += "arm64-v8a" }
        }
        // x86_64 for the Android emulator; debug only (the release variant is disabled below).
        create("emulator") {
            dimension = "abi"
            ndk { abiFilters += "x86_64" }
        }
    }

    signingConfigs {
        if (releaseKey) {
            create("release") {
                storeFile = File(signingEnv.getValue("MT_KS")!!)
                storePassword = signingEnv.getValue("MT_KS_PASS")
                keyAlias = signingEnv.getValue("MT_KEY_ALIAS")
                keyPassword = signingEnv.getValue("MT_KEY_PASS")
                storeType = "PKCS12"
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName(if (releaseKey) "release" else "debug")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = libs.versions.cmake.get()
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.toVersion(libs.versions.jvm.target.get())
        targetCompatibility = JavaVersion.toVersion(libs.versions.jvm.target.get())
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    // ggml finds its CPU variant libraries by listing nativeLibraryDir, so the libraries must be extracted on install,
    // not only mapped from the APK. whisper.cpp's CMake also builds libparakeet (another speech model): not needed.
    packaging {
        jniLibs {
            useLegacyPackaging = true
            excludes += "**/libparakeet.so"
        }
    }

    // Models are copied out of the APK to a file before whisper.cpp opens them; stored uncompressed, that is a plain copy.
    androidResources {
        noCompress += listOf("bin", "wav")
    }

    lint {
        // Lint 9.5.1's BidiSpoofing check (BidirectionalTextDetector) did not finish on these sources: it walked one
        // file's syntax tree for over 40 minutes (KotlinUFile.getAllCommentsInFile). The workflow checks the sources
        // for bidirectional control characters itself instead.
        disable += "BidiSpoofing"
    }
}

androidComponents {
    beforeVariants(selector().withFlavor("abi" to "emulator").withBuildType("release")) { it.enable = false }
    // AGP 9 makes JVM test tasks for the tested build type (debug) only; the release build is the one that ships, so
    // its tests run too (testArmReleaseUnitTest).
    beforeVariants(selector().withFlavor("abi" to "arm").withBuildType("release")) {
        (it as HasHostTestsBuilder).hostTests[HostTestBuilder.UNIT_TEST_TYPE]?.enable = true
    }

    onVariants { variant ->
        val name = variant.name.replaceFirstChar { it.uppercase() }
        val models = tasks.register<FetchModels>("fetch${name}Models") {
            files.set(bundledModels)
            cacheDir.set(File(gradle.gradleUserHomeDir, "caches/meeting-transcriber-models"))
        }
        val shared = tasks.register<CopySharedFiles>("copy${name}SharedFiles") {
            sharedDir.set(rootProject.layout.projectDirectory.dir("../shared"))
            names.set(appSharedFiles)
        }
        variant.sources.assets?.addGeneratedSourceDirectory(models, FetchModels::outputDir)
        variant.sources.assets?.addGeneratedSourceDirectory(shared, CopySharedFiles::outputDir)
        // The emulator tests read mt.py's answers (the vectors) from their own APK, not from the app's.
        variant.androidTest?.let { test ->
            val vectors = tasks.register<CopySharedFiles>("copy${name}AndroidTestVectors") {
                sharedDir.set(rootProject.layout.projectDirectory.dir("../shared"))
                names.set(testSharedFiles)
            }
            test.sources.assets?.addGeneratedSourceDirectory(vectors, CopySharedFiles::outputDir)
        }
    }
}

// The JVM tests read meeting-transcriber/shared (made_up.json, speed_contract.json, the clip), as the core's do.
val sharedForTests: File = rootProject.layout.projectDirectory.dir("../shared").asFile.canonicalFile
tasks.withType<Test>().configureEach {
    systemProperty("mt.shared", sharedForTests.path)
    inputs.files(fileTree(sharedForTests) { include("*.json", "speedcheck/*") })
        .withPropertyName("sharedFiles")
        .withPathSensitivity(PathSensitivity.RELATIVE)
    testLogging {
        events("failed")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}

if (!releaseKey) {
    val missing = signingEnv.filterValues { it == null }.keys.joinToString(", ")
    tasks.configureEach {
        if (name.startsWith("package") && name.endsWith("Release")) {
            doFirst {
                logger.warn("warning: $missing not set: this release APK is signed with the debug key")
            }
        }
    }
}

dependencies {
    implementation(project(":core"))
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.material3)
    implementation(libs.activity.compose)
    implementation(libs.core.ktx)
    implementation(libs.coroutines.android)
    implementation(libs.mlkit.translate)

    testImplementation(libs.junit4)
    androidTestImplementation(libs.junit4)
    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
}

/** Downloads the pinned models once into the Gradle user home, checks size and sha256, and copies them to the assets. */
abstract class FetchModels : DefaultTask() {
    @get:Input
    abstract val files: ListProperty<String>

    @get:Internal
    abstract val cacheDir: DirectoryProperty

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @TaskAction
    fun fetch() {
        val out = outputDir.get().asFile.resolve("models")
        out.deleteRecursively()
        out.mkdirs()
        for (spec in files.get()) {
            val (repo, revision, path, size, sha256) = spec.split("|")
            val cached = cacheDir.get().asFile.resolve("$sha256/$path")
            if (!(cached.isFile && cached.length() == size.toLong() && sha256(cached) == sha256)) {
                download("https://huggingface.co/$repo/resolve/$revision/$path", cached, size.toLong(), sha256)
            }
            cached.copyTo(out.resolve(path), overwrite = true)
        }
    }

    private fun download(url: String, target: File, size: Long, sha256: String) {
        target.parentFile.mkdirs()
        val part = File(target.path + ".part")
        logger.lifecycle("Downloading $url")
        val conn = URI(url).toURL().openConnection() as HttpURLConnection
        conn.connectTimeout = 30_000
        conn.readTimeout = 120_000
        try {
            if (conn.responseCode != 200) throw GradleException("$url: HTTP ${conn.responseCode}")
            conn.inputStream.use { input -> part.outputStream().use { input.copyTo(it, 1 shl 16) } }
        } finally {
            conn.disconnect()
        }
        val got = sha256(part)
        val length = part.length()
        if (length != size || got != sha256) {
            part.delete()
            throw GradleException("$url: got $length bytes with sha256 $got, expected $size bytes with $sha256")
        }
        if (!part.renameTo(target)) throw GradleException("cannot move $part to $target")
    }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}

/** Copies the named files of meeting-transcriber/shared (JSON files, the speed-check clip) to the assets under shared/. */
abstract class CopySharedFiles : DefaultTask() {
    @get:Internal
    abstract val sharedDir: DirectoryProperty

    @get:Input
    abstract val names: ListProperty<String>

    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    val sharedFiles: FileTree
        get() = sharedDir.asFileTree.matching { include(names.get()) }

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @get:Inject
    abstract val fs: FileSystemOperations

    @TaskAction
    fun copy() {
        val required = names.get()
        val root = sharedDir.get().asFile
        val missing = required.filterNot { root.resolve(it).isFile }
        if (missing.isNotEmpty()) throw GradleException("missing in $root: ${missing.joinToString(", ")}")
        fs.sync {
            from(sharedFiles)
            into(outputDir.dir("shared"))
        }
    }
}
