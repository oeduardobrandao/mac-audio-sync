import AppKit
import Combine
import Darwin
import Foundation
import Network

public enum AppRole: String, CaseIterable, Identifiable, Sendable {
    /// Plays music from this Mac (and on it, unless disabled).
    case host
    /// Plays what another Mac is hosting.
    case speaker

    public var id: String { rawValue }
}

/// The Host a Speaker connected (or is connecting) to.
public struct ConnectedHostInfo: Equatable, Sendable {
    /// DiscoveredHost.id for Bonjour hosts, nil for manual addresses.
    public var id: String?
    public var name: String
}

/// The operation an error message came from: a later success of the same operation clears it.
enum ErrorContext: Equatable {
    case output
    case hosting
    case source
    case connection
}

/// App state for the window: owns the output, the sources, and the role-specific session.
/// Every engine callback is funnelled onto the main actor.
@MainActor
public final class AppModel: ObservableObject {
    private enum Keys {
        static let role = "role"
        static let source = "selectedSource"
        static let playLocally = "playLocally"
        static let liveLatencyMs = "liveLatencyMs"
        static let manualAddress = "manualAddress"
        static let channelMode = "channelMode"
        static let volume = "volume"
        static let trimMs = "trimMs"
        static let muted = "muted"
        static let requireApproval = "requireApproval"
        static let approvedSpeakers = "approvedSpeakers"
    }

    /// The model driving the app's window (for the app delegate's quit handling).
    static weak var current: AppModel?

    // MARK: Role

    @Published public var role: AppRole {
        didSet {
            guard role != oldValue else { return }
            defaults.set(role.rawValue, forKey: Keys.role)
            leave(oldValue)
            enter(role)
        }
    }

    /// True while a stopped Host or Speaker session is still winding down (fading out, saying bye)
    /// off the main thread. Starting again waits for it.
    @Published public private(set) var isStopping = false

    // MARK: Host state

    @Published public private(set) var isHosting = false
    /// The source shown in the picker (.files, .systemAudio or .clicks).
    @Published public var selectedSource: SourceKind {
        didSet {
            if selectedSource == .none { selectedSource = oldValue; return }
            guard selectedSource != oldValue else { return }
            defaults.set(selectedSource.rawValue, forKey: Keys.source)
            if isHosting { activate(selectedSource) }
        }
    }
    /// The source the HostEngine is actually running (.none while idle or after a failure).
    @Published public private(set) var activeSource: SourceKind = .none
    @Published public private(set) var filePlayer = FilePlayerState()
    @Published public private(set) var speakers: [ConnectedSpeaker] = []
    /// IDs of connected Speakers whose underrun count went up in the last few seconds.
    @Published public private(set) var speakersWithDropouts: Set<String> = []
    /// "Also play on this Mac". Only HostEngine acts on it (it suppresses local playback without
    /// touching the user's Mute).
    @Published public var playLocally: Bool {
        didSet {
            defaults.set(playLocally, forKey: Keys.playLocally)
            hostEngine?.playLocally = playLocally
        }
    }
    /// System-audio latency; applies the next time capture starts.
    @Published public var liveLatencyMs: Double {
        didSet {
            defaults.set(liveLatencyMs, forKey: Keys.liveLatencyMs)
            systemAudioSource.latencyMs = liveLatencyMs
            if requestedSource == .systemAudio { liveLatencyNeedsRestart = liveLatencyMs != activeLiveLatencyMs }
        }
    }
    /// True while the running capture uses an older latency than `liveLatencyMs`.
    @Published public private(set) var liveLatencyNeedsRestart = false
    /// True while system-audio capture is really running (the tap is set up).
    @Published public private(set) var systemAudioCapturing = false
    /// Why system-audio capture stopped by itself; cleared once it captures again.
    @Published public private(set) var systemAudioStopReason: String?
    /// The engine still runs the system-audio source but its capture died (it recovers by itself
    /// when the default output changes, or with Restart Capture).
    public var systemAudioInterrupted: Bool {
        isHosting && activeSource == .systemAudio && !systemAudioCapturing
    }
    @Published public private(set) var lastError: String?

    // MARK: Host reachability

