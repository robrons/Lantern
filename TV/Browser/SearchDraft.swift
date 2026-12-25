import Foundation

/// tvOS search can replace the whole query on each press of the microphone.
/// Keep earlier phrases separate from the one the recognizer is still revising.
struct SearchDraft {
    private(set) var prefix = ""
    private(set) var phrase = ""
    private var changedAt: TimeInterval = 0
    private var previousOnClear = ""
    private var receivedWords = false

    var query: String {
        guard !prefix.isEmpty, !phrase.isEmpty else { return prefix + phrase }
        let separator = ",.!?;:’'".contains(phrase.first!) ? "" : " "
        return prefix + separator + phrase
    }

    mutating func update(_ input: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let next = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = query
        guard next != current, next != phrase else { return }

        // Time is only a hint for distinguishing a new phrase from a revision.
        // It never submits, dismisses or discards a query.
        let settled = now - changedAt >= 1.2
        changedAt = now
        if next.isEmpty {
            // Some keyboards send an empty update before the new phrase.
            // A normal sequence of backspaces ends with a single character.
            previousOnClear = settled && receivedWords && current.count > 1 ? current : prefix
            prefix = ""
            phrase = ""
            receivedWords = false
            return
        }

        let batch = next.count > phrase.count + 1
        if !previousOnClear.isEmpty {
            if batch && !next.hasPrefix(previousOnClear) { prefix = previousOnClear }
            previousOnClear = ""
        } else if !prefix.isEmpty && next.hasPrefix(prefix) {
            // An edit to the combined text after it was mirrored into the bar.
            phrase = String(next.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if phrase.isEmpty { prefix = ""; phrase = next }
            return
        } else if !prefix.isEmpty && Self.isEdit(from: current, to: next) {
            prefix = ""
        } else if settled && receivedWords && !Self.isEdit(from: phrase, to: next) {
            prefix = current
        }
        // Never turn two addresses into a Google query.
        if URLInput.looksLikeAddress(next) || URLInput.looksLikeAddress(prefix) { prefix = "" }
        receivedWords = receivedWords || batch
        phrase = next
    }

    /// Preserve ordinary typing, backspaces, and a correction within the text.
    private static func isEdit(from old: String, to new: String) -> Bool {
        if old.hasPrefix(new) || new.hasPrefix(old) { return true }
        let shared = old.commonPrefix(with: new).count
        let suffix = zip(old.dropFirst(shared).reversed(), new.dropFirst(shared).reversed())
            .prefix(while: { $0 == $1 }).count
        return max(old.count, new.count) - shared - suffix <= 1
    }
}
