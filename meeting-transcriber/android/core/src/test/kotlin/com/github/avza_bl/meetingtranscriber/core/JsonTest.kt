package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Test

/** The core's own JSON reader and writer. */
class JsonTest {
    @Test
    fun readsWhatPythonWrites() {
        val v = Json.parse("""{"a": [1, 2.5, -0.0, 1e-5, 12345678901], "s": "\u00e9\ud83d\ude00\n\"\\/", "n": null, "b": true, "a": 3}""")
        assertEquals(Json.Num(3.0), v["a"])                               // a key given twice keeps its last value
        assertEquals("é\uD83D\uDE00\n\"\\/", v["s"].string)
        assertEquals(Json.Null, v["n"])
        assertEquals(true, v["b"].bool)
        assertEquals(listOf("a", "s", "n", "b"), v.obj.keys.toList())
        val list = Json.parse("[1, 2.5, 12345678901, 1E+2]").array
        assertEquals(listOf(1L, null, 12345678901L, 100L), list.map { it.long })
        assertEquals(Json.Num(1.0), Json.Num(1.0, 1))                     // 1 == 1.0, as in Python
    }

    @Test
    fun writesWhatItReads() {
        val v = Json.obj(
            "text" to Json.Str("Хорошо, \"да\"\t\u0001 谢谢 \uD83D\uDE00"), "t" to Json.Num(4.12), "limit" to Json.Num(14400.0),
            "bytes" to Json.of(574041195L), "none" to Json.Null, "list" to Json.of(listOf("en", "ru")), "small" to Json.Num(1e-5),
        )
        val text = v.write()
        assertEquals(
            """{"text":"Хорошо, \"да\"\t\u0001 谢谢 ${"\uD83D\uDE00"}","t":4.12,"limit":14400.0,"bytes":574041195,"none":null,""" +
                """"list":["en","ru"],"small":1.0E-5}""",
            text,
        )
        assertEquals(v, Json.parse(text))
        assertEquals("\"\\ud800x\"", Json.Str("\uD800x").write())          // a lone surrogate stays an escape
    }

    @Test
    fun refusesWhatIsNotJson() {
        for (bad in listOf("", "{", "[1,]", "{\"a\" 1}", "01", "1.", "NaN", "\"a\u0001\"", "[1] 2", "tru", "\"\\x\"")) {
            assertThrows(JsonException::class.java, { Json.parse(bad) }, bad)
        }
        assertThrows(IllegalArgumentException::class.java) { Json.Num(Double.NaN).write() }
    }
}