    /// The TCP port Speakers connect to (nil until the listener is ready).
    @Published public private(set) var listeningPort: UInt16?
    /// The Bonjour name actually registered; nil until registered or when advertising failed.
    @Published public private(set) var advertisedName: String?
    /// This Mac's LAN IPv4 addresses.
    @Published public private(set) var localAddresses: [String] = []
    /// Listening for a while but no Bonjour name registered (e.g. local network access denied):
    /// Speakers must connect by address.
    @Published public private(set) var discoveryUnavailable = false

    // MARK: Approval

    /// "Ask before new Macs connect".
    @Published public var requireApproval: Bool {
        didSet {
            defaults.set(requireApproval, forKey: Keys.requireApproval)
            hostEngine?.requiresApproval = requireApproval
        }
    }
    /// Speakers waiting for Allow / Deny.
    @Published public private(set) var pendingSpeakers: [PendingSpeaker] = []
    /// Macs that connect without asking: device ID → last known name.
    @Published public private(set) var approvedSpeakers: [String: String]

    // MARK: Speaker state

    @Published public private(set) var discoveredHosts: [DiscoveredHost] = []
    @Published public var manualAddress: String {
        didSet { defaults.set(manualAddress, forKey: Keys.manualAddress) }
    }
    @Published public private(set) var speakerStatus = SpeakerStatus()
    @Published public private(set) var connectedHost: ConnectedHostInfo?
    /// The Host that declined this Mac; shown until the next connection attempt.
    @Published public private(set) var declinedBy: String?
    /// This Mac's playback underran in the last few seconds (Speaker role).
    @Published public private(set) var speakerHasDropouts = false

    // MARK: Output state

    @Published public var channelMode: ChannelMode {
        didSet {
            defaults.set(channelMode.rawValue, forKey: Keys.channelMode)
            output.channelMode = channelMode
        }
    }
    /// Linear 0...1.
    @Published public var volume: Float {
        didSet {
            defaults.set(volume, forKey: Keys.volume)
            output.volume = volume
        }
    }
    /// Calibration trim, -100...100 ms; positive = this Mac plays later.
    @Published public var trimMs: Double {
        didSet {
            let clamped = min(max(trimMs, -100), 100)
            if clamped != trimMs { trimMs = clamped } // does not re-run didSet
            defaults.set(trimMs, forKey: Keys.trimMs)
            output.trimMs = trimMs
        }
    }
    /// The user's Mute. The only thing that drives `output.muted`.
    @Published public var muted: Bool {
        didSet {
            defaults.set(muted, forKey: Keys.muted)
            output.muted = muted
        }
    }
    @Published public private(set) var outputRunning = false
    @Published public private(set) var deviceName = "—"
    @Published public private(set) var latencyMs: Double = 0
    @Published public private(set) var renderStats = RenderStats()
    /// Peak meters, linear 0...1+ (the renderer's decaying peak-hold).
    @Published public private(set) var meterLeft: Double = 0
    @Published public private(set) var meterRight: Double = 0

    public var systemAudioSupported: Bool { SystemAudioSource.isSupported }
    /// The name other Macs see when this one hosts (before any Bonjour conflict rename).
    public var serviceName: String { hostServiceName }

    /// "192.168.1.20:52740" for every LAN address, once the Host is listening.
    public var hostEndpoints: [String] {
        guard let port = listeningPort else { return [] }
        return LocalAddresses.endpoints(addresses: localAddresses, port: port)
    }

    /// The Host is producing audio that Speakers should be playing right now.
    public var isProducingAudio: Bool {
        switch activeSource {
        case .none: return false
        case .files: return filePlayer.isPlaying
        case .clicks: return true
        case .systemAudio: return systemAudioCapturing
        }
    }

    // MARK: Owned objects

