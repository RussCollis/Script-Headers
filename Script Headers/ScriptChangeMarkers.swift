import Foundation

// =============================================================================
// MARK: - Script change markers
// =============================================================================

/// Marks what changed between the previous version of a script and this one, following the
/// `script-change-markers` skill: every change gets a greppable `# >>> vX.Y KIND` marker.
///
/// - A single changed or new line gets the marker on the end of the line, lined up in one column with
///   the other end-of-line markers.
/// - A new or changed block gets a short explanation on its own line above it.
/// - Removed code leaves a comment block where it was, saying what it was and why it went.
///
/// Markers from earlier versions are never touched, so each version's changes can be listed on their
/// own with `grep -n '>>> v1.1 '`. Only comments are added: every line of the current script is kept,
/// and `verify` proves it before anything is written.
enum ScriptChangeMarkers {

    // -------------------------------------------------------------------------
    // MARK: Types
    // -------------------------------------------------------------------------

    /// What a change did. The raw value is the word written in the marker.
    enum Kind: String, CaseIterable, Identifiable {
        case new = "NEW"
        case changed = "CHANGED"
        case fixed = "FIXED"
        case removed = "REMOVED"
        case reEnabled = "RE-ENABLED"

        var id: String { rawValue }

        /// SF Symbol shown next to the change in the window.
        var symbol: String {
            switch self {
            case .new: "plus.circle.fill"
            case .changed: "pencil.circle.fill"
            case .fixed: "wrench.and.screwdriver.fill"
            case .removed: "minus.circle.fill"
            case .reEnabled: "arrow.uturn.backward.circle.fill"
            }
        }

        /// Kinds the user can pick for a change. A removal is always REMOVED, and code that is still
        /// there can't be REMOVED.
        static func choices(isRemoval: Bool) -> [Kind] {
            isRemoval ? [.removed] : [.new, .changed, .fixed, .reEnabled]
        }
    }

    /// One difference between the previous version and the current script.
    struct Change: Identifiable, Equatable {
        let id = UUID()
        var kind: Kind
        /// First line (from 0) of the change in the current script's body. For a removal, the line the
        /// removed code used to sit above.
        let start: Int
        /// Lines of the current body the change covers; 0 for a removal.
        let count: Int
        /// The previous version's lines that were replaced or removed.
        let oldLines: [String]
        /// The current lines that were added or changed.
        let newLines: [String]
        /// The short reason written after the marker, e.g. "was 10, slow Macs timed out".
        var note = ""

        var isRemoval: Bool { count == 0 }

        /// The first line of code the change is about, for the list in the window.
        var preview: String {
            let lines = isRemoval ? oldLines : newLines
            return lines.first { !$0.trimmed.isEmpty }?.trimmed ?? ""
        }
    }

    /// The marked body, plus what was added, so the result can be checked and highlighted.
    struct Marked {
        var text: String
        /// Indexes (from 0) of the whole comment lines that were added: block and removal markers.
        var addedLines: Set<Int>
        /// Indexes of lines that got an end-of-line marker, with the line's length before it was added.
        var trailing: [Int: Int]
        /// Changes that couldn't be marked safely (e.g. inside a heredoc with no statement above it).
        var skipped: [Change]
        /// How many markers were written; one per change that wasn't skipped.
        var markerCount: Int
    }

    // -------------------------------------------------------------------------
    // MARK: Finding the changes
    // -------------------------------------------------------------------------

