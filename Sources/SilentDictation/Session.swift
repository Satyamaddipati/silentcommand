import AppKit
import AVFoundation
import Carbon.HIToolbox
import Foundation

enum Section: String, CaseIterable, Identifiable {
    case collect = "Collect"
    case practice = "Try it"
    case listen = "Listen"
    case evaluate = "Evaluate"
    var id: Self { self }
}

enum Prompt {
    case pair(Phrase, PairSlot, TakeKind)
    case control(Int)
    case practice
    case evaluation(UUID, Int, Trial)

    var usesMicrophone: Bool {
        if case .pair(_, _, .spoken) = self { return true }
        return false
    }

    var title: String {
        switch self {
        case let .pair(phrase, _, _): return phrase.text
        case let .control(index): return Dataset.trainingControls[index].title
        case .practice: return "Choose a phrase"
        case let .evaluation(_, _, trial): return trial.title
        }
    }

    var modeTitle: String {
        if usesMicrophone { return "SAY IT ALOUD" }
        switch self {
        case .control: return "MOTION CONTROL"
        case let .evaluation(_, _, trial) where trial.control != nil: return "MOTION CONTROL"
        default:
            return "MOUTH IT SILENTLY"
        }
    }

    var instruction: String {
        switch self {
        case .pair(_, _, .spoken): return "Use your normal speaking voice. Stop after saying the phrase once."
        case .pair: return "Shape the words with your lips and jaw without voicing them."
        case let .control(index): return Dataset.trainingControls[index].instruction
        case .practice: return "Silently mouth one of your trained phrases once."
        case let .evaluation(_, _, trial):
            return trial.control?.instruction ?? "Silently mouth the displayed phrase once."
        }
    }
}

private struct Capture {
    let id: UUID
    let prompt: Prompt
    let startedAt: Date
    let startedAtUptime: Double
    let audioStartedAtUptime: Double?
    let recorder: AVAudioRecorder?
    var samples: [MotionSample] = []
}

@MainActor
final class Session: ObservableObject {
    @Published private(set) var dataset = Dataset()
    @Published private(set) var motion: MotionState = .checking
    @Published private(set) var transcriberStatus = "Checking transcription…"
    @Published private(set) var transcriberReady = false
    @Published private(set) var model: ModelBundle?
    @Published private(set) var evaluationModel: ModelBundle?
    @Published private(set) var loadingError: String?
    @Published private(set) var message: String?
    @Published private(set) var recordingAt: Date?
    @Published private(set) var isTraining = false
    @Published private(set) var isRequestingMic = false
    @Published private(set) var practiceResult: Prediction?
    @Published private(set) var transcribing = Set<UUID>()
    @Published private(set) var selectedPair: PairSlot?
    @Published private(set) var pairKind: TakeKind = .spoken
    @Published private(set) var selectedControl: Int?
    @Published private(set) var isListening = false
    @Published private(set) var detections: [Detection] = []
    @Published var outputMode: ListenOutput {
        didSet { UserDefaults.standard.set(outputMode.rawValue, forKey: "listenOutput") }
    }
    @Published var section: Section = .collect

    let store: DatasetStore
    private let feed = MotionFeed()
    private var capture: Capture?
    private var autoStop: Timer?
    private var runtime: (any Transcriber)?
    private var detector = ActivityDetector()
    private var transcriptionChain: Task<Void, Never>?
    private var hotKey: GlobalHotKey?

    init(store: DatasetStore = DatasetStore()) {
        self.store = store
        outputMode = UserDefaults.standard.string(forKey: "listenOutput").flatMap(ListenOutput.init) ?? .type
        do {
            dataset = try store.load()
            if let id = dataset.modelID { model = try? store.readModel(id) }
            if let evaluation = activeEvaluation {
                evaluationModel = try? store.readModel(evaluation.modelID)
            }
            moveToNextCollection()
        } catch {
            loadingError = "Could not open the local dataset. \(error.localizedDescription)"
        }
    }

