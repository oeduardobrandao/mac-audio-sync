import SwiftUI

struct HostView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        Button {
                            model.toggleHosting()
                        } label: {
                            Label(hostButtonTitle,
                                  systemImage: model.isHosting ? "stop.fill" : "dot.radiowaves.left.and.right")
                                .frame(minWidth: 120)
                        }
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                        .tint(model.isHosting ? .red : .accentColor)
                        // The previous session is still fading out and saying bye.
                        .disabled(!model.isHosting && model.isStopping)

                        VStack(alignment: .leading, spacing: 2) {
                            if model.isHosting {
                                Text(visibilityText)
                                    .font(.callout)
                                Text(reachabilityText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(activeSourceText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(model.isStopping ? "Stopping…" : "Other Macs can connect once you start hosting.")
                                    .font(.callout)
                            }
                        }
                        Spacer(minLength: 0)
                    }

                    Toggle("Also play on this Mac", isOn: $model.playLocally)

                    ApprovalSettingsView()

                    Picker("Source", selection: $model.selectedSource) {
                        Label("Music Files", systemImage: "music.note.list").tag(SourceKind.files)
                        Label("System Audio", systemImage: "waveform").tag(SourceKind.systemAudio)
                        Label("Sync Test", systemImage: "metronome").tag(SourceKind.clicks)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    switch model.selectedSource {
                    case .systemAudio: SystemAudioView()
                    case .clicks: SyncTestView()
                    default: FilePlayerView()
                    }
                }
                .padding(6)
            } label: {
                Label("Host", systemImage: "music.note.house")
            }

            if !model.pendingSpeakers.isEmpty {
                PendingSpeakersView()
            }

            SpeakersListView()
        }
    }

    private var hostButtonTitle: String {
        if model.isHosting { return "Stop Hosting" }
        return model.isStopping ? "Stopping…" : "Start Hosting"
    }

    private var visibilityText: String {
        if let name = model.advertisedName { return "Visible to other Macs as “\(name)”" }
        return model.discoveryUnavailable ? "Not discoverable by name (Bonjour unavailable): connect by address"
                                          : "Hosting on this Mac"
    }

    private var reachabilityText: String {
        HostReachability.text(port: model.listeningPort, endpoints: model.hostEndpoints)
    }

    private var activeSourceText: String {
        switch model.activeSource {
        case .none: return "No source playing"
        case .files: return "Source: music files"
        case .systemAudio: return model.systemAudioInterrupted ? "Source: system audio (capture interrupted)"
                                                               : "Source: system audio"
        case .clicks: return "Source: sync test clicks"
        }
    }
}

/// How Speakers can reach this Host by address (works without Bonjour too).
enum HostReachability {
    static func text(port: UInt16?, endpoints: [String]) -> String {
        guard port != nil else { return "Opening a network port…" }
        guard let first = endpoints.first else {
            return "No network connection: other Macs can't reach this one."
        }
        let others = endpoints.dropFirst()
        return "Speakers can connect to \(first)" + (others.isEmpty ? "" : " (or \(others.joined(separator: ", ")))")
    }
}

// MARK: - Approval

struct ApprovalSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Ask before new Macs connect", isOn: $model.requireApproval)
            Text(model.requireApproval
                 ? "A Mac that hasn't been allowed before waits until you click Allow."
                 : "Any Mac on this network can connect and play.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !model.approvedSpeakers.isEmpty {
                AllowedMacsView()
            }
        }
    }
}

struct AllowedMacsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var expanded = false

    private struct AllowedMac: Identifiable {
        var id: String
        var name: String
    }

    private var macs: [AllowedMac] {
        model.approvedSpeakers
            .map { AllowedMac(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(macs) { mac in
                    HStack {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(.secondary)
                        Text(mac.name)
                            .lineLimit(1)
                        Spacer()
                        Button("Forget") { model.forgetApprovedSpeaker(id: mac.id) }
                            .help("Ask again the next time this Mac connects")
                    }
                }
                HStack {
                    Text("Forgotten Macs have to be allowed again the next time they connect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget All") { model.forgetAllApprovedSpeakers() }
                }
            }
            .controlSize(.small)
            .padding(.top, 4)
        } label: {
            Text(macs.count == 1 ? "1 Mac is allowed to connect without asking"
                                 : "\(macs.count) Macs are allowed to connect without asking")
                .font(.caption)
        }
    }
}