    /// The changes from `previous` to `current`, both script bodies (the code below the header).
    ///
    /// Lines are compared with trailing spaces and end-of-line markers removed, and marker comment
    /// lines are left out, so markers from earlier versions never count as changes. Changes to blank
    /// lines or comments alone aren't code changes, so they aren't marked.
    static func changes(from previous: String, to current: String, language: ScriptLanguage) -> [Change] {
        let marker = commentMarker(for: language)
        let oldLines = lines(previous)
        let newLines = lines(current)

        // Each side reduced to the lines that take part in the comparison, keeping their positions.
        let old = comparable(oldLines, marker: marker)
        let new = comparable(newLines, marker: marker)

        // Swift's Myers diff: fast enough for scripts tens of thousands of lines long.
        let difference = new.map(\.key).difference(from: old.map(\.key))
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for step in difference {
            switch step {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }

        // Walk both sides together. Matching lines move both on; a run of removed and/or inserted
        // lines between two matches is one change (a "hunk").
        var changes: [Change] = []
        var i = 0
        var j = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, !removed.contains(i), !inserted.contains(j) {
                i += 1
                j += 1
                continue
            }
            // Where the hunk sits in the current body: on the current line, or after the last line.
            let anchor = j < new.count ? new[j].index : newLines.count
            var gone: [String] = []
            var added: [String] = []
            var addedIndexes: [Int] = []
            // Removals and insertions can alternate inside one hunk, so keep taking both until neither moves.
            var moved = true
            while moved {
                moved = false
                while i < old.count, removed.contains(i) {
                    gone.append(oldLines[old[i].index])
                    i += 1
                    moved = true
                }
                while j < new.count, inserted.contains(j) {
                    added.append(newLines[new[j].index])
                    addedIndexes.append(new[j].index)
                    j += 1
                    moved = true
                }
            }
            // Safety net: a diff that leaves an unmatched line neither removed nor inserted can't
            // happen, but if it did, step past it rather than loop for ever.
            if gone.isEmpty, added.isEmpty {
                i += 1
                j += 1
                continue
            }
            changes += split(gone: gone, added: added, addedIndexes: addedIndexes, anchor: anchor, language: language)
        }
        return changes
    }

    /// One line taking part in the comparison: where it is in the script, and the text compared.
    private struct Comparable {
        let index: Int
        let key: String
    }

    /// The lines worth comparing: marker comment lines and removed-code `was:` lines are left out, and
    /// end-of-line markers and trailing spaces are taken off.
    private static func comparable(_ lines: [String], marker: String) -> [Comparable] {
        var result: [Comparable] = []
        var inRemovedBlock = false
        for (index, line) in lines.enumerated() {
            if isMarkerLine(line, marker: marker) {
                // A REMOVED marker is followed by the `was:` lines of the code it replaced.
                inRemovedBlock = line.contains(" \(Kind.removed.rawValue)")
                continue
            }
            if inRemovedBlock, isWasLine(line, marker: marker) { continue }
            inRemovedBlock = false
            result.append(Comparable(index: index, key: stripTrailingMarkers(line, marker: marker)))
        }
        return result
    }

    /// Largest hunk (old lines × new lines) that is split line by line; bigger ones stay one change.
    private static let largestSplitHunk = 40_000

