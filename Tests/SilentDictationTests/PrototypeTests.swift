import Foundation
import Testing
@testable import SilentDictation

struct PrototypeTests {
    @Test func timeWarpMatchesDifferentTempoAndRejectsControls() throws {
        let first = UUID()
        let second = UUID()
        let reference = try #require(Trace(motion(0, duration: 1.3)))
        let newTempo = try #require(Trace(motion(0, duration: 2.1, warp: 1.35)))
        let other = try #require(Trace(motion(1, duration: 1.45)))
        let idle = try #require(Trace(motion(nil, duration: 1.5)))
        let classifier = MotionClassifier([
            Example(label: first, pairIndex: 1, kind: .spoken, trace: reference),
            Example(label: second, pairIndex: 1, kind: .spoken, trace: other),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: idle)
        ])
        #expect(reference.distance(to: newTempo) < reference.distance(to: other))
        #expect(classifier.match(newTempo)?.label == first)
        #expect(classifier.match(idle) == nil)
    }

    @Test func closePhrasesReturnTentativeGuessWhileControlsAreRejected() throws {
        let first = UUID()
        let second = UUID()
        let phrase = try #require(Trace(motion(0, duration: 1.5)))
        let idle = try #require(Trace(motion(nil, duration: 1.5)))
        let head = try #require(Trace(motion(0, duration: 1.5, amplitude: 0.7)))
        let classifier = MotionClassifier([
            Example(label: first, pairIndex: 1, kind: .silent, trace: phrase),
            Example(label: second, pairIndex: 1, kind: .silent, trace: phrase),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: idle, control: .idle),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: head, control: .head)
        ])
        let match = try #require(classifier.match(phrase))
        #expect(match.tentative)
        #expect(Set([match.label, try #require(match.alternative)]) == Set([first, second]))
        #expect(classifier.match(idle) == nil)
        #expect(classifier.match(head) == nil)

        let encoded = try JSONEncoder().encode(classifier)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "calibration")
        let restored = try JSONDecoder().decode(MotionClassifier.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(restored.match(phrase) == nil)
    }

    @Test func modelsSavedBeforeTuningKeepTheOriginalFeatures() throws {
        let classifier = MotionClassifier([
            Example(label: UUID(), pairIndex: 1, kind: .spoken, trace: try #require(Trace(motion(0, duration: 1.3))))
        ])
        #expect(classifier.settings == .standard)
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(classifier)) as? [String: Any])
        saved.removeValue(forKey: "tuning")
        let restored = try JSONDecoder().decode(MotionClassifier.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(restored.settings == .original)
        #expect(!restored.settings.trimsInactivity)
    }

    @Test func trimmingIgnoresStillnessAroundThePhrase() throws {
        let bare = motion(0, duration: 1.3)
        let padded = still(seconds: 1.2, from: 98.8, last: 0) + bare.dropFirst() + still(seconds: 1.5, from: 101.32, last: 0)
        let window = try #require(Trace.activeWindow(padded))
        let start = padded[window.lowerBound].timestamp
        let end = padded[window.upperBound].timestamp
        #expect(start > 99.5 && start < 100.2)
        #expect(end > 101.1 && end < 101.8)
        #expect(Trace.activeWindow(motion(nil, duration: 2)) == nil)

        let reference = try #require(Trace(bare))
        let trimmed = try #require(Trace(padded, trimming: true))
        let untrimmed = try #require(Trace(padded, trimming: false))
        #expect(reference.distance(to: trimmed) < reference.distance(to: untrimmed) / 2)
    }

    @Test func crossValidationScoresHeldOutPairsAndControls() {
        let phrases = (0..<3).map { _ in UUID() }
        var recordings: [Recording] = []
        for (channel, label) in phrases.enumerated() {
            for pair in 1...3 {
                let jitter = Double(pair) * 0.07
                recordings.append(Recording(label: label, pairIndex: pair, kind: .spoken,
                                            samples: motion(channel, duration: 1.2 + jitter, warp: 1 + jitter)))
                recordings.append(Recording(label: label, pairIndex: pair, kind: .silent,
                                            samples: motion(channel, duration: 1.6 - jitter, warp: 1.1 - jitter,
                                                            amplitude: 0.05)))
            }
        }
        recordings.append(Recording(label: nil, pairIndex: nil, kind: .trainingControl, control: .idle,
                                    samples: motion(nil, duration: 2)))
        recordings.append(Recording(label: nil, pairIndex: nil, kind: .trainingControl, control: .idle,
                                    samples: motion(nil, duration: 2.2)))
        let validation = CrossValidation(training: recordings,
                                         evaluation: [Recording(label: phrases[1], pairIndex: nil, kind: .evaluation,
                                                                samples: motion(1, duration: 1.5, warp: 1.2))])
        let reports = validation.run([.standard, .original])
        for report in reports {
            #expect(report.combined.trials == 9)
            // Distinct synthetic phrases are never confused; extreme held-out tempos may be rejected.
            #expect(report.combined.correct + report.combined.unsure == 9)
            #expect(report.combined.correct >= 6)
            #expect(report.combinedControls.trials == 2)
            #expect(report.combinedControls.correct == 2)
            #expect(report.combinedEvaluation.correct == 1)
        }
    }

    @Test func trainAndReloadKeepBothModelsAndExcludeHeldOutAndReplacedTakes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DatasetStore(folder: folder)
        var dataset = try store.load()
        let testPhrase = dataset.phrases[0]
        let outdated = take(kind: .spoken, phrase: testPhrase, pairIndex: 1)
        dataset.takes.append(outdated)
        for (channel, phrase) in dataset.phrases.prefix(2).enumerated() {
            for kind in [TakeKind.spoken, .silent] {
                let example = take(kind: kind, phrase: phrase, pairIndex: 1)
                if channel == 0 && kind == .spoken {
                    dataset.takes[0].supersededBy = example.id
                }
                try store.writeMotion(motion(channel, duration: kind == .spoken ? 1.3 : 1.8), id: example.id)
                dataset.takes.append(example)
            }
        }
        dataset.takes.append(take(kind: .evaluation, phrase: testPhrase))
        dataset.takes.append(take(kind: .practice))
        dataset.takes.append(take(kind: .spoken, phrase: testPhrase, pairIndex: 2))
        let control = take(kind: .trainingControl, controlIndex: 0)
        try store.writeMotion(motion(nil, duration: 1.5), id: control.id)
        dataset.takes.append(control)
        try store.save(dataset)
        let loaded = try store.load()
        #expect(loaded.nextPair == PairSlot(phraseID: testPhrase.id, index: 2))
        let fitted = try ModelBundle.train(dataset: loaded, store: store)
        #expect(!fitted.trainingIDs.contains(outdated.id))
        #expect(!fitted.needsUpgrade)
        #expect(fitted.spoken.examples.map(\.kind) == [.spoken, .spoken, .trainingControl])
        #expect(fitted.combined.examples.map(\.kind) == [.spoken, .silent, .spoken, .silent, .trainingControl])
        try store.writeModel(fitted)
        let restored = try store.readModel(fitted.id)
        let fresh = motion(0, duration: 1.7, warp: 1.25)
        #expect(restored.predict(fresh, combined: false).phraseID == testPhrase.id)
        #expect(restored.predict(fresh, combined: true).phraseID == testPhrase.id)
    }

    @Test func detectorFindsOnePhraseAndIgnoresStillnessAndLongMovement() throws {
        func run(_ samples: [MotionSample]) -> [[MotionSample]] {
            var detector = ActivityDetector()
            return samples.compactMap { detector.push($0) }
        }
        func shifted(_ samples: [MotionSample], by offset: Double) -> [MotionSample] {
            samples.map { MotionSample(timestamp: $0.timestamp + offset, rotationX: $0.rotationX, rotationY: $0.rotationY,
                                       rotationZ: $0.rotationZ, accelerationX: $0.accelerationX,
                                       accelerationY: $0.accelerationY, accelerationZ: $0.accelerationZ) }
        }
        let phrase = motion(0, duration: 1.3)
        let stream = still(seconds: 2, from: 98, last: 0) + phrase.dropFirst() + still(seconds: 2, from: 101.32, last: 0)
        let found = run(stream)
        #expect(found.count == 1)
        let burst = try #require(found.first)
        let span = burst.last!.timestamp - burst.first!.timestamp
        #expect(span > 1.2 && span < 2.6)
        #expect(Trace(burst) != nil)

        #expect(run(still(seconds: 5, from: 100, last: 0)).isEmpty)
        // Two phrases separated by a pause are two detections.
        let second = shifted(Array(phrase.dropFirst()), by: 2.5)
        #expect(run(stream + second + still(seconds: 2, from: 104, last: 0)).count == 2)
        // A movement that never settles is not a phrase.
        let long = shifted(motion(0, duration: 9), by: 2)
        #expect(run(still(seconds: 1, from: 100, last: 0) + long + still(seconds: 2, from: 112, last: 0)).isEmpty)
    }

    @Test func detectorIgnoresBriefJoltsAndDropsBurstsWithGaps() {
        func run(_ samples: [MotionSample]) -> Int {
            var detector = ActivityDetector()
            return samples.compactMap { detector.push($0) }.count
        }
        // A 0.1 s jolt (cough, bump) is shorter than any phrase.
        let jolt = motion(0, duration: 0.1, amplitude: 0.3)
        #expect(run(still(seconds: 2, from: 98, last: 0) + jolt.dropFirst() + still(seconds: 2, from: 100.12, last: 0)) == 0)
        // A phrase interrupted by a 0.4 s dropout is discarded instead of misclassified.
        let phrase = motion(0, duration: 1.3)
        let cut = phrase.enumerated().filter { !(30..<50).contains($0.offset) }.map(\.element)
        #expect(run(still(seconds: 2, from: 98, last: 0) + cut.dropFirst() + still(seconds: 2, from: 101.32, last: 0)) == 0)
    }

    private func motion(_ channel: Int?, duration: Double, warp: Double = 1, amplitude: Double = 0.07) -> [MotionSample] {
        let steps = Int(duration * 50)
        return (0...steps).map { index in
            let progress = pow(Double(index) / Double(steps), warp)
            let value = amplitude * sin(progress * 4 * .pi) * sin(progress * .pi)
            return MotionSample(timestamp: 100 + Double(index) / 50,
                                rotationX: channel == 0 ? value : 0, rotationY: channel == 1 ? value : 0,
                                rotationZ: 0, accelerationX: 0, accelerationY: 0, accelerationZ: 0)
        }
    }

    /// Near-still samples with sensor-sized noise, ending at `from + seconds`.
    private func still(seconds: Double, from start: Double, last: Int) -> [MotionSample] {
        (0..<Int(seconds * 50)).map { index in
            let noise = 0.002 * sin(Double(index) * 2.3)
            return MotionSample(timestamp: start + Double(index) / 50, rotationX: noise, rotationY: -noise,
                                rotationZ: noise / 2, accelerationX: noise / 10, accelerationY: 0, accelerationZ: 0)
        }
    }

    private func take(kind: TakeKind, phrase: Phrase? = nil, pairIndex: Int? = nil,
                      controlIndex: Int? = nil) -> Take {
        Take(id: UUID(), kind: kind, phraseID: phrase?.id, label: phrase?.text, pairIndex: pairIndex,
             control: controlIndex.map { Dataset.trainingControls[$0] }, controlIndex: controlIndex,
             evaluationID: nil, evaluationIndex: nil, recordedAt: Date(), startedAtUptime: 100,
             stoppedAtUptime: 102, audioStartedAtUptime: nil, sampleCount: 101, observedHz: 50)
    }
}
