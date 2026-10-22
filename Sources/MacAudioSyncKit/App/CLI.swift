import Foundation
import Network
import SyncCore

// MARK: - Options

/// Parsed command line. Produced by `CommandLineMode.parse(_:)`, a pure function.
struct CLIOptions: Equatable {
    enum Mode: Equatable {
        case help
        case host
        /// Manual address ("192.168.1.5", "macbook.local:52740", …) or "auto".
        case speaker(String)
        case clockServer
        case clockClient(host: String, port: UInt16)
        case analyze(reference: String, other: String)
    }

    enum HostSource: Equatable {
        case clicks
        case files([String])
        case systemAudio
    }

    var mode: Mode
    var hostSource: HostSource = .clicks
    var playLocally = true
    var name: String?
    var port: UInt16?
    var latencyMs: Double?
    var virtualOutput: String?
    var durationSec: Double?
    var fakeOffsetMs: Double?
    var fakeSkewPpm: Double?
    var channel: ChannelMode?
    var volume: Float?
    var trimMs: Double?

    init(mode: Mode) { self.mode = mode }

    var usesFakeClock: Bool { fakeOffsetMs != nil || fakeSkewPpm != nil }
}

struct CLIParseError: Error, Equatable, CustomStringConvertible {
    var message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

// MARK: - Entry

/// Headless modes for testing and measurement (see `usage`).
public enum CommandLineMode {
    /// Default UDP port of `--clock-server` / `--clock-client`.
    static let defaultClockPort: UInt16 = AppConstants.tcpPort + 1

    static let modeFlags: Set<String> = ["--host", "--speaker", "--clock-server", "--clock-client", "--analyze", "--help", "-h"]

    static let usage = """
    Mac Audio Sync \(AppConstants.appVersion) — play the same audio on several Macs in sync.
    Without any of the mode flags below the app opens its window.

    USAGE
      MacAudioSync --host [--click | --files <file|folder>... | --system-audio [--latency-ms N]]
                   [--no-local] [--name NAME] [--port P] [output options]
      MacAudioSync --speaker <address|auto> [--name NAME] [output options]
      MacAudioSync --clock-server [--port P]
      MacAudioSync --clock-client <host[:port]>
      MacAudioSync --analyze <reference.wav> <other.wav>
      MacAudioSync --help

    MODES
      --host                 Host a session and advertise it with Bonjour. Every Speaker is admitted
                             without asking (no pairing code); the stream is encrypted all the same.
        --click              Calibration click track (default source).
        --files F...         Play these files / folders as a playlist.
        --system-audio       Capture everything this Mac plays (macOS 14.2+).
        --latency-ms N       System-audio capture-to-speaker latency (default \(Int(AppConstants.defaultLiveLatencyMs))).
        --no-local           Don't play on this Mac (Speakers only).
        --name NAME          Bonjour service name (default: this Mac's name).
        --port P             TCP port (default \(AppConstants.tcpPort); falls back to a free port).
      --speaker <address|auto>
                             Connect to a Host by address ("192.168.1.5", "mac.local:52740",
                             "[fe80::1%en0]:52740") or to the first Host Bonjour finds ("auto").
        --name NAME          Name shown on the Host (default: this Mac's name).
                             A Host that asks before new Macs connect holds this one until its user
                             clicks Allow: the pairing code to compare is printed here, and a
                             line when it is no longer valid (only the latest code counts).
      --clock-server         Answer clock-sync requests on UDP port P (default \(defaultClockPort)).
      --clock-client <host[:port]>
                             Run clock sync against a clock server and print the estimate every
                             second (port default \(defaultClockPort)). With --fake-* it also prints
                             the error against the truth, assuming an unperturbed server on this Mac.
      --analyze A.wav B.wav  Compare two --virtual-output recordings (each needs its .json sidecar):
                             per-window offsets, mean, max |offset|, correlation.
                             Positive offset = B plays later than A.

    OUTPUT OPTIONS (--host, --speaker)
      --virtual-output F.wav No audio hardware: render on the real clock at 48 kHz into a 16-bit
                             WAV; F.wav.json (start time, rate) is written on exit.
      --channel MODE         stereo | left | right | mono | swap
      --volume V             0...1
      --trim-ms N            Calibration trim; positive = this Mac plays later.

    COMMON OPTIONS
      --duration SEC         Stop after SEC seconds (otherwise run until Ctrl-C / SIGTERM).
      --fake-offset-ms X     Test hook: offset this process' clock by X ms.
      --fake-skew-ppm Y      Test hook: make this process' clock run Y ppm fast.

    --host and --speaker use a new key for every run (printed at start). So an app Host that asks
    before new Macs connect asks again on every run of a command-line Speaker (compare the pairing
    code each time), and every key it allowed stays in its Allowed Macs list until forgotten there.

    Headless modes print a status line every second and exit with status 0 when stopped, or 1
    when they cannot do their job (e.g. --files without a playable file, a source that fails, a
    Speaker that the Host declined or that stopped waiting for approval).
    """

