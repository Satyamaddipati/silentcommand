import SwiftUI

@MainActor
struct LiveMotionSidebar: View {
    let motion: MotionState
    let samples: () -> [MotionSample]

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1.0 / 20)) { _ in
            let window = samples()
            VStack(alignment: .leading, spacing: 14) {
                header(isLive: !window.isEmpty)
                MotionPlot(kind: .rotation, samples: window)
                MotionPlot(kind: .acceleration, samples: window)
                Spacer(minLength: 0)
            }
        }
        .padding(15)
        .frame(width: 230)
        .background(.white.opacity(0.025))
    }

    private func header(isLive: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Live motion")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if isLive, let rate = motion.rate {
                Text(String(format: "%.1f Hz · Last %.0f seconds", rate, MotionFeed.displaySeconds))
                    .monospacedDigit()
                    .foregroundStyle(.mint)
            } else {
                Text(motion.rate == nil ? motion.title : "Waiting for fresh samples")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private enum MotionAxis: String, CaseIterable {
    case x = "X"
    case y = "Y"
    case z = "Z"

    var color: Color {
        switch self {
        case .x: return .mint
        case .y: return .cyan
        case .z: return .orange
        }
    }

    var stroke: StrokeStyle {
        switch self {
        case .x: return StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
        case .y: return StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [4, 3])
        case .z: return StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round, dash: [1, 3])
        }
    }
}

private enum MotionQuantity {
    case rotation, acceleration

    var title: String { self == .rotation ? "Rotation rate" : "User acceleration" }
    var unit: String { self == .rotation ? "rad/s" : "g" }
    var minimumRange: Double { self == .rotation ? 0.10 : 0.02 }

    func value(_ sample: MotionSample, on axis: MotionAxis) -> Double {
        switch (self, axis) {
        case (.rotation, .x): return sample.rotationX
        case (.rotation, .y): return sample.rotationY
        case (.rotation, .z): return sample.rotationZ
        case (.acceleration, .x): return sample.accelerationX
        case (.acceleration, .y): return sample.accelerationY
        case (.acceleration, .z): return sample.accelerationZ
        }
    }
}

private struct MotionPlot: View {
    let kind: MotionQuantity
    let samples: [MotionSample]

    private var range: Double {
        let peak = samples.reduce(kind.minimumRange) { current, sample in
            MotionAxis.allCases.reduce(current) { max($0, abs(kind.value(sample, on: $1))) }
        }
        let base = pow(10.0, floor(log10(peak)))
        let step = [1.0, 2.0, 5.0, 10.0].first { $0 * base >= peak } ?? 10
        return step * base
    }

    var body: some View {
        let limit = range
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(kind.title).font(.caption.weight(.semibold))
                Spacer()
                Text(kind.unit).font(.caption2).foregroundStyle(.secondary)
            }
            plot(limit: limit)
            HStack {
                Text("−\(Int(MotionFeed.displaySeconds)) s")
                Spacer()
                Text("Now")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                ForEach(MotionAxis.allCases, id: \.self) { axis in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Canvas { context, size in
                                var line = Path()
                                line.move(to: CGPoint(x: 1, y: size.height / 2))
                                line.addLine(to: CGPoint(x: size.width - 1, y: size.height / 2))
                                context.stroke(line, with: .color(axis.color), style: axis.stroke)
                            }
                            .frame(width: 14, height: 7)
                            .accessibilityHidden(true)
                            Text(axis.rawValue).foregroundStyle(axis.color)
                        }
                        Text(samples.last.map { String(format: "%.3f", kind.value($0, on: axis)) } ?? "—")
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.caption2)
        }
        .padding(10)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(kind.title)
    }

    private func plot(limit: Double) -> some View {
        ZStack(alignment: .topTrailing) {
            Canvas { context, size in
                let plot = CGRect(x: 2, y: 13, width: max(1, size.width - 4), height: max(1, size.height - 17))
                var grid = Path()
                for i in 0...3 {
                    let x = plot.minX + Double(i) * plot.width / 3
                    grid.move(to: CGPoint(x: x, y: plot.minY))
                    grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                }
                for y in [plot.minY, plot.midY, plot.maxY] {
                    grid.move(to: CGPoint(x: plot.minX, y: y))
                    grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                }
                context.stroke(grid, with: .color(.secondary.opacity(0.25)), lineWidth: 0.6)

                guard let last = samples.last else { return }
                let start = last.timestamp - MotionFeed.displaySeconds
                for axis in MotionAxis.allCases {
                    var line = Path()
                    var previous: Double?
                    for sample in samples {
                        let x = plot.minX + (sample.timestamp - start) / MotionFeed.displaySeconds * plot.width
                        let y = plot.midY - kind.value(sample, on: axis) / limit * plot.height / 2
                        let point = CGPoint(x: x, y: y)
                        if let previous, sample.timestamp - previous <= 0.2 {
                            line.addLine(to: point)
                        } else {
                            line.move(to: point)
                        }
                        previous = sample.timestamp
                    }
                    context.stroke(line, with: .color(axis.color), style: axis.stroke)
                }
            }
            if !samples.isEmpty {
                Text(String(format: "±%.2f", limit))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 81)
        .accessibilityHidden(true)
    }
}
