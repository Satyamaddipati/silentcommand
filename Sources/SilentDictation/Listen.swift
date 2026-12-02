import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Finds phrase-sized bursts of head motion in a live sample stream, so no key press is needed.
struct ActivityDetector {
    /// Smoothed motion (in the classifier's scaled units) that starts and keeps a burst going.
    var startThreshold = 0.30
    var stopThreshold = 0.15
    var preRoll = 0.4
    /// Stillness that ends a burst.
    var quietTime = 0.45
    var minimumDuration = 0.45
    var maximumDuration = 6.0
    var cooldown = 0.6

    private var recent: [MotionSample] = []
    private var segment: [MotionSample] = []
    private var baseline: [Double]?
    private var smoothed = 0.0
    private var active = false
    private var armed = true
    private var lastActive = 0.0
    private var ignoreUntil = 0.0

    init() {}

    /// Level of the current motion, for display. Roughly 0 when still, above 0.3 when a burst starts.
    var level: Double { smoothed }
    var isCapturing: Bool { active }

    mutating func reset() {
        recent = []
        segment = []
        baseline = nil
        smoothed = 0
        active = false
        armed = true
    }

    /// Feeds one sample and returns a finished burst, including a little lead-in, when one ends.
    mutating func push(_ sample: MotionSample) -> [MotionSample]? {
        if let last = recent.last ?? segment.last, sample.timestamp - last.timestamp > 1 { reset() }
        let values = sample.values
        let reference = baseline ?? values
        var energy = 0.0
        for index in values.indices {
            let delta = (values[index] - reference[index]) / Trace.scale[index]
            energy += delta * delta
        }
        smoothed += 0.3 * (energy.squareRoot() - smoothed)

        if !active {
            // Track slow sensor drift only while still, so a long movement is not absorbed.
            baseline = zip(reference, values).map { $0 + 0.02 * ($1 - $0) }
            recent.append(sample)
            while let first = recent.first, sample.timestamp - first.timestamp > preRoll { recent.removeFirst() }
            if !armed, smoothed < stopThreshold, sample.timestamp >= ignoreUntil { armed = true }
            if armed, smoothed > startThreshold, sample.timestamp >= ignoreUntil {
                active = true
                segment = recent
                recent = []
                lastActive = sample.timestamp
            }
            return nil
        }

        segment.append(sample)
        if smoothed > stopThreshold { lastActive = sample.timestamp }
        let duration = sample.timestamp - (segment.first?.timestamp ?? sample.timestamp)
        let finished = sample.timestamp - lastActive >= quietTime
        guard finished || duration > maximumDuration else { return nil }

        let burst = segment
        active = false
        armed = false
        segment = []
        ignoreUntil = sample.timestamp + cooldown
        // Very long or very short movement is not a phrase.
        return finished && duration >= minimumDuration ? burst : nil
    }
}

enum ListenOutput: String, CaseIterable, Identifiable {
    case type, clipboard, showOnly
    var id: Self { self }
    var title: String {
        switch self {
        case .type: return "Type into the active app"
        case .clipboard: return "Copy to clipboard"
        case .showOnly: return "Only show it"
        }
    }
}

struct Detection: Identifiable {
    enum Outcome { case sent, copied, shown, guessed, ignored }
    let id = UUID()
    let date = Date()
    let prediction: Prediction
    let outcome: Outcome

    var title: String {
        switch outcome {
        case .guessed: return "Best guess · \(prediction.text)" + (prediction.alternative.map { " or \($0)" } ?? "")
        case .ignored: return "Motion not recognized"
        default: return prediction.text
        }
    }

    var detail: String {
        switch outcome {
        case .sent: return "Typed"
        case .copied: return "Copied to clipboard"
        case .shown: return "Shown only"
        case .guessed: return "Not sent · not confident enough"
        case .ignored: return "Ignored"
        }
    }
}

enum TextOutput {
    static var canType: Bool { AXIsProcessTrusted() }

    static func requestTypingAccess() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Types `text` into whichever app has focus. Requires the Accessibility permission.
    @discardableResult
    static func type(_ text: String) -> Bool {
        guard canType, let source = CGEventSource(stateID: .hidSystemState) else { return false }
        let units = Array(text.utf16)
        for start in stride(from: 0, to: units.count, by: 16) {
            let chunk = Array(units[start..<min(units.count, start + 16)])
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { return false }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.post(tap: .cghidEventTap)
            }
        }
        return true
    }
}

/// A short-lived overlay near the bottom of the screen that shows what was recognized.
@MainActor
final class HUD {
    static let shared = HUD()
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var generation = 0

    func show(_ text: String, confident: Bool) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        label.stringValue = text
        label.textColor = confident ? .white : .systemOrange
        label.sizeToFit()
        let size = NSSize(width: max(180, label.frame.width + 44), height: 52)
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY + 90, width: size.width, height: size.height),
                           display: true)
        }
        label.frame = NSRect(x: 0, y: (size.height - label.frame.height) / 2, width: size.width, height: label.frame.height)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        generation += 1
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.7) { [weak self] in
            guard let self, self.generation == current else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.panel?.animator().alphaValue = 0 },
                                                 completionHandler: { if self.generation == current { self.panel?.orderOut(nil) } })
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 52),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        label.font = .systemFont(ofSize: 20, weight: .semibold)
        label.alignment = .center
        background.addSubview(label)
        panel.contentView = background
        return panel
    }
}

/// A system-wide shortcut that needs no extra permission.
final class GlobalHotKey {
    nonisolated(unsafe) private static var action: (() -> Void)?
    private var reference: EventHotKeyRef?

    init(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        Self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            GlobalHotKey.action?()
            return noErr
        }, 1, &spec, nil, nil)
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), EventHotKeyID(signature: 0x5344_4B59, id: 1),
                            GetApplicationEventTarget(), 0, &reference)
    }

    deinit { if let reference { UnregisterEventHotKey(reference) } }
}
