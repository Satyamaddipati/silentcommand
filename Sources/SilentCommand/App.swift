import AppKit
import SwiftUI

@main
enum Entry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--probe-motion") {
            runMotionProbe()
        } else if arguments.contains("--diagnose-motion") {
            MotionDiagnosis().run(seconds: 15)
        } else if let index = arguments.firstIndex(of: "--cross-validate") {
            do {
                try runCrossValidation(arguments: Array(arguments[(index + 1)...]))
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else if let index = arguments.firstIndex(of: "--transcribe"),
                  arguments.indices.contains(index + 1) {
            do {
                let runtime = try WhistleRuntime.installed()
                print(try runtime.transcribe(URL(fileURLWithPath: arguments[index + 1])))
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else {
            SilentCommandApp.main()
        }
    }
}

@MainActor
private struct SilentCommandApp: App {
    @StateObject private var session = Session()

    var body: some Scene {
        Window("Silent Command", id: "workspace") {
            WorkspaceView(session: session)
        }
        .defaultSize(width: 1060, height: 620)

        MenuBarExtra {
            MenuContent(session: session)
        } label: {
            Image(systemName: session.isListening ? "waveform.circle.fill" : "waveform.circle")
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
private struct MenuContent: View {
    @ObservedObject var session: Session
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(session.isListening ? "Stop listening" : "Start listening  ⌃⌥Space") { session.toggleListening() }
            .disabled(!session.isListening && (!session.canListen || session.recordingAt != nil))
        if let last = session.latestDetection {
            Text("\(last.title) · \(last.detail)")
        } else if !session.canListen {
            Text("Train a model to listen")
        }
        Text(session.motion.title)
        Divider()
        Picker("Output", selection: $session.outputMode) {
            ForEach(ListenOutput.allCases) { Text($0.title).tag($0) }
        }
        Divider()
        Button("Open window") {
            openWindow(id: "workspace")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit Silent Command") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
