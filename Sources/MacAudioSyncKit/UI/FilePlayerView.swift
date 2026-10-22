import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FilePlayerView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TransportView(state: model.filePlayer)
            PlaylistView(state: model.filePlayer)
            if let error = model.filePlayer.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

// MARK: - Transport

struct TransportView: View {
    @EnvironmentObject private var model: AppModel
    let state: FilePlayerState

    @State private var isScrubbing = false
    @State private var scrubSec = 0.0
    /// Shown after a seek until the timeline catches up (the seek is heard ~250 ms later).
    @State private var pendingSeekSec: Double?
    @State private var seekGeneration = 0
    /// Bumped whenever a debounced keyboard/accessibility seek must be dropped.
    @State private var scrubToken = 0

    private var currentItem: PlaylistItem? {
        state.currentIndex.flatMap { state.items.indices.contains($0) ? state.items[$0] : nil }
    }

    private var duration: Double { state.durationSec ?? currentItem?.durationSec ?? 0 }

    private var shownPosition: Double {
        min(isScrubbing ? scrubSec : (pendingSeekSec ?? state.positionSec), max(duration, 0))
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentItem?.title ?? (state.items.isEmpty ? "No music added" : "Not playing"))
                        .font(.headline)
                        .lineLimit(1)
                    Text(currentItem?.artist ?? (state.items.isEmpty ? "Add files or drop them below" : " "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                transportButtons
            }

            HStack(spacing: 8) {
                Text(Fmt.clock(shownPosition))
                    .frame(width: 52, alignment: .trailing)
                Slider(value: Binding(get: { shownPosition }, set: { scrub(to: $0) }),
                       in: 0...max(duration, 0.1),
                       onEditingChanged: editingChanged)
                    .disabled(duration <= 0)
                    .controlSize(.small)
                Text(duration > 0 ? "-" + Fmt.clock(max(duration - shownPosition, 0)) : "--:--")
                    .frame(width: 52, alignment: .leading)
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    private var transportButtons: some View {
        HStack(spacing: 14) {
            Button { model.previous() } label: {
                Image(systemName: "backward.fill")
            }
            .help("Previous")
            Button { model.togglePlayPause() } label: {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24))
                    .frame(width: 30)
            }
            .help(state.isPlaying ? "Pause" : "Play")
            Button { model.next() } label: {
                Image(systemName: "forward.fill")
            }
            .help("Next")
        }
        .font(.title3)
        .buttonStyle(.borderless)
        .disabled(state.items.isEmpty)
    }

    private func editingChanged(_ editing: Bool) {
        scrubToken += 1
        if editing {
            if pendingSeekSec == nil { scrubSec = shownPosition }
            isScrubbing = true
        } else {
            isScrubbing = false
            commitSeek(scrubSec)
        }
    }

    private func scrub(to seconds: Double) {
        scrubSec = seconds
        guard !isScrubbing else { return }
        // Keyboard / accessibility adjustments arrive without an editing session. Debounce them
        // so a value that arrives just before onEditingChanged(true) doesn't seek on its own.
        pendingSeekSec = seconds
        scrubToken += 1
        let token = scrubToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            if scrubToken == token && !isScrubbing { commitSeek(scrubSec) }
        }
    }

    private func commitSeek(_ seconds: Double) {
        model.seek(toSec: seconds)
        pendingSeekSec = seconds
        seekGeneration += 1
        let generation = seekGeneration
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            if seekGeneration == generation { pendingSeekSec = nil }
        }
    }
}

// MARK: - Playlist

struct PlaylistView: View {
    @EnvironmentObject private var model: AppModel
    let state: FilePlayerState

    @State private var selection = Set<PlaylistItem.ID>()
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            List(selection: $selection) {
                ForEach(Array(state.items.enumerated()), id: \.element.id) { index, item in
                    PlaylistRow(index: index, item: item, isCurrent: index == state.currentIndex,
                                isPlaying: state.isPlaying)
                }
                .onMove { model.moveFiles(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered)
            .frame(height: 220)
            .contextMenu(forSelectionType: PlaylistItem.ID.self) { ids in
                if let first = firstSelected(in: ids) {
                    Button("Play") { model.play(itemID: first) }
                }
                Button("Remove from Playlist") { remove(ids) }
            } primaryAction: { ids in
                if let first = firstSelected(in: ids) { model.play(itemID: first) }
            }
            .onDeleteCommand { remove(selection) }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: drop)
            .overlay {
                if state.items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.title)
                        Text("Drop music files or folders here")
                    }
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }

            HStack(spacing: 8) {
                Button {
                    presentOpenPanel()
                } label: {
                    Label("Add Music…", systemImage: "plus")
                }
                Button {
                    remove(selection)
                } label: {
                    Label("Remove", systemImage: "minus")
                }
                .disabled(selection.isEmpty)
                .help("Remove the selected tracks (⌫)")
                Spacer()
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var summary: String {
        let count = state.items.count
        guard count > 0 else { return "" }
        let total = state.items.compactMap(\.durationSec).reduce(0, +)
        let tracks = count == 1 ? "1 track" : "\(count) tracks"
        return total > 0 ? "\(tracks) · \(Fmt.clock(total))" : tracks
    }

    /// The first selected item in playlist order.
    private func firstSelected(in ids: Set<PlaylistItem.ID>) -> PlaylistItem.ID? {
        state.items.first { ids.contains($0.id) }?.id
    }

    private func remove(_ ids: Set<PlaylistItem.ID>) {
        model.removeFiles(ids)
        selection.subtract(ids)
    }

    private func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Add Music"
        panel.prompt = "Add"
        panel.message = "Choose audio files or folders of music."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK {
            model.addFiles(panel.urls)
        }
    }

    /// Loads every dropped file URL, then adds them in drop order.
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let collector = DropCollector(count: fileProviders.count)
        let group = DispatchGroup()
        for (index, provider) in fileProviders.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                collector.set(url, at: index)
                group.leave()
            }
        }
        let model = self.model
        group.notify(queue: .main) {
            let urls = collector.urls
            Task { @MainActor in model.addFiles(urls) }
        }
        return true
    }
}

/// Thread-safe slots for URLs that NSItemProvider delivers on arbitrary queues.
private final class DropCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [URL?]

    init(count: Int) { slots = Array(repeating: nil, count: count) }

    func set(_ url: URL?, at index: Int) {
        lock.lock()
        slots[index] = url
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return slots.compactMap { $0 }
    }
}

struct PlaylistRow: View {
    let index: Int
    let item: PlaylistItem
    let isCurrent: Bool
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if isCurrent {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .foregroundStyle(.tint)
                } else {
                    Text("\(index + 1)")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .monospacedDigit()
            .frame(width: 24, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                if let artist = item.artist, !artist.isEmpty {
                    Text(artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let duration = item.durationSec {
                Text(Fmt.clock(duration))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}
