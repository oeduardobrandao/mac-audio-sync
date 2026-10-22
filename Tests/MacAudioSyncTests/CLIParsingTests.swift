import XCTest
@testable import MacAudioSyncKit

final class CLIParsingTests: XCTestCase {
    private func parse(_ line: String) throws -> CLIOptions {
        try CommandLineMode.parse(line.split(separator: " ").map(String.init))
    }

    private func assertError(_ line: String, contains fragment: String, file: StaticString = #filePath, line number: UInt = #line) {
        XCTAssertThrowsError(try parse(line), file: file, line: number) { error in
            XCTAssertTrue("\(error)".contains(fragment), "\"\(error)\" lacks \"\(fragment)\"", file: file, line: number)
        }
    }

    // MARK: shouldRun

    func testShouldRunOnlyForModeFlags() {
        let exe = "/Applications/MacAudioSync.app/Contents/MacOS/MacAudioSync"
        for flag in ["--host", "--speaker", "--clock-server", "--clock-client", "--analyze", "--help"] {
            XCTAssertTrue(CommandLineMode.shouldRun([exe, flag]), flag)
        }
        XCTAssertTrue(CommandLineMode.shouldRun([exe, "--speaker=auto"]))
        XCTAssertTrue(CommandLineMode.shouldRun([exe, "--volume", "0.5", "--host"]))
        XCTAssertFalse(CommandLineMode.shouldRun([exe]))
        XCTAssertFalse(CommandLineMode.shouldRun([]))
        // Arguments the system or Xcode pass to GUI apps.
        XCTAssertFalse(CommandLineMode.shouldRun([exe, "-psn_0_1234567"]))
        XCTAssertFalse(CommandLineMode.shouldRun([exe, "-NSDocumentRevisionsDebugMode", "YES"]))
        XCTAssertFalse(CommandLineMode.shouldRun([exe, "--volume", "0.5"]))
    }

    // MARK: Host

    func testHostDefaultsToClicksAndLocalPlayback() throws {
        let o = try parse("--host")
        XCTAssertEqual(o.mode, .host)
        XCTAssertEqual(o.hostSource, .clicks)
        XCTAssertTrue(o.playLocally)
        XCTAssertNil(o.name)
        XCTAssertNil(o.port)
        XCTAssertNil(o.virtualOutput)
        XCTAssertNil(o.durationSec)
        XCTAssertFalse(o.usesFakeClock)
    }

    func testHostWithFilesAndOptions() throws {
        let o = try parse("--host --files a.mp3 b.flac Music --no-local --name Studio --port 5000")
        XCTAssertEqual(o.mode, .host)
        XCTAssertEqual(o.hostSource, .files(["a.mp3", "b.flac", "Music"]))
        XCTAssertFalse(o.playLocally)
        XCTAssertEqual(o.name, "Studio")
        XCTAssertEqual(o.port, 5000)
    }

    func testFilesStopAtTheNextOption() throws {
        let o = try parse("--files x.wav --host --duration 5")
        XCTAssertEqual(o.hostSource, .files(["x.wav"]))
        XCTAssertEqual(o.durationSec, 5)
    }

    func testHostSystemAudioWithLatency() throws {
        let o = try parse("--host --system-audio --latency-ms 400")
        XCTAssertEqual(o.hostSource, .systemAudio)
        XCTAssertEqual(o.latencyMs, 400)
    }

    func testHostClickExplicit() throws {
        XCTAssertEqual(try parse("--host --click").hostSource, .clicks)
    }

    func testHostSourceErrors() {
        assertError("--host --click --system-audio", contains: "one source")
        assertError("--host --files", contains: "at least one file")
        assertError("--host --files --no-local", contains: "at least one file")
        assertError("--host --latency-ms 300", contains: "--system-audio")
        assertError("--host --system-audio --latency-ms 1", contains: "between")
        assertError("--host --port 0", contains: "valid port")
        assertError("--host --port 70000", contains: "valid port")
        assertError("--host --name", contains: "needs a value")
    }

    // MARK: Speaker

    func testSpeakerAutoAndAddress() throws {
        XCTAssertEqual(try parse("--speaker auto").mode, .speaker("auto"))
        XCTAssertEqual(try parse("--speaker 192.168.1.5:52740").mode, .speaker("192.168.1.5:52740"))
        XCTAssertEqual(try parse("--speaker=[fe80::1%en0]:52740").mode, .speaker("[fe80::1%en0]:52740"))
        let o = try parse("--speaker mac.local --name Kitchen --channel right --volume 0.25 --trim-ms -3.5")
        XCTAssertEqual(o.mode, .speaker("mac.local"))
        XCTAssertEqual(o.name, "Kitchen")
        XCTAssertEqual(o.channel, .right)
        XCTAssertEqual(o.volume, 0.25)
        XCTAssertEqual(o.trimMs, -3.5)
    }