    func start() {
        feed.onState = { [weak self] state in
            guard let self else { return }
            self.motion = state
            if state.rate == nil, self.capture != nil {
                self.cancelRecording("The AirPods stream stopped. Reconnect them and redo this take.")
            }
        }
        feed.onSample = { [weak self] sample in
            guard let self else { return }
            self.capture?.samples.append(sample)
            if self.isListening, let burst = self.detector.push(sample) { self.heard(burst) }
        }
        if hotKey == nil {
            // Control-Option-Space toggles listening from any app.
            hotKey = GlobalHotKey(keyCode: kVK_Space, modifiers: controlKey | optionKey) { [weak self] in
                Task { @MainActor in self?.toggleListening() }
            }
            if hotKey?.registered == false {
                message = "Control-Option-Space is already used by another app. Use the menu bar item or the Listen tab instead."
            }
        }
        feed.start()
        if runtime == nil { checkTranscriber() }
        if currentModel?.needsUpgrade == true { train() }
    }

    func retryMotion() { feed.retry() }

    var canListen: Bool { currentModel != nil && loadingError == nil }
    var latestDetection: Detection? { detections.first }
    var motionLevel: Double { detector.level }

    func toggleListening() {
        if isListening {
            isListening = false
            detector.reset()
            return
        }
        guard recordingAt == nil, !isTraining else { return }
        guard canListen else {
            message = currentModel == nil ? "Train a model first, then turn Listen on." : nil
            HUD.shared.show("Train a model first", confident: false)
            return
        }
        if outputMode == .type, !TextOutput.canType {
            TextOutput.requestTypingAccess()
            message = "To type into other apps, allow Silent Dictation in System Settings → Privacy & Security → Accessibility. Until then recognized phrases are copied to the clipboard."
        }
        detector.reset()
        isListening = true
        section = .listen
    }

    /// Classifies a finished burst of motion and sends confident matches to the chosen output.
    private func heard(_ burst: [MotionSample]) {
        guard let model = currentModel else { return }
        let prediction = model.predict(burst, combined: true)
        var outcome = Detection.Outcome.ignored
        if prediction.phraseID != nil {
            if prediction.tentative == true {
                outcome = .guessed
            } else {
                switch outputMode {
                case .type:
                    // Never type into this app's own window or a password field.
                    if NSApp.isActive || IsSecureEventInputEnabled() { outcome = .blocked }
                    else if TextOutput.type(prediction.text + " ") { outcome = .sent }
                    else { TextOutput.copy(prediction.text); outcome = .copied }
                case .clipboard:
                    TextOutput.copy(prediction.text)
                    outcome = .copied
                case .showOnly:
                    outcome = .shown
                }
            }
        }
        let detection = Detection(prediction: prediction, outcome: outcome)
        detections.insert(detection, at: 0)
        if detections.count > 30 { detections.removeLast(detections.count - 30) }
        if outcome != .ignored {
            HUD.shared.show(detection.title, confident: outcome != .guessed && outcome != .blocked)
        }
    }

    func displayMotion() -> [MotionSample] { feed.displaySamples() }

    func checkTranscriber() {
        transcriberStatus = "Checking transcription…"
        Task {
            do {
                let local = try await Transcribers.preferred()
                runtime = local
                transcriberReady = true
                transcriberStatus = "Transcripts: \(local.name)"
                for take in dataset.takes where take.kind == .spoken && take.supersededBy == nil &&
                    take.transcript == nil && take.transcriptionError == nil {
                    transcribe(take.id)
                }
            } catch {
                transcriberReady = false
                transcriberStatus = error.localizedDescription
            }
        }
    }