    /// Splits one hunk into the changes a person would describe. A diff sees five edited lines in a
    /// row as one block, but `timeout=10` → `timeout=30` next to a new loop is a CHANGED line and a
    /// NEW block. Old and new lines that look alike are paired in order (an LCS over "alike"), each
    /// pair becomes a one-line change, and the unpaired runs become REMOVED or NEW blocks.
    private static func split(gone: [String], added: [String], addedIndexes: [Int], anchor: Int,
                              language: ScriptLanguage) -> [Change] {
        guard !gone.isEmpty, !added.isEmpty, gone.count * added.count <= largestSplitHunk else {
            return makeChange(gone: gone, added: added, addedIndexes: addedIndexes, anchor: anchor,
                              language: language).map { [$0] } ?? []
        }
        // table[i][j]: most pairs that can be made from gone[i...] and added[j...].
        let alike = gone.map { old in added.map { isAlike(old, $0, language: language) } }
        var table = Array(repeating: Array(repeating: 0, count: added.count + 1), count: gone.count + 1)
        for i in stride(from: gone.count - 1, through: 0, by: -1) {
            for j in stride(from: added.count - 1, through: 0, by: -1) {
                table[i][j] = alike[i][j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }

        var changes: [Change] = []
        var oldRun: [String] = []
        var newRun: [String] = []
        var newRunIndexes: [Int] = []
        /// Turns the unpaired lines collected so far into changes. Removed code is noted above `next`,
        /// the line that now sits where it was.
        func flush(next: Int) {
            if !oldRun.isEmpty || !newRun.isEmpty {
                // Removed lines are written above whatever replaced them, so they come first.
                if !oldRun.isEmpty, let removal = makeChange(gone: oldRun, added: [], addedIndexes: [],
                                                             anchor: newRunIndexes.first ?? next, language: language) {
                    changes.append(removal)
                }
                if !newRun.isEmpty, let addition = makeChange(gone: [], added: newRun, addedIndexes: newRunIndexes,
                                                              anchor: next, language: language) {
                    changes.append(addition)
                }
            }
            oldRun = []
            newRun = []
            newRunIndexes = []
        }

        var i = 0
        var j = 0
        while i < gone.count || j < added.count {
            if i < gone.count, j < added.count, alike[i][j], table[i][j] == table[i + 1][j + 1] + 1 {
                flush(next: addedIndexes[j])
                if let pair = makeChange(gone: [gone[i]], added: [added[j]], addedIndexes: [addedIndexes[j]],
                                         anchor: addedIndexes[j], language: language) {
                    changes.append(pair)
                }
                i += 1
                j += 1
            } else if j < added.count, i == gone.count || table[i][j + 1] >= table[i + 1][j] {
                newRun.append(added[j])
                newRunIndexes.append(addedIndexes[j])
                j += 1
            } else {
                oldRun.append(gone[i])
                i += 1
            }
        }
        flush(next: anchor)
        return changes
    }

    /// True when `new` looks like an edited `old`: the same line with a comment marker taken off,
    /// an assignment to the same variable, or mostly the same words.
    private static func isAlike(_ old: String, _ new: String, language: ScriptLanguage) -> Bool {
        let a = old.trimmed
        let b = new.trimmed
        guard !a.isEmpty, !b.isEmpty else { return false }
        if uncommented(old, language: language) == b { return true }
        let assignment = #"^(?:local\s+|export\s+|declare\s+\S+\s+|readonly\s+|\$)?([A-Za-z_]\w*)\s*="#
        if let left = a.firstMatch(assignment)?[1], let right = b.firstMatch(assignment)?[1] { return left == right }
        let words = { (text: String) in Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)) }
        let oldWords = words(a)
        let newWords = words(b)
        let union = oldWords.union(newWords).count
        guard union > 0 else { return false }
        let shared = Double(oldWords.intersection(newWords).count) / Double(union)
        // The same command with arguments added or changed (`print(text)` → `print(text, file=sys.stderr)`)
        // is still that line, edited.
        let command = { (text: String) in text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.first }
        if let first = command(a), first == command(b), shared >= 0.3 { return true }
        return shared >= 0.5
    }

    /// Turns a hunk into a `Change`, or nil when only blank lines or comments changed.
    private static func makeChange(gone: [String], added: [String], addedIndexes: [Int], anchor: Int,
                                   language: ScriptLanguage) -> Change? {
        // Blank lines at either end of an added block aren't part of the change; the marker should
        // sit on the first real line.
        var first = 0
        var last = added.count
        while first < last, added[first].trimmed.isEmpty { first += 1 }
        while last > first, added[last - 1].trimmed.isEmpty { last -= 1 }
        let kept = Array(added[first..<last])
        let start = kept.isEmpty ? anchor : addedIndexes[first]

        let isComment = { (line: String) in
            line.trimmed.isEmpty || language.lineCommentPrefixes.contains { line.trimmed.hasPrefix($0) }
        }
        // Code that was commented out in the previous version and is live again.
        let reEnabled = !kept.isEmpty && !gone.isEmpty && kept.allSatisfy { line in
            line.trimmed.isEmpty || gone.contains { uncommented($0, language: language) == line.trimmed }
        }
        // Comments and blank lines alone aren't code changes.
        if !reEnabled, gone.allSatisfy(isComment), kept.allSatisfy(isComment) { return nil }

        if kept.isEmpty {
            return Change(kind: .removed, start: start, count: 0, oldLines: gone, newLines: [])
        }
        let kind: Kind = reEnabled ? .reEnabled : gone.allSatisfy(isComment) ? .new : .changed
        return Change(kind: kind, start: start, count: kept.count, oldLines: gone, newLines: kept)
    }