    func testSpeakerErrors() {
        assertError("--speaker", contains: "address")
        assertError("--speaker --duration 3", contains: "address")
        assertError("--speaker auto --no-local", contains: "--host")
        assertError("--speaker auto --port 5", contains: "--port")
    }

    // MARK: Output and test hooks

    func testVirtualOutputAndFakeClock() throws {
        let o = try parse("--host --virtual-output /tmp/a.wav --duration 30 --fake-offset-ms 12.5 --fake-skew-ppm -40")
        XCTAssertEqual(o.virtualOutput, "/tmp/a.wav")
        XCTAssertEqual(o.durationSec, 30)
        XCTAssertEqual(o.fakeOffsetMs, 12.5)
        XCTAssertEqual(o.fakeSkewPpm, -40)
        XCTAssertTrue(o.usesFakeClock)
        XCTAssertTrue(try parse("--clock-client 127.0.0.1 --fake-skew-ppm 3").usesFakeClock)
    }

    func testChannelNames() throws {
        let expected: [String: ChannelMode] = ["stereo": .stereo, "left": .left, "right": .right, "mono": .mono,
                                               "swap": .swapped, "SWAPPED": .swapped]
        for (name, mode) in expected {
            XCTAssertEqual(try parse("--host --channel \(name)").channel, mode, name)
        }
        assertError("--host --channel center", contains: "--channel must be")
    }

    func testOutputValueErrors() {
        assertError("--host --volume 1.5", contains: "between 0 and 1")
        assertError("--host --volume loud", contains: "not a number")
        assertError("--host --trim-ms 5000", contains: "between")
        assertError("--host --duration 0", contains: "between")
        assertError("--host --duration nan", contains: "not a number")
        assertError("--clock-server --virtual-output x.wav", contains: "--host or --speaker")
        assertError("--analyze a.wav b.wav --duration 3", contains: "not --analyze")
    }

    // MARK: Clock modes

    func testClockServer() throws {
        let o = try parse("--clock-server --port 6000 --duration 2")
        XCTAssertEqual(o.mode, .clockServer)
        XCTAssertEqual(o.port, 6000)
        XCTAssertNil(try parse("--clock-server").port)
    }

    func testClockClientAddresses() throws {
        let d = CommandLineMode.defaultClockPort
        XCTAssertEqual(try parse("--clock-client 127.0.0.1:6000").mode, .clockClient(host: "127.0.0.1", port: 6000))
        XCTAssertEqual(try parse("--clock-client mac.local").mode, .clockClient(host: "mac.local", port: d))
        XCTAssertEqual(try parse("--clock-client [::1]:7000").mode, .clockClient(host: "::1", port: 7000))
        XCTAssertEqual(try parse("--clock-client fe80::1%en0").mode, .clockClient(host: "fe80::1%en0", port: d))
        assertError("--clock-client host:0", contains: "cannot parse")
        assertError("--clock-client [::1", contains: "cannot parse")
        assertError("--clock-client", contains: "host")
    }

    func testParseHostPort() {
        func p(_ s: String) -> String? {
            CommandLineMode.parseHostPort(s, defaultPort: 9).map { "\($0.host)|\($0.port)" }
        }
        XCTAssertEqual(p("a"), "a|9")
        XCTAssertEqual(p("a:1"), "a|1")
        XCTAssertEqual(p(" 10.0.0.2:65535 "), "10.0.0.2|65535")
        XCTAssertEqual(p("[fe80::1%en0]"), "fe80::1%en0|9")
        XCTAssertEqual(p("[fe80::1%en0]:80"), "fe80::1%en0|80")
        XCTAssertEqual(p("::1"), "::1|9")
        XCTAssertNil(p(""))
        XCTAssertNil(p(":80"))
        XCTAssertNil(p("a:"))
        XCTAssertNil(p("a:x"))
        XCTAssertNil(p("a:65536"))
        XCTAssertNil(p("[::1]x"))
    }

    // MARK: Analyze, help, general errors

    func testAnalyze() throws {
        XCTAssertEqual(try parse("--analyze a.wav b.wav").mode, .analyze(reference: "a.wav", other: "b.wav"))
        assertError("--analyze a.wav", contains: "two WAV files")
    }

    func testHelpWinsOverEverything() throws {
        XCTAssertEqual(try parse("--help").mode, .help)
        XCTAssertEqual(try parse("--host --help").mode, .help)
        XCTAssertEqual(try parse("-h").mode, .help)
    }

    func testModeErrors() {
        XCTAssertThrowsError(try CommandLineMode.parse([]))
        assertError("--volume 0.5", contains: "choose a mode")
        assertError("--host --speaker auto", contains: "only one mode")
        assertError("--host --bogus", contains: "unknown option --bogus")
        assertError("--host stray", contains: "unexpected argument 'stray'")
    }

    func testEqualsSyntax() throws {
        let o = try parse("--host --port=5001 --volume=0.5 --channel=mono")
        XCTAssertEqual(o.port, 5001)
        XCTAssertEqual(o.volume, 0.5)
        XCTAssertEqual(o.channel, .mono)
    }

