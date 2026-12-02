import SwiftUI
import AppKit
import ChiakiCore

public struct LogViewerView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var filterText = ""

    public init() {}

    private var filteredEntries: [ChiakiLogEntry] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return appState.logEntries }
        return appState.logEntries.filter { $0.message.localizedCaseInsensitiveContains(q) }
    }

    public var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Journal libchiaki")
                    .font(.title2.bold())
                Spacer()
                TextField("Filtrer...", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                Button("Copier") {
                    let all = filteredEntries.map { "[\($0.level.symbol)] \($0.message)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(all, forType: .string)
                }
                Button("Effacer") {
                    appState.logger.clear()
                }
                Button("Fermer") { dismiss() }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(filteredEntries) { entry in
                            Text("[\(entry.level.symbol)] \(entry.message)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(for: entry.level))
                                .textSelection(.enabled)
                                .id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: filteredEntries.count) { _, _ in
                    if let last = filteredEntries.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 760, height: 500)
    }

    private func color(for level: ChiakiLogEntry.Level) -> Color {
        switch level {
        case .error: return .red
        case .warning: return .orange
        case .info: return .primary
        case .verbose, .debug: return .secondary
        }
    }
}
