package com.github.avza_bl.meetingtranscriber.core

// mark_doubt (mt.py) as a phone can work it out: the signs found in a line's text, its times and its neighbours. The
// speech detector's signs (no-speech, quiet), lang-island and past-audio need what only the Mac has; a line that has
// them (loaded from the Mac's transcript.json) keeps them as they are. The test vectors are shared/core_vectors.json
// "doubt", "doubt_note", made_up "looped" and "letters", and the constants there.

object Doubt {
    /** mt.py DOUBT_WEIGHTS: each sign and its weight, in the order a line lists signs of one weight. */
    val WEIGHTS: List<Pair<String, Int>> = listOf(
        "no-speech" to 3, "loop" to 2, "fast" to 2, "copy" to 2, "repeated" to 2, "quiet" to 1, "no-speech-audible" to 1,
        "quick" to 1, "copy-short" to 1, "repeated-short" to 1, "lang-island" to 1, "past-audio" to 1,
    )

    /** mt.py DOUBT_STRENGTH: signs weighing this much or more make a line doubtful. */
    const val STRENGTH = 3

    /** mt.py DOUBT_MARK: how the mark in a transcript file begins, `[doubtful: signs] ` or `[doubtful] `. */
    const val MARK = "[doubtful"

    /** mt.py FAST_LPS and QUICK_LPS: letters a second ([letters]) over which a line is fast or quick. */
    const val FAST_LPS = 30.0
    const val QUICK_LPS = 20.0

    /** mt.py SPEED_MIN_S: a shorter line has no speed (its times are too coarse). */
    const val SPEED_MIN_S = 0.3

    /** mt.py COPY_S: a copy of the line before it comes at most this many seconds after it. */
    const val COPY_S = 10.0

    /** mt.py REPEAT_S and REPEAT_TIMES: the same words this many times within this many seconds are repeated. */
    const val REPEAT_S = 600.0
    const val REPEAT_TIMES = 3

    /** The signs the phone works out; any other sign on a line is kept as it is. */
    val TEXT_SIGNS = setOf("loop", "fast", "quick", "copy", "copy-short", "repeated", "repeated-short")

    private val weight = WEIGHTS.toMap()
    private val order = WEIGHTS.mapIndexed { k, (sign, _) -> sign to k }.toMap()

    /** The signs strongest first, then in [WEIGHTS]' order; a sign this version does not know comes last. */
    fun sorted(signs: Collection<String>): List<String> =
        signs.distinct().sortedWith(compareBy({ -(weight[it] ?: 0) }, { order[it] ?: WEIGHTS.size }))

    /** Whether the signs weigh [STRENGTH] or more. */
    fun isDoubtful(signs: Collection<String>): Boolean = signs.distinct().sumOf { weight[it] ?: 0 } >= STRENGTH

    /**
     * _letters (mt.py): the letters of a text, for its speed. A letter is what Python's str.isalpha takes (Unicode
     * categories Lu, Ll, Lt, Lm, Lo); Han, kana and Hangul (U+3040-30FF, U+3400-9FFF, U+AC00-D7AF) count 2.5.
     */
    fun letters(text: String): Double {
        var n = 0.0
        for (cp in PyText.codePoints(text)) {
            when (Character.getType(cp).toByte()) {
                Character.UPPERCASE_LETTER, Character.LOWERCASE_LETTER, Character.TITLECASE_LETTER,
                Character.MODIFIER_LETTER, Character.OTHER_LETTER ->
                    n += if (cp in 0x3040..0x30FF || cp in 0x3400..0x9FFF || cp in 0xAC00..0xD7AF) 2.5 else 1.0
            }
        }
        return n
    }