    /// True when the arguments ask for a headless mode instead of the GUI.
    public static func shouldRun(_ args: [String]) -> Bool {
        args.contains { arg in
            modeFlags.contains(arg) || modeFlags.contains { arg.hasPrefix($0 + "=") }
        }
    }

    public static func run(_ args: [String]) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        // CommandLine.arguments starts with the executable path; tolerate callers that drop it.
        let arguments = (args.first.map { !$0.hasPrefix("-") } ?? false) ? Array(args.dropFirst()) : args
        let options: CLIOptions
        do {
            options = try parse(arguments)
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\nRun with --help for usage.\n".utf8))
            exit(2)
        }
        // The fake clock must be installed before anything else touches SyncCore.
        if options.usesFakeClock {
            sc_clock_set_fake(Int64(((options.fakeOffsetMs ?? 0) * 1e6).rounded()), options.fakeSkewPpm ?? 0)
        }

        switch options.mode {
        case .help:
            print(usage)
            exit(0)
        case .analyze(let reference, let other):
            do {
                let result = try SyncAnalyzer.analyze(reference: URL(fileURLWithPath: reference),
                                                      other: URL(fileURLWithPath: other))
                print("reference:   \(reference)\nother:       \(other)")
                print(result)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                exit(1)
            }
        case .host, .speaker, .clockServer, .clockClient:
            let runner = HeadlessRunner(options: options)
            runner.start()
            withExtendedLifetime(runner) { dispatchMain() }
        }
    }

    // MARK: Parsing

    static func parse(_ arguments: [String]) throws -> CLIOptions {
        var modes: [CLIOptions.Mode] = []
        var source: CLIOptions.HostSource?
        var sourceFlags: [String] = []
        var seen: [String] = []
        var o = CLIOptions(mode: .help)

        // Split "--opt=value" into "--opt", "value".
        var args: [String] = []
        for arg in arguments {
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                args.append(String(arg[..<eq]))
                args.append(String(arg[arg.index(after: eq)...]))
            } else {
                args.append(arg)
            }
        }

        var i = 0
        func value(for flag: String) throws -> String {
            guard i + 1 < args.count else { throw CLIParseError("\(flag) needs a value") }
            i += 1
            return args[i]
        }
        func operand(for flag: String, _ what: String) throws -> String {
            guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { throw CLIParseError("\(flag) needs \(what)") }
            i += 1
            return args[i]
        }
        func number(for flag: String, in range: ClosedRange<Double>) throws -> Double {
            let text = try value(for: flag)
            guard let v = Double(text), v.isFinite else { throw CLIParseError("\(flag): '\(text)' is not a number") }
            guard range.contains(v) else {
                throw CLIParseError("\(flag) must be between \(format(range.lowerBound)) and \(format(range.upperBound))")
            }
            return v
        }
        func portValue(for flag: String) throws -> UInt16 {
            let text = try value(for: flag)
            guard let p = UInt16(text), p > 0 else { throw CLIParseError("\(flag): '\(text)' is not a valid port") }
            return p
        }