    private let defaults: UserDefaults
    let output: OutputEngine
    private let hostTCPPort: UInt16
    private let hostServiceName: String
    /// Tests turn the Bonjour advertisement off (no mDNS traffic / local-network prompt).
    var advertisesHost = true
    private let fileSource = FileSource()
    private let clickSource = ClickSource()
    let systemAudioSource: SystemAudioSource
    private(set) var hostEngine: HostEngine?
    private var session: SpeakerSession?
    private var browser: HostBrowser?
    /// What we last asked the engine to run; reconciled with the engine after activation.
    private var requestedSource: SourceKind = .none
    /// setSource calls whose activation has not been confirmed yet.
    private var pendingActivations = 0
    private var activeLiveLatencyMs: Double = AppConstants.defaultLiveLatencyMs
    private var errorContext: ErrorContext?
    private var hostDropouts = UnderrunTracker()
    private var ownDropouts = UnderrunTracker()
    /// Bumped by every connect/disconnect so a deferred connect from an older click is dropped.
    private var connectGeneration = 0
    private var timer: AnyCancellable?
    private var terminationObserver: AnyCancellable?
    private var tickCount = 0
    private var isShutDown = false
    /// When the listener was seen ready without a registered Bonjour name.
    private var unadvertisedSinceNs: Int64?
    private static let advertiseGraceNs: Int64 = 3_000_000_000