    /**
     * _looped (mt.py): one word 4 times, or a phrase of 2 to loop_words words 3 times, back to back, or a loop
     * [MadeUpRules.cutLoops] already cut (loop_keep copies of one word before its "…"). Words are split and compared as
     * cutLoops compares them ([MadeUpRules.wordKey]); a word without a letter or digit, other than "…", is passed over.
     */
    fun looped(rules: MadeUpRules, text: String): Boolean {
        val keys = ArrayList<List<Int>?>()                   // null: the "…" that ends a cut loop
        for (word in MadeUpRules.words(text)) {
            val key = rules.wordKey(word)
            if (key.isNotEmpty()) keys.add(key) else if (word == "…") keys.add(null)
        }
        val c = rules.constants
        for (n in 1..c.loopWords) {
            val times = if (n == 1) 4 else 3
            for (s in 0..keys.size - n) {
                val unit = keys.subList(s, s + n)
                if (unit.any { it == null }) continue
                var k = 1
                while (s + (k + 1) * n <= keys.size && keys.subList(s + k * n, s + (k + 1) * n) == unit) k++
                if (k >= times || (n == 1 && k >= c.loopKeep && s + k < keys.size && keys[s + k] == null)) return true
            }
        }
        return false
    }

    /**
     * mark_doubt (mt.py) of one track's lines, without its audio: the lines again, each spoken line that is not made up
     * and has a time with its [TEXT_SIGNS] worked out again (other signs kept), `doubt` strongest first and `doubtful`
     * when they weigh [STRENGTH] or more. Taken in time order (a stable sort): loop ([looped]); fast and quick
     * ([letters] a second, for a line of [SPEED_MIN_S] or more); copy (the same words, [MadeUpRules.outroKey], 2 or
     * more, as the line before it, at most [COPY_S] later; copy-short: fewer than 3 different words); repeated (the
     * same words, 3 or more, [REPEAT_TIMES] times within [REPEAT_S]: every copy in such a run; repeated-short: fewer
     * than 3 different words).
     */
    fun mark(rules: MadeUpRules, lines: List<TranscriptLine>): List<TranscriptLine> {
        val spoken = lines.indices
            .filter { lines[it].isSpeech && lines[it].madeUp.isNullOrEmpty() && lines[it].t != null }
            .sortedBy { lines[it].t!! }
        val signs = HashMap<Int, MutableList<String>>()
        val keys = HashMap<Int, String>()
        val words = HashMap<Int, List<String>>()
        for (i in spoken) {
            val line = lines[i]
            val text = line.text!!
            val t = line.t!!
            val own = line.doubt.filter { it !in TEXT_SIGNS }.toMutableList()
            if (looped(rules, text)) own.add("loop")
            val seconds = (line.end?.takeIf { it != 0.0 } ?: t) - t
            val speed = if (seconds >= SPEED_MIN_S) letters(text) / seconds else 0.0
            if (speed > FAST_LPS) own.add("fast") else if (speed > QUICK_LPS) own.add("quick")
            signs[i] = own
            keys[i] = rules.outroKey(text)
            words[i] = keys[i]!!.split(' ').filter { it.isNotEmpty() }
        }
        for (k in 1 until spoken.size) {
            val before = spoken[k - 1]
            val i = spoken[k]
            val w = words[i]!!
            if (w.size >= 2 && keys[i] == keys[before] && lines[i].t!! - lines[before].t!! <= COPY_S) {
                signs[i]!!.add(if (w.toSet().size >= 3) "copy" else "copy-short")
            }
        }
        val runs = HashMap<String, List<Int>>()
        for (i in spoken) {
            val w = words[i]!!
            if (w.size < 3) continue
            val key = keys[i]!!
            val run = (runs[key] ?: emptyList()).filter { lines[i].t!! - lines[it].t!! <= REPEAT_S } + i
            runs[key] = run
            if (run.size >= REPEAT_TIMES) {
                val sign = if (w.toSet().size >= 3) "repeated" else "repeated-short"
                for (j in run) if (sign !in signs[j]!!) signs[j]!!.add(sign)
            }
        }
        val out = lines.toMutableList()
        for (i in spoken) {
            val got = sorted(signs[i]!!)
            out[i] = lines[i].copy(doubt = got, doubtful = isDoubtful(got))
        }
        return out
    }
}
