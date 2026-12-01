package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** The speed check's rules against every case of speed_vectors.json; numbers within the contract's tolerance. */
class SpeedChooserTest {
    private val k = Fixtures.contract
    private val vectors = Fixtures.speedVectors

    private fun ladder(name: String) = vectors["ladders"][name].array.map {
        LadderModel(it["id"].string!!, it["rank"].int!!, it["family"].string!!, it["bytes"].long!!, it["bundled"].bool!!)
    }

    private fun result(model: String, v: Json) =
        SpeedResult(model, rtf = v["rtf"].double, rtfLive = v["rtf_live"].double, thermalEnd = v["thermal_end"].string,
                    error = v["error"].string)

    private fun json(c: SpeedChoice) = Json.obj(
        "after_model" to Json.of(c.afterModel), "slow" to Json.Bool(c.slow), "live_model" to Json.of(c.liveModel),
        "live_default" to Json.Bool(c.liveDefault), "hot" to Json.Bool(c.hot),
    )

    private fun json(step: WalkStep): Json = when (step) {
        is WalkStep.Measure -> Json.obj("measure" to Json.Str(step.model), "predicted" to step.predicted?.let { Json.Num(it) })
        is WalkStep.Skip -> Json.obj("skip" to Json.Str(step.model), "reason" to Json.Str(step.reason.id))
        is WalkStep.AskLive -> Json.obj("ask_live" to Json.Str(step.model))
        is WalkStep.Stop -> when (val s = step.stop) {
            WalkStop.Passed -> Json.obj("stop" to Json.Str("passed"))
            WalkStop.Declined -> Json.obj("stop" to Json.Str("declined"))
            WalkStop.LadderEnd -> Json.obj("stop" to Json.Str("ladder_end"))
            is WalkStop.Error -> Json.obj("stop" to Json.Str("error"), "model" to Json.Str(s.model))
            is WalkStop.Slow -> Json.obj("stop" to Json.Str("slow"), "model" to Json.Str(s.model))
            is WalkStop.Ram -> Json.obj("stop" to Json.Str("ram"), "model" to Json.Str(s.model))
            is WalkStop.Space -> Json.obj("stop" to Json.Str("space"), "model" to Json.Str(s.model))
            is WalkStop.Predicted ->
                Json.obj("stop" to Json.Str("predicted"), "model" to Json.Str(s.model), "predicted" to Json.Num(s.predicted))
        }
    }

    @Test
    fun theContractLoads() {
        assertEquals(30.0, k.clipS)
        assertEquals(1, k.warmupPasses)
        assertEquals(2, k.timedPasses)
        assertEquals(0.8, k.afterMax)
        assertEquals(0.5, k.liveMax)
        assertEquals(mapOf("tiny" to 1, "base" to 2, "small" to 3, "turbo" to 4), k.families)
        assertEquals(1e-9, k.tolerance)
        for (m in ladder("ios") + ladder("android")) assertEquals(k.families[m.family], m.rank, m.id)
    }

    @Test
    fun rtfOfThePasses() {
        val cases = vectors["rtf"].array
        assertEquals(3, cases.size)
        for (v in cases) {
            assertEquals(k.clipS, v["clip_s"].double)
            val (passes, rtf) = k.rtf(v["wall_s"].array.map { it.double!! })
            assertTrue(same(Json.Arr(passes.map { Json.Num(it) }), v["rtf_passes"], k.tolerance), v.write())
            assertTrue(same(Json.of(rtf), v["rtf"], k.tolerance), v.write())
        }
    }

    @Test
    fun choose() {
        val cases = vectors["choose"].array
        assertEquals(16, cases.size)
        for (v in cases) {
            val results = v["results"].array.map { result(it["model"].string!!, it) }
            assertEquals(v["choice"], json(k.choose(results, ladder(v["ladder"].string!!))), v["name"].string)
        }
    }

    @Test
    fun androidWalk() {
        val cases = vectors["android_walk"].array
        assertEquals(12, cases.size)
        for (v in cases) {
            val walk = AndroidWalk(ladder("android"), v["total_ram_bytes"].long!!, v["free_bytes"].long!!,
                                   v["on_disk"].strings.toSet(), k)
            val steps = ArrayList<Json>()
            for (n in 0 until 50) {
                val step = walk.next()
                steps.add(json(step))
                when (step) {
                    is WalkStep.Measure -> walk.record(result(step.model, v["measure"][step.model]))
                    is WalkStep.Stop -> break
                    else -> error("Android walks neither skip nor ask: $step")
                }
            }
            assertTrue(same(Json.Arr(steps), v["steps"], k.tolerance), "${v["name"].string}: ${Json.Arr(steps).write()} != ${v["steps"].write()}")
            assertEquals(v["choice"], json(walk.choice), v["name"].string)
            assertEquals(steps.last(), json(walk.next()), "a stopped walk stays stopped: ${v["name"].string}")
        }
    }

