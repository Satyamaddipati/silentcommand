import Foundation

/// Offline accuracy estimates from recorded takes, so classifier changes can be compared without
/// recording new evaluation rounds.
struct CrossValidation {
    struct Score {
        var trials = 0
        var correct = 0
        var confident = 0
        var unsure = 0
        var accuracy: Double { trials == 0 ? .nan : Double(correct) / Double(trials) }
    }

    struct Report {
        let tuning: Tuning
        /// Held-out silent takes, one fold per phrase pair.
        var spoken = Score()
        var combined = Score()
        /// Held-out training controls; correct means rejected.
        var spokenControls = Score()
        var combinedControls = Score()
        /// Evaluation-round takes scored by a model trained on every training take.
        var spokenEvaluation = Score()
        var combinedEvaluation = Score()

        /// Combined-model accuracy over held-out phrases and controls, used to rank settings.
        var overall: Double {
            let correct = combined.correct + combinedControls.correct
            let trials = combined.trials + combinedControls.trials
            return trials == 0 ? .nan : Double(correct) / Double(trials)
        }
    }

    let training: [Recording]
    var evaluation: [Recording] = []

    /// Leave-one-pair-out for phrases and leave-one-out for controls, using the app's two models.
    func run(_ tuning: Tuning) -> Report {
        var report = Report(tuning: tuning)
        let examples = training.compactMap { recording in Example(recording, tuning: tuning).map { (recording, $0) } }
        let folds = Set(examples.compactMap { pair -> PairSlot? in
            guard pair.0.kind == .silent, let label = pair.0.label, let index = pair.0.pairIndex else { return nil }
            return PairSlot(phraseID: label, index: index)
        })
        for fold in folds.sorted(by: { ($0.phraseID.uuidString, $0.index) < ($1.phraseID.uuidString, $1.index) }) {
            let held = { (example: Example) in example.label == fold.phraseID && example.pairIndex == fold.index }
            let rest = examples.map(\.1).filter { !held($0) }
            guard let models = Self.models(rest, tuning) else { continue }
            for query in examples where held(query.1) && query.0.kind == .silent {
                Self.score(&report.spoken, models.spoken.match(query.1.trace), expected: fold.phraseID)
                Self.score(&report.combined, models.combined.match(query.1.trace), expected: fold.phraseID)
            }
        }
        for (index, query) in examples.enumerated() where query.0.label == nil {
            var rest = examples.map(\.1)
            rest.remove(at: index)
            guard let models = Self.models(rest, tuning) else { continue }
            Self.score(&report.spokenControls, models.spoken.match(query.1.trace), expected: nil)
            Self.score(&report.combinedControls, models.combined.match(query.1.trace), expected: nil)
        }
        if !evaluation.isEmpty, let models = Self.models(examples.map(\.1), tuning) {
            for query in evaluation {
                Self.score(&report.spokenEvaluation, models.spoken.match(query.samples), expected: query.label)
                Self.score(&report.combinedEvaluation, models.combined.match(query.samples), expected: query.label)
            }
        }
        return report
    }

    /// Runs every setting concurrently and returns the reports in the same order.
    func run(_ settings: [Tuning]) -> [Report] {
        var reports = [Report?](repeating: nil, count: settings.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: settings.count) { index in
            let report = run(settings[index])
            lock.lock()
            reports[index] = report
            lock.unlock()
        }
        return reports.map { $0! }
    }

    static var sweep: [Tuning] {
        var settings: [Tuning] = []
        for trim in [true, false] {
            for width in [5, 9, 13] {
                for margin in [1.3, 1.55, 1.8] {
                    for weight in [1.0, 1.25, 1.5] {
                        settings.append(Tuning(trimsInactivity: trim, warpWidth: width, distanceMargin: margin,
                                               spokenWeight: weight))
                    }
                }
            }
        }
        return settings
    }

    private static func models(_ examples: [Example], _ tuning: Tuning) -> (spoken: MotionClassifier, combined: MotionClassifier)? {
        let spoken = examples.filter { $0.kind != .silent }
        guard Set(spoken.compactMap(\.label)).count >= 2 else { return nil }
        return (MotionClassifier(spoken, tuning: tuning), MotionClassifier(examples, tuning: tuning))
    }

    private static func score(_ score: inout Score, _ match: MotionClassifier.Match?, expected: UUID?) {
        score.trials += 1
        if match == nil { score.unsure += 1 }
        guard match?.label == expected else { return }
        score.correct += 1
        if match?.tentative != true { score.confident += 1 }
    }
}

extension CrossValidation {
    /// Loads the current training takes and every finished or partial evaluation take from a dataset folder.
    init(store: DatasetStore, dataset: Dataset) throws {
        training = try dataset.trainingTakes.map { Recording(take: $0, samples: try store.readMotion($0.id)) }
        evaluation = dataset.takes.filter { $0.kind == .evaluation }.compactMap { take in
            (try? store.readMotion(take.id)).map { Recording(take: take, samples: $0) }
        }
    }
}

func runCrossValidation(arguments: [String]) throws {
    let folderArgument = arguments.first { !$0.hasPrefix("--") }
    let folder = folderArgument.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? DatasetStore.defaultFolder
    guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("dataset.json").path) else {
        throw PrototypeError.message("No dataset.json in \(folder.path).")
    }
    let store = DatasetStore(folder: folder)
    let validation = try CrossValidation(store: store, dataset: store.load())
    let silent = validation.training.filter { $0.kind == .silent }.count
    let controls = validation.training.filter { $0.label == nil }.count
    print("Dataset: \(folder.path)")
    print("Held out: \(silent) silent takes (one fold per pair), \(controls) controls, "
          + "\(validation.evaluation.count) evaluation takes\n")

    let sweeping = arguments.contains("--sweep")
    var settings = [Tuning.standard, .original]
    if sweeping { settings += CrossValidation.sweep.filter { !settings.contains($0) } }
    let reports = validation.run(settings)
    let ranked = sweeping ? reports.sorted { $0.overall > $1.overall } : reports

    func percent(_ score: CrossValidation.Score) -> String {
        score.trials == 0 ? "   –" : String(format: "%3.0f%%", score.accuracy * 100)
    }
    print("Settings".padding(toLength: 62, withPad: " ", startingAt: 0)
          + "  Silent sp/comb  Confident  Controls sp/comb  Eval sp/comb")
    for report in ranked.prefix(sweeping ? 12 : ranked.count) {
        let tag = report.tuning == .standard ? " (default)" : report.tuning == .original ? " (before)" : ""
        let name = (report.tuning.description + tag).padding(toLength: 62, withPad: " ", startingAt: 0)
        print("\(name)  \(percent(report.spoken)) / \(percent(report.combined))   "
              + "\(String(format: "%3d/%-3d", report.combined.confident, report.combined.trials))    "
              + "\(percent(report.spokenControls)) / \(percent(report.combinedControls))     "
              + "\(percent(report.spokenEvaluation)) / \(percent(report.combinedEvaluation))")
    }
}
