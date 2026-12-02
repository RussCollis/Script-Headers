import Foundation
import Observation

/// One opened script or extension attribute and the header being built for it.
@Observable
final class HeaderDocument: Identifiable {
    /// Prose fields that are worked out from the code but can be edited.
    enum Generated: String, CaseIterable {
        case output = "Output"
        case deployment = "Deployment"
        case requirements = "Requirements"
    }

    let id = UUID()
    /// Where the script was opened from; nil for scripts pasted from the clipboard or loaded from Jamf Pro.
    var url: URL?
    /// The Jamf Pro script or extension attribute this was loaded from, if any.
    private(set) var jamfSource: JamfSource?
    /// Parameter labels from the Jamf Pro script settings, which name parameters better than the code can.
    private var jamfParameterLabels: [Int: String] = [:]
    /// The Info, Notes or Description saved in Jamf Pro, used when the script has no description.
    private var jamfNotes = ""
    var fileName: String
    private(set) var originalText: String
    private(set) var split: ScriptSplit
    private(set) var parsed: ParsedHeader
    private(set) var analysis: ScriptAnalysis

    var language: ScriptLanguage {
        didSet { if language != oldValue { load(originalText) } }
    }
    var kind: ScriptKind

    // Jamf Pro deployment
    var trigger: JamfTrigger = .recurringCheckIn
    var customEvent = ""
    var frequency: ExecutionFrequency = .oncePerComputer
    var dataType: EADataType = .string
    var minimumOS = UserDefaults.standard.string(forKey: "minimumOS") ?? "macOS 13 Ventura"

    // Header values
    /// The script's original author. Never guessed: "Unknown" unless the existing header names one.
    var author = HeaderDocument.unknownAuthor
    /// Who is adding or updating the header; recorded in Updated and the Change Log.
    var updatedBy = UserDefaults.standard.string(forKey: "updatedBy") ?? "Russell Collis"
    var descriptionText = ""
    var created = HeaderDate.today
    var bump: VersionBump = .patch
    var changeNote = UserDefaults.standard.bool(forKey: HeaderDocument.rebuildKey)
        ? HeaderDocument.rebuildNote : HeaderDocument.updateNote
    var parameters: [HeaderRow] = []
    var sections: [HeaderRow] = []
    var exitCodes: [HeaderRow] = []
    /// Text typed over (or kept from the existing header for) a generated field.
    var overrides: [Generated: String] = [:]

    static let standardDisclaimer = "Provided as is, without warranty of any kind. Test in a non-production "
        + "environment before deploying. Use at your own risk."
    var includeDisclaimer = UserDefaults.standard.object(forKey: "includeDisclaimer") as? Bool ?? true
    /// Rebuilds an existing header in the current format from the code instead of keeping its wording.
    /// Description, author, created date and change log are always kept.
    var rebuildsExistingHeader = UserDefaults.standard.bool(forKey: HeaderDocument.rebuildKey) {
        didSet {
            guard rebuildsExistingHeader != oldValue else { return }
            seed()
            if hasHouseHeader {
                changeNote = rebuildsExistingHeader ? Self.rebuildNote : Self.updateNote
            }
        }
    }
    static let rebuildKey = "rebuildExistingHeaders"
    static let rebuildNote = "Updated header"
    static let updateNote = "Updated header"
    var disclaimerText = UserDefaults.standard.string(forKey: "disclaimer") ?? HeaderDocument.standardDisclaimer

    /// Whether the header, comments above the code, or both are added. Remembered for the next script.
    var mode = OutputMode(rawValue: UserDefaults.standard.string(forKey: HeaderDocument.modeKey) ?? "") ?? .both {
        didSet {
            // Keep the suggested Change Log note in step with the mode, unless the user has typed their own.
            if changeNote == Self.updateNote(for: oldValue) { changeNote = Self.updateNote(for: mode) }
        }
    }
    static let modeKey = "outputMode"

    /// The suggested Change Log note when an existing header is updated.
    static func updateNote(for mode: OutputMode) -> String {
        switch mode {
        case .both: return "Updated header and added comments"
        case .comments: return "Comments added (no code changed)"
        case .header: return updateNote
        }
    }

