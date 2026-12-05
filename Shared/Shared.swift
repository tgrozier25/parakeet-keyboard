// Shared by the app and the keyboard extension: the App Group, where the
// models and the word list live, logging, and memory measurement.

import FluidAudio
import Foundation
import os

enum AppGroup {
    /// Set once in project.yml (APP_GROUP_ID) and passed through Info.plist,
    /// so the Swift code, both entitlements and both targets always agree.
    static let id: String = {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String, !id.isEmpty else {
            fatalError("AppGroupID missing from Info.plist")
        }
        return id
    }()

    static var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }
}

enum Models {
    /// The model the keyboard runs. Parakeet TDT v2 (English) had the lowest
    /// word error rate of every FluidAudio model in our tests and fits the
    /// keyboard's memory limit easily. See the README.
    static let version: AsrModelVersion = .v2

    /// The folder for `version` inside the App Group, named the way FluidAudio
    /// names it. AsrModels.download(to:) and load(from:) both take this folder.
    static var folder: URL? {
        AppGroup.container?
            .appendingPathComponent("Library/Application Support/Models", isDirectory: true)
            .appendingPathComponent(AsrModels.defaultCacheDirectory(for: version).lastPathComponent,
                                    isDirectory: true)
    }

    static var isStaged: Bool {
        guard let folder else { return false }
        return AsrModels.modelsExist(at: folder, version: version)
    }

    /// Parakeet CTC 110M, used only as a word spotter for the custom
    /// vocabulary (see Keyboard/KeyboardVocab.swift). About 100 MB.
    static var spotterFolder: URL? {
        AppGroup.container?
            .appendingPathComponent("Library/Application Support/Models", isDirectory: true)
            .appendingPathComponent(CtcModels.defaultCacheDirectory(for: .ctc110m).lastPathComponent,
                                    isDirectory: true)
    }

    static var isSpotterStaged: Bool {
        guard let spotterFolder else { return false }
        return CtcModels.modelsExist(at: spotterFolder)
    }
}

/// The custom word list, edited in the app and read by the keyboard.
enum Vocab {
    static var file: URL? {
        AppGroup.container?.appendingPathComponent("Library/Application Support/vocab.txt")
    }

    /// Written the first time the app opens. Lines starting with # are
    /// ignored, so an empty list (only comments) turns the feature off.
    static let starter = """
    # Words and phrases Parakeet tends to get wrong: names, jargon, commands.
    # One per line. After a colon, list ways it mishears them:
    #   Kubernetes: cooper netties, cuban eddies
    # Pick distinctive terms. A short word that sounds like an everyday word
    # (e.g. "Rex" vs "wrecks") can be swapped in where you didn't mean it.
    # Lines starting with # are ignored; delete everything to turn this off.
    Parakeet
    FluidAudio
    Kubernetes
    tmux
    """
}

/// Logs go to the unified log. Watch them in Console.app (filter on the
/// subsystem) with the phone connected. Lines from the keyboard carry its
/// memory footprint, which is what the extension memory limit judges.
let log = Logger(subsystem: "parakeet-keyboard", category: "asr")

enum Memory {
    /// phys_footprint in MB: what iOS's memory limit (jetsam) measures.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    /// "footprint 37.4 MB, limit ≈177 MB". Footprint plus the memory still
    /// available is the process's limit.
    static func summary() -> String {
        let footprint = footprintMB()
        let available = Double(os_proc_available_memory()) / 1_048_576
        return String(format: "footprint %.1f MB, limit ≈%.0f MB", footprint, footprint + available)
    }
}
