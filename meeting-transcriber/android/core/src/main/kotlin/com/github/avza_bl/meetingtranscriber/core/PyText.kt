package com.github.avza_bl.meetingtranscriber.core

import java.math.BigDecimal
import java.math.RoundingMode

/**
 * Python's own definitions where Java's differ: white space (str.isspace and re's \s), word characters (re's \w),
 * decimal digits (re's \d), strip, splitlines, and round() and int() on floats. Text is handled as code points, as
 * Python does; a Kotlin String is UTF-16.
 */
object PyText {
    /** str.isspace and re's \s for str patterns (the same set in CPython 3.13). */
    fun isSpace(cp: Int): Boolean = when (cp) {
        in 0x09..0x0D, in 0x1C..0x20, 0x85, 0xA0, 0x1680, in 0x2000..0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 -> true
        else -> false
    }

    /** re's \w for str patterns: str.isalnum() (a letter, L*, or a character with a numeric value) or "_". */
    fun isWord(cp: Int): Boolean {
        if (cp == '_'.code) return true
        return when (Character.getType(cp).toByte()) {
            Character.UPPERCASE_LETTER, Character.LOWERCASE_LETTER, Character.TITLECASE_LETTER,
            Character.MODIFIER_LETTER, Character.OTHER_LETTER -> true
            else -> Character.getNumericValue(cp) != -1
        }
    }

    /** re's \d: a decimal digit (Nd) and its value, or null. */
    fun digit(cp: Int): Int? =
        if (Character.getType(cp).toByte() == Character.DECIMAL_DIGIT_NUMBER) Character.digit(cp, 10).takeIf { it >= 0 } else null

    fun codePoints(text: String): IntArray = text.codePoints().toArray()

    fun string(cps: IntArray, from: Int = 0, to: Int = cps.size): String {
        val out = StringBuilder(to - from)
        for (k in from until to) out.appendCodePoint(cps[k])
        return out.toString()
    }

    /** The bounds of cps[from, to) without the code points `drop` takes at both ends. */
    inline fun trim(cps: IntArray, from: Int, to: Int, drop: (Int) -> Boolean): IntRange {
        var a = from
        var b = to
        while (a < b && drop(cps[a])) a++
        while (b > a && drop(cps[b - 1])) b--
        return a until b
    }

    /** str.strip() of cps[from, to). */
    fun strip(cps: IntArray, from: Int = 0, to: Int = cps.size): IntRange = trim(cps, from, to, ::isSpace)

    fun strip(text: String): String {
        val cps = codePoints(text)
        val r = strip(cps)
        return string(cps, r.first, r.last + 1)
    }

    /** str.splitlines(): \n, \r, \r\n, \v, \f, \x1c, \x1d, \x1e, \x85, U+2028, U+2029 end a line. */
    fun splitLines(text: String): List<String> {
        val s = codePoints(text)
        val lines = ArrayList<String>()
        var start = 0
        var k = 0
        while (k < s.size) {
            when (s[k]) {
                0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029 -> {
                    lines.add(string(s, start, k))
                    if (s[k] == 0x0D && k + 1 < s.size && s[k + 1] == 0x0A) k++
                    k++
                    start = k
                }
                else -> k++
            }
        }
        if (start < s.size) lines.add(string(s, start, s.size))
        return lines
    }

    /**
     * Python's round(x, digits): the decimal nearest to the exact binary value of x, a tie to the even digit, read back
     * as the nearest double (0.495 gives 0.49, 0.125 gives 0.12).
     */
    fun round(x: Double, digits: Int): Double {
        if (!x.isFinite() || x == 0.0) return x
        val rounded = BigDecimal(x).setScale(digits, RoundingMode.HALF_EVEN).toDouble()
        return if (rounded == 0.0 && x < 0) -0.0 else rounded
    }

    /** Python's round(x) on a float: to the nearest whole number, a tie to the even one. */
    fun roundToLong(x: Double): Long = if (x.isFinite()) Math.rint(x).toLong() else 0

    /** Python's int(x) on a float: toward zero. */
    fun truncate(x: Double): Long = if (x.isFinite()) x.toLong() else 0

    /** f"{n:02}". */
    fun pad2(n: Long): String = if (n in 0..9) "0$n" else "$n"

    /** Python's ==: the same code points. */
    fun same(a: String?, b: String?): Boolean = a == b
}
