import Foundation

struct Phrase: Codable, Identifiable {
    var id = UUID()
    let text: String
}

enum TakeKind: String, Codable {
    case spoken, silent, trainingControl, evaluation, practice
}

enum Control: String, Codable {
    case idle, head
    var title: String { self == .idle ? "Stay still" : "Move your head normally" }
    var instruction: String {
        self == .idle ? "Keep your mouth and head relaxed for about two seconds."
            : "Gently turn, nod, or look around for about two seconds."
    }
}

struct PairSlot: Hashable, Codable {
    let phraseID: UUID
    let index: Int
}

struct Take: Codable, Identifiable {
    let id: UUID
    let kind: TakeKind
    let phraseID: UUID?
    let label: String?
    let pairIndex: Int?
    let control: Control?
    let controlIndex: Int?
    let evaluationID: UUID?
    let evaluationIndex: Int?
    let recordedAt: Date
    let startedAtUptime: Double
    let stoppedAtUptime: Double
    let audioStartedAtUptime: Double?
    let sampleCount: Int
    let observedHz: Double
    var transcript: String?
    var transcriptionError: String?
    var supersededBy: UUID?
}

struct Trial: Codable {
    let phrase: Phrase?
    let control: Control?
    var title: String { phrase?.text ?? control?.title ?? "" }
}

struct TrialResult: Codable {
    let takeID: UUID
    let spoken: Prediction
    let combined: Prediction
}

struct Evaluation: Codable, Identifiable {
    var id = UUID()
    var startedAt = Date()
    let modelID: UUID
    let trials: [Trial]
    var results: [TrialResult] = []
    var finished: Bool { results.count == trials.count }
}

struct Dataset: Codable {
    static let pairGoal = 5
    static let trainingControls: [Control] = [.idle, .head, .idle, .head]
    static let defaultPhrases = [
        "Go ahead", "Stand by", "Say again", "All clear", "Copy that", "On my way"
    ]

    var phrases = defaultPhrases.map { Phrase(text: $0) }
    var takes: [Take] = []
    var evaluations: [Evaluation] = []
    var modelID: UUID?

    func take(in slot: PairSlot, kind: TakeKind) -> Take? {
        takes.first {
            $0.supersededBy == nil && $0.kind == kind &&
            $0.phraseID == slot.phraseID && $0.pairIndex == slot.index
        }
    }

    func complete(_ slot: PairSlot) -> Bool {
        take(in: slot, kind: .spoken) != nil && take(in: slot, kind: .silent) != nil
    }

    func pairCount(for phraseID: UUID) -> Int {
        (1...Self.pairGoal).filter { complete(PairSlot(phraseID: phraseID, index: $0)) }.count
    }

    var nextPair: PairSlot? {
        for phrase in phrases {
            for index in 1...Self.pairGoal {
                let slot = PairSlot(phraseID: phrase.id, index: index)
                if !complete(slot) { return slot }
            }
        }
        return nil
    }

    func trainingControl(_ index: Int) -> Take? {
        takes.first {
            $0.kind == .trainingControl && $0.controlIndex == index && $0.supersededBy == nil
        }
    }

    var nextControl: Int? {
        Self.trainingControls.indices.first { trainingControl($0) == nil }
    }

    var trainingTakes: [Take] {
        var examples: [Take] = []
        for phrase in phrases {
            for index in 1...Self.pairGoal {
                let slot = PairSlot(phraseID: phrase.id, index: index)
                if let spoken = take(in: slot, kind: .spoken), let silent = take(in: slot, kind: .silent) {
                    examples.append(contentsOf: [spoken, silent])
                }
            }
        }
        examples.append(contentsOf: Self.trainingControls.indices.compactMap(trainingControl))
        return examples
    }
}

struct DatasetStore {
    let folder: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    static var defaultFolder: URL {
        let manager = FileManager.default
        let support = manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let folder = support.appendingPathComponent("Silent Command", isDirectory: true)
        // The app was first called Silent Dictation. Carry its recordings over once.
        let previous = support.appendingPathComponent("Silent Dictation", isDirectory: true)
        if !manager.fileExists(atPath: folder.path), manager.fileExists(atPath: previous.path) {
            try? manager.moveItem(at: previous, to: folder)
        }
        return folder
    }

    init(folder: URL = Self.defaultFolder) {
        self.folder = folder
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func load() throws -> Dataset {
        try ensureFolders()
        if !FileManager.default.fileExists(atPath: manifest.path) {
            let dataset = Dataset()
            try save(dataset)
            return dataset
        }
        return try decoder.decode(Dataset.self, from: Data(contentsOf: manifest))
    }

    func save(_ dataset: Dataset) throws {
        try encoder.encode(dataset).write(to: manifest, options: .atomic)
    }

    func audioURL(_ id: UUID) -> URL { recordings.appendingPathComponent("\(id.uuidString).wav") }
    private func motionURL(_ id: UUID) -> URL { recordings.appendingPathComponent("\(id.uuidString).motion.json") }
    private func modelURL(_ id: UUID) -> URL { models.appendingPathComponent("\(id.uuidString).json") }

    func writeMotion(_ samples: [MotionSample], id: UUID) throws {
        try encoder.encode(samples).write(to: motionURL(id), options: .atomic)
    }

    func readMotion(_ id: UUID) throws -> [MotionSample] {
        try decoder.decode([MotionSample].self, from: Data(contentsOf: motionURL(id)))
    }

    func writeModel(_ model: ModelBundle) throws {
        try encoder.encode(model).write(to: modelURL(model.id), options: .atomic)
    }

    func readModel(_ id: UUID) throws -> ModelBundle {
        try decoder.decode(ModelBundle.self, from: Data(contentsOf: modelURL(id)))
    }

    func removeUncommittedFiles(_ id: UUID) {
        try? FileManager.default.removeItem(at: audioURL(id))
        try? FileManager.default.removeItem(at: motionURL(id))
    }

    private var manifest: URL { folder.appendingPathComponent("dataset.json") }
    private var recordings: URL { folder.appendingPathComponent("recordings", isDirectory: true) }
    private var models: URL { folder.appendingPathComponent("models", isDirectory: true) }

    private func ensureFolders() throws {
        for directory in [folder, recordings, models] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
        }
    }
}

enum PrototypeError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case let .message(message): return message
        }
    }
}
