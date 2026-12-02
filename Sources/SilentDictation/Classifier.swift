import Foundation

struct Prediction: Codable {
    let phraseID: UUID?
    let text: String
    var tentative: Bool? = nil
    var alternative: String? = nil

    static let unsure = Prediction(phraseID: nil, text: "Unsure")
    var displayText: String { tentative == true ? "\(text) (best guess)" : text }
}

struct ModelBundle: Codable {
    var id = UUID()
    var trainedAt = Date()
    let phrases: [Phrase]
    let trainingIDs: [UUID]
    let spoken: MotionClassifier
    let combined: MotionClassifier
    var usesLegacyClassifier: Bool { combined.calibration == nil }

    static func train(dataset: Dataset, store: DatasetStore) throws -> Self {
        let takes = dataset.trainingTakes
        let examples = try takes.map { take in
            let samples = try store.readMotion(take.id)
            guard let trace = Trace(samples) else {
                throw PrototypeError.message("A training recording is incomplete. Redo the affected take.")
            }
            return Example(label: take.phraseID, pairIndex: take.pairIndex, kind: take.kind, trace: trace,
                           control: take.control)
        }
        let spoken = examples.filter { $0.kind != .silent }
        let phraseIDs = Set(spoken.compactMap(\.label))
        guard phraseIDs.count >= 2 else {
            throw PrototypeError.message("Finish a pair for at least two different phrases to train.")
        }
        let phrases = dataset.phrases.filter { phraseIDs.contains($0.id) }
        return ModelBundle(phrases: phrases, trainingIDs: takes.map(\.id), spoken: MotionClassifier(spoken),
                           combined: MotionClassifier(examples))
    }

    func predict(_ trace: Trace?, combined useCombined: Bool) -> Prediction {
        guard let trace, let match = (useCombined ? combined : spoken).match(trace),
              let phrase = phrases.first(where: { $0.id == match.label }) else { return .unsure }
        let alternative = match.alternative.flatMap { id in phrases.first(where: { $0.id == id })?.text }
        return Prediction(phraseID: phrase.id, text: phrase.text,
                          tentative: match.tentative ? true : nil, alternative: alternative)
    }
}

struct Example: Codable {
    let label: UUID?
    let pairIndex: Int?
    let kind: TakeKind
    let trace: Trace
    var control: Control? = nil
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

    init(_ examples: [Example]) {
        self.examples = examples
        let phrases = examples.filter { $0.label != nil }
        let shapes = phrases.map { $0.trace.relativeMotion }
        let hasSilentTakes = phrases.contains { $0.kind == .silent }
        // Calibrate on the same kind of take the model will try to recognize when one is available.
        let ownDistances = phrases.indices.compactMap { index -> Double? in
            let query = phrases[index]
            guard !hasSilentTakes || query.kind == .silent else { return nil }
            return phrases.indices.lazy
                .filter { phrases[$0].label == query.label && phrases[$0].pairIndex != query.pairIndex }
                .map { shapes[index].distance(to: shapes[$0]) * Self.templateWeight(phrases[$0], hasSilentTakes) }
                .min()
        }.sorted()
        let percentileIndex = Int((Double(max(0, ownDistances.count - 1)) * 0.85).rounded(.up))
        let typicalDistance = ownDistances.isEmpty ? 0.9 : ownDistances[percentileIndex]
        maxDistance = max(0.45, typicalDistance * 1.55)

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

    func match(_ trace: Trace) -> Match? {
        guard let calibration else { return legacyMatch(trace) }
        let magnitude = trace.magnitude
        guard magnitude >= (calibration.minimumMagnitude ?? 0),
              magnitude <= (calibration.maximumMagnitude ?? .infinity) else { return nil }

        let shape = trace.relativeMotion
        let hasSilentTakes = examples.contains { $0.kind == .silent }
        var nearestByPhrase: [UUID: Double] = [:]
        var nearestControl = Double.infinity
        for example in examples {
            if let label = example.label {
                let distance = shape.distance(to: example.trace.relativeMotion) * Self.templateWeight(example, hasSilentTakes)
                nearestByPhrase[label] = min(nearestByPhrase[label] ?? .infinity, distance)
            } else {
                if example.control == .idle && calibration.minimumMagnitude != nil { continue }
                if example.control == .head && calibration.maximumMagnitude != nil { continue }
                nearestControl = min(nearestControl, shape.distance(to: example.trace.relativeMotion))
            }
        }
        let ranked = nearestByPhrase.sorted {
            $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value < $1.value
        }
        guard let best = ranked.first, best.value <= maxDistance, best.value < nearestControl else { return nil }
        let runnerUp = ranked.dropFirst().first
        let close = runnerUp.map { $0.value <= best.value * 1.12 + 0.002 } ?? false
        return Match(label: best.key, tentative: close || best.value > calibration.typicalDistance,
                     alternative: close ? runnerUp?.key : nil)
    }

    private static func templateWeight(_ example: Example, _ hasSilentTakes: Bool) -> Double {
        hasSilentTakes && example.kind == .spoken ? 1.25 : 1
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

    init?(_ raw: [MotionSample]) {
        guard raw.count >= 8, let first = raw.first, let last = raw.last,
              last.timestamp - first.timestamp >= 0.35 else { return nil }
        var previous = first.timestamp
        for sample in raw.dropFirst() {
            let gap = sample.timestamp - previous
            guard gap > 0, gap <= 0.25 else { return nil }
            previous = sample.timestamp
        }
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

    func distance(to other: Trace) -> Double {
        // Banded dynamic time warping compensates for uneven speaking or mouthing speed.
        let n = Self.steps
        let width = 9
        let penalty = 0.004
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
