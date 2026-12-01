package com.github.avza_bl.meetingtranscriber.core

// A small JSON reader and writer (RFC 8259), so the core needs no library: the shared files, model_catalogue.json,
// transcript.json, phone.json, the checkpoint files and speed.json. Objects keep the order of their keys; a key given
// twice keeps its first place and its last value, as Python's json does.

/** Any JSON value. Numbers compare by value: 1 and 1.0 are equal, as in Python. */
sealed interface Json {
    data object Null : Json

    data class Bool(val value: Boolean) : Json

    /** A number; [whole] is set when it was written as a whole number that fits a Long. */
    class Num(val value: Double, val whole: Long? = null) : Json {
        override fun equals(other: Any?) = other is Num && other.value == value
        override fun hashCode() = if (value == 0.0) 0 else value.hashCode()
        override fun toString() = whole?.toString() ?: value.toString()
    }

    data class Str(val value: String) : Json

    data class Arr(val items: List<Json>) : Json

    data class Obj(val fields: Map<String, Json>) : Json

    operator fun get(key: String): Json = (this as? Obj)?.fields?.get(key) ?: Null

    operator fun get(index: Int): Json = (this as? Arr)?.items?.getOrNull(index) ?: Null

    val isNull: Boolean get() = this is Null
    val string: String? get() = (this as? Str)?.value
    val double: Double? get() = (this as? Num)?.value
    val bool: Boolean? get() = (this as? Bool)?.value
    val long: Long? get() = (this as? Num)?.let { it.whole ?: it.value.takeIf { v -> v == Math.rint(v) && Math.abs(v) < 9.0e15 }?.toLong() }
    val int: Int? get() = long?.takeIf { it in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt()
    val array: List<Json> get() = (this as? Arr)?.items ?: emptyList()
    val obj: Map<String, Json> get() = (this as? Obj)?.fields ?: emptyMap()
    val strings: List<String> get() = array.mapNotNull { it.string }

    /** The value written as compact JSON: UTF-8 text as it is (no \u escapes but for control characters). */
    fun write(): String = StringBuilder().also { JsonWriter.write(this, it) }.toString()

    companion object {
        fun parse(text: String): Json = JsonParser(text).parseAll()

        fun of(value: String?): Json = value?.let(::Str) ?: Null

        fun of(value: Double?): Json = value?.let { Num(it) } ?: Null

        fun of(value: Long?): Json = value?.let { Num(it.toDouble(), it) } ?: Null

        fun of(value: Int?): Json = of(value?.toLong())

        fun of(value: Boolean?): Json = value?.let(::Bool) ?: Null

        fun of(values: List<String>): Json = Arr(values.map(::Str))

        /** An object of these fields in this order; a field whose value is Kotlin null is left out. */
        fun obj(vararg fields: Pair<String, Json?>): Json = Obj(linkedMapOf<String, Json>().apply {
            for ((k, v) in fields) if (v != null) put(k, v)
        })
    }
}

class JsonException(message: String) : IllegalArgumentException(message)

private class JsonParser(private val s: String) {
    private var i = 0

    fun parseAll(): Json {
        space()
        val v = value()
        space()
        if (i != s.length) fail("text after the value")
        return v
    }

    private fun fail(what: String): Nothing = throw JsonException("JSON: $what at offset $i")

    private fun space() {
        while (i < s.length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) i++
    }

    private fun value(): Json {
        if (i >= s.length) fail("end of text")
        return when (s[i]) {
            '{' -> obj()
            '[' -> arr()
            '"' -> Json.Str(str())
            't' -> literal("true", Json.Bool(true))
            'f' -> literal("false", Json.Bool(false))
            'n' -> literal("null", Json.Null)
            else -> num()
        }
    }

    private fun literal(word: String, v: Json): Json {
        if (!s.startsWith(word, i)) fail("unknown word")
        i += word.length
        return v
    }

    private fun obj(): Json {
        i++
        val fields = linkedMapOf<String, Json>()
        space()
        if (i < s.length && s[i] == '}') {
            i++
            return Json.Obj(fields)
        }
        while (true) {
            space()
            if (i >= s.length || s[i] != '"') fail("a key expected")
            val key = str()
            space()
            if (i >= s.length || s[i] != ':') fail("':' expected")
            i++
            space()
            fields[key] = value()                       // a key given again keeps its place, as in Python
            space()
            if (i >= s.length) fail("end of text in an object")
            when (s[i++]) {
                ',' -> continue
                '}' -> return Json.Obj(fields)
                else -> {
                    i--
                    fail("',' or '}' expected")
                }
            }
        }
    }