        while i < args.count {
            let arg = args[i]
            if arg.hasPrefix("-") { seen.append(arg) }
            switch arg {
            case "--help", "-h":
                modes.append(.help)
            case "--host":
                modes.append(.host)
            case "--speaker":
                modes.append(.speaker(try operand(for: arg, "an address or 'auto'")))
            case "--clock-server":
                modes.append(.clockServer)
            case "--clock-client":
                let text = try operand(for: arg, "<host[:port]>")
                guard let (host, port) = parseHostPort(text, defaultPort: defaultClockPort) else {
                    throw CLIParseError("--clock-client: cannot parse '\(text)' as host[:port]")
                }
                modes.append(.clockClient(host: host, port: port))
            case "--analyze":
                let a = try operand(for: arg, "two WAV files")
                let b = try operand(for: arg, "two WAV files")
                modes.append(.analyze(reference: a, other: b))
            case "--click":
                source = .clicks; sourceFlags.append(arg)
            case "--system-audio":
                source = .systemAudio; sourceFlags.append(arg)
            case "--files":
                var files: [String] = []
                while i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                    i += 1
                    files.append(args[i])
                }
                guard !files.isEmpty else { throw CLIParseError("--files needs at least one file or folder") }
                source = .files(files); sourceFlags.append(arg)
            case "--latency-ms":
                o.latencyMs = try number(for: arg, in: 20...5000)
            case "--no-local":
                o.playLocally = false
            case "--name":
                let name = try value(for: arg).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { throw CLIParseError("--name must not be empty") }
                o.name = name
            case "--port":
                o.port = try portValue(for: arg)
            case "--virtual-output":
                o.virtualOutput = try operand(for: arg, "a WAV path")
            case "--duration":
                o.durationSec = try number(for: arg, in: 0.001...(365 * 86_400))
            case "--fake-offset-ms":
                o.fakeOffsetMs = try number(for: arg, in: -86_400_000...86_400_000)
            case "--fake-skew-ppm":
                o.fakeSkewPpm = try number(for: arg, in: -10_000...10_000)
            case "--channel":
                let text = try value(for: arg).lowercased()
                guard let mode = channelMode(named: text) else {
                    throw CLIParseError("--channel must be stereo, left, right, mono or swap (got '\(text)')")
                }
                o.channel = mode
            case "--volume":
                o.volume = Float(try number(for: arg, in: 0...1))
            case "--trim-ms":
                o.trimMs = try number(for: arg, in: -1000...1000)
            default:
                if arg.hasPrefix("-") { throw CLIParseError("unknown option \(arg)") }
                throw CLIParseError("unexpected argument '\(arg)'")
            }
            i += 1
        }

        if modes.contains(.help) { return CLIOptions(mode: .help) }
        guard let mode = modes.first else {
            throw CLIParseError("choose a mode: --host, --speaker, --clock-server, --clock-client or --analyze")
        }
        guard modes.count == 1 else { throw CLIParseError("choose only one mode") }
        o.mode = mode

        // Reject options that the chosen mode would silently ignore.
        func onlyWith(_ flags: [String], _ allowed: Bool, _ modeName: String) throws {
            if !allowed, let flag = flags.first(where: seen.contains) {
                throw CLIParseError("\(flag) can only be used with \(modeName)")
            }
        }
        let isHost = mode == .host
        let isPlayer: Bool
        switch mode {
        case .host, .speaker: isPlayer = true
        default: isPlayer = false
        }
        let isAnalyze: Bool
        if case .analyze = mode { isAnalyze = true } else { isAnalyze = false }
        try onlyWith(["--click", "--files", "--system-audio", "--no-local", "--latency-ms"], isHost, "--host")
        try onlyWith(["--name"], isPlayer, "--host or --speaker")
        try onlyWith(["--port"], isHost || mode == .clockServer, "--host or --clock-server")
        try onlyWith(["--virtual-output", "--channel", "--volume", "--trim-ms"], isPlayer, "--host or --speaker")
        try onlyWith(["--duration", "--fake-offset-ms", "--fake-skew-ppm"], !isAnalyze, "a running mode, not --analyze")

        if sourceFlags.count > 1 {
            throw CLIParseError("choose one source: \(sourceFlags.joined(separator: ", "))")
        }
        if let source { o.hostSource = source }
        if o.latencyMs != nil && o.hostSource != .systemAudio {
            throw CLIParseError("--latency-ms only applies to --system-audio")
        }
        return o
    }

    static func channelMode(named name: String) -> ChannelMode? {
        switch name {
        case "stereo": return .stereo
        case "left", "l": return .left
        case "right", "r": return .right
        case "mono": return .mono
        case "swap", "swapped": return .swapped
        default: return nil
        }
    }

    /// "host", "host:port", "[v6]", "[v6]:port", or a bare IPv6 address (several colons).
    static func parseHostPort(_ text: String, defaultPort: UInt16) -> (host: String, port: UInt16)? {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        var host = s
        var portText: String?
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portText = String(rest.dropFirst())
            }
        } else if s.filter({ $0 == ":" }).count == 1, let colon = s.firstIndex(of: ":") {
            host = String(s[..<colon])
            portText = String(s[s.index(after: colon)...])
        }
        guard !host.isEmpty else { return nil }
        guard let portText else { return (host, defaultPort) }
        guard let port = UInt16(portText), port > 0 else { return nil }
        return (host, port)
    }

    private static func format(_ v: Double) -> String {
        v == v.rounded() ? String(Int64(v)) : String(v)
    }

    /// Checks every --files argument: a missing path, a file of an unsupported type or a folder
    /// without audio files is a problem (one message each). `playable` = what the playlist gets.
    static func checkFiles(_ paths: [String]) -> (playable: [URL], problems: [String]) {
        var playable: [URL] = []
        var problems: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                problems.append("\(path): no such file or folder")
                continue
            }
            let found = FileSource.audioFiles(in: [url])
            if found.isEmpty {
                problems.append(isDirectory.boolValue ? "\(path): no supported audio files in this folder"
                                                      : "\(path): not a supported audio file")
            }
            playable.append(contentsOf: found)
        }
        return (playable, problems)
    }

    /// What a headless Speaker prints when its pairing code changes (`previous` = the code it
    /// printed last). A printed code stays in the terminal after this Mac stops showing it — the
    /// connection went, or the session gave up — while the Host may still list it, so that moment
    /// gets a line of its own; then the new code, if any. Nothing when the code went because the
    /// Host accepted this Mac (its `welcome` set hostName).
    static func pairingCodeLines(previous: String?, status: SpeakerStatus) -> [String] {
        guard status.pairingCode != previous else { return [] }
        var lines: [String] = []
        if let previous, status.hostName == nil {
            lines.append("pairing code \(previous) is no longer valid: don't allow it on the Host")
        }
        if let code = status.pairingCode {
            lines.append("waiting for the Host to accept this Mac · pairing code \(code): allow it there only if it "
                         + "shows the same code")
        }
        return lines
    }
}