    /// `# echo hi` → `echo hi`: a commented-out line without its comment marker.
    private static func uncommented(_ line: String, language: ScriptLanguage) -> String? {
        let trimmed = line.trimmed
        guard let prefix = language.lineCommentPrefixes.first(where: { trimmed.hasPrefix($0) }) else { return nil }
        return String(trimmed.dropFirst(prefix.count)).trimmed
    }

    // -------------------------------------------------------------------------
    // MARK: Writing the markers
    // -------------------------------------------------------------------------

    /// Lines longer than this don't push the end-of-line marker column out for everyone else.
    private static let longestAlignedLine = 100

    /// Adds a marker for each change to `body`, using `version` (e.g. "1.1") in every marker.
    static func apply(_ changes: [Change], to body: String, version: String, language: ScriptLanguage) -> Marked {
        let marker = commentMarker(for: language)
        let lines = lines(body)
        let safety = Safety(lines: lines, language: language)

        // 1. Decide where each change's marker goes: on the end of its line, or on new lines above.
        var trailing: [Int: Change] = [:]
        var above: [Int: [Change]] = [:]
        var skipped: [Change] = []
        for change in changes {
            if !change.isRemoval, change.count == 1, safety.canAppend(at: change.start) {
                trailing[change.start] = change
            } else if let line = safety.insertionPoint(atOrAbove: change.start) {
                above[line, default: []].append(change)
            } else {
                skipped.append(change)
            }
        }

        // 2. One column for every end-of-line marker: two spaces past the longest marked line
        //    (ignoring very long lines, which just get two spaces).
        let widths = trailing.keys.map { lines[$0].count }.filter { $0 <= longestAlignedLine }
        let column = (widths.max() ?? 0) + 2

        // 3. Build the marked body.
        var output: [String] = []
        output.reserveCapacity(lines.count + changes.count * 3)
        var added = Set<Int>()
        var trailingLengths: [Int: Int] = [:]

        /// Writes the comment lines for the changes anchored above line `index`.
        func writeAbove(_ index: Int) {
            guard let anchored = above[index] else { return }
            let indent = index < lines.count ? String(lines[index].prefix { $0 == " " || $0 == "\t" }) : ""
            for change in anchored {
                for comment in blockComment(for: change, version: version, marker: marker) {
                    added.insert(output.count)
                    output.append(indent + comment)
                }
            }
        }

        for (index, line) in lines.enumerated() {
            writeAbove(index)
            if let change = trailing[index] {
                trailingLengths[output.count] = line.count
                let padding = String(repeating: " ", count: max(2, column - line.count))
                output.append(line + padding + markerText(for: change, version: version, marker: marker))
            } else {
                output.append(line)
            }
        }
        // Code removed from the very end of the script.
        writeAbove(lines.count)

        return Marked(text: output.joined(separator: "\n"), addedLines: added, trailing: trailingLengths,
                      skipped: skipped, markerCount: changes.count - skipped.count)
    }

    /// `# >>> v1.1 CHANGED: was 10` — the marker that ends a line.
    private static func markerText(for change: Change, version: String, marker: String) -> String {
        let note = change.note.trimmed
        return "\(marker) >>> v\(version) \(change.kind.rawValue)" + (note.isEmpty ? "" : ": \(note)")
    }

    /// Most removed lines shown in a REMOVED block; any more are summed up in one line.
    private static let removedLinesShown = 30