    /// HostEngine.stop() and SpeakerSession.disconnect() run here, one at a time: a graceful stop
    /// lets the last audio fade out (a few hundred ms), which must not stall the UI. Both release
    /// the shared output, so whatever attaches it next waits for them (`whenTeardownsFinished`).
    private let teardownQueue = DispatchQueue(label: "MacAudioSync.AppModel.teardown", qos: .userInitiated)
    private var teardownsInFlight = 0
    private var afterTeardowns: [@MainActor () -> Void] = []

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, outputBackend: .device, hostTCPPort: AppConstants.tcpPort,
                  hostServiceName: DeviceIdentity.name)
        Self.current = self
    }

    /// Tests: a virtual output, an ephemeral host port and a test service name.
    init(defaults: UserDefaults, outputBackend: OutputEngine.Backend, hostTCPPort: UInt16, hostServiceName: String) {
        self.defaults = defaults
        self.output = OutputEngine(backend: outputBackend)
        self.hostTCPPort = hostTCPPort
        self.hostServiceName = hostServiceName
        role = defaults.string(forKey: Keys.role).flatMap(AppRole.init(rawValue:)) ?? .host
        let source = defaults.string(forKey: Keys.source).flatMap(SourceKind.init(rawValue:)) ?? .files
        selectedSource = source == .none ? .files : source
        playLocally = defaults.object(forKey: Keys.playLocally) as? Bool ?? true
        let latency = min(max(defaults.object(forKey: Keys.liveLatencyMs) as? Double ?? AppConstants.defaultLiveLatencyMs,
                              100), 1000)
        liveLatencyMs = latency
        manualAddress = defaults.string(forKey: Keys.manualAddress) ?? ""
        channelMode = (defaults.object(forKey: Keys.channelMode) as? Int).flatMap(ChannelMode.init(rawValue:)) ?? .stereo
        volume = min(max(defaults.object(forKey: Keys.volume) as? Float ?? 1, 0), 1)
        trimMs = min(max(defaults.object(forKey: Keys.trimMs) as? Double ?? 0, -100), 100)
        muted = defaults.object(forKey: Keys.muted) as? Bool ?? false
        requireApproval = defaults.object(forKey: Keys.requireApproval) as? Bool ?? true
        approvedSpeakers = defaults.dictionary(forKey: Keys.approvedSpeakers) as? [String: String] ?? [:]
        systemAudioSource = SystemAudioSource(latencyMs: latency)

        output.channelMode = channelMode
        output.volume = volume
        output.trimMs = trimMs
        output.muted = muted
        output.onDeviceChange = { [weak self] in
            onMain { self?.refreshDevice() }
        }
        fileSource.onStateChange = { [weak self] state in
            onMain { self?.filePlayer = state }
        }
        systemAudioSource.onError = { [weak self] message in
            onMain { self?.systemAudioFailed(message) }
        }
        filePlayer = fileSource.state

        startOutput()
        enter(role)
        timer = Timer.publish(every: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                onMain { self?.tick() }
            }
        // Here rather than in a view: by the time the app terminates the window may be gone.
        terminationObserver = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                onMain { self?.shutdownNow() }
            }
    }

    /// Stops everything: the Host fades out and says bye (or the Speaker disconnects), then the
    /// output stops. `completion` runs on the main actor once done. Idempotent.
    public func shutdown(completion: (@MainActor () -> Void)? = nil) {
        if !isShutDown {
            isShutDown = true
            timer = nil
            leave(role)
        }
        whenTeardownsFinished { [weak self] in
            self?.stopOutput()
            completion?()
        }
    }

    /// True when quitting has to wait for a session to wind down.
    var needsGracefulShutdown: Bool {
        hostEngine != nil || session != nil || teardownsInFlight > 0
    }

    /// Last resort (willTerminate): give a stop still in flight a short, bounded wait.
    private func shutdownNow() {
        terminationObserver = nil
        shutdown()
        if teardownsInFlight > 0 {
            let done = DispatchSemaphore(value: 0)
            teardownQueue.async { done.signal() }
            _ = done.wait(timeout: .now() + 1)
        }
        stopOutput()
    }

    private func stopOutput() {
        if output.isRunning { output.stop() }
        outputRunning = false
    }

    // MARK: Errors

    public func dismissError() {
        lastError = nil
        errorContext = nil
    }

    func report(_ message: String, _ context: ErrorContext) {
        lastError = message
        errorContext = context
    }

    /// The operation that failed earlier now worked: its message is stale.
    private func clearError(_ context: ErrorContext) {
        guard lastError != nil, errorContext == context else { return }
        lastError = nil
        errorContext = nil
    }

    // MARK: Output

    /// Starts (or retries) the audio output.
    public func startOutput() {
        do {
            if !output.isRunning { try output.start() }
            outputRunning = true
            clearError(.output)
        } catch {
            outputRunning = false
            report("Audio output could not start: \(error)", .output)
        }
        refreshDevice()
    }

    public func nudgeTrim(by deltaMs: Double) {
        trimMs = ((trimMs + deltaMs) * 10).rounded() / 10
    }

    private func refreshDevice() {
        deviceName = output.deviceName
        latencyMs = output.outputLatencyMs
        outputRunning = output.isRunning
    }

    private func tick() {
        tickCount += 1
        if outputRunning {
            let stats = output.stats()
            renderStats = stats
            // A decaying peak-hold in the renderer; reading it doesn't reset it.
            meterLeft = stats.peakLeft
            meterRight = stats.peakRight
        } else {
            meterLeft = 0
            meterRight = 0
        }
        let nowNs = HostClock.nowNs()
        if let engine = hostEngine {
            refreshReachability(engine, addresses: tickCount % 4 == 0)
            refreshCaptureState()
            setIfChanged(\.speakersWithDropouts, hostDropouts.recentIncreases(nowNs: nowNs))
        }
        if session != nil {
            setIfChanged(\.speakerHasDropouts, ownDropouts.hasRecentIncrease(id: Self.ownID, nowNs: nowNs))
        }
        if tickCount % 4 == 0 {
            refreshDevice()
            if let engine = hostEngine, pendingActivations == 0 { syncActiveSource(with: engine) }
        }
    }

    /// Assigns only real changes (every @Published assignment invalidates the views).
    private func setIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    // MARK: Teardown sequencing

    /// Runs a blocking stop off the main thread (serially with the others).
    private func runTeardown(_ work: @escaping () -> Void) {
        teardownsInFlight += 1
        isStopping = true
        teardownQueue.async { [weak self] in
            work()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.teardownFinished() }
            }
        }
    }

    private func teardownFinished() {
        teardownsInFlight -= 1
        guard teardownsInFlight == 0 else { return }
        isStopping = false
        // A deferred action may start another teardown; the rest then wait for that one too.
        while teardownsInFlight == 0, !afterTeardowns.isEmpty {
            afterTeardowns.removeFirst()()
        }
    }

    /// Runs `body` now, or once every stop in flight has released the output.
    private func whenTeardownsFinished(_ body: @escaping @MainActor () -> Void) {
        if teardownsInFlight == 0 {
            body()
        } else {
            afterTeardowns.append(body)
        }
    }

    // MARK: Roles

    private func enter(_ role: AppRole) {
        switch role {
        case .host:
            break // hosting starts on demand
        case .speaker:
            let session = SpeakerSession(output: output)
            session.onStatus = { [weak self, weak session] status in
                onMain {
                    guard let self, let session, self.session === session else { return }
                    self.speakerStatusChanged(status)
                }
            }
            let browser = HostBrowser()
            browser.onChange = { [weak self, weak browser] hosts in
                onMain {
                    guard let self, let browser, self.browser === browser else { return }
                    // No "own service" filter: this app never hosts while it is a Speaker, and a
                    // name match would hide another Mac that happens to share this Mac's name.
                    self.discoveredHosts = hosts
                }
            }
            self.session = session
            self.browser = browser
            ownDropouts = UnderrunTracker()
            browser.start()
        }
    }

    private func leave(_ role: AppRole) {
        switch role {
        case .host:
            stopHosting()
        case .speaker:
            connectGeneration += 1
            let session = self.session
            browser?.stop()
            self.session = nil
            browser = nil
            discoveredHosts = []
            connectedHost = nil
            declinedBy = nil
            speakerStatus = SpeakerStatus()
            speakerHasDropouts = false
            if let session {
                runTeardown { session.disconnect() }
            }
        }
    }

    // MARK: Hosting

    public func startHosting() {
        guard role == .host, hostEngine == nil, !isShutDown else { return }
        guard teardownsInFlight == 0 else {
            // The previous session still holds the output; start right after it lets go.
            whenTeardownsFinished { [weak self] in self?.startHosting() }
            return
        }
        if !output.isRunning { startOutput() }
        let engine = HostEngine(serviceName: hostServiceName, output: output, tcpPort: hostTCPPort)
        engine.advertisesService = advertisesHost
        engine.playLocally = playLocally
        engine.requiresApproval = requireApproval
        engine.approvedDeviceIDs = Set(approvedSpeakers.keys)
        engine.onSpeakersChanged = { [weak self, weak engine] speakers in
            onMain {
                guard let self, let engine, self.hostEngine === engine else { return }
                self.speakersChanged(speakers)
            }
        }
        engine.onPendingChanged = { [weak self, weak engine] pending in
            onMain {
                guard let self, let engine, self.hostEngine === engine else { return }
                self.pendingChanged(pending)
            }
        }
        engine.onError = { [weak self, weak engine] message in
            onMain {
                guard let self, let engine, self.hostEngine === engine else { return }
                self.report(message, .source)
            }
        }
        do {
            try engine.start()
        } catch {
            report("Could not start hosting: \(error)", .hosting)
            return
        }
        clearError(.hosting)
        hostEngine = engine
        isHosting = true
        refreshReachability(engine, addresses: true)
        activate(selectedSource)
    }

    /// Returns at once: the engine fades out and says bye to the Speakers off the main thread
    /// (`isStopping` meanwhile). The UI shows "not hosting" right away.
    public func stopHosting() {
        guard let engine = hostEngine else { return }
        hostEngine = nil
        isHosting = false
        speakers = []
        speakersWithDropouts = []
        hostDropouts = UnderrunTracker()
        pendingSpeakers = []
        requestedSource = .none
        pendingActivations = 0
        activeSource = .none
        systemAudioCapturing = false
        liveLatencyNeedsRestart = false
        listeningPort = nil
        advertisedName = nil
        discoveryUnavailable = false
        unadvertisedSinceNs = nil
        runTeardown { engine.stop() }
    }

    public func toggleHosting() {
        isHosting ? stopHosting() : startHosting()
    }

    /// Starts the selected kind of source on the running engine (nil/.none = idle).
    private func activate(_ kind: SourceKind) {
        guard let engine = hostEngine else { return }
        requestedSource = kind
        if kind == .systemAudio {
            activeLiveLatencyMs = liveLatencyMs
            liveLatencyNeedsRestart = false
            systemAudioStopReason = nil
        }
        engine.setSource(source(for: kind))
        pendingActivations += 1
        afterEngineQueue(engine) { [weak self] in
            guard let self, self.hostEngine === engine else { return }
            self.pendingActivations -= 1
            guard self.pendingActivations == 0 else { return }
            self.syncActiveSource(with: engine)
            // The source started (an activation error would have been reported before this).
            if self.activeSource != .none, !self.systemAudioInterrupted { self.clearError(.source) }
        }
    }

    private func source(for kind: SourceKind) -> HostSource? {
        switch kind {
        case .files: return fileSource
        case .clicks: return clickSource
        case .systemAudio: return systemAudioSource
        case .none: return nil
        }
    }

    private func syncActiveSource(with engine: HostEngine) {
        let kind = engine.currentSource?.kind ?? .none
        activeSource = kind
        requestedSource = kind
        refreshCaptureState()
        if kind != .systemAudio { liveLatencyNeedsRestart = false }
    }

    /// The UI follows SystemAudioSource.isCapturing, not just which source the engine runs: the
    /// capture can die (device gone, rebuild failed) while the source stays the engine's.
    private func refreshCaptureState() {
        let capturing = activeSource == .systemAudio && systemAudioSource.isCapturing
        setIfChanged(\.systemAudioCapturing, capturing)
        if capturing, systemAudioStopReason != nil {
            // Recovered by itself (e.g. after the default output changed): the error is stale.
            systemAudioStopReason = nil
            clearError(.source)
        }
    }

    /// SystemAudioSource reports a failure after activation (on main). Fatal ones also end the
    /// capture (isCapturing false); the silence warning leaves it running.
    private func systemAudioFailed(_ message: String) {
        report(message, .source)
        refreshCaptureState()
        if systemAudioInterrupted { systemAudioStopReason = message }
    }

    /// Runs `body` on the main actor once everything already queued on the engine has run
    /// (setSource may activate asynchronously).
    private func afterEngineQueue(_ engine: HostEngine, _ body: @escaping @MainActor () -> Void) {
        engine.queue.async {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    /// System audio / click test: start or stop that source (starting hosting if needed).
    public func toggleSource(_ kind: SourceKind) {
        guard role == .host else { return }
        if selectedSource != kind { selectedSource = kind }
        if !isHosting {
            startHosting()
        } else if requestedSource == kind {
            activate(.none)
        } else {
            activate(kind)
        }
    }

    /// Restarts system-audio capture so a changed latency takes effect.
    public func restartSystemAudio() {
        guard isHosting else { return }
        activate(.systemAudio)
    }

    private func refreshReachability(_ engine: HostEngine, addresses: Bool) {
        setIfChanged(\.listeningPort, engine.listeningPort)
        setIfChanged(\.advertisedName, engine.advertisedName)
        if addresses { setIfChanged(\.localAddresses, LocalAddresses.ipv4()) }
        if listeningPort != nil, advertisedName == nil {
            let nowNs = HostClock.nowNs()
            let since = unadvertisedSinceNs ?? nowNs
            unadvertisedSinceNs = since
            setIfChanged(\.discoveryUnavailable, nowNs - since >= Self.advertiseGraceNs)
        } else {
            unadvertisedSinceNs = nil
            setIfChanged(\.discoveryUnavailable, false)
        }
    }

    private func speakersChanged(_ list: [ConnectedSpeaker]) {
        speakers = list
        let nowNs = HostClock.nowNs()
        for speaker in list {
            if let status = speaker.status {
                hostDropouts.record(id: speaker.id, underruns: status.underruns, nowNs: nowNs)
            }
        }
        hostDropouts.retain(ids: Set(list.map(\.id)))
        setIfChanged(\.speakersWithDropouts, hostDropouts.recentIncreases(nowNs: nowNs))
        // Keep the names of allowed Macs current for the "Allowed Macs" list.
        var names = approvedSpeakers
        for speaker in list where names[speaker.id] != nil { names[speaker.id] = speaker.name }
        if names != approvedSpeakers { setApprovedSpeakers(names) }
    }

    // MARK: Approval

    private func pendingChanged(_ list: [PendingSpeaker]) {
        let known = Set(pendingSpeakers.map(\.id))
        pendingSpeakers = list
        if list.contains(where: { !known.contains($0.id) }) {
            // A Mac is waiting to be let in: bounce the Dock icon unless the app is frontmost.
            _ = NSApp?.requestUserAttention(.informationalRequest)
        }
    }

    /// Lets a waiting Speaker in and remembers it.
    public func allow(_ speaker: PendingSpeaker) {
        var names = approvedSpeakers
        names[speaker.id] = speaker.name
        setApprovedSpeakers(names)
        pendingSpeakers.removeAll { $0.id == speaker.id }
        hostEngine?.approve(deviceID: speaker.id)
    }

    public func deny(_ speaker: PendingSpeaker) {
        pendingSpeakers.removeAll { $0.id == speaker.id }
        hostEngine?.deny(deviceID: speaker.id)
    }

    /// The Mac will have to be allowed again the next time it connects.
    public func forgetApprovedSpeaker(id: String) {
        var names = approvedSpeakers
        names[id] = nil
        setApprovedSpeakers(names)
        hostEngine?.approvedDeviceIDs = Set(names.keys)
    }

    public func forgetAllApprovedSpeakers() {
        setApprovedSpeakers([:])
        hostEngine?.approvedDeviceIDs = []
    }

    private func setApprovedSpeakers(_ names: [String: String]) {
        approvedSpeakers = names
        defaults.set(names, forKey: Keys.approvedSpeakers)
    }

    // MARK: Music files

    public func addFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        fileSource.add(urls: urls)
    }

    public func removeFiles(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        fileSource.remove(ids: ids)
    }

    public func moveFiles(fromOffsets source: IndexSet, toOffset destination: Int) {
        fileSource.move(fromOffsets: source, toOffset: destination)
    }

    public func togglePlayPause() {
        forwardToFiles(starting: !filePlayer.isPlaying) { $0.togglePlayPause() }
    }
    public func next() { forwardToFiles(starting: false) { $0.next() } }
    public func previous() { forwardToFiles(starting: false) { $0.previous() } }
    public func play(itemID: UUID) { forwardToFiles(starting: true) { $0.playItem(id: itemID) } }
    public func seek(toSec seconds: Double) { forwardToFiles(starting: false) { $0.seek(toSec: seconds) } }

    /// Forwards a transport action to the FileSource. Actions that start playback first make it
    /// the engine's source (starting hosting if needed); the others only move the stored
    /// position unless the files are already playing.
    private func forwardToFiles(starting: Bool, _ action: @escaping (FileSource) -> Void) {
        let files = fileSource
        guard role == .host, starting || requestedSource == .files else { action(files); return }
        if hostEngine == nil, teardownsInFlight > 0 {
            // Hosting can only start once the previous session has let go of the output.
            whenTeardownsFinished { [weak self] in self?.forwardToFiles(starting: starting, action) }
            return
        }
        if selectedSource != .files { selectedSource = .files }
        if !isHosting { startHosting() }
        guard let engine = hostEngine else { action(files); return }
        if requestedSource != .files { activate(.files) }
        afterEngineQueue(engine) { action(files) }
    }

    // MARK: Speaker

    public func connect(to host: DiscoveredHost) {
        startConnection(ConnectedHostInfo(id: host.id, name: host.name), endpoint: host.endpoint)
    }

    public func connectManually() {
        let text = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session != nil, !text.isEmpty else { return }
        guard let endpoint = SpeakerClient.endpoint(fromManualAddress: text) else {
            report("“\(text)” is not a valid address. Use an IP address or host name, optionally with :port.", .connection)
            return
        }
        clearError(.connection)
        startConnection(ConnectedHostInfo(id: nil, name: text), endpoint: endpoint)
    }

    /// SpeakerSession.connect replaces any current connection itself. It attaches the output on
    /// `welcome`, so it waits for a Host that is still stopping to let go of it.
    private func startConnection(_ info: ConnectedHostInfo, endpoint: NWEndpoint) {
        guard let session else { return }
        connectGeneration += 1
        let generation = connectGeneration
        declinedBy = nil
        connectedHost = info
        whenTeardownsFinished { [weak self] in
            guard let self, self.connectGeneration == generation, self.session === session else { return }
            session.connect(to: endpoint)
        }
    }

    public func disconnect() {
        connectGeneration += 1
        connectedHost = nil
        declinedBy = nil
        guard let session else { return }
        runTeardown { session.disconnect() }
    }

    private static let ownID = "self"

    private func speakerStatusChanged(_ status: SpeakerStatus) {
        speakerStatus = status
        let nowNs = HostClock.nowNs()
        ownDropouts.record(id: Self.ownID, underruns: status.render.underruns, nowNs: nowNs)
        setIfChanged(\.speakerHasDropouts, ownDropouts.hasRecentIncrease(id: Self.ownID, nowNs: nowNs))
        switch status.connection {
        case .connected:
            if !status.awaitingApproval { clearError(.connection) }
        case .failed(let reason) where Self.isDeclined(reason):
            // Retrying would only put this Mac back in the Host's waiting list. (Later reports of
            // the same failure arrive with connectedHost already cleared.)
            guard let host = connectedHost else { break }
            declinedBy = host.name
            connectGeneration += 1
            connectedHost = nil
            if let session { runTeardown { session.disconnect() } }
        default:
            break
        }
    }

    /// The Host's deny() closes with `bye("not accepted")`; SpeakerSession turns that into
    /// `.failed("<host> declined this Mac")` (older builds: "Host ended the session: not accepted").
    static func isDeclined(_ reason: String) -> Bool {
        reason.hasSuffix("declined this Mac") || reason.localizedCaseInsensitiveContains(HostServer.notAcceptedReason)
    }
}