    var activeEvaluation: Evaluation? { dataset.evaluations.last(where: { !$0.finished }) }
    var latestEvaluation: Evaluation? { dataset.evaluations.last }
    var currentModel: ModelBundle? {
        guard let model, model.trainingIDs == dataset.trainingTakes.map(\.id) else { return nil }
        return model
    }
    var canEvaluate: Bool { currentModel?.phrases.count == dataset.phrases.count }
    var isBusy: Bool { recordingAt != nil || isTraining || isRequestingMic }
    var pairedCount: Int { dataset.phrases.reduce(0) { $0 + dataset.pairCount(for: $1.id) } }
    var controlCount: Int { Dataset.trainingControls.indices.filter { dataset.trainingControl($0) != nil }.count }
    var trainedPhraseCount: Int { dataset.phrases.filter { dataset.pairCount(for: $0.id) > 0 }.count }
    var canTrain: Bool { trainedPhraseCount >= 2 && !isBusy && !isListening && loadingError == nil }

    var prompt: Prompt? {
        switch section {
        case .collect:
            if let selectedPair, let phrase = dataset.phrases.first(where: { $0.id == selectedPair.phraseID }) {
                return .pair(phrase, selectedPair, pairKind)
            }
            if let selectedControl { return .control(selectedControl) }
            return nil
        case .practice: return currentModel == nil ? nil : .practice
        case .listen: return nil
        case .evaluate:
            guard evaluationModel != nil, let evaluation = activeEvaluation else { return nil }
            let index = evaluation.results.count
            return .evaluation(evaluation.id, index, evaluation.trials[index])
        }
    }

    var canRecord: Bool {
        if recordingAt != nil { return true }
        guard prompt != nil, !isListening, !isBusy, loadingError == nil, motion.rate != nil else { return false }
        return true
    }

    var displayedSpoken: Take? {
        if let selectedPair, let take = dataset.take(in: selectedPair, kind: .spoken) { return take }
        return dataset.takes.last { $0.kind == .spoken && $0.supersededBy == nil }
    }

    var lastCompletedPair: PairSlot? {
        for take in dataset.takes.reversed() where take.kind == .silent && take.supersededBy == nil {
            if let phraseID = take.phraseID, let index = take.pairIndex,
               dataset.phrases.contains(where: { $0.id == phraseID }) {
                return PairSlot(phraseID: phraseID, index: index)
            }
        }
        return nil
    }

    func selectPhrase(_ phraseID: UUID) {
        let index = (1...Dataset.pairGoal).first {
            !dataset.complete(PairSlot(phraseID: phraseID, index: $0))
        } ?? 1
        selectPair(PairSlot(phraseID: phraseID, index: index))
    }

    func selectPair(_ slot: PairSlot) {
        guard !isBusy else { return }
        selectedControl = nil
        selectedPair = slot
        pairKind = dataset.take(in: slot, kind: .spoken) == nil ? .spoken : .silent
        message = nil
    }

    func armRedo(_ kind: TakeKind) {
        guard !isBusy, let selectedPair, dataset.take(in: selectedPair, kind: kind) != nil else { return }
        pairKind = kind
        message = "Press Space to replace this \(kind.rawValue) take."
    }

    func selectControl(_ index: Int) {
        guard !isBusy else { return }
        selectedPair = nil
        selectedControl = index
        message = nil
    }

    func moveToNextCollection() {
        if let slot = dataset.nextPair { selectPair(slot) }
        else if let index = dataset.nextControl { selectControl(index) }
        else { selectedPair = nil; selectedControl = nil }
    }

    func savePhrases(_ inputs: [String]) throws {
        guard !isBusy else { return }
        let texts = inputs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let keys = texts.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        guard texts.count == Dataset.defaultPhrases.count, texts.allSatisfy({ !$0.isEmpty && $0.count <= 80 }),
              Set(keys).count == texts.count else {
            throw PrototypeError.message("Enter six distinct phrases of 1–80 characters.")
        }
        var updated = dataset
        updated.phrases = zip(dataset.phrases, texts).map { previous, text in
            previous.text == text ? previous : Phrase(text: text)
        }
        try commit(updated)
        moveToNextCollection()
    }

