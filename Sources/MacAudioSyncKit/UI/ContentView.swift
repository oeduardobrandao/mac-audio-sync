import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let message = model.lastError {
                    ErrorBanner(message: message) { model.dismissError() }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                HeaderView()
                switch model.role {
                case .host: HostView()
                case .speaker: SpeakerView()
                }
                OutputSection()
                IdentityFooter()
            }
            .padding(20)
            .animation(.default, value: model.lastError)
        }
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .keyboardShortcut(.cancelAction)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)))
    }
}

/// This Mac's key fingerprint, once it has been loaded (hosting or connecting loads it): what the
/// other Mac shows next to this one ("Host key" on a Speaker, the Allowed Macs list on a Host).
struct IdentityFooter: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let key = model.shortIdentityFingerprint {
            Text("This Mac's key: \(key)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(Self.help(for: model.role))
        }
    }

    /// What the key is good for in this role.
    static func help(for role: AppRole) -> String {
        switch role {
        case .host: return "Speakers show this as “Host key”; compare it if in doubt."
        case .speaker: return "Hosts recognise this Mac by its key, not its name."
        }
    }
}

struct HeaderView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "hifispeaker.2.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mac Audio Sync")
                        .font(.title2.weight(.semibold))
                    StatusLine(summary: StatusSummary(model: model))
                }
            }
            Picker("Role", selection: $model.role) {
                Text("Host").tag(AppRole.host)
                Text("Speaker").tag(AppRole.speaker)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(model.role == .host ? "Play music from this Mac on every connected Mac."
                                     : "Play what another Mac is hosting.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

struct StatusLine: View {
    let summary: StatusSummary

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(summary.health.color)
                .frame(width: 8, height: 8)
            Text(summary.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// One-line description of what this Mac is doing, for the header.
struct StatusSummary: Equatable {
    let text: String
    let health: Health

    init(text: String, health: Health) {
        self.text = text
        self.health = health
    }

    @MainActor
    init(model: AppModel) {
        switch model.role {
        case .host:
            let speakers = model.speakers.map {
                SpeakerHealth(status: $0.status, recentDropouts: model.speakersWithDropouts.contains($0.id),
                              hostProducing: model.isProducingAudio)
            }
            self.init(hosting: model.isHosting, stopping: model.isStopping, speakers: speakers)
        case .speaker:
            let status = model.speakerStatus
            self.init(speaker: status, hostName: status.hostName ?? model.connectedHost?.name ?? "host",
                      connectionRequested: model.connectedHost != nil, declinedBy: model.declinedBy,
                      hasDropouts: model.speakerHasDropouts)
        }
    }

    /// Host role. "in sync" only when every Speaker that should be playing is playing in sync.
    init(hosting: Bool, stopping: Bool, speakers: [SpeakerHealth]) {
        guard hosting else {
            self.init(text: stopping ? "Stopping…" : "Not hosting", health: .idle)
            return
        }
        var parts = ["Hosting", speakers.count == 1 ? "1 speaker" : "\(speakers.count) speakers"]
        var health = Health.good
        func count(_ match: (SpeakerHealth) -> Bool) -> Int { speakers.filter(match).count }
        let silent = count { $0 == .noAudio }
        let unsynced = count { $0 == .connecting || $0 == .syncingClock }
        let waiting = count { $0 == .waitingForAudio }
        let shaky = count { $0 == .dropouts || $0 == .lowBuffer }
        let errors = speakers.compactMap { speaker -> Double? in
            if case .playing(let error) = speaker { return error }
            return nil
        }
        if speakers.isEmpty {
            // Nothing to report yet.
        } else if silent > 0 {
            parts.append("\(silent) without audio")
            health = .bad
        } else if unsynced > 0 {
            parts.append("syncing…")
            health = .warning
        } else if waiting > 0 {
            parts.append("\(waiting) waiting for audio")
            health = .warning
        } else if shaky > 0 {
            parts.append("\(shaky) with dropouts")
            health = .warning
        } else if let worst = errors.max() {
            health = Health(syncErrorMs: worst)
            parts.append(health == .good ? "in sync" : "±" + Fmt.ms(worst, digits: 1))
        } else {
            parts.append("ready")
        }
        self.init(text: parts.joined(separator: " · "), health: health)
    }

    /// Speaker role. `hasDropouts`: this Mac's playback underran in the last few seconds.
    init(speaker status: SpeakerStatus, hostName: String, connectionRequested: Bool, declinedBy: String?,
         hasDropouts: Bool) {
        if let declinedBy {
            self.init(text: "\(declinedBy) didn't accept this Mac", health: .bad)
            return
        }
        if status.awaitingApproval {
            // The code first: the Host's name comes from the network (a Bonjour name, cleaned but
            // up to 63 bytes of anyone's choosing), and this one line is cut at its end.
            let text = status.pairingCode.map { "Code \($0) · waiting for \(hostName) to accept this Mac…" }
                ?? "Waiting for \(hostName) to accept this Mac…"
            self.init(text: text, health: .warning)
            return
        }
        switch status.connection {
        case .idle:
            self.init(text: connectionRequested ? "Connecting to \(hostName)…" : "Not connected",
                      health: connectionRequested ? .warning : .idle)
        case .connecting:
            self.init(text: "Connecting to \(hostName)…", health: .warning)
        case .connected:
            // Audio is scheduled right now (a segment covers this instant) on a playing Host.
            let expectingAudio = status.nowPlaying.map { $0.isPlaying && $0.positionSec != nil } ?? false
            if !status.clockSynced {
                self.init(text: "Connected to \(hostName) · syncing clock…", health: .warning)
            } else if status.render.playing {
                let error = abs(status.render.errorMs)
                if hasDropouts {
                    self.init(text: "Connected to \(hostName) · dropouts", health: .warning)
                } else {
                    self.init(text: "Connected to \(hostName) · ±" + Fmt.ms(error, digits: error < 1 ? 2 : 1),
                              health: Health(syncErrorMs: error))
                }
            } else if hasDropouts {
                self.init(text: "Connected to \(hostName) · no audio (buffering)", health: .bad)
            } else if expectingAudio {
                self.init(text: "Connected to \(hostName) · starting…", health: .warning)
            } else {
                self.init(text: "Connected to \(hostName) · ready", health: .idle)
            }
        case .failed(let reason):
            self.init(text: status.stoppedRetrying ? reason : "Connection lost: \(reason) · retrying", health: .bad)
        }
    }

    enum Health: Equatable {
        case idle, good, warning, bad

        init(syncErrorMs: Double) {
            self = syncErrorMs < 1 ? .good : syncErrorMs < 5 ? .warning : .bad
        }

        var color: Color {
            switch self {
            case .idle: return .secondary
            case .good: return .green
            case .warning: return .yellow
            case .bad: return .red
            }
        }
    }
}
