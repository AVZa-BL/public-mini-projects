package com.github.avza_bl.meetingtranscriber.core

import java.io.File
import java.nio.file.Files
import org.junit.jupiter.api.Assertions.assertEquals

/** The files the tests read: meeting-transcriber/shared, found through the system property the build sets
 *  (core/build.gradle.kts), and the app's build file (mt.app.build). */
object Fixtures {
    val shared = File(System.getProperty("mt.shared") ?: error("system property mt.shared is not set"))
    val appBuildFile = File(System.getProperty("mt.app.build") ?: error("system property mt.app.build is not set"))

    fun file(name: String) = File(shared, name)

    fun load(name: String): Json = Json.parse(file(name).readText(Charsets.UTF_8))

    val core: Json by lazy { load("core_vectors.json") }
    val madeUpVectors: Json by lazy { load("made_up_vectors.json") }
    val speedVectors: Json by lazy { load("speed_vectors.json") }

    /** The filter as the unit tests run it: on this JVM, with the JVM's flags. */
    val rules: MadeUpRules by lazy { MadeUpRules.read(file("made_up.json"), RegexEngine.JVM) }
    val contract: SpeedContract by lazy { SpeedContract.read(file("speed_contract.json")) }

    fun temporaryFolder(): File = Files.createTempDirectory("mt-core-test").toFile().also { it.deleteOnExit() }
}

/** The dict mt.py has for a line: the keys it sets, the engine's values as _lp, _temp, _cr. */
fun pyDict(line: TranscriptLine): Json {
    line.note?.let { return Json.obj("t" to Json.of(line.t), "note" to Json.Str(it)) }
    return Json.obj(
        "t" to Json.of(line.t), "lang" to Json.of(line.lang), "conf" to Json.Num(line.conf), "text" to Json.of(line.text),
        "end" to line.end?.let { Json.Num(it) }, "guess" to if (line.guess) Json.Bool(true) else null,
        "speaker" to line.speaker?.let(Json::Str), "made_up" to line.madeUp?.let(Json::Str),
        "_lp" to line.logprob?.let { Json.Num(it) }, "_temp" to line.temperature?.let { Json.Num(it) },
        "_cr" to line.compression?.let { Json.Num(it) },
        "doubt" to if (line.doubt.isNotEmpty()) Json.of(line.doubt) else null,
        "doubtful" to if (line.doubtful) Json.Bool(true) else null,
    )
}

/** A line from a vector's dict (the keys of mt.py's lines). */
fun lineFrom(v: Json): TranscriptLine {
    v["note"].string?.let { return TranscriptLine.note(it, v["t"].double) }
    return TranscriptLine(
        t = v["t"].double, end = v["end"].double, lang = v["lang"].string, conf = v["conf"].double ?: 1.0,
        text = v["text"].string ?: "", guess = v["guess"].bool ?: false, speaker = v["speaker"].string,
        madeUp = v["made_up"].string, logprob = v["_lp"].double, temperature = v["_temp"].double,
        compression = v["_cr"].double, doubt = v["doubt"].strings, doubtful = v["doubtful"].bool ?: false,
    )
}

fun probabilities(v: Json): List<LanguageProbability> = v.array.map { LanguageProbability(it[0].string!!, it[1].double!!) }

/** Equal, numbers within [tolerance] (the speed check's comparison). */
fun same(a: Json, b: Json, tolerance: Double): Boolean = when {
    a is Json.Num && b is Json.Num -> Math.abs(a.value - b.value) <= tolerance
    a is Json.Arr && b is Json.Arr -> a.items.size == b.items.size && a.items.indices.all { same(a.items[it], b.items[it], tolerance) }
    a is Json.Obj && b is Json.Obj ->
        a.fields.keys == b.fields.keys && a.fields.all { (k, v) -> same(v, b.fields.getValue(k), tolerance) }
    else -> a == b
}

/** Fails with every difference listed, so one run shows them all. */
fun assertNoFailures(failures: List<String>) {
    assertEquals(emptyList<String>(), failures, "${failures.size} differences:\n" + failures.take(40).joinToString("\n"))
}