    func toggleRecording() {
        if capture != nil { finishRecording(); return }
        guard let prompt, canRecord else { return }
        message = nil
        if prompt.usesMicrophone {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: beginRecording(prompt)
            case .notDetermined:
                isRequestingMic = true
                Task {
                    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    isRequestingMic = false
                    guard allowed else {
                        message = Self.microphonePermissionMessage
                        return
                    }
                    guard motion.rate != nil else { return }
                    message = "Microphone allowed. Press Space when you’re ready."
                }
            default: message = Self.microphonePermissionMessage
            }
        } else {
            beginRecording(prompt)
        }
    }

    private static let microphonePermissionMessage = "Allow Silent Dictation in System Settings → Privacy & Security → Microphone."

    private func beginRecording(_ prompt: Prompt) {
        let id = UUID()
        let startedAt = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        do {
            let recorder = try prompt.usesMicrophone ? startMicrophone(at: store.audioURL(id)) : nil
            let audioStart = recorder.map { _ in ProcessInfo.processInfo.systemUptime }
            capture = Capture(id: id, prompt: prompt, startedAt: startedAt, startedAtUptime: uptime,
                              audioStartedAtUptime: audioStart, recorder: recorder)
            recordingAt = startedAt
            autoStop = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.finishRecording() }
            }
        } catch {
            store.removeUncommittedFiles(id)
            message = error.localizedDescription
        }
    }

    private func endRecording() -> Capture? {
        let previous = capture
        capture = nil
        recordingAt = nil
        autoStop?.invalidate()
        autoStop = nil
        previous?.recorder?.stop()
        return previous
    }

    func cancelRecording(_ reason: String = "Take canceled. Press Space when you’re ready to try again.") {
        guard let recording = endRecording() else { return }
        store.removeUncommittedFiles(recording.id)
        message = reason
    }

    private func finishRecording() {
        let stopUptime = ProcessInfo.processInfo.systemUptime
        guard let recording = endRecording() else { return }
        guard let hz = MotionSample.rate(recording.samples), Trace(recording.samples) != nil else {
            store.removeUncommittedFiles(recording.id)
            message = "Too little continuous motion data. Keep recording for at least half a second and try again."
            return
        }
        do {
            if recording.prompt.usesMicrophone { try ensureAudioRecorded(at: store.audioURL(recording.id)) }
            let take = makeTake(recording, stopUptime: stopUptime, hz: hz)
            try store.writeMotion(recording.samples, id: take.id)
            try save(take, samples: recording.samples, prompt: recording.prompt)
        } catch {
            store.removeUncommittedFiles(recording.id)
            message = error.localizedDescription
        }
    }

    private func makeTake(_ capture: Capture, stopUptime: Double, hz: Double) -> Take {
        var phrase: Phrase?
        var control: Control?
        var pairIndex: Int?
        var controlIndex: Int?
        var evaluationID: UUID?
        var evaluationIndex: Int?
        let kind: TakeKind
        switch capture.prompt {
        case let .pair(selectedPhrase, slot, pairKind):
            kind = pairKind
            phrase = selectedPhrase
            pairIndex = slot.index
        case let .control(index):
            kind = .trainingControl
            control = Dataset.trainingControls[index]
            controlIndex = index
        case .practice:
            kind = .practice
        case let .evaluation(id, index, trial):
            kind = .evaluation
            phrase = trial.phrase
            control = trial.control
            evaluationID = id
            evaluationIndex = index
        }
        return Take(id: capture.id, kind: kind, phraseID: phrase?.id, label: phrase?.text,
                    pairIndex: pairIndex, control: control, controlIndex: controlIndex,
                    evaluationID: evaluationID, evaluationIndex: evaluationIndex, recordedAt: capture.startedAt,
                    startedAtUptime: capture.startedAtUptime, stoppedAtUptime: stopUptime,
                    audioStartedAtUptime: capture.audioStartedAtUptime, sampleCount: capture.samples.count,
                    observedHz: hz)
    }

    private func save(_ take: Take, samples: [MotionSample], prompt: Prompt) throws {
        var updated = dataset
        switch prompt {
        case let .pair(_, slot, kind):
            if let prior = dataset.take(in: slot, kind: kind), let index = updated.takes.firstIndex(where: { $0.id == prior.id }) {
                updated.takes[index].supersededBy = take.id
            }
        case let .control(index):
            if let prior = dataset.trainingControl(index), let position = updated.takes.firstIndex(where: { $0.id == prior.id }) {
                updated.takes[position].supersededBy = take.id
            }
        case let .evaluation(id, index, _):
            guard let model = evaluationModel, let position = updated.evaluations.firstIndex(where: { $0.id == id }),
                  updated.evaluations[position].results.count == index else {
                throw PrototypeError.message("The evaluation could not find its model and prompt.")
            }
            updated.evaluations[position].results.append(TrialResult(takeID: take.id,
                spoken: model.predict(samples, combined: false), combined: model.predict(samples, combined: true)))
        case .practice: break
        }
        updated.takes.append(take)
        try commit(updated)

        switch prompt {
        case let .pair(_, slot, kind):
            if kind == .spoken { transcribe(take.id) }
            if dataset.complete(slot) { moveToNextCollection() }
            else { pairKind = .silent }
        case .control:
            moveToNextCollection()
        case .practice:
            practiceResult = currentModel?.predict(samples, combined: true) ?? .unsure
        case .evaluation:
            break
        }
    }

    private func transcribe(_ id: UUID) {
        guard let runtime, !transcribing.contains(id) else { return }
        transcribing.insert(id)
        let audio = store.audioURL(id)
        // One transcription at a time: the speech recognizer times out under parallel load.
        let previous = transcriptionChain
        transcriptionChain = Task {
            await previous?.value
            defer { transcribing.remove(id) }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try runtime.transcribe(audio) }
            }.value
            guard let index = dataset.takes.firstIndex(where: { $0.id == id }) else { return }
            var updated = dataset
            switch result {
            case let .success(text):
                updated.takes[index].transcript = text
                updated.takes[index].transcriptionError = nil
            case let .failure(error): updated.takes[index].transcriptionError = error.localizedDescription
            }
            do { try commit(updated) }
            catch { message = "Could not save the transcript. \(error.localizedDescription)" }
        }
    }

    func train() {
        guard canTrain else { return }
        isTraining = true
        practiceResult = nil
        message = nil
        let snapshot = dataset
        let fileStore = store
        Task {
            defer { isTraining = false }
            do {
                let trained = try await Task.detached(priority: .userInitiated) {
                    let result = try ModelBundle.train(dataset: snapshot, store: fileStore)
                    try fileStore.writeModel(result)
                    return result
                }.value
                var updated = dataset
                updated.modelID = trained.id
                try commit(updated)
                model = trained
                message = "Trained both models on \(trained.phrases.count) phrases."
            } catch {
                message = "Training failed. \(error.localizedDescription)"
            }
        }
    }

    func beginEvaluation() {
        guard !isBusy, !isListening, activeEvaluation == nil, canEvaluate, let currentModel else { return }
        var trials = dataset.phrases.flatMap { phrase in
            Array(repeating: Trial(phrase: phrase, control: nil), count: 2)
        }
        trials += Dataset.trainingControls.map { Trial(phrase: nil, control: $0) }
        var updated = dataset
        updated.evaluations.append(Evaluation(modelID: currentModel.id, trials: trials.shuffled()))
        do {
            try commit(updated)
            evaluationModel = currentModel
            section = .evaluate
            message = nil
        } catch {
            message = "Could not start evaluation. \(error.localizedDescription)"
        }
    }

    private func commit(_ updated: Dataset) throws {
        try store.save(updated)
        dataset = updated
    }
}
