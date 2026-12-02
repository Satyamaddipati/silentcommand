import CoreAudio
import CoreMotion
import Foundation

struct MotionSample: Codable {
    let timestamp: Double
    let rotationX: Double
    let rotationY: Double
    let rotationZ: Double
    let accelerationX: Double
    let accelerationY: Double
    let accelerationZ: Double
    var values: [Double] {
        [rotationX, rotationY, rotationZ, accelerationX, accelerationY, accelerationZ]
    }

    static func rate(_ samples: [Self]) -> Double? {
        guard samples.count >= 2, let first = samples.first, let last = samples.last,
              last.timestamp > first.timestamp else { return nil }
        return Double(samples.count - 1) / (last.timestamp - first.timestamp)
    }
}

enum MotionState: Equatable {
    case checking
    case unavailable
    case permissionDenied
    case waiting
    case interrupted(String)
    case streaming(Double)

    var rate: Double? {
        if case let .streaming(rate) = self { return rate }
        return nil
    }

    var title: String {
        switch self {
        case .checking: return "Checking AirPods motion…"
        case .unavailable: return "AirPods motion unavailable"
        case .permissionDenied: return "Motion permission is off"
        case .waiting: return "Waiting for motion samples"
        case .interrupted: return "Motion stream interrupted"
        case let .streaming(rate): return String(format: "AirPods streaming · %.1f Hz observed", rate)
        }
    }

    var detail: String {
        switch self {
        case .checking: return "Checking the headphone motion sensor."
        case .unavailable: return "Wear your AirPods and connect them to this Mac in Control Center."
        case .permissionDenied: return "Allow Silent Command in System Settings → Privacy & Security → Motion & Fitness."
        case .waiting: return AudioRoute.waitingHint()
        case let .interrupted(reason): return reason
        case .streaming: return "Rotation rate and user acceleration"
        }
    }
}

// The Core Motion callback, timer, and recording controls all run on the main queue.
final class MotionFeed {
    static let displaySeconds: Double = 3

    private let manager = CMHeadphoneMotionManager()
    private var timer: Timer?
    private var recentSamples: [MotionSample] = []
    private var lastArrival: TimeInterval?
    private var startedAt: TimeInterval = 0
    private var lastError: String?
    private(set) var samplesReceived = 0
    private(set) var lastSample: MotionSample?
    private(set) var state: MotionState = .checking
    var onState: ((MotionState) -> Void)?
    var onSample: ((MotionSample) -> Void)?

    func displaySamples() -> [MotionSample] {
        guard state.rate != nil, let lastArrival,
              ProcessInfo.processInfo.systemUptime - lastArrival < 0.75 else { return [] }
        return recentSamples
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.check()
        }
        check()
    }

    func retry() {
        manager.stopDeviceMotionUpdates()
        resetStream()
        check()
    }

    private func resetStream() {
        recentSamples.removeAll(keepingCapacity: true)
        lastArrival = nil
        lastError = nil
    }

    private func publish(_ current: MotionState) {
        guard current != state else { return }
        state = current
        onState?(current)
    }

    private func check() {
        let authorization = CMHeadphoneMotionManager.authorizationStatus()
        guard authorization != .denied, authorization != .restricted else {
            if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
            resetStream()
            publish(.permissionDenied)
            return
        }
        guard manager.isDeviceMotionAvailable else {
            if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
            resetStream()
            publish(.unavailable)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !manager.isDeviceMotionActive || now - (lastArrival ?? startedAt) > 6 {
            manager.stopDeviceMotionUpdates()
            resetStream()
            startedAt = now
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
                self?.receive(motion, error: error)
            }
        }

        if let lastArrival, now - lastArrival < 1.5, let last = recentSamples.last,
           let index = recentSamples.firstIndex(where: { last.timestamp - $0.timestamp <= 2 }),
           last.timestamp - recentSamples[index].timestamp >= 0.35 {
            let rate = Double(recentSamples.count - 1 - index) / (last.timestamp - recentSamples[index].timestamp)
            publish(.streaming((rate * 10).rounded() / 10))
        } else if let lastError {
            publish(.interrupted(lastError))
        } else {
            publish(.waiting)
        }
    }

    private func receive(_ motion: CMDeviceMotion?, error: Error?) {
        if let error { lastError = error.localizedDescription }
        guard let motion else { return }
        let rotation = motion.rotationRate
        let acceleration = motion.userAcceleration
        let sample = MotionSample(timestamp: motion.timestamp, rotationX: rotation.x, rotationY: rotation.y,
                                  rotationZ: rotation.z, accelerationX: acceleration.x,
                                  accelerationY: acceleration.y, accelerationZ: acceleration.z)
        guard sample.timestamp.isFinite, sample.values.allSatisfy(\.isFinite) else { return }
        if let last = recentSamples.last, sample.timestamp <= last.timestamp { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastArrival, now - lastArrival >= 1.5 { recentSamples.removeAll(keepingCapacity: true) }
        lastArrival = now
        lastError = nil
        recentSamples.append(sample)
        let cutoff = sample.timestamp - Self.displaySeconds
        if let firstRecent = recentSamples.firstIndex(where: { $0.timestamp >= cutoff }), firstRecent > 0 {
            recentSamples.removeFirst(firstRecent)
        }
        samplesReceived += 1
        lastSample = sample
        onSample?(sample)
    }

    deinit {
        timer?.invalidate()
        manager.stopDeviceMotionUpdates()
    }
}

