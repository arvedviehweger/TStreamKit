import Foundation

/// One selectable subtitle track of a stream.
///
/// European broadcasts carry subtitles in two forms: DVB subtitles, which are
/// pictures, and teletext pages, which are text. Many channels offer both, and
/// the private German ones usually only teletext.
public struct TStreamSubtitleTrack: Identifiable, Hashable, Sendable {
    /// Stable within one stream, across seeks too. Built from the elementary
    /// PID and the page, because one PID can carry several languages.
    public let id: Int
    /// As the broadcast declares it — ISO 639-2, so "deu" rather than "de".
    /// Nil for a teletext page the broadcaster never announced.
    public let language: String?
    public let format: Format
    /// Made for deaf and hard-of-hearing viewers: names speakers and sounds.
    public let isForHardOfHearing: Bool

    public enum Format: Hashable, Sendable {
        case dvb
        /// The page number as viewers know it, "150".
        case teletext(page: String)
    }

    public init(id: Int, language: String?, format: Format, isForHardOfHearing: Bool = false) {
        self.id = id
        self.language = language
        self.format = format
        self.isForHardOfHearing = isForHardOfHearing
    }
}