    init(text: String, fileName: String, url: URL?) {
        self.url = url
        self.fileName = fileName
        originalText = text
        let language = ScriptLanguage.detect(shebang: text.components(separatedBy: "\n").first, fileName: fileName)
        self.language = language
        let split = ScriptSplit(text: text, language: language)
        let analysis = ScriptAnalyzer.analyse(split.body, language: language)
        self.split = split
        parsed = HeaderParser.parse(split)
        self.analysis = analysis
        kind = analysis.reportsResult ? .extensionAttribute : .script
        seed()
    }

    /// Opens a script or extension attribute read from Jamf Pro.
    convenience init(record: JamfRecord, source: JamfSource) {
        self.init(text: record.contents, fileName: record.item.name, url: nil)
        jamfSource = source
        jamfParameterLabels = record.parameterLabels
        jamfNotes = record.notes
        kind = record.item.kind.scriptKind
        if let dataType = record.dataType { self.dataType = dataType }
        seed()
    }

    /// Re-reads the script, e.g. after saving or changing the language.
    func load(_ text: String) {
        originalText = text
        split = ScriptSplit(text: text, language: language)
        parsed = HeaderParser.parse(split)
        analysis = ScriptAnalyzer.analyse(split.body, language: language)
        seed()
        if let previousText { findChanges(since: previousText) }
    }

    /// Fills the editable values: code first, with useful details folded in from any existing header.
    /// When rebuilding, the existing header's wording is only used where the code has nothing better.
    private func seed() {
        let keepsWording = !rebuildsExistingHeader
        descriptionText = parsed.description.isEmpty ? jamfNotes : parsed.description
        if keepsWording, let disclaimer = parsed.fields[.disclaimer] {
            includeDisclaimer = true
            disclaimerText = disclaimer
        } else if !keepsWording {
            includeDisclaimer = UserDefaults.standard.object(forKey: "includeDisclaimer") as? Bool ?? true
            disclaimerText = UserDefaults.standard.string(forKey: "disclaimer") ?? Self.standardDisclaimer
        }
        author = parsed.fields[.author].flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed } ?? Self.unknownAuthor
        created = parsed.fields[.created].map { HeaderDate.normalise($0) } ?? HeaderDate.today

        overrides = [:]
        if keepsWording {
            if let output = parsed.fields[.output] { overrides[.output] = output }
            if let deployment = parsed.fields[.deployment] { overrides[.deployment] = deployment }
            if let requirements = parsed.fields[.requirements] { overrides[.requirements] = requirements }
        }

        /// Picks the existing meaning or the one read from the code, depending on the mode.
        func meaning(existing: String?, fromCode: String, isGeneric: Bool) -> String {
            guard let existing, !existing.trimmed.isEmpty else { return fromCode }
            // When the code now finds more reasons and the existing wording is just one of them (as an
            // earlier version of this app wrote it), the fuller list from the code is used.
            if let cleaned = ScriptAnalyzer.clean(existing), fromCode.count > cleaned.count,
               fromCode.localizedCaseInsensitiveContains(cleaned) {
                return fromCode
            }
            return keepsWording || isGeneric || fromCode.isEmpty ? existing : fromCode
        }

