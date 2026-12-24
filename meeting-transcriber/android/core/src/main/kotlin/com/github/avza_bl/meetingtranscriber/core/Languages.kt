package com.github.avza_bl.meetingtranscriber.core

import java.io.File

// Whisper's languages (shared/languages.json) and the language choice of one chunk: best_allowed, choose_language,
// runner_up, mean_logprob (mt.py:1807-1840) and the decision of decode_unit (mt.py:3470-3486).

/** Whisper's probability of one language for a chunk. */
data class LanguageProbability(val code: String, val p: Double)

data class Language(val code: String, val name: String)

/** shared/languages.json: Whisper's 100 languages in mt.py's order, by the Mac app's names. */
class LanguageTable(val languages: List<Language>, val lowConf: Double, val unlistedConf: Double) {
    fun nameOf(code: String): String? = languages.firstOrNull { it.code == code }?.name

    fun codeOf(name: String): String? = languages.firstOrNull { it.name == name }?.code

    companion object {
        fun parse(text: String): LanguageTable {
            val v = Json.parse(text)
            val schema = v["schema"].int
            require(schema == 1) { "languages.json: schema $schema, expected 1" }
            return LanguageTable(
                v["languages"].array.map { Language(it["code"].string!!, it["name"].string!!) },
                v["low_conf"].double!!, v["unlisted_conf"].double!!,
            )
        }

        fun read(file: File) = parse(file.readText(Charsets.UTF_8))
    }
}

/** The language of one chunk (or piece of one). [conf] is the probability of [lang] rounded to 2 decimals, 1.0 for a
 *  forced language. */
data class LanguageChoice(val lang: String, val conf: Double, val guess: Boolean)

object LanguageRule {
    /** mt.py:54 LOW_CONF: below it the line is a guess, and decode_unit decodes the runner-up as well. */
    const val LOW_CONF = 0.5

    /** mt.py:55 UNLISTED_CONF: a language outside several chosen ones wins a chunk when Whisper is this sure of it. */
    const val UNLISTED_CONF = 0.7

    /** mt.py:56 UNLISTED_SURE: an unlisted language that won under this is checked: the best listed language is decoded
     *  too and the likelier decode kept (retryLanguage). */
    const val UNLISTED_SURE = 0.95

    /**
     * whisper.cpp's probabilities (whisper_lang_auto_detect: index i is the language whisper_lang_str(i)), best first.
     * A tie keeps Whisper's order, as faster-whisper's sorted() does for mt.py.
     */
    fun probabilities(codes: List<String>, values: FloatArray): List<LanguageProbability> {
        require(codes.size == values.size) { "${codes.size} codes for ${values.size} probabilities" }
        return codes.indices.map { LanguageProbability(codes[it], values[it].toDouble()) }.sortedByDescending { it.p }
    }

    /** Python's dict(probs): the last pair of a code wins. */
    private fun table(probs: List<LanguageProbability>): Map<String, Double> = HashMap<String, Double>().apply {
        for (pair in probs) put(pair.code, pair.p)
    }

    /** Python's max(items, key=...): the first of the largest. */
    private fun firstMax(items: List<String>, key: (String) -> Double): String? {
        var best: String? = null
        var bestKey = Double.NEGATIVE_INFINITY
        for (item in items) {
            val k = key(item)
            if (best == null || k > bestKey) {
                best = item
                bestKey = k
            }
        }
        return best
    }

    /** best_allowed (mt.py:1807-1813): the likeliest of the allowed languages (the first listed on a tie) with its own
     *  probability, not renormalised. null when nothing is allowed. */
    fun bestAllowed(probs: List<LanguageProbability>, allowed: List<String>): Pair<String, Double>? {
        val table = table(probs)
        val best = firstMax(allowed) { table[it] ?: 0.0 } ?: return null
        return Pair(best, PyText.round(table[best] ?: 0.0, 2))
    }

    /** choose_language (mt.py:1816-1829). [allowed] empty: any language. */
    fun choose(probs: List<LanguageProbability>, allowed: List<String>): LanguageChoice {
        val top = probs.firstOrNull() ?: return LanguageChoice(allowed.firstOrNull() ?: "en", 0.0, true)
        if (allowed.size > 1 && top.code !in allowed) {
            if (top.p >= UNLISTED_CONF) return LanguageChoice(top.code, PyText.round(top.p, 2), true)
            val (lang, conf) = bestAllowed(probs, allowed)!!         // allowed has two or more
            return LanguageChoice(lang, conf, false)
        }
        return LanguageChoice(top.code, PyText.round(top.p, 2), false)
    }

    /** runner_up (mt.py:1832-1836): the likeliest allowed language other than [lang], or null. */
    fun runnerUp(probs: List<LanguageProbability>, allowed: List<String>, lang: String): String? {
        val table = table(probs)
        return firstMax(allowed.filter { it != lang }) { table[it] ?: 0.0 }
    }

    /** The first decision of decode_unit (mt.py:3472-3475): a forced language (the one language spoken) with conf 1.0
     *  and no detection, else choose_language. */
    fun decide(probs: List<LanguageProbability>, allowed: List<String>, forced: String?): LanguageChoice =
        if (!forced.isNullOrEmpty()) LanguageChoice(forced, 1.0, false) else choose(probs, allowed)

    /** retry_language (mt.py): the second language to decode when the first choice is in doubt (never when forced).
     *  Unsure (conf below LOW_CONF, not a guess): the runner-up among several allowed ones, or with none allowed
     *  Whisper's own second choice. An unlisted language that won (a guess) under UNLISTED_SURE: the best listed one.
     *  null: decode once. */
    fun retryLanguage(probs: List<LanguageProbability>, allowed: List<String>, forced: String?, choice: LanguageChoice): String? {
        if (!forced.isNullOrEmpty()) return null
        if (choice.guess && allowed.size > 1 && choice.lang !in allowed && choice.conf < UNLISTED_SURE) {
            return bestAllowed(probs, allowed)?.first
        }
        if (choice.guess || choice.conf >= LOW_CONF) return null
        val other = when {
            allowed.size > 1 -> runnerUp(probs, allowed, choice.lang)
            allowed.isEmpty() && probs.size > 1 -> probs[1].code
            else -> null
        }
        return other?.ifEmpty { null }
    }

    /** mean_logprob (mt.py:1839-1840): the mean log-probability of a decode; -infinity for no segments. Segments
     *  without a log-probability are left out of the mean. */
    fun meanLogprob(segments: List<DecodedSegment>): Double {
        val values = segments.mapNotNull { it.logprob }
        return if (values.isEmpty()) Double.NEGATIVE_INFINITY else values.sum() / values.size
    }

    /** decode_unit (mt.py): decide, decode, and when in doubt decode the retry language too and keep the likelier one
     *  (by mean log-probability; the first on a tie). conf and guess stay those of the first choice. */
    inline fun decodeUnit(probs: List<LanguageProbability>, allowed: List<String>, forced: String?,
                          decode: (String) -> List<DecodedSegment>): Pair<List<DecodedSegment>, LanguageChoice> {
        var choice = decide(probs, allowed, forced)
        var segments = decode(choice.lang)
        val other = retryLanguage(probs, allowed, forced, choice)
        if (other != null) {
            val alternative = decode(other)
            if (meanLogprob(alternative) > meanLogprob(segments)) {
                segments = alternative
                choice = choice.copy(lang = other)
            }
        }
        return Pair(segments, choice)
    }
}
