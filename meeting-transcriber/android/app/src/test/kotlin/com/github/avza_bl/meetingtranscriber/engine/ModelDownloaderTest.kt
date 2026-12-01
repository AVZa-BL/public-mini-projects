package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.CatalogueFile
import com.github.avza_bl.meetingtranscriber.core.CatalogueModel
import com.github.avza_bl.meetingtranscriber.core.FileCheck
import com.github.avza_bl.meetingtranscriber.core.ModelCatalogue
import com.sun.net.httpserver.HttpServer
import java.io.File
import java.net.InetSocketAddress
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** The download plan and the resumable, checked download against a local server. */
class ModelDownloaderTest {
    private val body = ByteArray(300_000) { (it * 31 % 251).toByte() }
    private val sha = MessageDigest.getInstance("SHA-256").digest(body).joinToString("") { "%02x".format(it) }
    private lateinit var server: HttpServer
    private val ranges = CopyOnWriteArrayList<String?>()
    private var honourRange = true
    private var serve: ByteArray = body
    private lateinit var dir: File
    private lateinit var catalogue: ModelCatalogue

    @Before
    fun start() {
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { ex ->
            val range = ex.requestHeaders.getFirst("Range")
            ranges.add(range)
            if (ex.requestURI.path.endsWith("/moved")) {
                ex.responseHeaders.add("Location", "/repo/resolve/rev/ggml-test.bin")
                ex.sendResponseHeaders(302, -1)
                ex.close()
                return@createContext
            }
            val from = if (honourRange && range != null) range.removePrefix("bytes=").removeSuffix("-").toInt() else 0
            if (from >= serve.size) {
                ex.sendResponseHeaders(416, -1)
            } else {
                ex.sendResponseHeaders(if (from > 0) 206 else 200, (serve.size - from).toLong())
                ex.responseBody.use { it.write(serve, from, serve.size - from) }
            }
            ex.close()
        }
        server.start()
        dir = Shared.temp()
        catalogue = catalogueFor("http://127.0.0.1:${server.address.port}/{repo}/resolve/{revision}/{path}")
    }

    @After
    fun stop() = server.stop(0)

    private fun catalogueFor(url: String): ModelCatalogue {
        val f = CatalogueFile("ggml-test.bin", body.size.toLong(), sha)
        val tiny = CatalogueModel("ggml-tiny.bin", 1, "tiny", 10, "Tiny", true, listOf(CatalogueFile("ggml-tiny.bin", 10, "0".repeat(64))))
        val vad = CatalogueModel("vad.bin", 0, "vad", 10, "VAD", true, listOf(CatalogueFile("vad.bin", 10, "1".repeat(64))))
        return ModelCatalogue(1, "repo", "rev", url, listOf(tiny, CatalogueModel("ggml-test.bin", 2, "base", body.size.toLong(), "Test", false, listOf(f))), vad)
    }

    private fun downloader(network: Boolean = true, free: Long = Long.MAX_VALUE) =
        ModelDownloader(ModelFiles(dir, catalogue) { null }, { network }, { free })

    private val model get() = catalogue.model("ggml-test.bin")!!

    @Test
    fun aFreshDownloadIsCheckedAndInstalled() {
        val files = ModelFiles(dir, catalogue) { null }
        assertEquals(listOf(FileCheck.Download(model.files[0], 0)), catalogue.plan(model, files.sizes(model), files.verifiedPaths(model)))
        val seen = ArrayList<Long>()
        downloader().install(model) { have, _ -> seen.add(have) }
        assertTrue(files.isInstalled(model))
        assertEquals(body.size.toLong(), seen.last())
        assertEquals(listOf<String?>(null), ranges)
        assertTrue(catalogue.plan(model, files.sizes(model), files.verifiedPaths(model)).isEmpty())
    }

    @Test
    fun aPartFileIsContinuedWithARangeRequest() {
        File(dir, "ggml-test.bin.part").writeBytes(body.copyOf(120_000))
        downloader().install(model)
        assertEquals(listOf<String?>("bytes=120000-"), ranges)
        assertTrue(ModelFiles(dir, catalogue) { null }.isInstalled(model))
        assertFalse(File(dir, "ggml-test.bin.part").exists())
    }

    @Test
    fun aServerThatIgnoresTheRangeStartsOver() {
        honourRange = false
        File(dir, "ggml-test.bin.part").writeBytes(ByteArray(50_000))
        downloader().install(model)
        assertTrue(ModelFiles(dir, catalogue) { null }.isInstalled(model))
    }

    @Test
    fun aDamagedDownloadIsDeleted() {
        serve = body.copyOf().also { it[1000] = (it[1000] + 1).toByte() }
        val e = assertThrows(DownloadException::class.java) { downloader().install(model) }
        assertEquals(DownloadException.Kind.DAMAGED, e.kind)
        assertEquals("Download damaged; try again", e.message)
        assertFalse(File(dir, "ggml-test.bin.part").exists())
        assertFalse(File(dir, "ggml-test.bin").exists())
    }

    @Test
    fun aFullFileWithAWrongHashIsFoundAtTheCheck() {
        File(dir, "ggml-test.bin").writeBytes(ByteArray(body.size))
        val files = ModelFiles(dir, catalogue) { null }
        assertEquals(listOf(FileCheck.Verify(model.files[0])), catalogue.plan(model, files.sizes(model), files.verifiedPaths(model)))
        assertThrows(DownloadException::class.java) { downloader().install(model) }
        assertFalse(File(dir, "ggml-test.bin").exists())
        downloader().install(model)                             // the next try downloads it
        assertTrue(files.isInstalled(model))
    }

    @Test
    fun withoutWiFiNothingIsFetched() {
        val e = assertThrows(DownloadException::class.java) { downloader(network = false).install(model) }
        assertEquals(DownloadException.Kind.WIFI, e.kind)
        assertTrue(ranges.isEmpty())
    }

    @Test
    fun withoutSpaceForTheRestPlusTenPercentNothingIsFetched() {
        val e = assertThrows(DownloadException::class.java) { downloader(free = body.size.toLong()).install(model) }
        assertEquals(DownloadException.Kind.SPACE, e.kind)
        downloader(free = (body.size * 1.1).toLong() + 1).install(model)
    }

    @Test
    fun redirectsAreFollowedWithTheRange() {
        catalogue = catalogueFor("http://127.0.0.1:${server.address.port}/{repo}/{revision}/{path}/moved")
        File(dir, "ggml-test.bin.part").writeBytes(body.copyOf(1000))
        downloader().install(model)
        assertEquals(listOf<String?>("bytes=1000-", "bytes=1000-"), ranges)
        assertTrue(ModelFiles(dir, catalogue) { null }.isInstalled(model))
    }

    @Test
    fun theBundledModelIsCopiedOutOnceAndChecked() {
        val data = ByteArray(10) { it.toByte() }
        val digest = MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
        val tiny = CatalogueModel("ggml-tiny.bin", 1, "tiny", 10, "Tiny", true, listOf(CatalogueFile("ggml-tiny.bin", 10, digest)))
        val c = ModelCatalogue(1, "repo", "rev", catalogue.url, listOf(tiny), catalogue.vad)
        var opened = 0
        val files = ModelFiles(dir, c) { opened++; data.inputStream() }
        val f = files.ensureBundled(tiny)
        files.ensureBundled(tiny)
        assertEquals(1, opened)
        assertTrue(f.readBytes().contentEquals(data))
        assertTrue(files.isInstalled(tiny))
    }
}
