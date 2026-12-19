import SwiftUI
import AppKit

/// Réglages › Captures: where screenshots go and the keyboard shortcut that takes one.
struct CapturesSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var recording = false
    @State private var monitor: Any?
    @State private var rejected = false

    var body: some View {
        let prefs = appState.settings.preferences
        Form {
            Section {
                LabeledContent("Dossier") {
                    Text(appState.screenshotFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("Choisir…") { chooseFolder() }
                    Button("Afficher dans le Finder") { revealFolder() }
                    Spacer()
                    Button("Dossier par défaut") {
                        appState.settings.preferences.screenshotFolderPath = nil
                    }
                    .disabled(prefs.screenshotFolderPath == nil)
                }
            } header: {
                Text("Enregistrement")
            } footer: {
                Text("Chaque console a son sous-dossier à son nom. L'image est celle envoyée par la console, à sa résolution, sans les retouches du Mac ni la barre de boutons. PNG, ou HEIC en HDR pour garder ses couleurs.")
            }

            Section {
                LabeledContent("Raccourci clavier") {
                    HStack(spacing: 8) {
                        Button {
                            recording ? stopRecording() : startRecording()
                        } label: {
                            Text(recording ? L("Tapez le raccourci…") : prefs.screenshotShortcut.display)
                                .monospaced()
                                .frame(minWidth: 120)
                        }
                        if prefs.screenshotShortcut != .default {
                            Button("Par défaut") {
                                appState.settings.preferences.screenshotShortcut = .default
                            }
                        }
                    }
                }
                if rejected {
                    Text("Le raccourci doit utiliser ⌘, ⌃ ou ⌥ avec une touche, pour ne pas prendre une touche du jeu.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Prendre une capture pendant le jeu")
            } footer: {
                Text("Aussi avec le bouton appareil photo de la barre du jeu, ou un appui court sur Share (Créer) de la manette. Un appui long sur Share reste envoyé à la console, pour son menu Créer.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(L("Captures"))
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        rejected = false
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape: keep the current shortcut
                stopRecording()
                return nil
            }
            if let shortcut = CaptureShortcut(event: event) {
                appState.settings.preferences.screenshotShortcut = shortcut
                stopRecording()
            } else {
                rejected = true
            }
            return nil
        }
    }

    private func stopRecording() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = appState.screenshotFolder
        panel.prompt = L("Choisir")
        if panel.runModal() == .OK, let url = panel.url {
            appState.settings.preferences.screenshotFolderPath = url.path
        }
    }

    private func revealFolder() {
        let folder = appState.screenshotFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}