        // Rows come from the code; existing meanings are kept where the code still has them.
        exitCodes = analysis.exitCodes.map { row in
            let existing = parsed.exitCodes.first { $0.key == row.key }?.value
            return HeaderRow(key: row.key, value: meaning(existing: existing, fromCode: row.value,
                                                          isGeneric: row.value == ScriptAnalyzer.genericFailure))
        }
        parameters = analysis.parameters.map { row in
            let jamfLabel = Int(row.key.dropFirst()).flatMap { jamfParameterLabels[$0] }
            let existing = parsed.parameters.first { $0.key == row.key }?.value
            return HeaderRow(key: row.key, value: jamfLabel ?? meaning(existing: existing, fromCode: row.value,
                                                                       isGeneric: row.value == "Custom parameter"))
        }
        // Parameters labelled in Jamf Pro are documented even if the code reads them indirectly.
        for (number, label) in jamfParameterLabels.sorted(by: { $0.key < $1.key })
        where !parameters.contains(where: { $0.key == "$\(number)" }) {
            parameters.append(HeaderRow(key: "$\(number)", value: label))
        }
        parameters.sort { (Int($0.key.dropFirst()) ?? 0) < (Int($1.key.dropFirst()) ?? 0) }
        if analysis.sections.isEmpty {
            sections = parsed.sections
        } else {
            sections = analysis.sections.map { row in
                // Hand-written summaries are kept; function lists are refreshed from the code.
                let existing = parsed.sections.first { $0.key.lowercased() == row.key.lowercased() }?.value
                let kept = existing.flatMap { $0.isEmpty || $0.contains("Functions:") ? nil : $0 }
                return HeaderRow(key: row.key, value: meaning(existing: kept, fromCode: row.value, isGeneric: false))
            }
        }
    }

    // MARK: - Version

    static let unknownAuthor = "Unknown"
    /// Version assumed for a script that has never had one.
    static let assumedVersion = "1.0.0"
    static let headerAddedNote = "Header added"

    /// The Change Log note for a script that had no header.
    var addedNote: String { mode == .both ? "Header and comments added" : Self.headerAddedNote }

    /// The version in the existing header, if there is one.
    var existingVersion: String? { parsed.version }

    /// True when the script already has a header in the house format, so this is an update.
    var hasHouseHeader: Bool { parsed.fields[.scriptName] != nil }

    /// Adding or updating the header is a change, so the version is bumped. Just Comments leaves the
    /// header alone, so the version stays as it is.
    var version: String {
        mode.includesHeader || marksChanges ? bump.apply(to: existingVersion ?? Self.assumedVersion) : existingVersion ?? ""
    }

    /// The Change Log: earlier entries plus one for this change.
    var changeLog: [ChangeLogEntry] {
        var entries = parsed.changeLog.map { entry in
            var entry = entry
            // An entry with no author was written by the header's author, when the header names one.
            if entry.author.isEmpty { entry.author = parsed.fields[.author].map(\.trimmed).flatMap { $0.isEmpty ? nil : $0 } ?? Self.unknownAuthor }
            return entry
        }
        let note = hasHouseHeader || marksChanges ? changeNote.trimmed : addedNote
        entries.append(ChangeLogEntry(version: version, date: HeaderDate.today, author: updatedBy.trimmed, note: note))
        return entries
    }

    // MARK: - Generated text

    func text(for field: Generated) -> String {
        overrides[field] ?? generated(field)
    }

    func isOverridden(_ field: Generated) -> Bool {
        overrides[field] != nil
    }

    /// The value worked out from the code and the Jamf Pro settings.
    func generated(_ field: Generated) -> String {
        switch field {
        case .output:
            if kind == .extensionAttribute {
                return (["<result>…</result> on stdout, read into Jamf Pro inventory"] + analysis.outputs)
                    .joined(separator: "\n")
            }
            return analysis.outputs.isEmpty ? "None (stdout only)" : analysis.outputs.joined(separator: "\n")
        case .deployment:
            if kind == .extensionAttribute {
                return "Jamf Pro computer extension attribute (Input Type: Script, Data Type: \(dataType.rawValue)). "
                    + "Runs as root on every inventory update (recon)."
            }
            let when: String = switch trigger {
            case .recurringCheckIn: "triggered at recurring check-in"
            case .login: "triggered at login"
            case .startup: "triggered at startup"
            case .enrolmentComplete: "triggered at enrolment complete"
            case .selfService: "made available in Self Service"
            case .customEvent: "triggered by the custom event \"\(customEvent.trimmed)\""
            case .manual: "run manually (sudo jamf policy -id <ID>)"
            }
            var text = "Jamf Pro policy, \(when), \(frequency.rawValue.lowercased()). Runs as root."
            if analysis.usesConsoleUser { text += " Parts run as the console user (launchctl asuser)." }
            return text
        case .requirements:
            var lines = ["\(minimumOS) or later"]
            lines.append(analysis.checksForRoot ? "Root privileges (checked by the script)"
                                                : "Root privileges (Jamf Pro runs scripts as root)")
            if !analysis.requiredBinaries.isEmpty { lines.append("Uses: " + analysis.requiredBinaries.joined(separator: ", ")) }
            if !analysis.optionalBinaries.isEmpty { lines.append("Optional: " + analysis.optionalBinaries.joined(separator: ", ")) }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: - Result

    var header: ScriptHeader {
        ScriptHeader(scriptName: fileName, description: descriptionText.trimmed, author: author.trimmed,
                     version: version, created: created, updated: "\(HeaderDate.today) by \(updatedBy.trimmed)",
                     output: text(for: .output), deployment: text(for: .deployment),
                     parameters: parameters.filter { !$0.key.trimmed.isEmpty },
                     sections: sections.filter { !$0.key.trimmed.isEmpty },
                     requirements: text(for: .requirements),
                     exitCodes: exitCodes.filter { !$0.key.trimmed.isEmpty },
                     results: kind == .extensionAttribute ? analysis.results : [],
                     disclaimer: includeDisclaimer ? disclaimerText.trimmed : "",
                     changeLog: changeLog,
                     extraFields: parsed.extraFields, notes: headerNotes,
                     customSections: parsed.customSections)
    }

    /// The script as it will be saved, with what was added marked for the preview.
    struct Output {
        var text: String
        /// Lines from the top that make up the new header; 0 when the header isn't changed.
        var headerLineCount: Int
        /// Indexes of the comment lines added above the code.
        var commentLines: Set<Int>
        /// Indexes of the lines carrying this version's change markers.
        var markerLines: Set<Int> = []
    }

    var output: Output {
        let exitMeanings = Dictionary(exitCodes.map { ($0.key.trimmed, $0.value) }, uniquingKeysWith: { first, _ in first })
        // With a previous version to compare against, the code below the header carries the change markers.
        let split = workingSplit
        var result: Output
        switch mode {
        case .header:
            result = Output(text: HeaderRenderer.apply(header, to: split, language: language),
                            headerLineCount: headerLineCount, commentLines: [])
        case .comments:
            // The original text, header and all, with comment lines added above the code.
            let text = originalText.replacingOccurrences(of: "\r\n", with: "\n")
            let commented = ScriptCommenter.comment(text, language: language, exitMeanings: exitMeanings)
            result = Output(text: commented.text, headerLineCount: 0, commentLines: commented.addedLines)
        case .both:
            let headerLines = headerLineCount
            let commented = ScriptCommenter.comment(HeaderRenderer.apply(header, to: split, language: language),
                                                    language: language, exitMeanings: exitMeanings,
                                                    protectedLines: headerLines)
            result = Output(text: commented.text, headerLineCount: headerLines, commentLines: commented.addedLines)
        }
        if marksChanges {
            result.markerLines = ScriptChangeMarkers.markedLines(in: result.text, version: markerVersion, language: language)
        }
        return result
    }

    var rendered: String { output.text }

    /// The script as it will be written, once `ScriptIntegrity` has confirmed that every line of the
    /// original code is still there, in order, however long the script is. Every path that writes or
    /// sends the script (Save, Save As, Download, Copy, Update in Jamf Pro) goes through this, so a
    /// header or comment rule that misreads a script can never cut code off.
    func verifiedText() throws -> String {
        let output = self.output
        var original = originalText
        if let marked {
            // The skill's checks: taking the markers out gives back the code exactly, one marker per
            // change, and the shell still accepts the script.
            try ScriptChangeMarkers.verify(original: split.body, marked: marked, version: markerVersion, language: language)
            original = try originalWithMarkers(marked)
            if let error = ScriptChangeMarkers.syntaxError(in: output.text, language: language),
               ScriptChangeMarkers.syntaxError(in: originalText, language: language) == nil {
                throw ScriptIntegrity.Failure(message: "The marked script fails the syntax check:\n\(error)")
            }
        }
        // The markers are part of the code now (on the end of lines), so the code is checked against
        // the original with them added.
        try ScriptIntegrity.verify(original: original, updated: output.text, language: language,
                                   addedLines: mode == .comments ? output.commentLines : nil)
        return output.text
    }

    /// Line count of the new header, used to highlight it in the preview.
    var headerLineCount: Int {
        HeaderRenderer.leadingLines(header, to: split, language: language).count
    }

    /// What Save does, in words for the confirmation.
    var saveSummary: String {
        if marksChanges {
            return "The file is overwritten with version \(version), with \(changeCount) change marker(s) for v\(markerVersion). "
                + "Markers are comments, so what the code does isn't changed."
        }
        return switch mode {
        case .header: "The file is overwritten with version \(version). The code below the header isn't changed."
        case .comments: "Comment lines are added above the code. The header and every line of code are left as they are."
        case .both: "The file is overwritten with version \(version), with comment lines added above the code. No line of code is changed."
        }
    }

    // MARK: - README

    /// A Markdown README describing the script, built from the header fields.
    var readme: String {
        ReadmeRenderer.markdown(for: self)
    }

    /// How the script works, written by Apple Intelligence; nil until Write README has been used.
    var readmeInsights: ReadmeInsights?
    /// True while Apple Intelligence is writing the README.
    private(set) var isWritingReadme = false

    /// Asks Apple Intelligence to explain the script for the README. The facts in the README are unchanged.
    func writeReadme() async throws {
        if let reason = ReadmeWriter.unavailableReason {
            throw NSError(domain: "ReadmeWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        isWritingReadme = true
        defer { isWritingReadme = false }
        readmeInsights = try await ReadmeWriter.insights(for: self)
    }

    /// `install_chrome.sh` → `install_chrome README.md`.
    var readmeFileName: String {
        let base = (fileName as NSString).deletingPathExtension
        return (base.isEmpty ? fileName : base) + " README.md"
    }

    /// Folder name for exporting the script and README bundle (e.g. "Installomator").
    var exportFolderName: String {
        let base = (fileName as NSString).deletingPathExtension
        return base.isEmpty ? fileName : base
    }

    /// Jamf Pro Cloud web URL if opened from Jamf Pro or found in original text.
    var jamfWebURL: URL? {
        if let source = jamfSource, let url = source.webURL {
            return url
        }
        if let match = originalText.firstMatch(#"https?://[^\s"'<>()]+(?:jamfcloud\.com|/view/settings/computer-management/)[^\s"'<>()]+"#) {
            return URL(string: match[0])
        }
        return nil
    }

    /// Exports both the script and its Markdown README into a folder named after the script inside `parentDirectory`.
    @discardableResult
    func exportToFolder(in parentDirectory: URL) throws -> URL {
        // Checked before the folder is made, so a refused script leaves nothing behind.
        let script = try verifiedText()
        let folderURL = parentDirectory.appendingPathComponent(exportFolderName, isDirectory: true)
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: folderURL.path) {
            try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
        }

        // 1. Write the script file as plain text (`install_chrome.sh` → `install_chrome.txt`)
        //    so it opens in any text editor and is safe to attach or share.
        let scriptURL = folderURL.appendingPathComponent(exportFolderName).appendingPathExtension("txt")
        try Self.write(script, to: scriptURL, makeExecutable: false)

        // 2. Write the README file
        let readmeURL = folderURL.appendingPathComponent("README.md")
        try Data(readme.utf8).write(to: readmeURL, options: .atomic)

        return folderURL
    }

    /// Fields the user should confirm before saving, as the skill asks.
    var checks: [String] {
        var items: [String] = []
        if !mode.includesHeader {
            // Only the code is touched, so the header's fields don't need checking.
            if split.shebang == nil, language.isShell {
                items.append("There's no shebang, so Jamf Pro runs this with /bin/sh. Script Scribe won't add one.")
            }
            items.append("Comments are written by fixed rules. Read them in the preview before saving.")
            return items
        }
        if url == nil, jamfSource == nil { items.append("The file name \"\(fileName)\" was guessed. Check Script Name.") }
        if descriptionText.trimmed.isEmpty { items.append("Add a description of what the script does and why.") }
        if !isOverridden(.requirements) { items.append("The minimum OS (\(minimumOS)) is assumed. Confirm it.") }
        if existingVersion == nil {
            items.append("No version was found, so \(Self.assumedVersion) is assumed and this becomes \(version).")
        }
        if author == Self.unknownAuthor { items.append("No author was found, so Author is left as Unknown.") }
        let unexplained = exitCodes.filter { $0.value.trimmed.isEmpty || $0.value == ScriptAnalyzer.genericFailure }
        if !unexplained.isEmpty {
            items.append("Describe exit code \(unexplained.map(\.key).joined(separator: ", ")).")
        }
        let bare = sections.filter { $0.value.trimmed.isEmpty }
        if !bare.isEmpty { items.append("Add summaries for \(bare.count) section(s).") }
        if parameters.contains(where: { $0.value == "Custom parameter" }) {
            items.append("Give each Jamf parameter the label used in its Jamf Pro script settings.")
        }
        if kind == .script, trigger == .customEvent, customEvent.trimmed.isEmpty {
            items.append("Enter the custom event name.")
        }
        if hasHouseHeader, changeNote.trimmed.isEmpty { items.append("Describe this change for the Change Log.") }
        if split.shebang == nil, language.isShell {
            items.append("There's no shebang, so Jamf Pro runs this with /bin/sh. Script Scribe won't add one.")
        }
        items += changeMarkerChecks
        items += privacyWarnings
        return items
    }

    /// Emails, secrets and hostnames shouldn't be in a header unless asked for.
    private var privacyWarnings: [String] {
        let text = HeaderRenderer.content(header, width: 78).joined(separator: "\n")
        var items: [String] = []
        if text.firstMatch(#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, options: [.caseInsensitive]) != nil {
            items.append("The header contains an email address. Remove it unless it's meant to be there.")
        }
        if text.firstMatch(#"(?:api[_ -]?key|token|password|secret|bearer)\s*[:=]"#, options: [.caseInsensitive]) != nil {
            items.append("The header looks like it contains a secret or token. Remove it.")
        }
        if text.firstMatch(#"https?://[^\s/]+\.(?:local|lan|internal|corp)\b|\b[\w-]+\.(?:local|lan|internal|corp)\b"#,
                           options: [.caseInsensitive]) != nil {
            items.append("The header contains an internal hostname. Remove it unless it's needed.")
        }
        return items
    }

    /// When the header was last written to disk in this session.
    private(set) var lastSaved: Date?
    /// The version written by the last save or push, and what the preview was straight afterwards,
    /// so the window can show "Saved" until something else changes.
    private(set) var savedVersion: String?
    private var renderedAfterSave: String?

    /// True when the last save or push is still what's on screen.
    var isUpToDate: Bool { savedVersion != nil && rendered == renderedAfterSave }

    /// The version in words for the window: "1.0.0 → 1.0.1" before saving, "1.0.1 · Saved" after.
    var versionSummary: String {
        if let savedVersion, isUpToDate { return "Version \(savedVersion) · Saved" }
        if !mode.includesHeader { return "Version \(existingVersion ?? "none") · Comments only" }
        return "Version \(existingVersion ?? "\(Self.assumedVersion) (assumed)") → \(version)"
    }

    // MARK: - Saving

    /// Writes the script back to where it was opened, keeping its permissions.
    func save() throws {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        try commit(to: url, makeExecutable: false)
    }

    /// Finishes Save As. The header names the file, so it's written again if the name changed.
    func didSave(to newURL: URL) throws {
        url = newURL
        fileName = newURL.lastPathComponent
        try commit(to: newURL, makeExecutable: true)
    }

    /// Writes the script, then reloads it so the next change is counted from the saved version.
    private func commit(to url: URL, makeExecutable: Bool) throws {
        let text = try verifiedText()
        try Self.write(text, to: url, makeExecutable: makeExecutable)
        didSave(text)
    }

    /// Records that `text` was written to the file or pushed to Jamf Pro, ready for the next change.
    func didSave(_ text: String) {
        // Keep the Jamf Pro settings, which aren't stored in the file.
        let settings = (kind, trigger, customEvent, frequency, dataType, bump)
        rebuildsExistingHeader = UserDefaults.standard.bool(forKey: Self.rebuildKey)
        // The marked changes are now part of the file, so the next change is counted from here.
        let wasMarking = marksChanges
        clearPrevious()
        load(text)
        (kind, trigger, customEvent, frequency, dataType, bump) = settings
        if wasMarking { bump = .patch }
        lastSaved = .now
        savedVersion = parsed.version
        renderedAfterSave = rendered
        UserDefaults.standard.set(updatedBy, forKey: "updatedBy")
        UserDefaults.standard.set(minimumOS, forKey: "minimumOS")
        UserDefaults.standard.set(includeDisclaimer, forKey: "includeDisclaimer")
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
        if includeDisclaimer { UserDefaults.standard.set(disclaimerText, forKey: "disclaimer") }
    }

    /// Writes atomically, then puts back the file's permissions so scripts stay executable.
    static func write(_ text: String, to url: URL, makeExecutable: Bool) throws {
        let manager = FileManager.default
        let existing = (try? manager.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber
        try Data(text.utf8).write(to: url, options: .atomic)
        // Copies saved with Save As get the usual 755.
        let permissions = makeExecutable ? 0o755 : existing?.intValue ?? 0o755
        try? manager.setAttributes([.posixPermissions: NSNumber(value: permissions)], ofItemAtPath: url.path)
    }

    // MARK: - Change markers

    /// The previous version of the script picked with Compare With Previous Version, if any. While
    /// it's set, every change since then is marked in the code (the `script-change-markers` skill).
    private(set) var previousText: String?
    /// Where the previous version came from, for the window ("install_chrome v1.0.sh").
    private(set) var previousName: String?
    /// What changed since the previous version; each change's kind and note can be edited.
    var changes: [ScriptChangeMarkers.Change] = []

    /// True while changes since a previous version are being marked.
    var marksChanges: Bool { previousText != nil }

    /// Starts marking the changes since `text`, the previous version of this script.
    func compare(withPrevious text: String, name: String) {
        previousName = name
        findChanges(since: text)
        // Code changes are a new minor version (v1.0 → v1.1), and the header must be written to
        // carry the Change Key and the Change Log entry.
        if bump == .patch { bump = .minor }
        if mode == .comments { mode = .header }
        changeNote = suggestedChangeNote
    }

    /// Stops marking changes; the script goes back to a header-only update.
    func stopComparing() {
        clearPrevious()
        if bump == .minor { bump = .patch }
        changeNote = Self.updateNote(for: mode)
    }

    private func clearPrevious() {
        previousText = nil
        previousName = nil
        changes = []
    }

    /// Compares the code below the two headers, so a header change alone isn't marked.
    private func findChanges(since text: String) {
        let previous = text.replacingOccurrences(of: "\r\n", with: "\n")
        previousText = previous
        let previousSplit = ScriptSplit(text: previous, language: language)
        changes = ScriptChangeMarkers.changes(from: previousSplit.body, to: split.body, language: language)
    }

    /// The version written in the markers: `1.1` for 1.1.0, as in the skill, otherwise the full version.
    var markerVersion: String {
        let parts = version.split(separator: ".")
        if parts.count == 3, parts[2] == "0" { return parts.prefix(2).joined(separator: ".") }
        return version
    }

    /// Changes that will be marked (all of them unless a change sits where no comment can go).
    var changeCount: Int { changes.count - (marked?.skipped.count ?? 0) }

    /// `grep -n '>>> v1.1 ' install_chrome.sh` — lists this version's markers.
    var grepCommand: String { "grep -n '>>> v\(markerVersion) ' \(fileName)" }

    /// "2 NEW, 1 CHANGED" — the changes counted by kind.
    var changeTally: String {
        ScriptChangeMarkers.Kind.allCases.compactMap { kind in
            let count = changes.filter { $0.kind == kind }.count
            return count == 0 ? nil : "\(count) \(kind.rawValue)"
        }.joined(separator: ", ")
    }

    /// The Change Log note suggested for marked changes.
    var suggestedChangeNote: String {
        // No quotes or grep here: the Change Log table wraps on spaces, and the Change Key says how to list them.
        changes.isEmpty ? "No code changes found" : "Marked v\(markerVersion): \(changeTally)"
    }

    /// The body with this version's markers added; nil when nothing is being compared.
    var marked: ScriptChangeMarkers.Marked? {
        guard marksChanges else { return nil }
        return ScriptChangeMarkers.apply(changes, to: split.body, version: markerVersion, language: language)
    }

    /// `split` with the marked body, used to build the output.
    private var workingSplit: ScriptSplit {
        guard let marked else { return split }
        var working = split
        working.body = marked.text
        return working
    }

    /// The original text with the marked body in place of its body, for the integrity check.
    private func originalWithMarkers(_ marked: ScriptChangeMarkers.Marked) throws -> String {
        let text = originalText.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.hasSuffix(split.body) else {
            throw ScriptIntegrity.Failure(message: "The code below the header couldn't be found to check the change markers.")
        }
        return String(text.dropLast(split.body.count)) + marked.text
    }

    /// The Change Key lines written into the header once a script has markers.
    static func changeKey(for language: ScriptLanguage) -> [String] {
        let marker = ScriptChangeMarkers.commentMarker(for: language)
        return [
            "** Change Key: \"\(marker) >>> vX.Y KIND\" marks a line or block changed in vX.Y **",
            "** KIND: NEW, CHANGED, FIXED, REMOVED or RE-ENABLED **",
            "** List one version: grep -n '>>> vX.Y ' <script> **",
        ]
    }

    /// The header's notes, with the Change Key at the end whenever the script has (or gets) markers.
    /// An existing Change Key is moved rather than repeated.
    private var headerNotes: [String] {
        let key = Self.changeKey(for: language)
        let prefixes = key.compactMap { $0.components(separatedBy: ":").first }
        var notes = parsed.notes.filter { note in !prefixes.contains { note.trimmed.hasPrefix($0) } }
        if marksChanges || !earlierMarkers.isEmpty { notes += key }
        return notes
    }

    /// Markers already in the script from earlier versions, oldest first. They're always kept.
    var earlierMarkers: [(version: String, count: Int)] {
        ScriptChangeMarkers.markerVersions(in: split.body, language: language)
    }

    /// The README's "What changed" section, read back from the script as it will be saved so the line
    /// numbers match `grep -n`.
    var whatChanged: ReadmeRenderer.WhatChanged? {
        guard marksChanges else { return nil }
        let markers = ScriptChangeMarkers.markers(in: rendered, version: markerVersion, language: language)
        let earlier = earlierMarkers.filter { $0.version != markerVersion }
        return ReadmeRenderer.WhatChanged(version: markerVersion, markers: markers, grepCommand: grepCommand,
                                          earlier: earlier)
    }

    /// Things to check before saving marked changes.
    private var changeMarkerChecks: [String] {
        guard marksChanges else { return [] }
        var items: [String] = []
        if changes.isEmpty {
            items.append("No code changes were found since \(previousName ?? "the previous version").")
        }
        if let skipped = marked?.skipped, !skipped.isEmpty {
            items.append("\(skipped.count) change(s) sit where a comment would change the script, so they aren't marked.")
        }
        let unexplained = changes.filter { $0.note.trimmed.isEmpty }.count
        if unexplained > 0 { items.append("Say why for \(unexplained) change(s), so each marker explains itself.") }
        // Markers for this version or later already in the script mean the previous version picked is too old.
        if let newest = earlierMarkers.last?.version,
           VersionBump.compare(newest, markerVersion) != .orderedAscending {
            items.append("The script already has v\(newest) markers. Pick the version saved after them, or change the version.")
        }
        return items
    }
}
