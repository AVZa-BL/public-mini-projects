import Foundation

/// The kinds of failure the script names in the last field of RESULT (and the
/// last CSV column), with a short label and what to do about each.
enum FailureKind {
    /// Display order: the most common causes first.
    static let order = ["duration", "decode_tail", "encode", "nospace", "audio", "format", "replace", "other"]

    /// The code for a RESULT, falling back to the status for output of older scripts.
    static func code(status: String, reasonCode: String) -> String {
        if !reasonCode.isEmpty { return order.contains(reasonCode) ? reasonCode : "other" }
        switch status {
        case "FAILED_NOSPACE": return "nospace"
        case "FAILED_ENCODE": return "encode"
        case "FAILED_REPLACE": return "replace"
        default: return "other"
        }
    }

    static func label(_ code: String) -> String {
        switch code {
        case "duration": return "length mismatch"
        case "decode_tail": return "damaged ending"
        case "encode": return "encode error"
        case "nospace": return "not enough space"
        case "audio": return "audio lost"
        case "format": return "wrong output format"
        case "replace": return "could not replace"
        default: return "other"
        }
    }

    static func hint(_ code: String) -> String {
        switch code {
        case "duration":
            return "The new file is shorter or longer than the source, usually because the source is cut off or damaged. Play the original to the end; if it stops early, the file itself is damaged."
        case "decode_tail":
            return "The last seconds of the new file do not decode, usually because the end of the source is damaged. Retry once; if it fails again, try the x264 encoder."
        case "encode":
            return "ffmpeg stopped with an error, usually a damaged source or an unusual format. Open ffmpeg Errors for the details; trying the x264 encoder often helps."
        case "nospace":
            return "The drive is too full for the new file (10 GB is always kept free). Free some space, then press Retry failed."
        case "audio":
            return "The source's audio track could not be converted, often because it is damaged. Check the original's sound in a player."
        case "format":
            return "The new file did not match the standard (codec, size, frame rate or pixel format). Try the x264 encoder; if it repeats, keep the ffmpeg Errors log."
        case "replace":
            return "The new file passed every check but could not be moved into place. Check that the drive is writable and still connected."
        default:
            return "See the reason in the list and the ffmpeg Errors log."
        }
    }
}
