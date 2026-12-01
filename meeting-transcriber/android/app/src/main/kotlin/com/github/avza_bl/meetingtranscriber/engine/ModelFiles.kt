package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.CatalogueFile
import com.github.avza_bl.meetingtranscriber.core.CatalogueModel
import com.github.avza_bl.meetingtranscriber.core.ModelCatalogue
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest

/**
 * The model files in the app's storage (`files/models/`): one ggml file per model, a `.part` file while it is being
 * downloaded, and a `.ok` marker once its sha256 was found right (size, modification time and hash), so a model is
 * hashed once, not at every start. The bundled models are copied out of the APK on first use (whisper.cpp opens a path).
 */
class ModelFiles(
    val dir: File,
    val catalogue: ModelCatalogue,
    /** Opens a bundled model in the APK (assets/models/<path>), or null when it is not there. */
    private val openBundled: (String) -> InputStream?,
) {
    fun file(model: CatalogueModel): File = File(dir, model.files.single().path)

    fun part(file: CatalogueFile): File = File(dir, file.path + ".part")

    private fun marker(file: CatalogueFile): File = File(dir, file.path + ".ok")

    /** Whether the file's sha256 was checked and the file has not changed since. */
    fun verified(file: CatalogueFile): Boolean {
        val f = File(dir, file.path)
        val m = marker(file)
        if (!f.isFile || !m.isFile) return false
        val want = "${file.size} ${file.sha256} ${f.lastModified()}"
        return f.length() == file.size && runCatching { m.readText().trim() }.getOrNull() == want
    }

    fun isInstalled(model: CatalogueModel): Boolean = model.files.all(::verified)

    /** The models that are installed (checked), by id. */
    fun installed(): Set<String> = (catalogue.models + catalogue.vad).filter(::isInstalled).map { it.id }.toSet()

    /** Sizes on disk by path, for [ModelCatalogue.plan]: the finished file when there is one, else the .part file. */
    fun sizes(model: CatalogueModel): Map<String, Long> = model.files.mapNotNull { f ->
        val done = File(dir, f.path)
        val part = part(f)
        when {
            done.isFile -> f.path to done.length()
            part.isFile -> f.path to part.length()
            else -> null
        }
    }.toMap()

    fun verifiedPaths(model: CatalogueModel): Set<String> = model.files.filter(::verified).map { it.path }.toSet()

    /** Bytes on disk for a model (finished and partial files). */
    fun bytesOnDisk(model: CatalogueModel): Long =
        model.files.sumOf { (File(dir, it.path).takeIf(File::isFile)?.length() ?: 0) + (part(it).takeIf(File::isFile)?.length() ?: 0) }

    /** Checks a finished file (or a full .part file, which is then moved into place): true when its size and sha256
     *  are right. A wrong file is deleted. */
    fun check(file: CatalogueFile, candidate: File = File(dir, file.path)): Boolean {
        if (!candidate.isFile) return false
        val ok = candidate.length() == file.size && sha256(candidate) == file.sha256
        if (!ok) {
            candidate.delete()
            return false
        }
        val target = File(dir, file.path)
        if (candidate != target && !candidate.renameTo(target)) throw IOException("cannot move ${candidate.name} into place")
        marker(file).writeText("${file.size} ${file.sha256} ${target.lastModified()}\n")
        return true
    }

    /** The bundled model, copied out of the APK and checked once. Returns its file. */
    fun ensureBundled(model: CatalogueModel): File {
        require(model.bundled) { "${model.id} is not bundled" }
        dir.mkdirs()
        val f = model.files.single()
        if (!verified(f)) {
            val part = part(f)
            val input = openBundled(f.path) ?: throw IOException("${f.path} is missing from the app")
            input.use { src -> part.outputStream().use { src.copyTo(it, 1 shl 16) } }
            if (!check(f, part)) throw IOException("the bundled ${f.path} is damaged")
        }
        return File(dir, f.path)
    }

    /** Deletes a downloaded model (files, partial files and markers). The bundled ones stay. */
    fun delete(model: CatalogueModel) {
        if (model.bundled) return
        for (f in model.files) {
            File(dir, f.path).delete()
            part(f).delete()
            marker(f).delete()
        }
    }

    companion object {
        fun sha256(file: File): String {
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
}
