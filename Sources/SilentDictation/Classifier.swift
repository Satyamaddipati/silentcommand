import Foundation

struct Prediction: Codable {
    let phraseID: UUID?
    let text: String
    var tentative: Bool? = nil
    var alternative: String? = nil

    static let unsure = Prediction(phraseID: nil, text: "Unsure")
    var displayText: String { tentative == true ? "\(text) (best guess)" : text }
}

/// Feature and scoring settings. A model stores the settings it was trained with, so saved models and
/// evaluation rounds keep scoring the same way after the defaults change.
struct Tuning: Codable, Hashable, CustomStringConvertible {
    /// Crop each take to the span with clear motion before time-normalizing it.
    var trimsInactivity = true
    var warpWidth = 9
    var warpPenalty = 0.004
    /// Reject matches farther than this multiple of the typical same-phrase distance.
    var distanceMargin = 1.55
    var calibrationPercentile = 0.85
    /// Distance multiplier for spoken templates when silent templates are present.
    var spokenWeight = 1.25
    /// A runner-up within this ratio of the best match makes the guess tentative.
    var closeRatio = 1.12

    static let standard = Tuning()
    /// Settings of models trained before `Tuning` existed.
    static let original = Tuning(trimsInactivity: false)

    var description: String {
        String(format: "trim %@ · warp %d · margin %.2f · spoken ×%.2f · close %.2f",
               trimsInactivity ? "on " : "off", warpWidth, distanceMargin, spokenWeight, closeRatio)
    }
}

struct ModelBundle: Codable {
    var id = UUID()
    var trainedAt = Date()
    let phrases: [Phrase]
    let trainingIDs: [UUID]
    let spoken: MotionClassifier
    let combined: MotionClassifier
    var usesLegacyClassifier: Bool { combined.calibration == nil }
    /// True when the model predates the current classifier and should be retrained from its takes.
    var needsUpgrade: Bool { usesLegacyClassifier || combined.settings != .standard }

    static func train(dataset: Dataset, store: DatasetStore, tuning: Tuning = .standard) throws -> Self {
        let takes = dataset.trainingTakes
        let examples = try takes.map { take in
            let recording = Recording(take: take, samples: try store.readMotion(take.id))
            guard let example = Example(recording, tuning: tuning) else {
                throw PrototypeError.message("A training recording is incomplete. Redo the affected take.")
            }
            return example
        }
        let spoken = examples.filter { $0.kind != .silent }
        let phraseIDs = Set(spoken.compactMap(\.label))
        guard phraseIDs.count >= 2 else {
            throw PrototypeError.message("Finish a pair for at least two different phrases to train.")
        }
        let phrases = dataset.phrases.filter { phraseIDs.contains($0.id) }
        return ModelBundle(phrases: phrases, trainingIDs: takes.map(\.id),
                           spoken: MotionClassifier(spoken, tuning: tuning),
                           combined: MotionClassifier(examples, tuning: tuning))
    }

    func predict(_ samples: [MotionSample], combined useCombined: Bool) -> Prediction {
        let classifier = useCombined ? combined : spoken
        guard let match = classifier.match(samples),
              let phrase = phrases.first(where: { $0.id == match.label }) else { return .unsure }
        let alternative = match.alternative.flatMap { id in phrases.first(where: { $0.id == id })?.text }
        return Prediction(phraseID: phrase.id, text: phrase.text,
                          tentative: match.tentative ? true : nil, alternative: alternative)
    }
}

/// Raw motion of one labeled take, before feature extraction.
struct Recording {
    let label: UUID?
    let pairIndex: Int?
    let kind: TakeKind
    let control: Control?
    let samples: [MotionSample]

    init(label: UUID?, pairIndex: Int?, kind: TakeKind, control: Control? = nil, samples: [MotionSample]) {
        self.label = label
        self.pairIndex = pairIndex
        self.kind = kind
        self.control = control
        self.samples = samples
    }