struct PendingSpeakersView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.pendingSpeakers.enumerated()), id: \.element.id) { index, speaker in
                    if index > 0 { Divider() }
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer")
                            .font(.title2)
                            .foregroundStyle(.orange)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(speaker.name)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text("\(speaker.address) · wants to play this Mac's audio")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        Button("Deny") { model.deny(speaker) }
                        Button("Allow") { model.allow(speaker) }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 6)
                }
            }
        } label: {
            Label("Waiting to Connect", systemImage: "hand.raised")
        }
    }
}

// MARK: - Sources

struct SystemAudioView: View {
    @EnvironmentObject private var model: AppModel

    /// The engine runs the system-audio source (the button stops it).
    private var running: Bool { model.isHosting && model.activeSource == .systemAudio }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Plays what apps send to this Mac's current output — Spotify, Music, browser — on every connected Mac. "
                 + "The original output is muted and replayed in sync.")
                .fixedSize(horizontal: false, vertical: true)

            LabeledContent {
                HStack {
                    Slider(value: $model.liveLatencyMs, in: 100...1000, step: 10)
                    Text("\(Int(model.liveLatencyMs)) ms")
                        .monospacedDigit()
                        .frame(width: 64, alignment: .trailing)
                }
            } label: {
                Text("Latency")
            }
            Text("How far behind the apps the sound plays. Raise it if a speaker on Wi-Fi drops out.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if model.liveLatencyNeedsRestart {
                HStack {
                    Label("The new latency applies the next time capture starts.", systemImage: "info.circle")
                        .font(.callout)
                    Spacer()
                    Button("Restart Capture") { model.restartSystemAudio() }
                }
            }

            HStack {
                Button {
                    model.toggleSource(.systemAudio)
                } label: {
                    Label(running ? "Stop Capture" : "Start Capture",
                          systemImage: running ? "stop.fill" : "record.circle")
                }
                if model.systemAudioCapturing {
                    Label("Capturing", systemImage: "waveform")
                        .foregroundStyle(.green)
                        .font(.callout)
                } else if model.systemAudioInterrupted {
                    Label("Capture interrupted", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                        .help(model.systemAudioStopReason ?? "Nothing is being captured right now.")
                    Button("Restart Capture") { model.restartSystemAudio() }
                }
            }
            if model.systemAudioInterrupted {
                Text("Nothing is being captured, so the other Macs are silent. It resumes by itself when the "
                     + "output device changes, or restart it now.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Label {
                Text(model.systemAudioSupported
                     ? "The first time, macOS asks to allow “System Audio Recording” "
                        + "(System Settings › Privacy & Security). Requires macOS 14.2 or later."
                     : "System audio needs macOS 14.2 or later. Use Music Files on this Mac.")
            } icon: {
                Image(systemName: model.systemAudioSupported ? "lock.shield" : "exclamationmark.triangle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .disabled(!model.systemAudioSupported)
    }
}

struct SyncTestView: View {
    @EnvironmentObject private var model: AppModel

    private var playing: Bool { model.isHosting && model.activeSource == .clicks }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Calibrate by ear: every Mac plays a click twice a second. Stand between the Macs and, on each "
                 + "Speaker, adjust Trim in its Output section until the clicks sound like one.")
                .fixedSize(horizontal: false, vertical: true)
            Text("A Mac whose click comes first needs a positive trim (plays later); one that lags needs a negative trim.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button {
                    model.toggleSource(.clicks)
                } label: {
                    Label(playing ? "Stop Clicks" : "Play Clicks", systemImage: playing ? "stop.fill" : "metronome")
                }
                if playing {
                    Label("Clicking", systemImage: "waveform")
                        .foregroundStyle(.green)
                        .font(.callout)
                }
            }
        }
    }
}

// MARK: - Speakers