// MARK: - Helpers

/// Remembers when each counter (a Speaker's underruns) last went up, so dropouts stay visible for
/// a few seconds instead of only in the one status report that saw them.
struct UnderrunTracker {
    static let recentWindowNs: Int64 = 5_000_000_000

    private struct Entry {
        var underruns: UInt64
        var lastIncreaseNs: Int64?
    }

    private var entries: [String: Entry] = [:]

    /// The first value is a baseline; a counter that went down (new session) is a new baseline.
    mutating func record(id: String, underruns: UInt64, nowNs: Int64) {
        guard var entry = entries[id] else {
            entries[id] = Entry(underruns: underruns, lastIncreaseNs: nil)
            return
        }
        if underruns > entry.underruns { entry.lastIncreaseNs = nowNs }
        entry.underruns = underruns
        entries[id] = entry
    }

    mutating func retain(ids: Set<String>) {
        entries = entries.filter { ids.contains($0.key) }
    }

    func hasRecentIncrease(id: String, nowNs: Int64) -> Bool {
        guard let last = entries[id]?.lastIncreaseNs else { return false }
        return nowNs - last <= Self.recentWindowNs
    }

    func recentIncreases(nowNs: Int64) -> Set<String> {
        Set(entries.keys.filter { hasRecentIncrease(id: $0, nowNs: nowNs) })
    }
}