    init(take: Take, samples: [MotionSample]) {
        self.init(label: take.phraseID, pairIndex: take.pairIndex, kind: take.kind, control: take.control,
                  samples: samples)
    }
}

struct Example: Codable {
    let label: UUID?
    let pairIndex: Int?
    let kind: TakeKind
    let trace: Trace
    var control: Control? = nil
}

extension Example {
    init?(_ recording: Recording, tuning: Tuning) {
        guard let trace = Trace(recording.samples, trimming: tuning.trimsInactivity) else { return nil }
        self.init(label: recording.label, pairIndex: recording.pairIndex, kind: recording.kind, trace: trace,
                  control: recording.control)
    }
}

struct MotionClassifier: Codable {
    struct Calibration: Codable {
        let typicalDistance: Double
        let minimumMagnitude: Double?
        let maximumMagnitude: Double?
    }

    struct Match {
        let label: UUID
        var tentative = false
        var alternative: UUID?
    }

    let examples: [Example]
    let maxDistance: Double
    // Older models have no calibration and keep the original scoring for saved evaluation rounds.
    let calibration: Calibration?
    // Models trained before tuning existed decode with nil and use `Tuning.original`.
    let tuning: Tuning?
    var settings: Tuning { tuning ?? .original }

    init(_ examples: [Example], tuning: Tuning = .standard) {
        self.examples = examples
        self.tuning = tuning
        let phrases = examples.filter { $0.label != nil }
        let shapes = phrases.map { $0.trace.relativeMotion }
        let hasSilentTakes = phrases.contains { $0.kind == .silent }
        // Calibrate on the same kind of take the model will try to recognize when one is available.
        let ownDistances = phrases.indices.compactMap { index -> Double? in
            let query = phrases[index]
            guard !hasSilentTakes || query.kind == .silent else { return nil }
            return phrases.indices.lazy
                .filter { phrases[$0].label == query.label && phrases[$0].pairIndex != query.pairIndex }
                .map {
                    shapes[index].distance(to: shapes[$0], width: tuning.warpWidth, penalty: tuning.warpPenalty)
                        * Self.templateWeight(phrases[$0], hasSilentTakes, tuning)
                }
                .min()
        }.sorted()
        let percentileIndex = Int((Double(max(0, ownDistances.count - 1)) * tuning.calibrationPercentile).rounded(.up))
        let typicalDistance = ownDistances.isEmpty ? 0.9 : ownDistances[percentileIndex]
        maxDistance = max(0.45, typicalDistance * tuning.distanceMargin)

        let magnitudes = phrases.map { $0.trace.magnitude }
        let idle = examples.filter { $0.control == .idle }.map { $0.trace.magnitude }.max()
        let head = examples.filter { $0.control == .head }.map { $0.trace.magnitude }.min()
        // Learn a motion range only where controls and phrases are separated in the training set.
        let minimum = idle.flatMap { idle in
            magnitudes.min().flatMap { $0 > idle ? ($0 + idle) / 2 : nil }
        }
        let maximum = head.flatMap { head in
            magnitudes.max().flatMap { $0 < head ? ($0 + head) / 2 : nil }
        }
        calibration = Calibration(typicalDistance: typicalDistance, minimumMagnitude: minimum, maximumMagnitude: maximum)
    }

    /// Extracts features with this model's own settings and matches them.
    func match(_ samples: [MotionSample]) -> Match? {
        Trace(samples, trimming: settings.trimsInactivity).flatMap(match)
    }