// MARK: - Headless runner

/// Runs one headless mode on the main queue until a signal or --duration, then exits.
private final class HeadlessRunner {
    private let options: CLIOptions
    private var output: OutputEngine?
    private var engine: HostEngine?
    private var fileSource: FileSource?
    private var session: SpeakerSession?
    private var browser: HostBrowser?
    private var timeServer: TimeSyncServer?
    private var timeClient: TimeSyncClient?
    private var keepAlive: [AnyObject] = []
    private var startNs: Int64 = 0
    private var stopping = false
    /// The file source has started playing at least once.
    private var filesPlayed = false
    private var lastConnection: SpeakerClientState?
    private var lastHostFingerprint: String?
    private var lastPairingCode: String?
    private var lastSpeakerIDs: Set<String> = []

    init(options: CLIOptions) {
        self.options = options
    }

    func start() {
        startNs = HostClock.nowNs()
        installSignalHandlers()
        if let duration = options.durationSec {
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                self?.shutdown(reason: "duration elapsed")
            }
        }
        do {
            switch options.mode {
            case .host: try startHost()
            case .speaker(let target): try startSpeaker(target: target)
            case .clockServer: try startClockServer()
            case .clockClient(let host, let port): try startClockClient(host: host, port: port)
            case .help, .analyze: break
            }
        } catch {
            log("error: \(error)")
            teardown()
            exit(1)
        }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.printStatus() }
        timer.resume()
        keepAlive.append(timer)
    }

    // MARK: Modes

    private func makeOutput() -> OutputEngine {
        let backend: OutputEngine.Backend = options.virtualOutput
            .map { .virtual(wavURL: URL(fileURLWithPath: $0)) } ?? .device
        let output = OutputEngine(backend: backend)
        if let channel = options.channel { output.channelMode = channel }
        if let volume = options.volume { output.volume = volume }
        if let trim = options.trimMs { output.trimMs = trim }
        self.output = output
        return output
    }

    private func startHost() throws {
        // A typo in --files must not turn into a silent recording that "succeeds".
        var playableFiles: [URL] = []
        if case .files(let paths) = options.hostSource {
            let (playable, problems) = CommandLineMode.checkFiles(paths)
            for problem in problems { log("error: --files \(problem)") }
            guard problems.isEmpty else {
                throw CLIParseError(playable.isEmpty ? "no playable audio files" : "some --files arguments can't be played")
            }
            playableFiles = playable
        }

        let output = makeOutput()
        // A new key per run: command-line hosts are for scripts and measurements.
        let engine = HostEngine(serviceName: options.name ?? DeviceIdentity.name, output: output,
                                tcpPort: options.port ?? AppConstants.tcpPort,
                                identity: EphemeralIdentityStore().loadIdentity())
        engine.onError = { [weak self] message in self?.log("error: \(message)") }
        engine.onSpeakersChanged = { [weak self] speakers in self?.speakersChanged(speakers) }
        engine.playLocally = options.playLocally
        // Headless hosts are for scripts and measurements: nobody is there to click Allow.
        engine.requiresApproval = false
        self.engine = engine
        try engine.start()
        log("hosting as \"\(engine.serviceName)\" (requested TCP port \(options.port ?? AppConstants.tcpPort))"
            + " · output: \(output.deviceName)" + (options.playLocally ? "" : " (muted: --no-local)"))
        log("host key \(KeyFingerprint.short(engine.identityFingerprint)) (\(engine.identityFingerprint))")
        logListeningPort(attempt: 0)

        switch options.hostSource {
        case .clicks:
            engine.setSource(ClickSource())
            requireSource("sync test clicks")
            log("source: sync test clicks")
        case .systemAudio:
            let source = SystemAudioSource(latencyMs: options.latencyMs ?? AppConstants.defaultLiveLatencyMs)
            // Capture died after it had started: what remains would be a silent session.
            source.onError = { [weak self] message in self?.fail("system audio capture failed: \(message)") }
            engine.setSource(source)
            requireSource("system audio")
            log("source: system audio, latency \(Int(source.latencyMs)) ms")
        case .files:
            let files = FileSource()
            files.onStateChange = { [weak self] state in self?.fileStateChanged(state) }
            files.add(urls: playableFiles)
            fileSource = files
            engine.setSource(files)
            requireSource("music files")
            log("source: \(playableFiles.count) audio file(s)")
            // setSource may activate asynchronously on engine.queue; play once that has happened
            // and the playlist has been populated.
            engine.queue.async { [weak self] in
                DispatchQueue.main.async { self?.playWhenLoaded(attempt: 0) }
            }
        }
    }

    /// A host whose source failed to start would just record silence: exit 1 instead. Checked
    /// once the activation has run on engine.queue and engine.onError (queued on main during it)
    /// has logged why.
    private func requireSource(_ name: String) {
        guard let engine else { return }
        engine.queue.async { [weak self] in
            DispatchQueue.main.async {
                guard let self, let engine = self.engine, engine.currentSource == nil else { return }
                self.fail("could not start the \(name) source")
            }
        }
    }

    /// The listener picks its port asynchronously (and falls back to a free one when the
    /// requested port is busy): log the real one once it is known.
    private func logListeningPort(attempt: Int) {
        guard let engine, !stopping else { return }
        guard let port = engine.listeningPort else {
            if attempt < 100 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.logListeningPort(attempt: attempt + 1)
                }
            } else {
                log("warning: the TCP listener is not ready after 5 s")
            }
            return
        }
        let requested = options.port ?? AppConstants.tcpPort
        var line = "listening on TCP port \(port)"
        if port != requested { line += " (requested port \(requested) was not available)" }
        let endpoints = LocalAddresses.endpoints(addresses: LocalAddresses.ipv4(), port: port)
        if !endpoints.isEmpty { line += " · speakers can connect to " + endpoints.joined(separator: ", ") }
        log(line)
    }

    private func playWhenLoaded(attempt: Int) {
        guard let files = fileSource, !stopping else { return }
        if !files.state.items.isEmpty {
            files.play()
            return
        }
        guard attempt < 100 else {
            fail("no playable audio files found")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.playWhenLoaded(attempt: attempt + 1) }
    }

    private var lastFileIndex: Int?
    private var lastFileError: String?

    private func fileStateChanged(_ state: FilePlayerState) {
        if state.currentIndex != lastFileIndex, let index = state.currentIndex, state.items.indices.contains(index) {
            let item = state.items[index]
            log("track \(index + 1)/\(state.items.count): \(item.title)" + (item.artist.map { " — \($0)" } ?? ""))
        }
        lastFileIndex = state.currentIndex
        if let error = state.error, error != lastFileError { log("file error: \(error)") }
        lastFileError = state.error
        if state.isPlaying {
            filesPlayed = true
        } else if !filesPlayed, let error = state.error {
            // play() found nothing it could decode.
            fail("could not play any file (\(error))")
        }
    }

    private func speakersChanged(_ speakers: [ConnectedSpeaker]) {
        let ids = Set(speakers.map(\.id))
        for s in speakers where !lastSpeakerIDs.contains(s.id) { log("speaker joined: \(s.name) (\(s.address))") }
        if lastSpeakerIDs.count > ids.count || !lastSpeakerIDs.isSubset(of: ids) {
            log("speaker left (\(ids.count) connected)")
        }
        lastSpeakerIDs = ids
    }

    private func startSpeaker(target: String) throws {
        let output = makeOutput()
        try output.start()
        // A new key per run, so several headless speakers on one Mac show up separately.
        let session = SpeakerSession(output: output, deviceName: options.name ?? DeviceIdentity.name,
                                     identity: EphemeralIdentityStore().loadIdentity())
        session.onStatus = { [weak self] status in self?.speakerStatusChanged(status) }
        self.session = session
        log("speaker \"\(session.deviceName)\" · output: \(output.deviceName)")
        log("speaker key \(KeyFingerprint.short(session.identity.fingerprint)) (\(session.identity.fingerprint))")

        if target.lowercased() == "auto" {
            let browser = HostBrowser()
            var connected = false
            browser.onChange = { [weak self, weak session] hosts in
                guard !connected, let host = hosts.first, let session else { return }
                connected = true
                self?.log("found host \"\(host.name)\", connecting")
                session.connect(to: host.endpoint)
            }
            self.browser = browser
            browser.start()
            log("browsing for hosts (\(bonjourServiceType))…")
        } else {
            guard let endpoint = SpeakerClient.endpoint(fromManualAddress: target) else {
                throw CLIParseError("cannot parse '\(target)' as an address")
            }
            log("connecting to \(target)")
            session.connect(to: endpoint)
        }
    }

    private func speakerStatusChanged(_ status: SpeakerStatus) {
        if status.hostFingerprint != lastHostFingerprint, let key = status.hostFingerprint {
            log("host key \(KeyFingerprint.short(key)) (\(key))")
        }
        lastHostFingerprint = status.hostFingerprint
        // Before the connection line: a code withdrawn by a give-up is printed ahead of fail().
        for line in CommandLineMode.pairingCodeLines(previous: lastPairingCode, status: status) {
            log(line)
        }
        lastPairingCode = status.pairingCode
        guard status.connection != lastConnection else { return }
        lastConnection = status.connection
        switch status.connection {
        case .idle: log("disconnected")
        case .connecting: log("connecting…")
        case .connected: log("connected to \(status.hostName ?? "host")")
        case .failed(let why) where status.stoppedRetrying:
            // Declined, or the session's pairing bounds ran out: nothing more will happen.
            fail("connection failed: \(why)")
        case .failed(let why): log("connection failed: \(why) (retrying)")
        }
    }

    private func startClockServer() throws {
        let server = TimeSyncServer()
        let port = try server.start(port: options.port ?? CommandLineMode.defaultClockPort)
        timeServer = server
        log("clock server listening on UDP port \(port)")
    }

    private func startClockClient(host: String, port: UInt16) throws {
        let client = TimeSyncClient(host: NWEndpoint.Host(host), port: port)
        try client.start()
        timeClient = client
        log("clock client → \(host):\(port)" + (options.usesFakeClock
            ? String(format: " · fake clock offset %+.3f ms, skew %+.1f ppm", options.fakeOffsetMs ?? 0, options.fakeSkewPpm ?? 0)
            : ""))
    }

    // MARK: Status

    private func printStatus() {
        guard !stopping else { return }
        switch options.mode {
        case .host: log(hostStatus())
        case .speaker: log(speakerStatus())
        case .clockServer: log("clock server · port \(timeServer?.port ?? 0)")
        case .clockClient: log(clockClientStatus())
        case .help, .analyze: break
        }
    }

    private func hostStatus() -> String {
        guard let engine, let output else { return "host · not running" }
        var parts = ["host" + (engine.listeningPort.map { " :\($0)" } ?? "")]
        if let np = NowPlayingResolver.display(nowPlaying: engine.nowPlaying, segments: engine.segments,
                                               hostNs: HostClock.nowNs()) {
            var text = np.title
            if let pos = np.positionSec { text += " \(Fmt.clock(pos))" }
            parts.append(text)
        }
        let r = output.stats()
        parts.append("local " + renderSummary(r))
        let speakers = engine.speakers
        if speakers.isEmpty {
            parts.append("no speakers")
        } else {
            let list = speakers.map { s -> String in
                guard let st = s.status else { return "\(s.name): waiting for status" }
                return "\(s.name): " + (st.clockSynced ? "err \(Fmt.ms(st.syncErrorMs, signed: true))" : "syncing clock")
                    + " rtt \(Fmt.ms(st.clockRttMs)) buf \(Int(st.bufferedMs)) ms underruns \(st.underruns)"
            }
            parts.append("\(speakers.count) speaker\(speakers.count == 1 ? "" : "s") [\(list.joined(separator: "; "))]")
        }
        return parts.joined(separator: " · ")
    }

    private func speakerStatus() -> String {
        guard let session else { return "speaker · not running" }
        let s = session.status()
        var parts = ["speaker"]
        switch s.connection {
        case .idle: parts.append("idle")
        case .connecting: parts.append("connecting")
        case .connected: parts.append("connected to \(s.hostName ?? "host")")
        case .failed(let why): parts.append("failed: \(why)")
        }
        if s.awaitingApproval {
            parts.append("waiting for approval" + (s.pairingCode.map { ", code \($0)" } ?? ""))
        } else if s.connection == .connected {
            var clock = s.clockSynced ? "clock synced" : "clock syncing"
            if let off = s.clockOffsetMs { clock += " off \(Fmt.ms(off, signed: true, digits: 3))" }
            if let rtt = s.clockRttMs { clock += " rtt \(Fmt.ms(rtt))" }
            if let jitter = s.clockJitterMs { clock += " jitter \(Fmt.ms(jitter, digits: 3))" }
            if let skew = s.clockSkewPpm { clock += String(format: " skew %+.2f ppm", skew) }
            parts.append(clock)
            parts.append("render " + renderSummary(s.render))
            parts.append("buf \(Int(s.bufferedMs)) ms")
            if let np = s.nowPlaying {
                parts.append(np.title + (np.positionSec.map { " \(Fmt.clock($0))" } ?? ""))
            }
        }
        return parts.joined(separator: " · ")
    }

    private func renderSummary(_ r: RenderStats) -> String {
        (r.playing ? "playing" : "idle") + " err \(Fmt.ms(r.errorMs, signed: true, digits: 3))"
            + String(format: " corr %+.1f ppm", r.correctionPpm)
            + " underruns \(r.underruns) jumps \(r.jumps)"
    }

    private func clockClientStatus() -> String {
        guard let client = timeClient else { return "clock client · not running" }
        guard let e = client.currentEstimate else { return "clock client · waiting for samples" }
        // One tick reading converted both ways so "local now" and "real now" are the same instant.
        let ticks = mach_absolute_time()
        let now = sc_ticks_to_ns(ticks)
        let offsetNs = Double(e.hostNs(fromLocal: now) - now)
        var line = String(format: "clock · offset %+.3f ms · skew %+.2f ppm · min rtt %.3f ms · jitter %.1f µs · n=%d",
                          offsetNs / 1e6, e.skew * 1e6, e.minRttNs / 1e6, e.jitterNs / 1e3, e.sampleCount)
        line += client.isConverged ? " · converged" : " · converging"
        if options.usesFakeClock {
            // The server is an unperturbed process on this Mac, so its clock is the real clock.
            let truthNs = Double(sc_ticks_to_real_ns(ticks) - now)
            line += String(format: " · error vs truth %+.1f µs", (offsetNs - truthNs) / 1e3)
        }
        return line
    }

    // MARK: Lifecycle

    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.shutdown(reason: sig == SIGINT ? "SIGINT" : "SIGTERM") }
            source.resume()
            keepAlive.append(source)
        }
    }

    /// Stops and exits; status 1 when the run failed (scripts check it).
    private func shutdown(reason: String, status: Int32 = 0) {
        guard !stopping else { return }
        stopping = true
        log("stopping (\(reason))")
        teardown()
        if let path = options.virtualOutput { log("wrote \(path) and \(path).json") }
        exit(status)
    }

    private func fail(_ message: String) {
        guard !stopping else { return }
        log("error: \(message)")
        shutdown(reason: "error", status: 1)
    }

    private func teardown() {
        browser?.stop()
        session?.disconnect()
        engine?.stop()
        // Stopping the output finalizes a virtual WAV and writes its sidecar.
        if let output, output.isRunning { output.stop() }
        timeClient?.stop()
        timeServer?.stop()
    }

    private func log(_ message: String) {
        let elapsed = Double(HostClock.nowNs() - startNs) / 1e9
        print(String(format: "[%7.1fs] ", elapsed) + message)
    }
}

/// Small number formatters shared by the CLI and the UI.
enum Fmt {
    static func ms(_ value: Double, signed: Bool = false, digits: Int = 2) -> String {
        String(format: signed ? "%+.\(digits)f ms" : "%.\(digits)f ms", value)
    }

    /// m:ss (or h:mm:ss).
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let total = Int(max(0, seconds).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
