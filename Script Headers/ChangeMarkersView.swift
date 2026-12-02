import SwiftUI
import AppKit

// =============================================================================
// MARK: - Change markers in the window
// =============================================================================

extension ScriptChangeMarkers.Kind {
    /// Status colour from the app theme. Always shown with the kind's symbol, never colour alone.
    var tint: Color {
        switch self {
        case .new: Theme.green
        case .changed: Theme.blue
        case .fixed: Theme.teal
        case .removed: Theme.red
        case .reEnabled: Theme.purple
        }
    }
}

/// Picks the previous version of a script to compare against, from a file or the clipboard.
enum PreviousVersion {
    /// Asks for the previous version's file and starts marking the changes since it.
    /// Returns an error message to show, or nil when it worked or was cancelled.
    @MainActor
    static func pickFile(for document: HeaderDocument) -> String? {
        let panel = NSOpenPanel()
        panel.title = "Compare With Previous Version"
        panel.prompt = "Compare"
        panel.message = "Choose the version of \(document.fileName) before your changes"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = document.url?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Same rules as opening a script: UTF-8 or Latin-1 text, nothing binary.
        guard let data = try? Data(contentsOf: url), !data.contains(0),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return "Couldn't read \(url.lastPathComponent) as a text script."
        }
        document.compare(withPrevious: text, name: url.lastPathComponent)
        return nil
    }

    /// Uses the script on the clipboard as the previous version.
    @MainActor
    static func paste(for document: HeaderDocument) -> String? {
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmed.isEmpty else {
            return "The clipboard doesn't contain any text."
        }
        document.compare(withPrevious: text, name: "the clipboard")
        return nil
    }
}

/// The title of the open script, what it is, and chips summing up what Save will do.
struct DocumentSummaryBar: View {
    let document: HeaderDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: document.fileName,
                       subtitle: "\(document.kind.rawValue) · \(document.language.rawValue) · \(document.versionSummary)") {
                if document.isUpToDate {
                    StatusLabel(text: "Saved", symbol: "checkmark.circle.fill", color: Theme.green)
                }
            }
            ChipRow {
                let checks = document.checks.count
                StatChip(symbol: checks == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                         count: checks, label: checks == 1 ? "check" : "checks",
                         tint: checks == 0 ? Theme.green : Theme.orange)
                if document.mode.includesComments {
                    StatChip(symbol: "text.bubble.fill", count: document.output.commentLines.count,
                             label: "comment lines", tint: Theme.teal)
                }
                if document.marksChanges {
                    StatChip(symbol: "flag.fill", count: document.changeCount,
                             label: "v\(document.markerVersion) markers", tint: Theme.purple)
                }
                ForEach(document.earlierMarkers.filter { !document.marksChanges || $0.version != document.markerVersion },
                        id: \.version) { earlier in
                    StatChip(symbol: "clock.arrow.circlepath", count: earlier.count,
                             label: "v\(earlier.version) markers kept", tint: Theme.grey)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panel)
    }
}

/// The form section for the `script-change-markers` skill: pick the previous version, then give each
/// change its kind and a short reason.
struct ChangeMarkersSection: View {
    @Bindable var document: HeaderDocument
    /// Called with an error message when the previous version couldn't be read.
    let onError: (String) -> Void

    @State private var copiedGrep = false

    var body: some View {
        Section {
            if document.marksChanges {
                comparing
            } else {
                Text("Updating code you've changed? Pick the version from before your changes. Every change "
                     + "gets a # >>> vX.Y marker, and the header and README say what changed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Button {
                        if let error = PreviousVersion.pickFile(for: document) { onError(error) }
                    } label: {
                        Label("Compare With Previous Version…", systemImage: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.panel)
                    Button {
                        if let error = PreviousVersion.paste(for: document) { onError(error) }
                    } label: {
                        Label("Paste Previous", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.panel)
                    .help("Use the script on the clipboard as the version before your changes")
                }
            }
        } header: {
            Text("Change Markers")
        } footer: {
            if document.marksChanges {
                Text("Markers for earlier versions are always kept. Markers are only comments: the code itself isn't changed, and Save checks that.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Not for brand-new scripts, since there's nothing to compare against.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The list of changes while a previous version is being compared.
    @ViewBuilder
    private var comparing: some View {
        LabeledContent("Compared With") {
            HStack {
                Text(document.previousName ?? "")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Stop") { document.stopComparing() }
                    .buttonStyle(.link)
                    .help("Stop marking changes and go back to updating the header only")
            }
        }
        if document.changes.isEmpty {
            StatusLabel(text: "No code changes found", symbol: "equal.circle", color: Theme.grey)
        } else {
            LabeledContent("Found") {
                Text(document.changeTally)
                    .monospacedDigit()
            }
            ForEach($document.changes) { $change in
                ChangeRow(change: $change)
            }
            HStack {
                Text(document.grepCommand)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(document.grepCommand, forType: .string)
                    withAnimation { copiedGrep = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation { copiedGrep = false }
                    }
                } label: {
                    Image(systemName: copiedGrep ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy the command that lists this version's markers")
                .accessibilityLabel("Copy grep command")
            }
        }
    }
}

/// One change: its kind (with icon and colour), the code it's about, and the reason in the marker.
private struct ChangeRow: View {
    @Binding var change: ScriptChangeMarkers.Change

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: change.kind.symbol)
                    .foregroundStyle(change.kind.tint)
                    .accessibilityHidden(true)
                Picker("Kind", selection: $change.kind) {
                    ForEach(ScriptChangeMarkers.Kind.choices(isRemoval: change.isRemoval)) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(change.isRemoval)
                Text(location)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(change.preview)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(change.isRemoval ? Theme.red : .primary)
                .strikethrough(change.isRemoval)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)
            TextField("Why", text: $change.note,
                      prompt: Text(change.isRemoval ? "What it was and why it went" : "Short reason, e.g. was 10, slow Macs timed out"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
        }
        .padding(.vertical, 2)
    }

    /// "Line 12" or "Lines 12–16" in the code below the header; removals say where they were.
    private var location: String {
        let first = change.start + 1
        if change.isRemoval { return "\(change.oldLines.count) line\(change.oldLines.count == 1 ? "" : "s") above body line \(first)" }
        return change.count == 1 ? "Body line \(first)" : "Body lines \(first)–\(first + change.count - 1)"
    }
}

#Preview("Marking changes") {
    let previous = "#!/bin/zsh\ntimeout=10\n# softwareupdate --list\nif [[ $(arch) == \"i386\" ]]; then\n    softwareupdate --install-rosetta\nfi\necho \"done\"\n"
    let current = "#!/bin/zsh\ntimeout=30\nsoftwareupdate --list\nuntil pgrep -q Dock; do\n    sleep 1\ndone\necho \"done\"\n"
    let document = HeaderDocument(text: current, fileName: "install_acme.zsh", url: nil)
    document.compare(withPrevious: previous, name: "install_acme v1.0.zsh")
    document.changes[0].note = "was 10, slow Macs timed out"
    return NavigationStack {
        DocumentView(document: document, jamf: JamfModel()) {}
    }
    .frame(width: 1250, height: 820)
}