    func match(_ trace: Trace) -> Match? {
        guard let calibration else { return legacyMatch(trace) }
        let tuning = settings
        let magnitude = trace.magnitude
        guard magnitude >= (calibration.minimumMagnitude ?? 0),
              magnitude <= (calibration.maximumMagnitude ?? .infinity) else { return nil }

        let shape = trace.relativeMotion
        let hasSilentTakes = examples.contains { $0.kind == .silent }
        var nearestByPhrase: [UUID: Double] = [:]
        var nearestControl = Double.infinity
        for example in examples {
            let distance = shape.distance(to: example.trace.relativeMotion, width: tuning.warpWidth,
                                          penalty: tuning.warpPenalty)
            if let label = example.label {
                let weighted = distance * Self.templateWeight(example, hasSilentTakes, tuning)
                nearestByPhrase[label] = min(nearestByPhrase[label] ?? .infinity, weighted)
            } else {
                if example.control == .idle && calibration.minimumMagnitude != nil { continue }
                if example.control == .head && calibration.maximumMagnitude != nil { continue }
                nearestControl = min(nearestControl, distance)
            }
        }
        let ranked = nearestByPhrase.sorted {
            $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value < $1.value
        }
        guard let best = ranked.first, best.value <= maxDistance, best.value < nearestControl else { return nil }
        let runnerUp = ranked.dropFirst().first
        let close = runnerUp.map { $0.value <= best.value * tuning.closeRatio + 0.002 } ?? false
        return Match(label: best.key, tentative: close || best.value > calibration.typicalDistance,
                     alternative: close ? runnerUp?.key : nil)
    }

    private static func templateWeight(_ example: Example, _ hasSilentTakes: Bool, _ tuning: Tuning) -> Double {
        hasSilentTakes && example.kind == .spoken ? tuning.spokenWeight : 1
    }

    private func legacyMatch(_ trace: Trace) -> Match? {
        var nearestByClass: [UUID?: Double] = [:]
        for example in examples {
            let distance = trace.distance(to: example.trace)
            nearestByClass[example.label] = min(nearestByClass[example.label] ?? .infinity, distance)
        }
        let ranked = nearestByClass.sorted { $0.value < $1.value }
        guard let best = ranked.first, let label = best.key, best.value <= maxDistance else { return nil }
        if ranked.count > 1 && ranked[1].value <= best.value * 1.12 + 0.002 { return nil }
        return Match(label: label)
    }
}

struct Trace: Codable {
    private static let steps = 40
    private static let channels = 6
    private static let scale = [0.10, 0.10, 0.10, 0.015, 0.015, 0.015]
    private let values: [Double]

    private init(values: [Double]) { self.values = values }

    var magnitude: Double { Self.rms(values) }

    var relativeMotion: Trace {
        let radius = 7
        let centered = values.indices.map { index in
            let step = index / Self.channels
            let channel = index % Self.channels
            let window = max(0, step - radius)...min(Self.steps - 1, step + radius)
            let mean = window.reduce(0.0) { $0 + values[$1 * Self.channels + channel] } / Double(window.count)
            // Emphasize rotation and remove slower drift before comparing motion shape.
            return (values[index] - mean) * (channel < 3 ? 2.5 : 1)
        }
        let amplitude = max(0.025, Self.rms(centered))
        return Trace(values: centered.map { $0 / amplitude })
    }

    private static func rms(_ values: [Double]) -> Double {
        (values.reduce(0.0) { $0 + $1 * $1 } / Double(values.count)).squareRoot()
    }

    private static func isUsable(_ raw: ArraySlice<MotionSample>) -> Bool {
        guard raw.count >= 8, let first = raw.first, let last = raw.last else { return false }
        return last.timestamp - first.timestamp >= 0.35
    }