    /// The comment lines written above a block, or where removed code used to be.
    private static func blockComment(for change: Change, version: String, marker: String) -> [String] {
        let note = change.note.trimmed
        let size = change.isRemoval
            ? (change.oldLines.count > 1 ? " (\(change.oldLines.count) lines)" : "")
            : (change.count > 1 ? " (\(change.count) lines)" : "")
        var lines = ["\(marker) >>> v\(version) \(change.kind.rawValue)\(size)" + (note.isEmpty ? "" : ": \(note)")]
        guard change.isRemoval else { return lines }

        // What the removed code was, as comments, with its own indentation kept relative to the block.
        let code = change.oldLines.filter { !$0.trimmed.isEmpty }
        let indent = code.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        for line in code.prefix(removedLinesShown) {
            let text = String(line.dropFirst(indent)).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            lines.append("\(marker)   was: \(text)")
        }
        if code.count > removedLinesShown {
            lines.append("\(marker)   … and \(code.count - removedLinesShown) more lines")
        }
        return lines
    }

    // -------------------------------------------------------------------------
    // MARK: Where a marker can safely go
    // -------------------------------------------------------------------------

    /// Works out, line by line, where a comment can be added without changing what the script does.
    /// A comment written inside a heredoc, a multi-line string or a block comment would become data,
    /// and one after a trailing `\` would end the command early.
    private struct Safety {
        /// `starts[i]`: line `i` starts a new statement, outside any data or open quote.
        private var starts: [Bool] = []
        /// `ends[i]`: after line `i` the script is back at a statement boundary, quotes closed.
        private var ends: [Bool] = []
        /// `isComment[i]`: line `i` is already a whole-line comment.
        private var isComment: [Bool] = []
        private let lines: [String]

        init(lines: [String], language: ScriptLanguage) {
            self.lines = lines
            var scanner = CodeScanner(language: language)
            var quote = QuoteTracker(language: language)
            for line in lines {
                let trimmed = line.trimmed
                starts.append(scanner.isAtStatementStart && !quote.isOpen)
                isComment.append(language.lineCommentPrefixes.contains { trimmed.hasPrefix($0) })
                // Quotes only matter in code: heredoc text and block comments are data, so their
                // apostrophes must not count as opening a string.
                let wasInData = scanner.isInData
                scanner.consume(line)
                if !wasInData { quote.consume(line) }
                // Opening a heredoc or a Python triple-quoted string is the scanner's job; its quotes
                // would otherwise look like one left open.
                if scanner.isInData { quote.reset() }
                ends.append(scanner.isAtStatementStart && !quote.isOpen)
            }
            // After the last line: code removed from the end can be noted there if the script ends cleanly.
            starts.append(scanner.isAtStatementStart && !quote.isOpen)
        }

        /// True when line `index` can have a marker added to its end.
        func canAppend(at index: Int) -> Bool {
            guard index < lines.count, !lines[index].trimmed.isEmpty else { return false }
            return starts[index] && ends[index]
        }

        /// The nearest line at or above `index` that a whole comment line can go above.
        func insertionPoint(atOrAbove index: Int) -> Int? {
            var line = min(index, lines.count)
            while line >= 0 {
                if starts[line] { return line }
                line -= 1
            }
            return nil
        }
    }

    /// Follows quotes across lines, so a comment is never placed inside a string that carries on to
    /// the next line (`echo "line one` / `line two"`). Backslash escapes and comments are respected.
    private struct QuoteTracker {
        private let quotes: Set<Character>
        private let commentMarker: String
        private let escape: Character
        /// Shells only treat `#` as a comment at the start of a word.
        private let commentNeedsWordStart: Bool
        private(set) var open: Character?

        var isOpen: Bool { open != nil }

        init(language: ScriptLanguage) {
            switch language {
            // AppleScript strings only use double quotes; `'` is just an apostrophe.
            case .appleScript: quotes = ["\""]
            case .javaScript: quotes = ["\"", "'", "`"]
            default: quotes = ["\"", "'"]
            }
            commentMarker = ScriptChangeMarkers.commentMarker(for: language)
            // PowerShell escapes with a backtick; everything else with a backslash.
            escape = language == .powerShell ? "`" : "\\"
            commentNeedsWordStart = language.isShell
        }

        mutating func reset() { open = nil }