struct SpeakersListView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                if model.speakers.isEmpty {
                    Text(emptyText)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                } else {
                    ForEach(Array(model.speakers.enumerated()), id: \.element.id) { index, speaker in
                        if index > 0 { Divider() }
                        SpeakerRow(speaker: speaker,
                                   health: SpeakerHealth(status: speaker.status,
                                                         recentDropouts: model.speakersWithDropouts.contains(speaker.id),
                                                         hostProducing: model.isProducingAudio))
                            .padding(.vertical, 8)
                            .padding(.horizontal, 6)
                    }
                }
            }
        } label: {
            Label(model.speakers.isEmpty ? "Speakers" : "Speakers (\(model.speakers.count))", systemImage: "hifispeaker.2")
        }
    }

    private var emptyText: String {
        guard model.isHosting else { return "Start hosting to let other Macs connect." }
        var text = "No speakers yet. On another Mac, open Mac Audio Sync and choose Speaker"
        if let name = model.advertisedName {
            text += ", then connect to “\(name)”"
            if let endpoint = model.hostEndpoints.first { text += " (or enter \(endpoint))" }
        } else if let endpoint = model.hostEndpoints.first {
            text += ", then enter \(endpoint)"
        }
        return text + "."
    }
}

struct SpeakerRow: View {
    let speaker: ConnectedSpeaker
    let health: SpeakerHealth

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "laptopcomputer")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(speaker.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    SyncBadge(health: health)
                    Spacer(minLength: 0)
                }
                Text(speaker.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let status = speaker.status {
                    Text(details(status))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func details(_ s: StatusMsg) -> String {
        var parts = [
            "RTT " + Fmt.ms(s.clockRttMs, digits: 1),
            "Buffer \(Int(s.bufferedMs.rounded())) ms",
            ChannelLabels.name(s.channelMode),
        ]
        if s.trimMs != 0 { parts.append("Trim " + Fmt.ms(s.trimMs, signed: true, digits: 1)) }
        parts.append(s.underruns == 1 ? "1 underrun" : "\(s.underruns) underruns")
        return parts.joined(separator: " · ")
    }
}

/// What the Host knows about one Speaker, for its badge and the header. Never green unless the
/// Speaker is really playing in sync: a starved Speaker reports playing = false and error 0, so
/// "not playing" is told apart by the underrun counter and by whether the Host is producing.
enum SpeakerHealth: Equatable {
    case connecting
    case syncingClock
    /// Clock synced, nothing to play right now.
    case ready
    /// The Host is producing audio but this Speaker isn't playing it (yet).
    case waitingForAudio
    /// Not playing while its underrun count keeps rising: starved.
    case noAudio
    /// Playing, but it underran in the last few seconds.
    case dropouts
    /// Playing with almost nothing buffered.
    case lowBuffer
    case playing(errorMs: Double)

    static let lowBufferMs: Double = 20

    init(status: StatusMsg?, recentDropouts: Bool, hostProducing: Bool) {
        guard let s = status else { self = .connecting; return }
        guard s.clockSynced else { self = .syncingClock; return }
        guard s.playing else {
            self = recentDropouts ? .noAudio : hostProducing ? .waitingForAudio : .ready
            return
        }
        if recentDropouts {
            self = .dropouts
        } else if s.bufferedMs < Self.lowBufferMs {
            self = .lowBuffer
        } else {
            self = .playing(errorMs: abs(s.syncErrorMs))
        }
    }

    var badge: (text: String, level: StatusSummary.Health) {
        switch self {
        case .connecting: return ("Connecting…", .idle)
        case .syncingClock: return ("Syncing clock…", .idle)
        case .ready: return ("Ready", .idle)
        case .waitingForAudio: return ("Waiting for audio", .warning)
        case .noAudio: return ("No audio", .bad)
        case .dropouts: return ("Dropouts", .warning)
        case .lowBuffer: return ("Low buffer", .warning)
        case .playing(let error):
            if error < 1 { return ("In sync", .good) }
            return ("±" + Fmt.ms(error, digits: 1), StatusSummary.Health(syncErrorMs: error))
        }
    }
}

/// Green "In sync" (< 1 ms), yellow (< 5 ms or degraded), red (off or starved); grey otherwise.
struct SyncBadge: View {
    let health: SpeakerHealth

    var body: some View {
        let (text, level) = health.badge
        HStack(spacing: 4) {
            Circle()
                .fill(level.color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(level.color.opacity(0.15)))
    }
}

enum ChannelLabels {
    static func name(_ mode: ChannelMode) -> String {
        mode == .swapped ? "Swap" : mode.label
    }
}
