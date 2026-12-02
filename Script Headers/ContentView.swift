import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var library: HeaderLibrary
    @State private var isDropTargeted = false

    var body: some View {
        NavigationSplitView {
            List(selection: $library.selection) {
                if !library.documents.isEmpty {
                    Section {
                        ForEach(library.documents) { document in
                            DocumentRow(document: document, isSelected: library.selection == document.id) {
                                library.close(document.id)
                            }
                                .tag(document.id)
                                .contextMenu {
                                    Button("Close") { library.close(document.id) }
                                }
                        }
                    } header: {
                        Text("OPEN SCRIPTS")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(Theme.sidebarHeading)
                    }
                }
            }
            .onDeleteCommand {
                if let selection = library.selection { library.close(selection) }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .top) { SidebarHeader() }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {
                        library.isImporting = true
                    } label: {
                        Label("Open Scripts…", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        library.isBrowsingJamf = true
                    } label: {
                        Label("Load from Jamf Pro…", systemImage: "server.rack")
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        library.newFromClipboard()
                    } label: {
                        Label("New from Clipboard", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                    }
                    SidebarFooter()
                }
                .buttonStyle(.bordered)
                // White keeps the buttons legible on the navy sidebar.
                .tint(.white)
                .foregroundStyle(Theme.sidebarText)
                .controlSize(.large)
                .padding(.horizontal, 12)
            }
            .background { SidebarBackground().ignoresSafeArea() }
            // Dark scheme keeps labels, symbols and selection legible on the navy sidebar.
            .environment(\.colorScheme, .dark)
        } detail: {
            if let document = library.selected {
                DocumentView(document: document, jamf: library.jamf) {
                    library.close(document.id)
                }
                .id(document.id)
            } else {
                ContentUnavailableView {
                    Label("No Script Open", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text("Drop Jamf Pro scripts or extension attributes here, open them, or load them straight from Jamf Pro to add a standard header.")
                } actions: {
                    HStack {
                        Button("Open Scripts…") { library.isImporting = true }
                            .buttonStyle(.panelPrimary)
                        Button("Load from Jamf Pro…") { library.isBrowsingJamf = true }
                            .buttonStyle(.panel)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.content)
                .navigationTitle("Script Scribe")
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            library.open(urls.filter(\.isFileURL))
            return true
        } isTargeted: { isDropTargeted = $0 }
        .fileImporter(isPresented: $library.isImporting, allowedContentTypes: [.text, .script, .data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): library.open(urls)
            case .failure(let error): library.errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $library.isBrowsingJamf) {
            JamfBrowser(jamf: library.jamf) { record, instance in
                library.open(record, from: instance)
            }
        }
        .alert("Script Scribe", isPresented: Binding(get: { library.errorMessage != nil },
                                                    set: { if !$0 { library.errorMessage = nil } })) {
            Button("OK") { library.errorMessage = nil }
        } message: {
            Text(library.errorMessage ?? "")
        }
        // A fixed tint stops the system accent colour showing on standard controls.
        .tint(Theme.primary)
    }
}

/// A script in the sidebar, with a dot until its header has been saved. A close button shows
/// while the row is selected or the pointer is over it.
private struct DocumentRow: View {
    let document: HeaderDocument
    let isSelected: Bool
    let close: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack {
            label
            Spacer(minLength: 4)
            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .imageScale(.large)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(.plain)
            .help("Close \(document.fileName)")
            .accessibilityLabel("Close \(document.fileName)")
            .opacity(isHovering || isSelected ? 1 : 0)
        }
        .onHover { isHovering = $0 }
    }

    private var label: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(document.fileName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.sidebarText)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text("\(document.kind.rawValue) · v\(document.isUpToDate ? document.savedVersion ?? document.version : document.version)")
                    // Shows at a glance which scripts are having their changes marked.
                    if document.marksChanges {
                        Text("· \(document.changes.count) changes")
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.sidebarDimText)
            }
        } icon: {
            Image(systemName: document.lastSaved != nil ? "checkmark.circle.fill"
                  : document.jamfSource != nil ? "server.rack" : document.kind.symbol)
        }
    }
}

/// The navy sidebar from the app theme (Version Report colour scheme), shared by Russell's other apps.
struct SidebarBackground: View {
    var body: some View {
        Theme.sidebar
    }
}

/// Logo and app name shown at the top of the sidebar.
struct SidebarHeader: View {
    var body: some View {
        VStack(spacing: 12) {
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 110, height: 110)
                .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
                .accessibilityHidden(true)
            Text("Script Scribe")
                .font(.title3.bold())
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .padding(.horizontal, 12)
    }
}

/// App version shown at the foot of the sidebar.
struct SidebarFooter: View {
    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        Text(version)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.sidebarDimText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
    }
}

#Preview {
    ContentView(library: HeaderLibrary())
}