/// This Mac's IPv4 addresses that other Macs on the LAN can reach (for "connect by address").
enum LocalAddresses {
    struct Interface: Equatable {
        var name: String
        var address: String
        var flags: UInt32
    }

    /// Tunnels and Apple-internal links: not reachable from the LAN.
    static let excludedPrefixes = ["utun", "ipsec", "ppp", "awdl", "llw", "anpi", "gif", "stf"]

    static func ipv4() -> [String] { usable(interfaces()) }

    static func endpoints(addresses: [String], port: UInt16) -> [String] {
        addresses.map { "\($0):\(port)" }
    }

    static func interfaces() -> [Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [Interface] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            result.append(Interface(name: String(cString: entry.ifa_name), address: String(cString: host),
                                    flags: entry.ifa_flags))
        }
        return result
    }

    /// Up and running, not loopback / point-to-point / link-local; Ethernet and Wi-Fi (en*) first.
    static func usable(_ interfaces: [Interface]) -> [String] {
        let candidates = interfaces.filter { i in
            let flags = Int32(bitPattern: i.flags)
            return flags & IFF_UP != 0 && flags & IFF_RUNNING != 0
                && flags & IFF_LOOPBACK == 0 && flags & IFF_POINTOPOINT == 0
                && !i.address.hasPrefix("127.") && !i.address.hasPrefix("169.254.")
                && !excludedPrefixes.contains(where: { i.name.hasPrefix($0) })
        }
        let sorted = candidates.sorted { a, b in
            let aEn = a.name.hasPrefix("en"), bEn = b.name.hasPrefix("en")
            if aEn != bEn { return aEn }
            return a.name.compare(b.name, options: .numeric) == .orderedAscending
        }
        var seen = Set<String>()
        return sorted.map(\.address).filter { seen.insert($0).inserted }
    }
}

/// Runs `body` on the main actor: inline when already on the main thread, else via the main queue.
private func onMain(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
}
