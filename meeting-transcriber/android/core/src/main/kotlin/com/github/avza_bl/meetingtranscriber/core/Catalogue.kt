package com.github.avza_bl.meetingtranscriber.core

import java.io.File

// The models the Android app uses (the resource model_catalogue.json beside this class): Hugging Face
// ggerganov/whisper.cpp at one pinned revision, one ggml file per model with its size and sha256; the tiny model is
// bundled in the APK, the others are downloaded. The Silero voice detector (ggml-org/whisper-vad) is bundled too. A
// model counts as installed only when its file has its size and its sha256; the app computes the hash, this file says
// what to check. The bundled files are pinned again in app/build.gradle.kts (bundledModels); a test keeps both equal.

data class CatalogueFile(
    /** The path in the repository, e.g. "ggml-base-q5_1.bin". */
    val path: String,
    val size: Long,
    /** Lower-case hex. */
    val sha256: String,
) {
    /** Whether a downloaded file is this one (the hash in either case of hex). */
    fun matches(size: Long, sha256: String) = size == this.size && sha256.lowercase() == this.sha256
}

data class CatalogueModel(
    /** The file name of the model, also its name in speed.json and phone.json. */
    val id: String,
    /** tiny 1, base 2, small 3, large/turbo 4 (0 for the voice detector, which is no rung). */
    val rank: Int,
    val family: String,
    /** The sum of the file sizes. */
    val bytes: Long,
    /** The name Settings shows, e.g. "Large (turbo), 574 MB". */
    val label: String,
    /** Inside the APK (assets/models/<path>): never downloaded. */
    val bundled: Boolean,
    val files: List<CatalogueFile>,
    /** Another repository and revision than the catalogue's (the voice detector); null: the catalogue's. */
    val repo: String? = null,
    val revision: String? = null,
) {
    val ladderModel: LadderModel get() = LadderModel(id, rank, family, bytes, bundled)
}

/** What to do with one file of a model, given what is on disk. */
sealed interface FileCheck {
    /** Missing ([have] 0) or cut short: fetch the rest with a Range request into the .part file. */
    data class Download(val file: CatalogueFile, val have: Long) : FileCheck

    /** Its full size, not yet checked: compute the sha256 and compare (a mismatch: delete it, "Download damaged; try
     *  again"). */
    data class Verify(val file: CatalogueFile) : FileCheck

    /** Larger than it should be: delete it and download again. */
    data class Replace(val file: CatalogueFile) : FileCheck
}

class CatalogueException(message: String) : IllegalArgumentException(message)

data class ModelCatalogue(
    val schema: Int,
    val repo: String,
    val revision: String,
    /** The download URL of a file: {repo}, {revision} and {path} filled in. */
    val url: String,
    /** The ladder, smallest first. */
    val models: List<CatalogueModel>,
    /** The bundled Silero voice detector. */
    val vad: CatalogueModel,
) {
    init {
        validate()
    }

    /** The catalogue's own consistency: schema 1, each model's bytes the sum of its files, every sha256 64 hex digits,
     *  ranks unique, a URL template with every field. */
    private fun validate() {
        if (schema != 1) throw CatalogueException("model_catalogue.json: schema $schema, expected 1")
        for (m in models + vad) {
            if (m.files.isEmpty()) throw CatalogueException("${m.id}: no files")
            if (m.files.sumOf { it.size } != m.bytes) throw CatalogueException("${m.id}: the file sizes do not add up to ${m.bytes}")
            for (f in m.files) {
                if (f.size <= 0) throw CatalogueException("${m.id}/${f.path}: size ${f.size}")
                if (!SHA256.matches(f.sha256)) throw CatalogueException("${m.id}/${f.path}: sha256 is not 64 hex digits")
            }
        }
        if (models.map { it.rank }.toSet().size != models.size) throw CatalogueException("ranks are not unique")
        for (field in listOf("{repo}", "{revision}", "{path}")) {
            if (field !in url) throw CatalogueException("the url has no $field")
        }
    }

    fun model(id: String): CatalogueModel? = models.firstOrNull { it.id == id } ?: vad.takeIf { it.id == id }

    /** The speed check's ladder. */
    val ladder: List<LadderModel> get() = models.map { it.ladderModel }

    /** The bundled rung (the tiny model). */
    val bundledModel: CatalogueModel? get() = models.firstOrNull { it.bundled }

    /** Where a file is downloaded from: always the pinned revision. */
    fun downloadUrl(model: CatalogueModel, file: CatalogueFile): String =
        url.replace("{repo}", model.repo ?: repo).replace("{revision}", model.revision ?: revision)
            .replace("{path}", file.path)

    /** What is left to do for a model: [sizes] are the sizes on disk by path (a missing path: not there), [verified] the
     *  paths whose sha256 was already found right. Empty: installed. */
    fun plan(model: CatalogueModel, sizes: Map<String, Long>, verified: Set<String>): List<FileCheck> =
        model.files.mapNotNull { f ->
            val have = sizes[f.path] ?: 0
            when {
                have > f.size -> FileCheck.Replace(f)
                have < f.size -> FileCheck.Download(f, have)
                f.path in verified -> null
                else -> FileCheck.Verify(f)
            }
        }

    /** The bytes still to download for a model. */
    fun remainingBytes(model: CatalogueModel, sizes: Map<String, Long>): Long = model.files.sumOf { f ->
        val have = sizes[f.path] ?: 0
        if (have > f.size) f.size else f.size - have
    }

    companion object {
        /** The resource's name, next to this class. */
        const val RESOURCE = "model_catalogue.json"

        private val SHA256 = Regex("^[0-9a-f]{64}$")

        fun parse(text: String): ModelCatalogue {
            val v = Json.parse(text)
            fun model(m: Json) = CatalogueModel(
                id = m["id"].string ?: throw CatalogueException("a model without an id"),
                rank = m["rank"].int ?: 0, family = m["family"].string ?: "", bytes = m["bytes"].long ?: -1,
                label = m["label"].string ?: "", bundled = m["bundled"].bool ?: false,
                files = m["files"].array.map {
                    CatalogueFile(it["path"].string ?: "", it["size"].long ?: -1, it["sha256"].string ?: "")
                },
                repo = m["repo"].string, revision = m["revision"].string,
            )
            return ModelCatalogue(
                schema = v["schema"].int ?: 0, repo = v["repo"].string ?: "", revision = v["revision"].string ?: "",
                url = v["url"].string ?: "", models = v["models"].array.map(::model),
                vad = model(v["vad"].takeUnless { it.isNull } ?: throw CatalogueException("no vad")),
            )
        }

        fun read(file: File) = parse(file.readText(Charsets.UTF_8))

        /** The catalogue the app ships: the resource beside this class (in the core's jar, so in the APK). */
        fun bundled(): ModelCatalogue {
            val stream = ModelCatalogue::class.java.getResourceAsStream(RESOURCE)
                ?: throw CatalogueException("the resource $RESOURCE is missing")
            return stream.use { parse(it.readBytes().toString(Charsets.UTF_8)) }
        }
    }
}
