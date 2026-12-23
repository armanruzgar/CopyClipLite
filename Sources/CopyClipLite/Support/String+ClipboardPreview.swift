import Foundation

extension String {
    var copyClipCharacterCountText: String {
        count == 1 ? "1 character" : "\(count) characters"
    }

    /// The first `limit` characters with leading blank space dropped, runs of spaces
    /// collapsed to one space, and runs of line breaks collapsed to one line break.
    ///
    /// It stops as soon as the limit is reached: rows ask for this on every render, and
    /// a clip can be far longer than what a row shows.
    func copyClipPreview(limit: Int) -> String {
        var preview = ""
        var previewCount = 0
        var pendingSeparator: Character?

        for character in self {
            if character.isWhitespace {
                if character.isNewline {
                    pendingSeparator = "\n"
                } else if pendingSeparator == nil {
                    pendingSeparator = " "
                }
                continue
            }
            let addedCount = pendingSeparator == nil || preview.isEmpty ? 1 : 2
            guard previewCount + addedCount <= limit else {
                return preview + "..."
            }
            if addedCount == 2, let pendingSeparator {
                preview.append(pendingSeparator)
            }
            preview.append(character)
            previewCount += addedCount
            pendingSeparator = nil
        }
        return preview
    }
}