    func testUsageMentionsEveryOption() {
        for flag in ["--host", "--click", "--files", "--system-audio", "--latency-ms", "--no-local", "--name", "--port",
                     "--speaker", "--clock-server", "--clock-client", "--virtual-output", "--duration",
                     "--fake-offset-ms", "--fake-skew-ppm", "--channel", "--volume", "--trim-ms", "--analyze", "--help"] {
            XCTAssertTrue(CommandLineMode.usage.contains(flag), flag)
        }
    }

    func testUsageExplainsKeysAndPairing() {
        let usage = CommandLineMode.usage
        // Headless hosts admit every Speaker; headless Speakers print the code an app Host asks for.
        XCTAssertTrue(usage.contains("without asking"), usage)
        XCTAssertTrue(usage.contains("pairing code"), usage)
        XCTAssertTrue(usage.contains("new key for every run"), usage)
        // An app Host asks again each run, and keeps the keys it allowed until they are forgotten.
        XCTAssertTrue(usage.contains("asks again on every run"), usage)
        XCTAssertTrue(usage.contains("Allowed Macs list until forgotten"), usage)
        XCTAssertFalse(usage.localizedCaseInsensitiveContains("device ID"), usage)
        XCTAssertFalse(usage.contains("deviceID"), usage)
    }

    func testHeadlessSpeakerSaysWhenAPrintedCodeStopsCounting() {
        var held = SpeakerStatus(connection: .connected)
        held.awaitingApproval = true
        held.pairingCode = "123 456"
        let shown = "waiting for the Host to accept this Mac · pairing code 123 456: allow it there only if it "
            + "shows the same code"
        let withdrawn = "pairing code 123 456 is no longer valid: don't allow it on the Host"
        XCTAssertEqual(CommandLineMode.pairingCodeLines(previous: nil, status: held), [shown])
        XCTAssertEqual(CommandLineMode.pairingCodeLines(previous: "123 456", status: held), [], "printed once")

        // The connection went (a retry follows) or the session gave up: the Host may still list it.
        let lost = SpeakerStatus(connection: .failed("timeout"))
        XCTAssertEqual(CommandLineMode.pairingCodeLines(previous: "123 456", status: lost), [withdrawn])
        var gaveUp = SpeakerStatus(connection: .failed("Pairing with Studio was interrupted too often."))
        gaveUp.stoppedRetrying = true
        XCTAssertEqual(CommandLineMode.pairingCodeLines(previous: "123 456", status: gaveUp), [withdrawn])

        // Straight to another code: the old one goes first.
        var next = held
        next.pairingCode = "654 321"
        XCTAssertEqual(CommandLineMode.pairingCodeLines(previous: "123 456", status: next),
                       [withdrawn, "waiting for the Host to accept this Mac · pairing code 654 321: allow it there "
                            + "only if it shows the same code"])

        // Accepted: the code did its job.
        let admitted = SpeakerStatus(connection: .connected, hostName: "Studio")
        XCTAssertEqual(CommandLineMode.pairingCodeLines(previous: "123 456", status: admitted), [])
    }

    // MARK: --files validation

    func testCheckFilesReportsEveryUnplayableArgument() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CLIFiles-\(UUID().uuidString)")
        let music = dir.appendingPathComponent("music")
        let empty = dir.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("song.wav")
        let inFolder = music.appendingPathComponent("a.mp3")
        let notes = dir.appendingPathComponent("notes.txt")
        for file in [song, inFolder, notes, empty.appendingPathComponent("cover.jpg")] {
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        }
        let missing = dir.appendingPathComponent("typo.flac").path

        let ok = CommandLineMode.checkFiles([song.path, music.path])
        XCTAssertEqual(ok.problems, [])
        XCTAssertEqual(ok.playable.map(\.lastPathComponent), ["song.wav", "a.mp3"])

        let bad = CommandLineMode.checkFiles([missing, notes.path, empty.path, song.path])
        XCTAssertEqual(bad.playable.map(\.lastPathComponent), ["song.wav"])
        XCTAssertEqual(bad.problems.count, 3)
        XCTAssertTrue(bad.problems[0].contains("typo.flac") && bad.problems[0].contains("no such file"), bad.problems[0])
        XCTAssertTrue(bad.problems[1].contains("not a supported audio file"), bad.problems[1])
        XCTAssertTrue(bad.problems[2].contains("no supported audio files"), bad.problems[2])
    }

    func testFormatters() {
        XCTAssertEqual(Fmt.clock(0), "0:00")
        XCTAssertEqual(Fmt.clock(61.9), "1:01")
        XCTAssertEqual(Fmt.clock(3725), "1:02:05")
        XCTAssertEqual(Fmt.clock(-3), "0:00")
        XCTAssertEqual(Fmt.clock(.nan), "--:--")
        XCTAssertEqual(Fmt.ms(1.234), "1.23 ms")
        XCTAssertEqual(Fmt.ms(0.5, signed: true, digits: 1), "+0.5 ms")
    }
}
