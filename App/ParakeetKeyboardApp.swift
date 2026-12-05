// The containing app exists to do two things the keyboard can't:
//   1. Ask for microphone permission. The keyboard's WebKit capture records
//      under this app's permission.
//   2. Download Parakeet (and the small word-spotter model the custom
//      vocabulary uses) into the shared App Group, so the keyboard never
//      downloads anything itself.
//   3. Edit the custom word list.
// It doesn't need to be running for the keyboard to work.

import AVFAudio
import FluidAudio
import SwiftUI

@main
struct ParakeetKeyboardApp: App {
    var body: some Scene {
        WindowGroup { SetupView() }
    }
}

@MainActor
final class Setup: ObservableObject {
    enum ModelState: Equatable { case checking, downloading(Double), ready, failed(String) }

    @Published var micGranted: Bool?
    @Published var model: ModelState = .checking

    func run() async {
        writeStarterVocab()
        micGranted = await AVAudioApplication.requestRecordPermission()
        await stageModel()
    }

    private func writeStarterVocab() {
        guard let file = Vocab.file, !FileManager.default.fileExists(atPath: file.path) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Vocab.starter.write(to: file, atomically: true, encoding: .utf8)
    }

    /// The user may have changed the permission in Settings and come back.
    func refreshMic() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: micGranted = true
        case .denied: micGranted = false
        default: break  // not asked yet: run() is asking
        }
    }

    func stageModel() async {
        guard let folder = Models.folder else {
            model = .failed("App Group unavailable. Check the App Group ID in project.yml.")
            return
        }
        guard let spotterFolder = Models.spotterFolder else { return }
        // modelsExist checks the files are load-ready, so an interrupted
        // download (partial weights) isn't mistaken for a finished one.
        if Models.isStaged, Models.isSpotterStaged { model = .ready; return }
        model = .downloading(0)
        // Parakeet v2 is ~443 MB of the ~550 MB; the spotter the rest.
        let report = { [weak self] (base: Double, share: Double) -> ProgressHandler in
            { progress in
                Task { @MainActor in
                    guard let self, case .downloading = self.model else { return }
                    self.model = .downloading(base + share * progress.fractionCompleted)
                }
            }
        }
        do {
            try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try await AsrModels.download(to: folder, version: Models.version,
                                         progressHandler: report(0, 0.82))
            _ = try await CtcModels.download(to: spotterFolder, variant: .ctc110m,
                                             progressHandler: report(0.82, 0.18))
            model = Models.isStaged && Models.isSpotterStaged
                ? .ready : .failed("Download finished but the model files are incomplete.")
        } catch {
            model = .failed(error.localizedDescription)
        }
    }
}

struct SetupView: View {
    @StateObject private var setup = Setup()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            List {
                Section("Status") {
                    row("Microphone", ok: setup.micGranted, detail: micDetail)
                    row("Models", ok: modelOK, detail: modelDetail)
                    if case .failed = setup.model {
                        Button("Retry download") { Task { await setup.stageModel() } }
                    }
                }
                Section("Turn on the keyboard") {
                    Text("Settings › General › Keyboard › Keyboards › Add New Keyboard › Parakeet")
                    Text("Then tap Parakeet in that list and turn on **Allow Full Access**. The keyboard needs it to read the model from the shared App Group. Nothing leaves the phone.")
                }
                Section("Custom vocabulary") {
                    NavigationLink("Edit word list") { VocabEditor() }
                    Text("Names and jargon Parakeet gets wrong. The keyboard checks the audio for each listed word and swaps it in where it fits. Changes apply the next time the keyboard opens.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Use it") {
                    Text("In any text field, switch to the Parakeet keyboard with the globe key, tap **Dictate**, speak, and tap again to insert the text.")
                    Text("The first use after installing compiles the model, which takes up to about a minute. After that it loads in about a second.")
                }
            }
            .navigationTitle("Parakeet Keyboard")
        }
        .task { await setup.run() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { setup.refreshMic() }
        }
    }

    private var modelOK: Bool? {
        switch setup.model {
        case .ready: true
        case .failed: false
        case .checking, .downloading: nil
        }
    }

    private var micDetail: String {
        switch setup.micGranted {
        case true?: "Allowed"
        case false?: "Denied. Allow it in Settings › Privacy & Security › Microphone."
        case nil: "Asking…"
        }
    }

    private var modelDetail: String {
        switch setup.model {
        case .checking: "Checking…"
        case .downloading(let fraction):
            String(format: "Downloading, %.0f%% of about 550 MB. Keep the app open until it finishes.", fraction * 100)
        case .ready: "Parakeet v2 and the word spotter are ready"
        case .failed(let message): "Failed: \(message)"
        }
    }

    private func row(_ title: String, ok: Bool?, detail: String) -> some View {
        HStack(alignment: .top) {
            Group {
                switch ok {
                case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case false?: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                case nil: ProgressView()
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// Plain-text editor for the word list in the App Group.
struct VocabEditor: View {
    @State private var text = ""
    @State private var loaded = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TextEditor(text: $text)
            .font(.body.monospaced())
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(.horizontal, 8)
            .navigationTitle("Word list")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                guard !loaded, let file = Vocab.file else { return }
                text = (try? String(contentsOf: file, encoding: .utf8)) ?? Vocab.starter
                loaded = true
            }
            .onDisappear(perform: save)
            // Also on leaving the app, which onDisappear doesn't cover; the
            // usual next step is switching to another app to dictate.
            .onChange(of: scenePhase) { _, phase in if phase != .active { save() } }
    }

    private func save() {
        guard loaded, let file = Vocab.file else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }
}
