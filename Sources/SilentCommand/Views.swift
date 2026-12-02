import AppKit
import SwiftUI

private let mint = Color(red: 0.45, green: 0.90, blue: 0.77)
private let panel = Color.white.opacity(0.055)
private let cardBorder = Color.white.opacity(0.10)

@MainActor
struct WorkspaceView: View {
    @ObservedObject var session: Session
    @AppStorage("showLiveMotionSidebar") private var showLiveMotionSidebar = true
    @State private var editing = false
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let error = session.loadingError {
                            Label(error, systemImage: "exclamationmark.triangle")
                        } else {
                            switch session.section {
                            case .collect: collection
                            case .practice: practice
                            case .listen: listen
                            case .evaluate: evaluation
                            }
                        }
                        if let message = session.message {
                            Text(message).font(.callout).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(27)
                }
                if showLiveMotionSidebar {
                    Divider()
                    LiveMotionSidebar(motion: session.motion) { session.displayMotion() }
                }
            }
            Divider()
            footer
        }
        .background(Color(red: 0.065, green: 0.085, blue: 0.10))
        .preferredColorScheme(.dark)
        .tint(mint)
        .frame(minWidth: showLiveMotionSidebar ? 935 : 790, minHeight: 575)
        .sheet(isPresented: $editing) {
            PhraseEditor(session: session, isPresented: $editing)
        }
        .onAppear {
            session.start()
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    handleKey(event)
                }
            }
        }
        .onDisappear {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
        }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard !editing, event.window == NSApp.mainWindow,
              !(event.window?.firstResponder is NSTextView),
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return event }
        if event.keyCode == 49 {
            if !event.isARepeat && session.canRecord { session.toggleRecording() }
            return nil
        }
        if event.keyCode == 53 && session.recordingAt != nil {
            session.cancelRecording()
            return nil
        }
        return event
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "waveform")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(mint)
                .frame(width: 42, height: 42)
                .background(mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Silent Command").font(.system(size: 20, weight: .semibold))
                Text("AirPods motion lab").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Label(session.motion.title, systemImage: session.motion.rate == nil ? "circle" : "waveform.path")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(session.motion.rate == nil ? Color.orange : mint)
                    .monospacedDigit()
                // The sound route can change without a motion update, so re-read it while waiting.
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    Text(session.motion.detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if session.motion.rate == nil {
                    Button("Open Sound settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
            .frame(maxWidth: 520, alignment: .trailing)
            Button { session.retryMotion() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Retry AirPods motion")
            .accessibilityLabel("Retry AirPods motion")
            .disabled(session.isBusy)
            Button {
                showLiveMotionSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(showLiveMotionSidebar ? mint : Color.primary)
            }
            .help(showLiveMotionSidebar ? "Hide live motion" : "Show live motion")
            .accessibilityLabel(showLiveMotionSidebar ? "Hide live motion" : "Show live motion")
        }
        .padding(.horizontal, 22).padding(.vertical, 15)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Section.allCases) { section in
                Button {
                    session.section = section
                } label: {
                    Label(section.rawValue, systemImage: icon(section))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 9)
                        .background(session.section == section ? mint.opacity(0.13) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(session.section == section ? mint : Color.primary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(session.isBusy)
            }
            Divider().padding(.vertical, 9)
            HStack {
                Text("Phrases").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Edit") { editing = true }
                    .buttonStyle(.link)
                    .disabled(session.isBusy || session.loadingError != nil)
            }
            .padding(.horizontal, 9)
            ForEach(session.dataset.phrases) { phrase in
                Button {
                    session.section = .collect
                    session.selectPhrase(phrase.id)
                } label: {
                    HStack {
                        Text(phrase.text).lineLimit(1)
                        Spacer(minLength: 5)
                        Text("\(session.dataset.pairCount(for: phrase.id))/\(Dataset.pairGoal)")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .background(session.section == .collect && session.selectedPair?.phraseID == phrase.id
                                ? panel : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(session.isBusy || session.loadingError != nil)
                .accessibilityLabel("\(phrase.text), \(session.dataset.pairCount(for: phrase.id)) of 5 pairs")
            }
            Button {
                session.section = .collect
                session.selectControl(session.dataset.nextControl ?? 0)
            } label: {
                HStack {
                    Text("Controls")
                    Spacer()
                    Text("\(session.controlCount)/\(Dataset.trainingControls.count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .background(session.section == .collect && session.selectedControl != nil
                            ? panel : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.isBusy || session.loadingError != nil)
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([session.store.folder])
            } label: {
                Label("Local recordings", systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
            }
            .buttonStyle(.plain)
        }
        .frame(width: 193)
        .padding(15)
    }

    private func icon(_ section: Section) -> String {
        switch section {
        case .collect: return "square.stack"
        case .practice: return "waveform"
        case .listen: return "ear"
        case .evaluate: return "chart.bar.xaxis"
        }
    }

    private var collection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Collect pairs").font(.title2.weight(.semibold))
                    Text("\(session.pairedCount) of \(session.dataset.phrases.count * Dataset.pairGoal) pairs · \(session.controlCount) of \(Dataset.trainingControls.count) controls")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                if let last = session.lastCompletedPair, last != session.selectedPair {
                    Button("Review last pair") { session.selectPair(last) }
                        .disabled(session.isBusy)
                }
            }

            if let prompt = session.prompt {
                VStack(alignment: .leading, spacing: 12) {
                    promptCard(prompt)
                    if let selectedPair = session.selectedPair {
                        pairControls(selectedPair)
                    } else if let selectedControl = session.selectedControl {
                        Picker("Control", selection: Binding(get: { selectedControl }, set: { session.selectControl($0) })) {
                            ForEach(Dataset.trainingControls.indices, id: \.self) { index in
                                Text("\(index + 1). \(Dataset.trainingControls[index].title)").tag(index)
                            }
                        }
                        .disabled(session.isBusy)
                        .frame(maxWidth: 260)
                    }
                }
            } else {
                emptyCard("Collection complete", "Train the motion models, or select a phrase to review its takes.")
            }

            if let spoken = session.displayedSpoken {
                transcriptCard(spoken)
            }
        }
    }

    private func pairControls(_ slot: PairSlot) -> some View {
        HStack(spacing: 9) {
            Picker("Pair", selection: Binding(get: { slot.index }, set: {
                session.selectPair(PairSlot(phraseID: slot.phraseID, index: $0))
            })) {
                ForEach(1...Dataset.pairGoal, id: \.self) { index in
                    let complete = session.dataset.complete(PairSlot(phraseID: slot.phraseID, index: index))
                    Text(complete ? "\(index) ✓" : "\(index)").tag(index)
                }
            }
            .frame(maxWidth: 116)
            Spacer()
            Button("Redo spoken") { session.armRedo(.spoken) }
                .keyboardShortcut("1", modifiers: [.command, .shift])
                .disabled(session.dataset.take(in: slot, kind: .spoken) == nil)
            Button("Redo silent") { session.armRedo(.silent) }
                .keyboardShortcut("2", modifiers: [.command, .shift])
                .disabled(session.dataset.take(in: slot, kind: .silent) == nil)
        }
        .disabled(session.isBusy)
    }

    private func transcriptCard(_ take: Take) -> some View {
        let transcript = take.transcript
        let normalized: (String) -> [String] = { value in
            value.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        let mismatch = transcript.map { normalized($0) != normalized(take.label ?? "") } ?? false
        return VStack(alignment: .leading, spacing: 6) {
            Text("Transcript").font(.subheadline.weight(.semibold))
            Text(take.transcriptionError ?? transcript.flatMap { $0.isEmpty ? nil : $0 }
                 ?? (transcript == "" ? "No speech recognized" : "Transcribing locally…"))
                .font(.callout)
                .foregroundStyle(mismatch || take.transcriptionError != nil ? Color.orange : Color.primary)
                .textSelection(.enabled)
            Text(mismatch ? "Check this take · Expected “\(take.label ?? "")”" : "Spoken label · \(take.label ?? "")")
                .font(.caption).foregroundStyle(.secondary)
        }
        .card()
    }

    private func promptCard(_ prompt: Prompt) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(prompt.modeTitle, systemImage: prompt.usesMicrophone ? "mic" : "waveform.path")
                    .font(.caption.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(mint)
                Spacer()
                if session.recordingAt != nil {
                    Label("Recording", systemImage: "record.circle")
                        .font(.caption.weight(.semibold)).foregroundStyle(.red)
                } else if let slot = session.selectedPair, session.section == .collect {
                    Text("PAIR \(slot.index) OF \(Dataset.pairGoal)")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Text(prompt.title)
                .font(.system(size: 40, weight: .semibold, design: .default))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(prompt.instruction).font(.callout).foregroundStyle(.secondary)
            if session.motion.rate == nil {
                Text("Recording opens when AirPods motion is streaming.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .card(padding: 20)
    }

    private var practice: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Try a silent phrase").font(.title2.weight(.semibold))
            if let prompt = session.prompt {
                promptCard(prompt)
                if let result = session.practiceResult {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(result.tentative == true ? "Best guess" : "Prediction")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(result.text).font(.title.weight(.semibold))
                            .foregroundStyle(result.phraseID == nil || result.tentative == true ? Color.orange : mint)
                        if let alternative = result.alternative {
                            Text("Also possible · \(alternative)")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .card()
                }
                if let model = session.currentModel {
                    Text("Trained phrases · " + model.phrases.map(\.text).joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                emptyCard("Train a model first", "Finish a pair for at least two phrases, then choose Train.")
            }
        }
    }

    private var listen: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Listen").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(session.isListening ? "LISTENING" : "OFF",
                          systemImage: session.isListening ? "ear.fill" : "ear")
                        .font(.caption.weight(.semibold)).tracking(1.1)
                        .foregroundStyle(session.isListening ? mint : Color.secondary)
                    Spacer()
                    Text("⌃⌥Space from any app").font(.caption).foregroundStyle(.secondary)
                }
                Text(session.isListening ? "Mouth a phrase silently" : "Silently mouth a trained phrase and it is sent where you choose.")
                    .font(.system(size: 26, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                if session.isListening {
                    TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                        ProgressView(value: min(1, session.motionLevel / 0.6))
                            .tint(session.motionLevel > 0.3 ? mint : .secondary)
                            .accessibilityLabel("Motion level")
                    }
                }
                if !session.canListen {
                    Text("Train a model first. Collect pairs for at least two phrases, then choose Train.")
                        .font(.caption).foregroundStyle(.orange)
                } else if session.motion.rate == nil {
                    Text("Waiting for AirPods motion.").font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Button(session.isListening ? "Stop listening" : "Start listening") { session.toggleListening() }
                        .buttonStyle(.borderedProminent)
                        .tint(session.isListening ? .red : mint)
                        .foregroundStyle(Color.black)
                        .disabled(!session.isListening && (!session.canListen || session.recordingAt != nil))
                    Spacer()
                    Picker("Send to", selection: $session.outputMode) {
                        ForEach(ListenOutput.allCases) { Text($0.title).tag($0) }
                    }
                    .frame(maxWidth: 330)
                }
                if session.outputMode == .type && !TextOutput.canType {
                    Text("Typing needs Accessibility access (System Settings → Privacy & Security → Accessibility). Until then phrases are copied to the clipboard.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .card(padding: 20)
            Text("Only confident matches are sent. Close calls show as a best guess and are not sent.")
                .font(.caption).foregroundStyle(.secondary)
            if !session.detections.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(session.detections) { detection in
                        HStack {
                            Text(detection.title)
                                .foregroundStyle([.ignored, .guessed, .blocked].contains(detection.outcome) ? Color.secondary : Color.primary)
                            Spacer()
                            Text(detection.detail).font(.caption).foregroundStyle(.secondary)
                            Text(detection.date, style: .time).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .font(.callout).padding(.vertical, 7)
                        Divider()
                    }
                }
                .card()
            }
        }
    }

    private var evaluation: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Evaluate on fresh takes").font(.title2.weight(.semibold))
            if let evaluation = session.activeEvaluation {
                if let prompt = session.prompt {
                    Text("Trial \(evaluation.results.count + 1) of \(evaluation.trials.count)")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    ProgressView(value: Double(evaluation.results.count), total: Double(evaluation.trials.count))
                        .accessibilityLabel("Evaluation progress")
                    promptCard(prompt)
                    Text("Predictions appear after the round.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    emptyCard("Evaluation model unavailable", "The saved model file for this round could not be opened.")
                }
            } else {
                if let evaluation = session.latestEvaluation, evaluation.finished {
                    EvaluationReport(evaluation: evaluation)
                } else {
                    emptyCard("Spoken only vs. spoken + silent",
                              "Record two fresh silent takes per phrase and four motion controls in shuffled order. Both models use the same test recordings.")
                }
                Button(session.latestEvaluation == nil ? "Start shuffled round" : "Start another round") {
                    session.beginEvaluation()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.canEvaluate || session.isBusy)
                if !session.canEvaluate {
                    Text("Finish at least one pair for all six phrases and train to unlock evaluation.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func emptyCard(_ title: String, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
        .card()
    }

    private var footer: some View {
        HStack(spacing: 13) {
            Button {
                session.toggleRecording()
            } label: {
                HStack(spacing: 9) {
                    Text("Space")
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
                    Text(session.recordingAt == nil ? "Start recording" : "Stop recording")
                        .fontWeight(.semibold)
                }
                .padding(4)
            }
            .buttonStyle(.borderedProminent)
            .tint(session.recordingAt == nil ? mint : .red)
            .foregroundStyle(Color.black)
            .disabled(!session.canRecord)
            .accessibilityLabel(session.recordingAt == nil ? "Start recording (Space)" : "Stop recording (Space)")

            if let started = session.recordingAt {
                TimelineView(.periodic(from: started, by: 0.1)) { tick in
                    Text(String(format: "%.1f s", max(0, tick.date.timeIntervalSince(started))))
                        .monospacedDigit().font(.callout).foregroundStyle(.red)
                }
                Text("Esc cancels").font(.caption).foregroundStyle(.secondary)
            } else if session.isRequestingMic {
                Text("Waiting for microphone access…").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(session.transcriberStatus)
                    .font(.caption).foregroundStyle(session.transcriberReady ? Color.secondary : .orange)
                    .lineLimit(2)
                    .help(session.transcriberStatus)
            }
            Spacer(minLength: 8)
            Button {
                session.train()
            } label: {
                Label(session.isTraining ? "Training…" : "Train", systemImage: "bolt")
                    .padding(4)
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!session.canTrain)
            .help("Train both motion models from the saved pairs and controls")
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
    }
}

@MainActor
private struct PhraseEditor: View {
    let session: Session
    @Binding var isPresented: Bool
    @State private var phrases: [String] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Edit phrases").font(.title2.weight(.semibold))
            Text("Changing a phrase starts its collection from pair one. Earlier takes stay in the local archive.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(phrases.indices, id: \.self) { index in
                TextField("Phrase \(index + 1)", text: $phrases[index])
            }
            if let error { Text(error).font(.callout).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button("Save phrases") {
                    do {
                        try session.savePhrases(phrases)
                        isPresented = false
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear { phrases = session.dataset.phrases.map(\.text) }
    }
}

private struct EvaluationReport: View {
    let evaluation: Evaluation

    private struct Score {
        var phraseTotal = 0
        var phraseCorrect = 0
        var controlTotal = 0
        var controlRejected = 0
        var confusions: [String: Int] = [:]
    }

    private func score(_ prediction: KeyPath<TrialResult, Prediction>) -> Score {
        var tally = Score()
        for (trial, result) in zip(evaluation.trials, evaluation.results) {
            let guess = result[keyPath: prediction]
            if let phrase = trial.phrase {
                tally.phraseTotal += 1
                if guess.phraseID == phrase.id {
                    tally.phraseCorrect += 1
                } else {
                    tally.confusions["\(phrase.text) → \(guess.text)", default: 0] += 1
                }
            } else {
                tally.controlTotal += 1
                if guess.phraseID == nil {
                    tally.controlRejected += 1
                } else {
                    tally.confusions["\(trial.title) → \(guess.text)", default: 0] += 1
                }
            }
        }
        return tally
    }

    var body: some View {
        let spoken = score(\.spoken)
        let combined = score(\.combined)
        let delta = combined.phraseCorrect - spoken.phraseCorrect
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                column("Spoken only", score: spoken)
                column("Spoken + silent", score: combined)
            }
            Text(delta == 0 ? "Both models got the same number of phrases right."
                 : "Adding silent takes got \(abs(delta)) \(delta > 0 ? "more" : "fewer") \(abs(delta) == 1 ? "phrase" : "phrases") right.")
                .font(.callout)
            DisclosureGroup("All \(evaluation.trials.count) trial results") {
                ForEach(evaluation.trials.indices, id: \.self) { index in
                    let trial = evaluation.trials[index]
                    let result = evaluation.results[index]
                    VStack(alignment: .leading, spacing: 3) {
                        Text(trial.title).fontWeight(.medium)
                        Text("Spoken  \(result.spoken.displayText)    ·    With silent  \(result.combined.displayText)")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            }
            .font(.callout)
        }
    }

    private func column(_ title: String, score: Score) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            Text("\(score.phraseCorrect)/\(score.phraseTotal)").font(.system(size: 33, weight: .semibold)).foregroundStyle(mint)
            Text("Phrases correct").font(.caption).foregroundStyle(.secondary)
            Text("\(score.controlRejected)/\(score.controlTotal) controls rejected").font(.callout)
            Divider()
            if score.confusions.isEmpty {
                Text("No confusions").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(score.confusions.keys.sorted(), id: \.self) { confusion in
                Text("\(confusion) · \(score.confusions[confusion, default: 0])").font(.caption)
            }
        }
        .card(padding: 13)
    }
}

private extension View {
    func card(padding: CGFloat = 15) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(panel, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(cardBorder).allowsHitTesting(false))
    }
}
