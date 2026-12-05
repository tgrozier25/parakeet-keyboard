// Custom vocabulary: words Parakeet tends to get wrong (names, jargon,
// commands), listed in the app. After Parakeet transcribes, a second, small
// model (Parakeet CTC 110M) checks the same audio for each listed word, and
// FluidAudio's rescorer swaps a word into the transcript only where the audio
// supports it better than what Parakeet wrote.
//
// Best-effort: if the spotter or the list can't load, dictation carries on
// without it.

import CoreML
import FluidAudio
import Foundation

@MainActor
final class KeyboardVocab {
    private struct Slot {
        let vocab: CustomVocabularyContext
        let rescorer: VocabularyRescorer
        let config: ContextBiasingConstants.VocabSizeConfig
        /// The word list's modification date when this slot was built.
        let listDate: Date
    }

    private var spotter: CtcKeywordSpotter?
    private var slot: Slot?
    private var prepareTask: Task<Void, Never>?
    /// How close a transcript word must be to a listed word (or one of its
    /// aliases) to be considered for replacement.
    private let minSimilarity: Float = 0.70

    var termCount: Int { slot?.vocab.terms.count ?? 0 }

    /// Loads the spotter (once) and (re)builds the word list when the file
    /// changed since last time. Cheap when nothing changed.
    func prepare(log: @escaping (String) -> Void) async {
        if let prepareTask { return await prepareTask.value }
        let task = Task {
            do {
                try await load(log: log)
            } catch {
                log("Custom vocabulary unavailable: \(error)")
            }
        }
        prepareTask = task
        await task.value
        prepareTask = nil
    }

    private func load(log: (String) -> Void) async throws {
        guard let file = Vocab.file,
              let listDate = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        else { slot = nil; return }  // no list yet: the app writes one on first open
        if let slot, slot.listDate == listDate { return }

        let loaded = try CustomVocabularyContext.loadFromSimpleFormat(from: file)
        guard !loaded.terms.isEmpty else {
            slot = nil
            log("Custom vocabulary is empty; off")
            return
        }
        guard let dir = Models.spotterFolder, Models.isSpotterStaged else {
            throw Failure.spotterNotDownloaded
        }
        if spotter == nil {
            let t0 = Date()
            let models = try await CtcModels.loadDirect(from: dir, variant: .ctc110m)
            spotter = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
            log(String(format: "Word spotter loaded in %.1f s", Date().timeIntervalSince(t0)))
        }
        guard let spotter else { return }
        // The rescorer matches on the spotter's own tokens.
        let tokenizer = try await CtcTokenizer.load(from: dir)
        let terms = loaded.terms.compactMap { term -> CustomVocabularyTerm? in
            let ids = tokenizer.encode(term.text)
            guard !ids.isEmpty else { return nil }
            return CustomVocabularyTerm(text: term.text, weight: term.weight, aliases: term.aliases,
                                        tokenIds: nil, ctcTokenIds: ids)
        }
        let vocab = CustomVocabularyContext(terms: terms)
        let rescorer = try await VocabularyRescorer.create(
            spotter: spotter, vocabulary: vocab, config: VocabularyRescorer.Config.default,
            ctcModelDirectory: dir)
        slot = Slot(vocab: vocab, rescorer: rescorer,
                    config: ContextBiasingConstants.rescorerConfig(forVocabSize: terms.count),
                    listDate: listDate)
        log("Custom vocabulary ready: \(terms.count) words")
    }

    /// Returns the transcript with listed words swapped in where the audio
    /// supports them, or Parakeet's text unchanged.
    func rescore(_ result: ASRResult, samples16k: [Float]) async throws -> String {
        guard let slot, let spotter, let timings = result.tokenTimings, !timings.isEmpty else {
            return result.text
        }
        let spot = try await spotter.spotKeywordsWithLogProbs(
            audioSamples: samples16k, customVocabulary: slot.vocab, minScore: nil)
        guard !spot.logProbs.isEmpty else { return result.text }
        let out = slot.rescorer.ctcTokenRescore(
            transcript: result.text, tokenTimings: timings, logProbs: spot.logProbs,
            frameDuration: spot.frameDuration, cbw: slot.config.cbw,
            marginSeconds: ContextBiasingConstants.defaultMarginSeconds, minSimilarity: minSimilarity)
        return out.wasModified ? out.text : result.text
    }

    enum Failure: Error, CustomStringConvertible {
        case spotterNotDownloaded
        var description: String { "word spotter not downloaded. Open the app once." }
    }
}
