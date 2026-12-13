import Foundation

/// Keyboard-internal IME pre-edit text buffer with Character-safe cursor editing
/// so dictated text can be reviewed, revised, or appended before committing to the host app.
struct KeyboardDraftBuffer: Equatable, Sendable {
    var text: String = ""
    var cursorOffset: Int = 0
    var preferredColumn: Int?

    var isEmpty: Bool {
        text.isEmpty
    }

    var characterCount: Int {
        text.count
    }

    var textBeforeCursor: String {
        let clamped = clampedOffset(cursorOffset)
        return String(text.prefix(clamped))
    }

    var textAfterCursor: String {
        let clamped = clampedOffset(cursorOffset)
        return String(text.dropFirst(clamped))
    }

    /// 1-based line and column indices at the current cursor position.
    var lineAndColumn: (line: Int, column: Int) {
        let lines = textBeforeCursor.split(separator: "\n", omittingEmptySubsequences: false)
        return (lines.count, (lines.last?.count ?? 0) + 1)
    }

    mutating func insert(_ incoming: String) {
        guard !incoming.isEmpty else { return }
        let clamped = clampedOffset(cursorOffset)
        let index = text.index(text.startIndex, offsetBy: clamped)
        text.insert(contentsOf: incoming, at: index)
        cursorOffset = clamped + incoming.count
        preferredColumn = nil
    }

    @discardableResult
    mutating func deleteBackward() -> Bool {
        let clamped = clampedOffset(cursorOffset)
        guard clamped > 0 else {
            cursorOffset = 0
            return false
        }
        let targetIndex = text.index(text.startIndex, offsetBy: clamped - 1)
        text.remove(at: targetIndex)
        cursorOffset = clamped - 1
        preferredColumn = nil
        return true
    }

    @discardableResult
    mutating func moveHorizontal(by delta: Int) -> Bool {
        let clamped = clampedOffset(cursorOffset)
        let next = clampedOffset(clamped + delta)
        preferredColumn = nil
        guard next != clamped else {
            cursorOffset = clamped
            return false
        }
        cursorOffset = next
        return true
    }

    @discardableResult
    mutating func moveVertical(byLines deltaLines: Int, softWrapUnits: Int = 28) -> Bool {
        guard deltaLines != 0, !text.isEmpty else { return false }
        let clamped = clampedOffset(cursorOffset)
        let allLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let beforeLines = textBeforeCursor.split(separator: "\n", omittingEmptySubsequences: false)

        let curLineIndex = beforeLines.count - 1
        let curCol = beforeLines.last?.count ?? 0
        let desiredCol = preferredColumn ?? curCol

        let targetLineIndex = min(allLines.count - 1, max(0, curLineIndex + deltaLines))
        if targetLineIndex != curLineIndex {
            var nextOffset = 0
            for idx in 0..<targetLineIndex {
                nextOffset += allLines[idx].count + 1
            }
            nextOffset += min(desiredCol, allLines[targetLineIndex].count)
            preferredColumn = desiredCol
            cursorOffset = clampedOffset(nextOffset)
            return cursorOffset != clamped
        }

        preferredColumn = nil
        let currentLine = allLines[curLineIndex]
        if deltaLines < 0 {
            guard curCol > 0 else { return false }
            let prefixChars = Array(currentLine.prefix(curCol))
            var consumedUnits = 0
            var stepChars = 0
            for ch in prefixChars.reversed() {
                consumedUnits += visualWidthUnits(for: ch)
                stepChars += 1
                if consumedUnits >= softWrapUnits {
                    break
                }
            }
            let next = clampedOffset(clamped - stepChars)
            cursorOffset = next
            return next != clamped
        } else {
            let remainingCount = currentLine.count - curCol
            guard remainingCount > 0 else { return false }
            let suffixChars = currentLine.dropFirst(curCol)
            var consumedUnits = 0
            var stepChars = 0
            for ch in suffixChars {
                consumedUnits += visualWidthUnits(for: ch)
                stepChars += 1
                if consumedUnits >= softWrapUnits {
                    break
                }
            }
            let next = clampedOffset(clamped + stepChars)
            cursorOffset = next
            return next != clamped
        }
    }

    mutating func setCursor(offset: Int) {
        cursorOffset = clampedOffset(offset)
        preferredColumn = nil
    }

    mutating func clear() {
        text.removeAll(keepingCapacity: false)
        cursorOffset = 0
        preferredColumn = nil
    }

    mutating func takeAllForCommit() -> String {
        let committed = text
        clear()
        return committed
    }

    private func clampedOffset(_ raw: Int) -> Int {
        min(text.count, max(0, raw))
    }
}

/// Computes UTF-16 cursor offsets compatible with `UITextDocumentProxy.adjustTextPosition(byCharacterOffset:)`.
enum HostCursorNavigator {
    static func horizontalUTF16Offset(before: String, after: String, moveLeft: Bool) -> Int {
        if moveLeft {
            guard let lastChar = before.last else { return 0 }
            return -lastChar.utf16.count
        } else {
            guard let firstChar = after.first else { return 0 }
            return firstChar.utf16.count
        }
    }

    static func verticalUTF16Offset(
        before: String,
        after: String,
        moveUp: Bool,
        softWrapUnits: Int = 34
    ) -> Int {
        if moveUp {
            if let curBreak = before.lastIndex(of: "\n") {
                let currentPrefix = before[before.index(after: curBreak)...]
                let currentColChars = currentPrefix.count
                let aboveAll = before[..<curBreak]
                let prevLineStart = aboveAll.lastIndex(of: "\n").map { aboveAll.index(after: $0) } ?? aboveAll.startIndex
                let prevLine = aboveAll[prevLineStart...]
                let targetCol = min(currentColChars, prevLine.count)
                let backwardUTF16 = prevLine.dropFirst(targetCol).utf16.count + 1 + currentPrefix.utf16.count
                return -backwardUTF16
            }

            guard !before.isEmpty else { return 0 }
            var units = 0
            var utf16Steps = 0
            for ch in before.reversed() {
                units += visualWidthUnits(for: ch)
                utf16Steps += ch.utf16.count
                if units >= softWrapUnits {
                    break
                }
            }
            return -utf16Steps
        } else {
            let curLineStart = before.lastIndex(of: "\n").map { before.index(after: $0) } ?? before.startIndex
            let currentColChars = before[curLineStart...].count

            if let nextBreak = after.firstIndex(of: "\n") {
                let currentSuffix = after[..<nextBreak]
                let afterBreak = after[after.index(after: nextBreak)...]
                let nextLineEnd = afterBreak.firstIndex(of: "\n") ?? afterBreak.endIndex
                let nextLine = afterBreak[..<nextLineEnd]
                let targetCol = min(currentColChars, nextLine.count)
                return currentSuffix.utf16.count + 1 + nextLine.prefix(targetCol).utf16.count
            }

            guard !after.isEmpty else { return 0 }
            var units = 0
            var utf16Steps = 0
            for ch in after {
                units += visualWidthUnits(for: ch)
                utf16Steps += ch.utf16.count
                if units >= softWrapUnits {
                    break
                }
            }
            return utf16Steps
        }
    }
}

private func visualWidthUnits(for character: Character) -> Int {
    character.isASCII ? 1 : 2
}
