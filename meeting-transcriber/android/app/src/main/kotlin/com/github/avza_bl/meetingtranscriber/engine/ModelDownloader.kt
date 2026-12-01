package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.CatalogueModel
import com.github.avza_bl.meetingtranscriber.core.FileCheck
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.URI

/** Why a download did not finish. [message] is what the screen shows. */
class DownloadException(message: String, val kind: Kind) : IOException(message) {
    enum class Kind { WIFI, SPACE, DAMAGED, HTTP, CANCELLED }
}

/**
 * Downloads a model from its pinned Hugging Face revision (spec section 9): a Range request continues a `.part` file
 * that was cut short, the file counts as installed only when its size and sha256 are right (a wrong file is deleted:
 * "Download damaged; try again"), Wi-Fi only unless the user allows mobile data, and only when there is space for what
 * is left plus 10 %.
 */
class ModelDownloader(
    private val files: ModelFiles,
    /** Whether the current network may be used: unmetered, or the user allowed mobile data. */
    private val networkAllowed: () -> Boolean,
    private val freeBytes: () -> Long,
    private val spaceFactor: Double = 1.1,
    private val open: (String) -> HttpURLConnection = { URI(it).toURL().openConnection() as HttpURLConnection },
) {
    /** Makes the model installed; [progress] gets (bytes on disk, model bytes). */
    fun install(model: CatalogueModel, cancel: Cancel = Cancel(), progress: (Long, Long) -> Unit = { _, _ -> }) {
        if (model.bundled) {
            files.ensureBundled(model)
            return
        }
        files.dir.mkdirs()
        var attempts = 0
        while (true) {
            val plan = files.catalogue.plan(model, files.sizes(model), files.verifiedPaths(model))
            if (plan.isEmpty()) return
            if (++attempts > 3) throw DownloadException("Download damaged; try again", DownloadException.Kind.DAMAGED)
            val remaining = files.catalogue.remainingBytes(model, files.sizes(model))
            if (remaining > 0 && freeBytes() < remaining * spaceFactor) {
                throw DownloadException("Not enough space: ${mb((remaining * spaceFactor).toLong())} MB needed",
                                        DownloadException.Kind.SPACE)
            }
            for (step in plan) {
                cancel.check()
                when (step) {
                    is FileCheck.Replace -> {
                        File(files.dir, step.file.path).delete()
                        files.part(step.file).delete()
                    }
                    is FileCheck.Verify -> {
                        val done = File(files.dir, step.file.path)
                        val candidate = if (done.isFile) done else files.part(step.file)
                        if (!files.check(step.file, candidate)) {
                            throw DownloadException("Download damaged; try again", DownloadException.Kind.DAMAGED)
                        }
                    }
                    is FileCheck.Download -> {
                        File(files.dir, step.file.path).takeIf { it.isFile }?.delete()   // a short finished file: start over
                        fetch(model, step.file, cancel) { have -> progress(have, model.bytes) }
                        if (!files.check(step.file, files.part(step.file))) {
                            throw DownloadException("Download damaged; try again", DownloadException.Kind.DAMAGED)
                        }
                    }
                }
            }
        }
    }

    private fun fetch(model: CatalogueModel, file: com.github.avza_bl.meetingtranscriber.core.CatalogueFile, cancel: Cancel,
                      progress: (Long) -> Unit) {
        if (!networkAllowed()) {
            throw DownloadException("Connect to Wi-Fi to download, or allow mobile data in Settings", DownloadException.Kind.WIFI)
        }
        val part = files.part(file)
        var have = if (part.isFile) part.length() else 0L
        if (have > file.size) {
            part.delete()
            have = 0
        }
        if (have == file.size) return
        val conn = connect(files.catalogue.downloadUrl(model, file), have)
        try {
            val code = conn.responseCode
            when {
                code == 416 && have > 0 -> return                       // nothing left to fetch: check what is there
                code == 206 -> {}
                code == 200 -> have = 0                                // the server sent the whole file
                else -> throw DownloadException("Download failed: HTTP $code", DownloadException.Kind.HTTP)
            }
            RandomAccessFile(part, "rw").use { out ->
                out.setLength(have)
                out.seek(have)
                conn.inputStream.use { input ->
                    val buffer = ByteArray(1 shl 16)
                    var sinceCheck = 0L
                    var sinceReport = 0L
                    while (true) {
                        if (cancel.cancelled) throw DownloadException("Download stopped", DownloadException.Kind.CANCELLED)
                        val n = input.read(buffer)
                        if (n < 0) break
                        if (have + n > file.size) throw DownloadException("Download damaged; try again", DownloadException.Kind.DAMAGED)
                        out.write(buffer, 0, n)
                        have += n
                        sinceCheck += n
                        sinceReport += n
                        if (sinceReport >= 256 * 1024) {
                            progress(have)
                            sinceReport = 0
                        }
                        if (sinceCheck >= 8L * 1024 * 1024) {
                            sinceCheck = 0
                            if (!networkAllowed()) {
                                throw DownloadException("Connect to Wi-Fi to go on, or allow mobile data in Settings",
                                                        DownloadException.Kind.WIFI)
                            }
                        }
                    }
                }
            }
            progress(have)
        } finally {
            conn.disconnect()
        }
    }

    /** The request, with the redirects followed by hand so that the Range header goes with each. */
    private fun connect(url: String, have: Long): HttpURLConnection {
        var target = url
        repeat(6) {
            val conn = open(target)
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 30_000
            conn.readTimeout = 60_000
            conn.setRequestProperty("User-Agent", "MeetingTranscriber-Android")
            if (have > 0) conn.setRequestProperty("Range", "bytes=$have-")
            val code = conn.responseCode
            if (code in listOf(301, 302, 303, 307, 308)) {
                val location = conn.getHeaderField("Location")
                conn.disconnect()
                if (location.isNullOrEmpty()) throw DownloadException("Download failed: HTTP $code", DownloadException.Kind.HTTP)
                target = URI(target).resolve(location).toString()
                return@repeat
            }
            return conn
        }
        throw DownloadException("Download failed: too many redirects", DownloadException.Kind.HTTP)
    }

    companion object {
        fun mb(bytes: Long): Long = (bytes + 500_000) / 1_000_000
    }
}
