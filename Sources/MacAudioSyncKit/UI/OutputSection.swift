import SwiftUI

struct OutputSection: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                deviceRow

                VStack(alignment: .leading, spacing: 4) {
                    Picker("Channels", selection: $model.channelMode) {
                        ForEach(ChannelMode.allCases, id: \.self) { mode in
                            Text(ChannelLabels.name(mode)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Put one Mac on Left and the other on Right for a stereo pair.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Volume") {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill")
                            .foregroundStyle(.secondary)
                        Slider(value: $model.volume, in: 0...1)
                        Image(systemName: "speaker.wave.3.fill")
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Trim") {
                        HStack(spacing: 8) {
                            Button { model.nudgeTrim(by: -1) } label: { Image(systemName: "minus") }
                                .help("1 ms earlier")
                            Slider(value: $model.trimMs, in: -100...100, step: 0.5)
                            Button { model.nudgeTrim(by: 1) } label: { Image(systemName: "plus") }
                                .help("1 ms later")
                            Text(Fmt.ms(model.trimMs, signed: model.trimMs != 0, digits: model.trimMs == model.trimMs.rounded() ? 0 : 1))
                                .monospacedDigit()
                                .frame(width: 70, alignment: .trailing)
                        }
                        .controlSize(.small)
                    }
                    Text(trimHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Toggle("Mute this Mac", isOn: $model.muted)
                    Spacer()
                    if model.trimMs != 0 {
                        Button("Reset Trim") { model.trimMs = 0 }
                            .controlSize(.small)
                    }
                }
            }
            .padding(6)
        } label: {
            Label("Output", systemImage: "speaker.wave.2")
        }
    }

    private var deviceRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: model.outputRunning ? "hifispeaker.fill" : "speaker.slash")
                .font(.title3)
                .foregroundStyle(model.outputRunning ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.deviceName)
                    .lineLimit(1)
                Text(model.outputRunning ? "Output latency " + Fmt.ms(model.latencyMs, digits: 1) : "Output not running")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 8)
            if model.outputRunning {
                VStack(spacing: 4) {
                    LevelMeter(level: model.meterLeft)
                    LevelMeter(level: model.meterRight)
                }
                .frame(width: 140)
                .help("Output level (left, right)")
            } else {
                Button("Retry") { model.startOutput() }
            }
        }
    }

    private var trimHint: String {
        let t = model.trimMs
        if t > 0 { return "\(Fmt.ms(t, signed: true, digits: t == t.rounded() ? 0 : 1)) = this Mac plays later" }
        if t < 0 { return "\(Fmt.ms(t, signed: true, digits: t == t.rounded() ? 0 : 1)) = this Mac plays earlier" }
        return "Fine-tune by ear with Sync Test: positive = this Mac plays later."
    }
}

/// Thin horizontal peak meter on a -60...0 dBFS scale.
struct LevelMeter: View {
    let level: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(color)
                    .frame(width: geometry.size.width * Self.fraction(level))
            }
        }
        .frame(height: 4)
        .animation(.linear(duration: 0.1), value: level)
    }

    private var color: Color {
        level >= 0.89 ? .red : level >= 0.5 ? .yellow : .green // -1 dBFS, -6 dBFS
    }

    static func fraction(_ peak: Double) -> Double {
        guard peak > 0, peak.isFinite else { return 0 }
        return min(1, max(0, (20 * log10(peak) + 60) / 60))
    }
}