    @Test
    fun iPhoneWalk() {
        val cases = vectors["ios_walk"].array
        assertEquals(16, cases.size)
        for (v in cases) {
            val walk = IPhoneWalk(ladder("ios"), v["supported"].strings, v["available_bytes"].long!!, v["free_bytes"].long!!,
                                  v["on_disk"].strings.toSet(), k)
            val answers = ArrayDeque(v["answers"].array.map { it.bool!! })
            val steps = ArrayList<Json>()
            for (n in 0 until 50) {
                val step = walk.next()
                steps.add(json(step))
                when (step) {
                    is WalkStep.Measure -> walk.record(result(step.model, v["measure"][step.model]))
                    is WalkStep.AskLive -> walk.answer(answers.removeFirst())
                    is WalkStep.Skip -> continue
                    is WalkStep.Stop -> break
                }
            }
            assertTrue(same(Json.Arr(steps), v["steps"], k.tolerance), "${v["name"].string}: ${Json.Arr(steps).write()} != ${v["steps"].write()}")
            assertEquals(v["choice"], json(walk.choice), v["name"].string)
            assertTrue(answers.isEmpty(), v["name"].string)
            assertEquals(steps.last(), json(walk.next()), "a stopped walk stays stopped: ${v["name"].string}")
        }
    }

    @Test
    fun runningRtfOverJobs() {
        val cases = vectors["ema"].array
        assertEquals(4, cases.size)
        for (v in cases) {
            var value = v["start"].double
            val values = v["jobs"].array.map { job ->
                value = k.runningRtf(value, job["audio_s"].double!!, job["proc_s"].double!!)
                Json.of(value)
            }
            assertTrue(same(Json.Arr(values), v["values"], k.tolerance), "${v["name"].string}: $values")
        }
    }

    @Test
    fun stepDownOffer() {
        val cases = vectors["step_down"].array
        assertEquals(6, cases.size)
        for (v in cases) {
            val watch = StepDownWatch(k, v["smaller_exists"].bool!!)
            val offers = v["updates"].array.withIndex().filter { (_, u) -> watch.update(u[0].double!!, u[1].double!!) }.map { it.index }
            assertEquals(v["offer_at"].int, offers.firstOrNull(), v["name"].string)
            assertTrue(offers.size <= 1, "at most once per job: ${v["name"].string}")
        }
    }

    @Test
    fun liveBacklogText() {
        val cases = vectors["live_backlog"].array
        assertEquals(6, cases.size)
        for (v in cases) assertEquals(v["text"].string, k.liveBacklogText(v["backlog_s"].double!!), v.write())
    }

    @Test
    fun measureAgain() {
        fun key(v: Json) = if (v.isNull) null else SpeedKey.fromJson(v)
        val cases = vectors["remeasure"].array
        assertEquals(11, cases.size)
        for (v in cases) {
            val reasons = k.remeasureReasons(key(v["stored"]), key(v["current"])!!)
            assertEquals(v["reasons"].strings, reasons.map { it.id }, v["name"].string)
            assertEquals(v["remeasure"].bool, reasons.isNotEmpty(), v["name"].string)
        }
    }

    @Test
    fun thermalStates() {
        val cases = vectors["thermal"].array
        assertEquals(11, cases.size)
        for (v in cases) {
            val state = if (v["platform"].string == "android") k.androidThermalState(v["status"].int!!) else v["state"].string
            assertEquals(v["state"].string, state, v.write())
            assertEquals(v["hot"].bool, k.isHot(state), v.write())
        }
    }

    @Test
    fun theAndroidLadderIsTheCatalogue() {
        assertEquals(ladder("android"), ModelCatalogue.bundled().ladder)
    }

    @Test
    fun speedFileRoundTrip() {
        val file = SpeedFile(
            key = SpeedKey("Pixel 9", "16", "whisper.cpp 1.9.6", "5359861c739e955e79d9a303bcbc70fb988958b1",
                           SpeedKey.androidCompute(4, "android_armv8.2_2")),
            measuredAt = "2026-11-29T15:00:00+01:00", clip = "bundled", clipS = 30.0,
            results = listOf(
                SpeedResult("ggml-tiny-q5_1.bin", rtf = 0.2, rtfLive = 0.3, thermalEnd = "fair", loadS = 0.4, firstLoad = true,
                            rtfPasses = listOf(0.19, 0.2), thermalStart = "nominal", lowPower = false),
                SpeedResult("ggml-base-q5_1.bin", error = "Download damaged; try again"),
            ),
            choice = SpeedChoice(afterModel = "ggml-tiny-q5_1.bin", liveModel = "ggml-tiny-q5_1.bin", liveDefault = true),
            rtfJobs = mapOf("ggml-tiny-q5_1.bin" to 0.21),
        )
        val text = file.toJson().write()
        assertEquals(file, SpeedFile.parse(text))
        val raw = Json.parse(text)
        assertEquals("cpu:4t:android_armv8.2_2", raw["key"]["compute"].string)
        assertEquals(Json.Str("ggml-tiny-q5_1.bin"), raw["choice"]["after_model"])
        assertEquals(Json.Num(0.21), raw["rtf_jobs"]["ggml-tiny-q5_1.bin"])
        assertEquals(Json.Num(0.3), raw["results"][0]["rtf_live"])
        assertTrue(raw["results"][1]["rtf"].isNull)
        assertEquals("16.0", SpeedContract.majorMinor("16"))
        assertEquals("26.1", SpeedContract.majorMinor("26.1.2"))
    }
}
