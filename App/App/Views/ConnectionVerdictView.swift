import SwiftUI

/// "Tester la connexion…" on a console of the home page: one sentence, then what to do about it.
struct ConnectionVerdictView: View {
    let card: ConsoleCardModel
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var startedAt = Date()

    /// An older report must not show as the answer of this test.
    private var report: ConnectionTestReport? {
        appState.connectionTestReport.flatMap { $0.date >= startedAt.addingTimeInterval(-1) && $0.consoleName == card.title ? $0 : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: card.title).foregroundStyle(.secondary)
            if let report {
                if let rec = report.recommendation {
                    Label(rec.headline, systemImage: rec.tier >= .good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(rec.tier >= .good ? .green : .orange)
                    ForEach(rec.reasons, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                } else {
                    Label(L("Test impossible : la console ne répond pas"), systemImage: "exclamationmark.triangle.fill")
                        .font(.title2.weight(.semibold)).foregroundStyle(.orange)
                    Text(L("Vérifiez qu'elle est allumée ou en mode repos, sur le même réseau.")).font(.callout).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(appState.connectionTestProgress ?? L("Test en cours…"))
                }
            }
            HStack {
                Spacer()
                if let report, let rec = report.recommendation, needsChange(rec, report) {
                    Button(L("Appliquer ces réglages")) {
                        appState.settings.applyStreamRecommendation(rec, isPS5: report.isPS5, wiredNetwork: appState.isWiredNetwork && !report.overInternet)
                        dismiss()
                    }
                }
                Button(L("Fermer")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 440, alignment: .leading)
    }

    /// Offered only when the current settings ask for more than the connection can carry.
    private func needsChange(_ rec: StreamRecommendation, _ report: ConnectionTestReport) -> Bool {
        rec.isBelow(appState.settings.effectiveVideoProfile(isPS5: report.isPS5, wiredNetwork: appState.isWiredNetwork && !report.overInternet))
    }
}