        mutating func consume(_ line: String) {
            var previous: Character = " "
            var escaped = false
            var index = line.startIndex
            while index < line.endIndex {
                let character = line[index]
                defer {
                    previous = character
                    index = line.index(after: index)
                }
                if escaped { escaped = false; continue }
                if let current = open {
                    // Single quotes in shells take everything literally, backslashes included.
                    if character == escape, current != "'" { escaped = true; continue }
                    if character == current { open = nil }
                    continue
                }
                if character == escape { escaped = true; continue }
                // A comment outside quotes ends the code on this line. In shells `#` only starts a
                // comment at the start of a word, so `${#array[@]}` isn't one.
                if line[index...].hasPrefix(commentMarker), !commentNeedsWordStart || previous.isWhitespace {
                    return
                }
                if quotes.contains(character) { open = character }
            }
        }
    }

    // -------------------------------------------------------------------------
    // MARK: Checking the result
    // -------------------------------------------------------------------------

    /// Throws unless taking the markers back out of `marked` gives exactly `original`, and there's one
    /// marker for every change that was marked. This is the skill's "count the markers" check, done
    /// before every save.
    static func verify(original: String, marked: Marked, version: String, language: ScriptLanguage) throws {
        let marker = commentMarker(for: language)
        let markedLines = lines(marked.text)
        var restored: [String] = []
        restored.reserveCapacity(markedLines.count)
        for (index, line) in markedLines.enumerated() {
            if marked.addedLines.contains(index) {
                // Every added line must be a comment, or it could run.
                guard line.trimmed.hasPrefix(marker) else {
                    throw ScriptIntegrity.Failure(message: "Change marker line \(index + 1) isn't a comment.")
                }
                continue
            }
            if let length = marked.trailing[index] {
                // The line as it was, then only spaces and the marker.
                let rest = String(line.dropFirst(length))
                guard rest.firstMatch("^ +" + NSRegularExpression.escapedPattern(for: marker) + " >>> v") != nil else {
                    throw ScriptIntegrity.Failure(message: "The change marker on line \(index + 1) changed the code.")
                }
                restored.append(String(line.prefix(length)))
                continue
            }
            restored.append(line)
        }
        if restored != lines(original) {
            throw ScriptIntegrity.Failure(message: "Adding the change markers changed the code.")
        }
        // Markers already in the script for this version (e.g. from an earlier save) aren't new ones.
        let written = markers(in: marked.text, version: version, language: language).count
            - markers(in: original, version: version, language: language).count
        if written != marked.markerCount {
            throw ScriptIntegrity.Failure(message: "\(marked.markerCount) change(s) were marked, but \(written) "
                + "v\(version) marker(s) were found in the script.")
        }
    }