    private fun arr(): Json {
        i++
        val items = ArrayList<Json>()
        space()
        if (i < s.length && s[i] == ']') {
            i++
            return Json.Arr(items)
        }
        while (true) {
            space()
            items.add(value())
            space()
            if (i >= s.length) fail("end of text in an array")
            when (s[i++]) {
                ',' -> continue
                ']' -> return Json.Arr(items)
                else -> {
                    i--
                    fail("',' or ']' expected")
                }
            }
        }
    }

    private fun str(): String {
        i++
        val out = StringBuilder()
        while (true) {
            if (i >= s.length) fail("end of text in a string")
            val c = s[i++]
            when {
                c == '"' -> return out.toString()
                c == '\\' -> {
                    if (i >= s.length) fail("end of text in an escape")
                    when (val e = s[i++]) {
                        '"' -> out.append('"')
                        '\\' -> out.append('\\')
                        '/' -> out.append('/')
                        'b' -> out.append('\b')
                        'f' -> out.append('\u000C')
                        'n' -> out.append('\n')
                        'r' -> out.append('\r')
                        't' -> out.append('\t')
                        'u' -> {
                            if (i + 4 > s.length) fail("short \\u escape")
                            val hex = s.substring(i, i + 4)
                            if (!hex.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) fail("bad \\u escape")
                            out.append(hex.toInt(16).toChar())
                            i += 4
                        }
                        else -> {
                            i--
                            fail("unknown escape \\$e")
                        }
                    }
                }
                c < ' ' -> {
                    i--
                    fail("a control character in a string")
                }
                else -> out.append(c)
            }
        }
    }

    private fun num(): Json {
        val start = i
        if (i < s.length && s[i] == '-') i++
        if (i >= s.length || s[i] !in '0'..'9') fail("a value expected")
        if (s[i] == '0') i++ else while (i < s.length && s[i] in '0'..'9') i++
        var whole = true
        if (i < s.length && s[i] == '.') {
            whole = false
            i++
            if (i >= s.length || s[i] !in '0'..'9') fail("digits expected after '.'")
            while (i < s.length && s[i] in '0'..'9') i++
        }
        if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
            whole = false
            i++
            if (i < s.length && (s[i] == '+' || s[i] == '-')) i++
            if (i >= s.length || s[i] !in '0'..'9') fail("digits expected in the exponent")
            while (i < s.length && s[i] in '0'..'9') i++
        }
        val text = s.substring(start, i)
        val long = if (whole) text.toLongOrNull() else null
        return if (long != null) Json.Num(long.toDouble(), long) else Json.Num(text.toDouble())
    }
}

private object JsonWriter {
    fun write(v: Json, out: StringBuilder) {
        when (v) {
            is Json.Null -> out.append("null")
            is Json.Bool -> out.append(if (v.value) "true" else "false")
            is Json.Num -> {
                val whole = v.whole
                if (whole != null) {
                    out.append(whole)
                } else {
                    require(v.value.isFinite()) { "JSON has no NaN or infinity: ${v.value}" }
                    out.append(v.value.toString())          // the shortest text that reads back as the same double
                }
            }
            is Json.Str -> string(v.value, out)
            is Json.Arr -> {
                out.append('[')
                v.items.forEachIndexed { k, item ->
                    if (k > 0) out.append(',')
                    write(item, out)
                }
                out.append(']')
            }
            is Json.Obj -> {
                out.append('{')
                var first = true
                for ((key, item) in v.fields) {
                    if (!first) out.append(',')
                    first = false
                    string(key, out)
                    out.append(':')
                    write(item, out)
                }
                out.append('}')
            }
        }
    }

    private fun string(s: String, out: StringBuilder) {
        out.append('"')
        var k = 0
        while (k < s.length) {
            val c = s[k]
            when {
                c == '"' -> out.append("\\\"")
                c == '\\' -> out.append("\\\\")
                c == '\n' -> out.append("\\n")
                c == '\r' -> out.append("\\r")
                c == '\t' -> out.append("\\t")
                c == '\b' -> out.append("\\b")
                c == '\u000C' -> out.append("\\f")
                c < ' ' -> unicodeEscape(c, out)
                // A lone surrogate cannot be written as UTF-8: kept as an escape, as Python's json writes it.
                c.isHighSurrogate() && k + 1 < s.length && s[k + 1].isLowSurrogate() -> {
                    out.append(c).append(s[k + 1])
                    k++
                }
                c.isSurrogate() -> unicodeEscape(c, out)
                else -> out.append(c)
            }
            k++
        }
        out.append('"')
    }

    private fun unicodeEscape(c: Char, out: StringBuilder) {
        out.append("\\u")
        for (shift in intArrayOf(12, 8, 4, 0)) out.append("0123456789abcdef"[(c.code shr shift) and 0xF])
    }
}