func runMotionProbe(seconds: Double = 8) {
    let feed = MotionFeed()
    feed.start()
    let end = Date().addingTimeInterval(seconds)
    while Date() < end, feed.state.rate == nil {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    print(feed.state.title)
    print(feed.state.detail)
    print("Core Motion callbacks with valid samples: \(feed.samplesReceived)")
    if let sample = feed.lastSample, let json = try? JSONEncoder().encode(sample) {
        print(String(decoding: json, as: UTF8.self))
    }
}


/// Headphone motion only streams from AirPods that are the Mac's active sound output.
enum AudioRoute {
    private static func defaultOutput() -> (name: String, bluetooth: Bool)? {
        func property<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, as type: T.Type, default value: T) -> T? {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var result = value
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr ? result : nil
        }
        guard let device = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                    as: AudioDeviceID.self, default: 0), device != 0 else { return nil }
        var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &nameSize, &nameRef) == noErr,
              let name = nameRef?.takeRetainedValue() else { return nil }
        let transport = property(device, kAudioDevicePropertyTransportType, as: UInt32.self, default: 0) ?? 0
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        return (name as String, bluetooth)
    }

    static func waitingHint() -> String {
        guard let output = defaultOutput() else {
            return "Wear your AirPods and choose them under System Settings → Sound → Output."
        }
        if output.bluetooth {
            return "Sound is going to \(output.name). Keep it in your ears; motion can take a few seconds to start."
        }
        return "Sound is playing through \(output.name), not your AirPods. Choose your AirPods under System Settings → Sound → Output. If they are not listed, they are probably connected to your iPhone: turn off its Bluetooth or tap Connect in Control Center on this Mac."
    }
}

/// Asks Core Motion directly what it sees, to explain a stream that never starts.
final class MotionDiagnosis: NSObject, CMHeadphoneMotionManagerDelegate {
    private let manager = CMHeadphoneMotionManager()
    private var events: [String] = []
    private var samples = 0
    private var firstError: String?
    private let began = Date()

    private func note(_ text: String) {
        events.append(String(format: "%5.1fs  %@", Date().timeIntervalSince(began), text))
    }

    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) { note("Core Motion: headphones CONNECTED") }
    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) { note("Core Motion: headphones DISCONNECTED") }

    func run(seconds: Double) {
        manager.delegate = self
        let names = ["notDetermined", "restricted", "denied", "authorized"]
        let status = Int(CMHeadphoneMotionManager.authorizationStatus().rawValue)
        print("authorization:        \(names.indices.contains(status) ? names[status] : String(status))")
        print("device motion available: \(manager.isDeviceMotionAvailable)")
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self else { return }
            if let error, self.firstError == nil {
                self.firstError = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)"
                self.note("error " + self.firstError!)
            }
            if motion != nil {
                if self.samples == 0 { self.note("first motion sample") }
                self.samples += 1
            }
        }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        print("device motion active:  \(manager.isDeviceMotionActive)")
        print("samples in \(Int(seconds)) s:       \(samples)")
        print("events:")
        events.forEach { print("  " + $0) }
        if events.isEmpty { print("  (none: Core Motion never reported the headphones or an error)") }
        manager.stopDeviceMotionUpdates()
    }
}