    /// Runs the shell's own syntax check (`zsh -n`, `bash -n`, `sh -n`) on `text`. Returns the error,
    /// or nil when it passes or the language has no check here.
    static func syntaxError(in text: String, language: ScriptLanguage) -> String? {
        let shell: String
        switch language {
        case .zsh: shell = "/bin/zsh"
        case .bash: shell = "/bin/bash"
        case .sh: shell = "/bin/sh"
        default: return nil
        }
        // A temporary file rather than stdin, so a long script can't fill the pipe while we wait.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("syntax-\(UUID().uuidString).sh")
        do {
            try Data(text.utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-n", file.path]
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            // Read before waiting, so lots of errors can't fill the pipe and stall the shell.
            let output = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus != 0 else { return nil }
            let message = String(decoding: output, as: UTF8.self)
                .replacingOccurrences(of: file.path, with: "script").trimmed
            return message.isEmpty ? "\(shell) -n failed" : message
        } catch {
            // The check couldn't run at all (e.g. the shell is missing); don't block saving for that.
            return nil
        }
    }

    // -------------------------------------------------------------------------
    // MARK: Reading markers back
    // -------------------------------------------------------------------------

    /// A marker found in a script: the line it's on (from 1), its kind and note.
    struct Found: Hashable {
        let line: Int
        let kind: String
        let note: String
    }

    /// Every `>>> v<version> KIND` marker in `text`, in order.
    static func markers(in text: String, version: String, language: ScriptLanguage) -> [Found] {
        let marker = NSRegularExpression.escapedPattern(for: commentMarker(for: language))
        let kinds = Kind.allCases.map { NSRegularExpression.escapedPattern(for: $0.rawValue) }.joined(separator: "|")
        let pattern = marker + " >>> v" + NSRegularExpression.escapedPattern(for: version)
            + " (" + kinds + #")(?: \(\d+ lines\))?(?::\s*(.*?))?(?=\s*$|\s+"# + marker + " >>> v)"
        var found: [Found] = []
        for (index, line) in lines(text).enumerated() where line.contains(">>> v\(version) ") {
            for match in line.allMatches(pattern) {
                found.append(Found(line: index + 1, kind: match[1], note: match[2].trimmed))
            }
        }
        return found
    }

    /// How many markers each version has in `text`, oldest version first, e.g. [("1.1", 4), ("1.2", 2)].
    static func markerVersions(in text: String, language: ScriptLanguage) -> [(version: String, count: Int)] {
        let marker = NSRegularExpression.escapedPattern(for: commentMarker(for: language))
        let kinds = Kind.allCases.map(\.rawValue).joined(separator: "|")
        var counts: [String: Int] = [:]
        for match in text.allMatches(marker + #" >>> v(\d+(?:\.\d+)*) (?:"# + kinds + #")\b"#) {
            counts[match[1], default: 0] += 1
        }
        return counts.sorted { VersionBump.compare($0.key, $1.key) == .orderedAscending }
            .map { (version: $0.key, count: $0.value) }
    }

    /// Indexes (from 0) of the lines in `text` that carry a `version` marker, or are the `was:` lines
    /// under one, for highlighting in the preview.
    static func markedLines(in text: String, version: String, language: ScriptLanguage) -> Set<Int> {
        let marker = commentMarker(for: language)
        var result = Set<Int>()
        var inRemovedBlock = false
        for (index, line) in lines(text).enumerated() {
            if line.contains("\(marker) >>> v\(version) ") {
                result.insert(index)
                inRemovedBlock = isMarkerLine(line, marker: marker) && line.contains(" \(Kind.removed.rawValue)")
            } else if inRemovedBlock, isWasLine(line, marker: marker) {
                result.insert(index)
            } else {
                inRemovedBlock = false
            }
        }
        return result
    }

    // -------------------------------------------------------------------------
    // MARK: Helpers
    // -------------------------------------------------------------------------

    /// The line comment used for markers: `#`, `--` for AppleScript, `//` for JavaScript.
    static func commentMarker(for language: ScriptLanguage) -> String {
        switch language {
        case .appleScript: "--"
        case .javaScript: "//"
        default: "#"
        }
    }

    /// A whole-line marker comment, such as `# >>> v1.1 NEW (6 lines): …`.
    private static func isMarkerLine(_ line: String, marker: String) -> Bool {
        line.trimmed.hasPrefix("\(marker) >>> v")
    }

    /// A `#   was: …` or `#   … and 4 more lines` line under a REMOVED marker.
    private static func isWasLine(_ line: String, marker: String) -> Bool {
        let trimmed = line.trimmed
        return trimmed.hasPrefix("\(marker)   was:") || trimmed.hasPrefix("\(marker)   … and ")
    }

    /// `x=1    # >>> v1.1 CHANGED: was 2` → `x=1`, with trailing spaces removed too. Removes every
    /// end-of-line marker, so a line marked in v1.1 and again in v1.2 compares as its code alone.
    private static func stripTrailingMarkers(_ line: String, marker: String) -> String {
        var text = line
        if !isMarkerLine(text, marker: marker), let range = text.range(of: " \(marker) >>> v") {
            text = String(text[..<range.lowerBound])
        }
        return text.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
    }

    /// Lines with `\r\n` treated as `\n`.
    private static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }
}
