import Foundation

/// The channel count `AudioDecoder` writes for a source of a given width, before any shaping cap.
///
/// Three to five channels leave as 5.1. The decoder writes FFmpeg's default layout for its width
/// (`makeResamplerOutputLayout`), and the defaults for those counts (2.1, 4.0, 5.0) have no place for
/// some channels a source of the same count carries:
///
/// | Source | Into its own count | Into 5.1 |
/// | --- | --- | --- |
/// | 3.0 (L R C) | 2.1: the centre folded into the fronts | the centre stays the centre |
/// | 3.1, 4.1 | 4.0, 5.0: the LFE dropped | the LFE stays |
/// | quad (L R and a rear pair) | 4.0: the rear pair folded into one back centre | the rear pair stays a pair |
/// | L R LFE and a side pair | 5.0: the LFE dropped | every channel stays |
///
/// The last row is a real disc: Jesus Christ Superstar's "Restoration 4.1 Remix" (DTS-HD MA) played
/// without its LFE on the software host. A one-surround layout (4.0) keeps its surround, -3 dB into
/// each rear. Every other width keeps its own count, so 1.0, 2.0, 5.1, 6.1 and 7.1 are untouched.
///
/// The renderer path asks the session for the same count (`AetherEngine.ownSourceChannels`), so tvOS
/// negotiates 6 channels instead of 3, 4 or 5.
enum RendererOutputWidth {

    /// The widths that leave as 5.1.
    static let widenedToFivePointOne: ClosedRange<Int32> = 3 ... 5

    static func channels(forSource source: Int32) -> Int32 {
        widenedToFivePointOne.contains(source) ? 6 : source
    }
}
