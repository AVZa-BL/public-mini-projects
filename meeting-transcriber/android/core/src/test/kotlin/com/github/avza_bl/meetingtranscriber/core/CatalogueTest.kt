package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** model_catalogue.json: its shape, its sums and hashes, the pinned revisions, the download plan, and that it agrees
 *  with the models app/build.gradle.kts bundles. */
class CatalogueTest {
    private val catalogue = ModelCatalogue.bundled()

    @Test
    fun itParsesAndHoldsTheLadderSmallestFirst() {
        val c = catalogue
        assertEquals(1, c.schema)
        assertEquals("ggerganov/whisper.cpp", c.repo)
        assertEquals("5359861c739e955e79d9a303bcbc70fb988958b1", c.revision)
        assertEquals(listOf("ggml-tiny-q5_1.bin", "ggml-base-q5_1.bin", "ggml-small-q5_1.bin", "ggml-large-v3-turbo-q5_0.bin"),
                     c.models.map { it.id })
        assertEquals(listOf(1, 2, 3, 4), c.models.map { it.rank })
        assertEquals(listOf("tiny", "base", "small", "turbo"), c.models.map { it.family })
        assertEquals(listOf(true, false, false, false), c.models.map { it.bundled })
        assertEquals(listOf("Tiny, 32 MB", "Base, 60 MB", "Small, 190 MB", "Large (turbo), 574 MB"), c.models.map { it.label })
        assertEquals("ggml-tiny-q5_1.bin", c.bundledModel?.id)
        assertEquals("ggml-silero-v6.2.0.bin", c.vad.id)
        assertTrue(c.vad.bundled)
    }

    @Test
    fun theFilesAreTheSpecsTable() {
        // Size and sha256 of each file at the pinned revision: the Hugging Face API (tree and paths-info, lfs.oid) and
        // the x-linked-etag of the download URL, fetched 2026-11-29.
        val want = mapOf(
            "ggml-tiny-q5_1.bin" to (32_152_673L to "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7"),
            "ggml-base-q5_1.bin" to (59_707_625L to "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"),
            "ggml-small-q5_1.bin" to (190_085_487L to "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"),
            "ggml-large-v3-turbo-q5_0.bin" to (574_041_195L to "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"),
            "ggml-silero-v6.2.0.bin" to (885_098L to "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"),
        )
        for ((id, sizeAndHash) in want) {
            val m = catalogue.model(id)!!
            assertEquals(1, m.files.size, id)
            assertEquals(id, m.files[0].path)
            assertEquals(sizeAndHash.first, m.files[0].size, id)
            assertEquals(sizeAndHash.first, m.bytes, id)
            assertEquals(sizeAndHash.second, m.files[0].sha256, id)
        }
    }

    @Test
    fun downloadsComeFromThePinnedRevisions() {
        val base = catalogue.model("ggml-base-q5_1.bin")!!
        assertEquals("https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base-q5_1.bin",
                     catalogue.downloadUrl(base, base.files[0]))
        val vad = catalogue.vad
        assertEquals("https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v6.2.0.bin",
                     catalogue.downloadUrl(vad, vad.files[0]))
    }

    @Test
    fun theBundledFilesAreTheAppsPins() {
        // app/build.gradle.kts: "repo|revision|file|bytes|sha256", a string literal possibly split with "+".
        val build = Fixtures.appBuildFile.readText(Charsets.UTF_8).replace(Regex("\"\\s*\\+\\s*\""), "")
        for (m in listOf(catalogue.bundledModel!!, catalogue.vad)) {
            val f = m.files.single()
            val pin = "${m.repo ?: catalogue.repo}|${m.revision ?: catalogue.revision}|${f.path}|${f.size}|${f.sha256}"
            assertTrue(build.contains("\"$pin\""), "app/build.gradle.kts does not bundle $pin")
        }
    }

    @Test
    fun thePlanSaysWhatIsLeft() {
        val base = catalogue.model("ggml-base-q5_1.bin")!!
        val f = base.files[0]
        assertEquals(listOf(FileCheck.Download(f, 0)), catalogue.plan(base, emptyMap(), emptySet()))
        assertEquals(base.bytes, catalogue.remainingBytes(base, emptyMap()))
        assertEquals(listOf(FileCheck.Download(f, 1000)), catalogue.plan(base, mapOf(f.path to 1000L), emptySet()))
        assertEquals(base.bytes - 1000, catalogue.remainingBytes(base, mapOf(f.path to 1000L)))
        assertEquals(listOf(FileCheck.Verify(f)), catalogue.plan(base, mapOf(f.path to f.size), emptySet()))
        assertEquals(emptyList<FileCheck>(), catalogue.plan(base, mapOf(f.path to f.size), setOf(f.path)))
        assertEquals(0, catalogue.remainingBytes(base, mapOf(f.path to f.size)))
        assertEquals(listOf(FileCheck.Replace(f)), catalogue.plan(base, mapOf(f.path to f.size + 1), setOf(f.path)))
        assertEquals(f.size, catalogue.remainingBytes(base, mapOf(f.path to f.size + 1)))
        assertTrue(f.matches(f.size, f.sha256.uppercase()))
        assertFalse(f.matches(f.size - 1, f.sha256))
    }

    @Test
    fun aBrokenCatalogueIsRefused() {
        val text = ModelCatalogue::class.java.getResourceAsStream(ModelCatalogue.RESOURCE)!!.use { it.readBytes().toString(Charsets.UTF_8) }
        assertEquals(catalogue, ModelCatalogue.parse(text))
        val sizes = assertThrows(CatalogueException::class.java) {
            ModelCatalogue.parse(text.replace("\"bytes\": 59707625", "\"bytes\": 59707626"))
        }
        assertTrue(sizes.message!!.startsWith("ggml-base-q5_1.bin:"), sizes.message)
        assertThrows(CatalogueException::class.java) { ModelCatalogue.parse(text.replace("\"rank\": 2", "\"rank\": 1")) }
        assertThrows(CatalogueException::class.java) {
            ModelCatalogue.parse(text.replace("422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898", "422F"))
        }
        assertThrows(CatalogueException::class.java) { ModelCatalogue.parse(text.replace("\"schema\": 1", "\"schema\": 2")) }
    }
}