    /// The index range of `raw` with clear motion, padded slightly, or nil when the take has no clear
    /// burst of activity (idle controls, constant movement) and should be used whole.
    static func activeWindow(_ raw: [MotionSample]) -> ClosedRange<Int>? {
        guard raw.count >= 8, let first = raw.first, let last = raw.last else { return nil }
        let rate = Double(raw.count - 1) / max(last.timestamp - first.timestamp, 1e-6)
        let baselines = (0..<channels).map { channel -> Double in
            let sorted = raw.map { $0.values[channel] }.sorted()
            return sorted[sorted.count / 2]
        }
        let activity = raw.map { sample in
            zip(sample.values.indices, sample.values).reduce(0.0) { total, entry in
                let delta = (entry.1 - baselines[entry.0]) / scale[entry.0]
                return total + delta * delta
            }.squareRoot()
        }
        let radius = max(1, Int((rate * 0.05).rounded()))
        let smoothed = activity.indices.map { index in
            let window = max(0, index - radius)...min(activity.count - 1, index + radius)
            return window.reduce(0.0) { $0 + activity[$1] } / Double(window.count)
        }
        let sorted = smoothed.sorted()
        let floor = sorted[sorted.count / 4]
        guard let peak = sorted.last, peak > floor * 3 + 0.3 else { return nil }
        let threshold = floor + (peak - floor) * 0.15
        guard let start = smoothed.firstIndex(where: { $0 >= threshold }),
              let end = smoothed.lastIndex(where: { $0 >= threshold }) else { return nil }
        let margin = Int((rate * 0.15).rounded())
        var window = max(0, start - margin)...min(raw.count - 1, end + margin)
        // Grow short bursts symmetrically to the minimum usable length.
        while !isUsable(raw[window]) && window.count < raw.count {
            window = max(0, window.lowerBound - 1)...min(raw.count - 1, window.upperBound + 1)
        }
        return window.count == raw.count ? nil : window
    }

    init?(_ samples: [MotionSample], trimming: Bool = Tuning.standard.trimsInactivity) {
        guard Self.isUsable(samples[...]) else { return nil }
        var previous = samples[0].timestamp
        for sample in samples.dropFirst() {
            let gap = sample.timestamp - previous
            guard gap > 0, gap <= 0.25 else { return nil }
            previous = sample.timestamp
        }
        let raw = trimming ? Self.activeWindow(samples).map { Array(samples[$0]) } ?? samples : samples
        guard let first = raw.first, let last = raw.last else { return nil }
        let pad = min(0.08, (last.timestamp - first.timestamp) * 0.06)
        let start = first.timestamp + pad
        let end = last.timestamp - pad
        let rows = raw.map(\.values)
        var resampled = [Double]()
        var right = 1
        for step in 0..<Self.steps {
            let time = start + (end - start) * Double(step) / Double(Self.steps - 1)
            while right < raw.count - 1 && raw[right].timestamp < time { right += 1 }
            let fraction = (time - raw[right - 1].timestamp) / (raw[right].timestamp - raw[right - 1].timestamp)
            for channel in 0..<Self.channels {
                let a = rows[right - 1][channel]
                let b = rows[right][channel]
                resampled.append((a + (b - a) * fraction) / Self.scale[channel])
            }
        }
        var centered = resampled
        for channel in 0..<Self.channels {
            let indices = stride(from: channel, to: resampled.count, by: Self.channels)
            let mean = indices.reduce(0.0) { $0 + resampled[$1] } / Double(Self.steps)
            for index in indices {
                let left = max(channel, index - Self.channels)
                let right = min(channel + (Self.steps - 1) * Self.channels, index + Self.channels)
                centered[index] = (resampled[left] + 2 * resampled[index] + resampled[right]) / 4 - mean
            }
        }
        values = centered
    }

    func distance(to other: Trace, width: Int = 9, penalty: Double = 0.004) -> Double {
        // Banded dynamic time warping compensates for uneven speaking or mouthing speed.
        let n = Self.steps
        var previous = [Double](repeating: .infinity, count: n + 1)
        previous[0] = 0
        for i in 1...n {
            var current = [Double](repeating: .infinity, count: n + 1)
            let a = (i - 1) * Self.channels
            for j in max(1, i - width)...min(n, i + width) {
                let b = (j - 1) * Self.channels
                var cost = 0.0
                for k in 0..<Self.channels {
                    let delta = values[a + k] - other.values[b + k]
                    cost += delta * delta
                }
                current[j] = cost / Double(Self.channels)
                    + min(previous[j - 1], min(previous[j], current[j - 1]) + penalty)
            }
            previous = current
        }
        return (previous[n] / Double(n)).squareRoot()
    }
}
