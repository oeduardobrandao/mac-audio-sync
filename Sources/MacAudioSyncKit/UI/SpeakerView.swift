import SwiftUI

struct SpeakerView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HostPickerView()
            SpeakerStatusView()
        }
    }
}

// MARK: - Choosing a host

struct HostPickerView: View {
    @EnvironmentObject private var model: AppModel

    private var isActive: Bool { model.connectedHost != nil }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if model.discoveredHosts.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Looking for Macs that are hosting…")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(Array(model.discoveredHosts.enumerated()), id: \.element.id) { index, host in
                        if index > 0 { Divider() }
                        hostRow(host)
                    }
                }

                ApprovalNotice()

                Divider()

                HStack(spacing: 8) {
                    TextField("Address", text: $model.manualAddress,
                              prompt: Text("IP address or name, e.g. 192.168.1.20"))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.connectManually() }
                        .labelsHidden()
                    Button("Connect") { model.connectManually() }
                        .disabled(model.manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text("If the Host doesn't appear above (for example on a network that blocks Bonjour), "
                     + "type the address it shows under Stop Hosting, e.g. 192.168.1.20:52740.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if isActive {
                    HStack {
                        Spacer()
                        Button(role: .destructive) {
                            model.disconnect()
                        } label: {
                            Label("Disconnect", systemImage: "xmark.circle")
                        }
                    }
                }
            }
            .padding(6)
        } label: {
            Label("Hosts on This Network", systemImage: "network")
        }
    }

    @ViewBuilder
    private func hostRow(_ host: DiscoveredHost) -> some View {
        let isThis = model.connectedHost?.id == host.id
        HStack(spacing: 10) {
            Image(systemName: "laptopcomputer")
                .font(.title3)
                .foregroundStyle(isThis ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 26)
            Text(host.name)
                .fontWeight(isThis ? .semibold : .regular)
                .lineLimit(1)
            Spacer()
            if isThis {
                Text(connectionLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Button("Connect") { model.connect(to: host) }
            }
        }
        .padding(.vertical, 2)
    }

    private var connectionLabel: String {
        if model.speakerStatus.awaitingApproval { return "Waiting for approval…" }
        switch model.speakerStatus.connection {
        case .connected: return "Connected"
        case .failed: return "Reconnecting…"
        case .connecting, .idle: return "Connecting…"
        }
    }
}

/// "Waiting for <host> to accept this Mac…" with the pairing code while the Host decides; a clear
/// message if it declined.
struct ApprovalNotice: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let host = model.declinedBy {
            notice(icon: "hand.raised.fill", color: .red,
                   title: "“\(host)” didn't accept this Mac.",
                   detail: "Connect again, then ask whoever is at that Mac to click Allow, but only if both "
                       + "Macs show the same new code.")
        } else if model.speakerStatus.awaitingApproval {
            let host = model.speakerStatus.hostName ?? model.connectedHost?.name ?? "the Host"
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Waiting for “\(host)” to accept this Mac…")
                        .fontWeight(.medium)
                    if let code = model.speakerStatus.pairingCode {
                        PairingCodeText(code: code)
                            .padding(.vertical, 2)
                        Text("Check that the Host shows the same code next to this Mac's name, then click Allow "
                             + "there. If the codes differ, don't.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("On that Mac, click Allow under “Waiting to Connect”.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func notice(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Status

struct SpeakerStatusView: View {
    @EnvironmentObject private var model: AppModel

    private var status: SpeakerStatus { model.speakerStatus }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(rows, id: \.title) { row in
                        GridRow {
                            Text(row.title)
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                            Text(row.value)
                                .textSelection(.enabled)
                        }
                    }
                }
                .font(.callout)
                .monospacedDigit()

                if let nowPlaying = status.nowPlaying {
                    Divider()
                    NowPlayingCard(display: nowPlaying)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Status", systemImage: "waveform.path.ecg")
        }
    }

    private var rows: [(title: String, value: String)] {
        [
            ("Connection", connectionText),
            ("Host", status.hostName ?? model.connectedHost?.name ?? "—"),
            // Proven by the handshake: the Host shows the same under “This Mac's key”.
            ("Host key", status.hostFingerprint.map(KeyFingerprint.short) ?? "—"),
            ("Clock", clockText),
            ("Clock offset", status.clockOffsetMs.map { Fmt.ms($0, signed: true, digits: 3) } ?? "—"),
            ("Round trip", status.clockRttMs.map { Fmt.ms($0) } ?? "—"),
            ("Jitter", status.clockJitterMs.map { Fmt.ms($0, digits: 3) } ?? "—"),
            ("Clock skew", status.clockSkewPpm.map { String(format: "%+.2f ppm", $0) } ?? "—"),
            ("Sync error", status.render.playing ? Fmt.ms(status.render.errorMs, signed: true, digits: 3) : "—"),
            ("Buffer", "\(Int(status.bufferedMs.rounded())) ms"),
            ("Underruns", "\(status.render.underruns)"),
        ]
    }

    private var connectionText: String {
        if status.awaitingApproval { return "Waiting for the Host to accept this Mac" }
        switch status.connection {
        case .idle: return model.connectedHost == nil ? "Not connected" : "Connecting…"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed(let reason): return status.stoppedRetrying ? reason : "Lost (\(reason)), retrying…"
        }
    }

    private var clockText: String {
        guard status.connection == .connected, !status.awaitingApproval else { return "—" }
        return status.clockSynced ? "Synchronized" : "Synchronizing…"
    }
}

struct NowPlayingCard: View {
    let display: NowPlayingDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: display.isPlaying ? "play.circle.fill" : "pause.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(display.title.isEmpty ? "Unknown" : display.title)
                        .font(.headline)
                        .lineLimit(1)
                    if let artist = display.artist, !artist.isEmpty {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            if let position = display.positionSec, let duration = display.durationSec, duration > 0 {
                ProgressView(value: min(max(position, 0), duration), total: duration)
                HStack {
                    Text(Fmt.clock(position))
                    Spacer()
                    Text("-" + Fmt.clock(max(duration - position, 0)))
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
    }
}
