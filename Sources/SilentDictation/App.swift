import AppKit
import SwiftUI

@main
enum Entry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--probe-motion") {
            runMotionProbe()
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
            SilentDictationApp.main()
        }
    }
}

@MainActor
private struct SilentDictationApp: App {
    @StateObject private var session = Session()

    var body: some Scene {
        Window("Silent Dictation", id: "workspace") {
            WorkspaceView(session: session)
        }
        .defaultSize(width: 1060, height: 620)
    }
}
