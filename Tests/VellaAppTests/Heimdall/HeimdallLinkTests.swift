import XCTest
import AppKit
@testable import Vella
@testable import VellaCore
import VellaTestSupport

/// An in-memory notification bus: records posts, delivers to observers on demand.
@MainActor final class MemoryHeimdallBus: HeimdallBus {
    var posts: [(name: String, object: String, info: [String: Any]?)] = []
    var handlers: [String: @MainActor ([AnyHashable: Any]?) -> Void] = [:]
    func post(_ name: String, object: String, userInfo: [String: Any]?) { posts.append((name, object, userInfo)) }
    func observe(_ name: String, object: String?, _ handler: @escaping @MainActor ([AnyHashable: Any]?) -> Void) { handlers[name] = handler }
    func deliver(_ name: String, _ info: [AnyHashable: Any]? = nil) { handlers[name]?(info) }
    func states() -> [[String: Any]] { posts.filter { $0.name == HeimdallNames.dictationState }.compactMap(\.info) }
    /// The fake server runs in this process, so the default pid passes the peer check.
    func ready(_ socket: String, pid: Int = Int(getpid()), app: String = HeimdallApp.personal) {
        deliver(HeimdallNames.asr, ["v": 1, "state": "ready", "socket": socket, "model": "parakeet-v3-ultra", "pid": pid, "sent": 1.0, "app": app])
    }
    func gone(pid: Int = Int(getpid()), app: String = HeimdallApp.personal) {
        deliver(HeimdallNames.asr, ["v": 1, "state": "gone", "socket": "", "model": "parakeet-v3-ultra", "pid": pid, "app": app])
    }
}

private final class TestRegistrar: ShortcutRegistrar {
    var registered: ShortcutConfiguration?
    func register(_ config: ShortcutConfiguration, onPress: @escaping () -> Void, onRelease: @escaping () -> Void) throws { registered = config }
    func unregister() { registered = nil }
}

@MainActor final class HeimdallLinkTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vella-heimdall-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Channel 1

    func testLaunchAsksForHeimdallsModelAndSaysHelloAndAnswersItsQuery() {
        let bus = MemoryHeimdallBus()
        let link = HeimdallLink(bus: bus, announcesDictation: true)
        link.start()
        XCTAssertTrue(bus.posts.contains { $0.name == HeimdallNames.asrQuery && $0.object == "dev.vella.dictation" })
        XCTAssertEqual(bus.states().map { $0["reason"] as? String }, ["hello"])
        XCTAssertEqual(bus.posts.first { $0.name == HeimdallNames.dictationState }?.object, "dev.vella.dictation")
        bus.deliver(HeimdallNames.vellaQuery)
        XCTAssertEqual(bus.states().map { $0["reason"] as? String }, ["hello", "hello"])
        XCTAssertEqual(bus.states().last?["state"] as? String, "off")
    }
    func testAQAOrLabInstanceNeverSpeaksForTheUsersVella() {
        let bus = MemoryHeimdallBus()
        let link = HeimdallLink(bus: bus, announcesDictation: false)
        link.start()
        bus.deliver(HeimdallNames.vellaQuery)
        XCTAssertTrue(bus.states().isEmpty)
        XCTAssertNil(bus.handlers[HeimdallNames.vellaQuery])
        XCTAssertTrue(bus.posts.contains { $0.name == HeimdallNames.asrQuery }, "it still borrows Heimdall's model")
    }
    func testHelloOnShortcutChange() {
        let bus = MemoryHeimdallBus()
        let link = HeimdallLink(bus: bus, announcesDictation: true)
        let engine = ShortcutEngine(configuration: .default, sinks: .init(start: {}, finish: {}, cancel: {}, isRecording: { false }, isBusy: { false }))
        let manager = ShortcutManager(engine: engine, store: ShortcutStore(), registrar: TestRegistrar())
        link.announcer?.shortcut = { shortcutSignalFields(manager.workingConfiguration) }
        manager.onBindingChange = { link.announcer?.shortcutMayHaveChanged() }
        link.start()
        let hold = ShortcutConfiguration(trigger: .modifierOnly(key: .option, side: .right), behavior: .holdToTalk)
        XCTAssertTrue(manager.apply(hold))
        let states = bus.states()
        XCTAssertEqual(states.map { $0["reason"] as? String }, ["hello", "hello"])
        XCTAssertEqual(try JSONDecoder().decode(ShortcutConfiguration.self, from: Data((states.last?["shortcut"] as? String ?? "").utf8)), hold)
        XCTAssertEqual(states.last?["shortcutLabel"] as? String, ShortcutLabels.display(hold))
        XCTAssertTrue(manager.apply(hold))
        XCTAssertEqual(bus.states().count, 2, "re-applying the same binding sends no hello")
    }

    private func controller(request: SessionTranscriber.Request? = nil) throws -> DictationController {
        let permission = InsertionPermission(isTrusted: { true }, prompt: {}, history: PermissionPromptHistory(read: { true }, write: {}))
        return DictationController(
            insertionPermission: permission, pasteboard: NSPasteboard.withUniqueName(), stopCapture: { _ in }, transcriptionRequest: request,
            configurationURL: root.appendingPathComponent("config.json"), captureDestination: { { "test: no destination" } },
            backend: Backend(runtime: try Runtime.isolated(root)), monitorDefaultInput: false)
    }

    func testControllerPhasesDriveTheSignal() throws {
        let bus = MemoryHeimdallBus()
        let link = HeimdallLink(bus: bus, announcesDictation: true)
        let model = try controller(); defer { model.shutdown() }
        model.heimdall = link
        link.start()
        // A Get or a recovery prepares too: not a dictation.
        model.update(.preparing, "Getting a model")
        model.update(.idle, "")
        // A press: preparing (on at once), recording, then Finish (off before transcription).
        model.beginCaptureSignal()
        model.update(.preparing, "Checking microphone permission…")
        model.update(.recording, "")
        model.update(.transcribing, "")
        model.update(.success, "")
        let reasons = bus.states().map { $0["reason"] as? String }
        XCTAssertEqual(reasons, ["hello", "start", "stop"])
        let start = bus.states()[1], stop = bus.states()[2]
        XCTAssertEqual(start["state"] as? String, "on"); XCTAssertEqual(stop["state"] as? String, "off")
        XCTAssertEqual(start["session"] as? String, stop["session"] as? String)
        XCTAssertEqual(start["mode"] as? String, "dictation")
        // A press that cannot record (no microphone permission): on, then off.
        model.beginCaptureSignal()
        model.update(.preparing, "")
        model.update(.failed, "Allow Vella under System Settings → Privacy & Security → Microphone.")
        XCTAssertEqual(bus.states().suffix(2).map { $0["reason"] as? String }, ["start", "stop"])
        // Quit while recording: stop, then quit.
        model.beginCaptureSignal(); model.update(.preparing, ""); model.update(.recording, "")
        model.cancel()
        link.announcer?.quit()
        XCTAssertEqual(bus.states().suffix(3).map { $0["reason"] as? String }, ["start", "stop", "quit"])
    }

    // MARK: Channel 2

    /// A finished one-segment dictation recorded with `model` (a path; empty: none selected).
    /// Recorded with Heimdall's row chosen unless `source` says otherwise.
    private func session(model: String = "/models/parakeet-ultra", seconds: Double = 1, source: DictationSource? = .heimdall) throws -> RecordingSession {
        var config = Configuration(model: model); config.dictationSource = source
        let session = try RecordingSession(root: root.appendingPathComponent("Recordings"), config: config)
        let writer = try SegmentedPCMWriter(session: session)
        let samples = (0..<Int(seconds * 16_000)).map { Float(0.1 * sin(Double($0) * 0.17)) }
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.finish(userStopped: true)
        return session
    }
    /// Counts the requests Vella's own model served.
    final class OwnModel {
        var calls = 0
        var request: SessionTranscriber.Request {
            { _, _ in
                self.calls += 1; return "own model text"
            }
        }
    }
    struct Rig {
        let bus: MemoryHeimdallBus
        let link: HeimdallLink
        let model: DictationController
        let own: OwnModel
        let lastDictation: () -> LastDictationStatus?
        let borrowChanges: () -> [String?]
        /// The process with this pid exits (what the exit watch reports).
        let exit: (Int) -> Void
        /// The pids being watched.
        let watched: () -> Set<Int>
    }
    private func rig(timeout: Double? = nil) throws -> Rig {
        let bus = MemoryHeimdallBus()
        let link = HeimdallLink(bus: bus, announcesDictation: false)
        link.findInstalled = { false }
        link.currentConfiguration = {
            var c = Configuration(model: "/models/parakeet-ultra"); c.dictationSource = .heimdall; return c
        }
        link.acceptAnnouncement = { _ in true } // the fake server lives in /tmp, not Heimdall's support folder
        if let timeout { link.exchange = { try await HeimdallASRClient.transcribe(socket: $0, samples: $1, timeout: timeout, peer: $2) } }
        link.busyPause = 1_000_000
        var last: LastDictationStatus?
        var changes: [String?] = []
        link.onLastDictation = { last = $0 }
        link.onBorrowChange = { now, _ in changes.append(now) }
        link.familyName = { _ in "Parakeet v3 Ultra" }
        var exits: [Int: @MainActor () -> Void] = [:]
        final class Token {
            let release: () -> Void
            init(_ release: @escaping () -> Void) { self.release = release }
            deinit { release() }
        }
        link.watchExit = { pid, exited in
            exits[pid] = exited
            return Token { exits[pid] = nil }
        }
        let own = OwnModel()
        let model = try controller(request: own.request)
        model.heimdall = link
        link.start()
        return Rig(
            bus: bus, link: link, model: model, own: own, lastDictation: { last }, borrowChanges: { changes }, exit: { exits[$0]?() },
            watched: { Set(exits.keys) })
    }
    private func dictate(_ rig: Rig, model path: String = "/models/parakeet-ultra", source: DictationSource? = .heimdall) async throws {
        let s = try session(model: path, source: source)
        rig.model.labTranscribe(s)
        for _ in 0..<1000 where rig.model.phase == .transcribing || rig.model.phase == .preparing { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testWithoutHeimdallVellasOwnModelServesAndNothingElseChanges() async throws {
        let r = try rig(); defer { r.model.shutdown() }
        try await dictate(r)
        XCTAssertEqual(r.model.phase, .success)
        XCTAssertEqual(r.model.lastText, "own model text")
        XCTAssertEqual(r.own.calls, 1)
        XCTAssertEqual(r.lastDictation()?.path, "vella")
        XCTAssertNil(r.lastDictation()?.fallback)
        XCTAssertEqual(r.link.borrow.label, "absent")
        XCTAssertEqual(r.borrowChanges(), [], "no residency change")
    }
    func testReadyHeimdallServesUltraDictations() async throws {
        let server = try FakeHeimdallServer(reply: .ok("  borrowed   text ")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        XCTAssertEqual(r.borrowChanges(), ["parakeet-v3-ultra"], "Vella's own copy is released")
        try await dictate(r)
        XCTAssertEqual(r.model.phase, .success)
        XCTAssertEqual(r.model.lastText, "borrowed text")
        XCTAssertEqual(r.own.calls, 0, "Vella's own model is never asked")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(server.requests.first?.samples, 16_000, "the segment's 16 kHz mono audio")
        XCTAssertEqual(r.lastDictation()?.path, "heimdall")
        XCTAssertEqual(r.lastDictation()?.model, "parakeet-v3-ultra")
    }
    /// Speech with pauses, cut by the recorder at the first pause after 5 s: several segments.
    private func segmentedSession() throws -> RecordingSession {
        var config = Configuration(model: "/models/parakeet-ultra"); config.dictationSource = .heimdall
        let session = try RecordingSession(root: root.appendingPathComponent("Recordings"), config: config)
        let writer = try SegmentedPCMWriter(session: session)
        var samples: [Float] = []
        for _ in 0..<3 {
            samples += (0..<(6 * 16_000)).map { Float(0.1 * sin(Double($0) * 0.17)) }
            samples += [Float](repeating: 0, count: 16_000)
        }
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.finish(userStopped: true)
        return session
    }
    /// The whole dictation is one round trip: no request per segment, no overlap sent twice, nothing before it.
    func testOneRequestPerDictation() async throws {
        let server = try FakeHeimdallServer(reply: .ok("whole dictation")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        let s = try segmentedSession()
        XCTAssertGreaterThan(s.manifest.segments.count, 2, "the fixture must cut into several segments")
        let newFrames = s.manifest.segments.enumerated().reduce(0) { $0 + ($1.offset == 0 ? $1.element.frames : $1.element.frames - $1.element.overlapFrames) }
        XCTAssertTrue(r.model.labTranscribe(s))
        for _ in 0..<1000 where r.model.phase == .transcribing { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(r.model.phase, .success)
        XCTAssertEqual(r.model.lastText, "whole dictation")
        XCTAssertEqual(server.requests.count, 1, "one connection, one request")
        XCTAssertEqual(server.requests.first?.samples, newFrames, "every sample once")
        XCTAssertEqual(r.model.lastRoute?.requests, 1)
        XCTAssertEqual(r.own.calls, 0)
        XCTAssertEqual(s.manifest.state, "transcribed")
    }
    func testOtherModelsAndStreamingAreUnaffected() async throws {
        let server = try FakeHeimdallServer(reply: .ok("borrowed")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        try await dictate(r, source: .own)
        XCTAssertEqual(r.own.calls, 1, "an explicit model of Vella's own never asks Heimdall")
        XCTAssertTrue(server.requests.isEmpty)
        var streaming = Configuration(model: "/models/nemotron"); streaming.mode = .streaming; streaming.dictationSource = .heimdall
        XCTAssertNil(r.link.socket(for: streaming), "streaming never borrows")
    }
    private func assertFallsBack(_ reply: FakeHeimdallServer.Reply, code: String, timeout: Double? = nil) async throws {
        let server = try FakeHeimdallServer(reply: reply); defer { server.stop() }
        let r = try rig(timeout: timeout); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        try await dictate(r)
        XCTAssertEqual(r.model.phase, .success, "\(code): the dictation still completes")
        XCTAssertEqual(r.model.lastText, "own model text")
        XCTAssertEqual(r.own.calls, 1)
        XCTAssertEqual(r.lastDictation()?.path, "vella")
        XCTAssertEqual(r.lastDictation()?.fallback, code)
        XCTAssertEqual(r.link.borrow.label, "unavailable")
        XCTAssertEqual(r.borrowChanges(), ["parakeet-v3-ultra", nil], "normal residency returns")
        // Unavailable until the next ready: the next dictation does not try Heimdall.
        server.setReply(.ok("borrowed again"))
        try await dictate(r)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(r.own.calls, 2)
        r.bus.ready(server.path)
        try await dictate(r)
        XCTAssertEqual(r.model.lastText, "borrowed again")
        XCTAssertEqual(server.requests.count, 2)
    }
    func testUnavailableFallsBack() async throws { try await assertFallsBack(.error("unavailable"), code: "unavailable") }
    /// Review of 2.2.1 (8 Nov): a moment of `busy` used to fail the dictation over to Vella's own model and keep
    /// Heimdall unavailable for a minute (a Get offer for every dictation then, without an own copy).
    func testAMomentOfBusyIsWaitedForAndNeverMarksHeimdallUnavailable() async throws {
        let server = try FakeHeimdallServer(reply: .error("busy")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        var calls = 0
        r.link.exchange = { [server] socket, samples, peer in
            calls += 1
            if calls == 3 { server.setReply(.ok("after busy")) }
            return try await HeimdallASRClient.transcribe(socket: socket, samples: samples, peer: peer)
        }
        try await dictate(r)
        XCTAssertEqual(r.model.lastText, "after busy")
        XCTAssertEqual(r.lastDictation()?.path, "heimdall")
        XCTAssertEqual(r.own.calls, 0)
        // Busy for longer than the wait: that dictation uses Vella's own copy; Heimdall stays available for the next.
        server.setReply(.error("busy"))
        r.link.exchange = { try await HeimdallASRClient.transcribe(socket: $0, samples: $1, peer: $2) }
        try await dictate(r)
        XCTAssertEqual(r.model.phase, .success)
        XCTAssertEqual(r.model.lastText, "own model text")
        XCTAssertEqual(r.lastDictation()?.fallback, "busy")
        XCTAssertEqual(r.link.borrow.label, "ready", "busy is not a failure")
        server.setReply(.ok("borrowed again"))
        try await dictate(r)
        XCTAssertEqual(r.model.lastText, "borrowed again")
    }
    func testGarbageFallsBack() async throws { try await assertFallsBack(.garbage, code: "invalid_reply") }
    func testSilenceFallsBackAfterTheDeadline() async throws { try await assertFallsBack(.silence, code: "timeout", timeout: 0.3) }
    func testHeimdallQuittingMidRequestFallsBack() async throws { try await assertFallsBack(.close, code: "invalid_reply") }
    func testAStaleSocketFallsBack() async throws {
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready("/tmp/vh-stale-\(UUID().uuidString.prefix(6)).sock")
        try await dictate(r)
        XCTAssertEqual(r.model.phase, .success)
        XCTAssertEqual(r.lastDictation()?.fallback, "connect")
        XCTAssertEqual(r.own.calls, 1)
    }
    func testHeimdallGoneMidSession() async throws {
        let server = try FakeHeimdallServer(reply: .ok("borrowed")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        try await dictate(r)
        XCTAssertEqual(r.lastDictation()?.path, "heimdall")
        r.bus.gone()
        XCTAssertEqual(r.borrowChanges(), ["parakeet-v3-ultra", nil])
        XCTAssertEqual(r.link.borrow.label, "absent")
        try await dictate(r)
        XCTAssertEqual(r.lastDictation()?.path, "vella")
        XCTAssertNil(r.lastDictation()?.fallback, "gone is not a failure")
        XCTAssertEqual(server.requests.count, 1)
    }
    func testWithoutAModelOfItsOwnVellaBorrowsInsteadOfOfferingADownload() async throws {
        let server = try FakeHeimdallServer(reply: .ok("first words")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(server.path)
        try await dictate(r, model: "", source: nil)
        XCTAssertEqual(r.model.phase, .success, "never chose, Heimdall detected: its model is the default")
        XCTAssertEqual(r.model.lastText, "first words")
        XCTAssertNil(r.model.pendingModelRequest)
        // When Heimdall then fails, the recording waits for a model as it did before.
        server.setReply(.error("unavailable"))
        r.bus.ready(server.path)
        try await dictate(r, model: "", source: nil)
        XCTAssertEqual(r.model.phase, .failed)
        XCTAssertEqual(r.model.savedSession?.manifest.failureCode, "no_model")
        XCTAssertEqual(r.own.calls, 0)
    }

    /// Each edition is trusted only at its own fixed path and only from a process signed as that edition, so the
    /// personal build, Heimdall T3 and the public alpha can never be taken for each other.
    func testEachEditionIsTrustedOnlyAtItsOwnPathWithItsOwnSignature() throws {
        let home = "/tmp/vh-h-\(UUID().uuidString.prefix(6))" // short: socket paths stay under 104 bytes
        defer { try? FileManager.default.removeItem(atPath: home) }
        var servers: [String: FakeHeimdallServer] = [:]
        defer { servers.values.forEach { $0.stop() } }
        for app in HeimdallApp.bundleIdentifiers {
            let path = HeimdallApp.socketPath(app: app, home: home)!
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            servers[app] = try FakeHeimdallServer(reply: .ok("x"), path: path)
        }
        let personal = HeimdallApp.socketPath(app: HeimdallApp.personal, home: home)!
        let alpha = HeimdallApp.socketPath(app: HeimdallApp.publicAlpha, home: home)!
        let t3 = HeimdallApp.socketPath(app: HeimdallApp.t3, home: home)!
        XCTAssertEqual(Set([personal, alpha, t3]).count, 3)
        XCTAssertFalse(alpha.contains("/Heimdall/"), "the public alpha never uses the personal edition's folder")
        XCTAssertFalse(t3.contains("/Heimdall/"), "Heimdall T3 never uses the personal edition's folder")
        let signedAs: (String) -> (Int) -> String? = { app in { _ in app } }
        func a(_ socket: String, _ app: String) -> HeimdallAnnouncement { .init(state: .ready, socket: socket, model: HeimdallNames.sharedModel, pid: 42, app: app) }
        XCTAssertTrue(HeimdallLink.trusted(a(personal, HeimdallApp.personal), home: home, identity: signedAs(HeimdallApp.personal)))
        XCTAssertTrue(HeimdallLink.trusted(a(alpha, HeimdallApp.publicAlpha), home: home, identity: signedAs(HeimdallApp.publicAlpha)))
        XCTAssertFalse(
            HeimdallLink.trusted(a(personal, HeimdallApp.publicAlpha), home: home, identity: signedAs(HeimdallApp.publicAlpha)),
            "the alpha announcing the personal socket")
        XCTAssertFalse(
            HeimdallLink.trusted(a(alpha, HeimdallApp.personal), home: home, identity: signedAs(HeimdallApp.personal)),
            "the personal build announcing the alpha's socket")
        XCTAssertFalse(
            HeimdallLink.trusted(a(personal, HeimdallApp.personal), home: home, identity: signedAs(HeimdallApp.publicAlpha)),
            "a process signed as the other edition")
        XCTAssertTrue(HeimdallLink.trusted(a(t3, HeimdallApp.t3), home: home, identity: signedAs(HeimdallApp.t3)))
        XCTAssertFalse(
            HeimdallLink.trusted(a(personal, HeimdallApp.t3), home: home, identity: signedAs(HeimdallApp.t3)),
            "T3 announcing the personal socket")
        XCTAssertFalse(
            HeimdallLink.trusted(a(t3, HeimdallApp.personal), home: home, identity: signedAs(HeimdallApp.personal)),
            "the personal build announcing T3's socket")
        XCTAssertFalse(
            HeimdallLink.trusted(a(t3, HeimdallApp.t3), home: home, identity: signedAs(HeimdallApp.personal)),
            "a process signed as the personal build announcing as T3")
        XCTAssertFalse(HeimdallLink.trusted(a(personal, HeimdallApp.personal), home: home, identity: { _ in nil }), "an unsigned process")
        XCTAssertNil(
            HeimdallAnnouncement(userInfo: ["v": 1, "state": "ready", "socket": personal, "model": "parakeet-v3-ultra", "pid": 42]),
            "a ready that names no edition")
    }
    /// Both editions ready: Vella borrows from the personal one and says so; the alpha announcing again or going away
    /// changes nothing; when the personal one goes, the alpha serves and the status names it.
    func testWithBothEditionsReadyThePersonalOneServesAndIsNamed() throws {
        var state = HeimdallBorrowState()
        state.receive(.init(state: .ready, socket: "/p", model: HeimdallNames.sharedModel, pid: 1, app: HeimdallApp.publicAlpha))
        XCTAssertEqual(state.ready?.app, HeimdallApp.publicAlpha)
        state.receive(.init(state: .ready, socket: "/q", model: HeimdallNames.sharedModel, pid: 2, app: HeimdallApp.personal))
        XCTAssertEqual(state.socket(for: HeimdallNames.sharedModel), "/q")
        state.failed("busy", for: state.ready)
        state.receive(.init(state: .ready, socket: "/p", model: HeimdallNames.sharedModel, pid: 1, app: HeimdallApp.publicAlpha))
        XCTAssertTrue(state.unavailable, "the other edition announcing does not clear the personal one's failure")
        state.receive(.init(state: .gone, socket: "", model: HeimdallNames.sharedModel, pid: 1, app: HeimdallApp.publicAlpha))
        XCTAssertEqual(state.ready?.app, HeimdallApp.personal, "the alpha leaving changes nothing")
        state.receive(.init(state: .ready, socket: "/p", model: HeimdallNames.sharedModel, pid: 1, app: HeimdallApp.publicAlpha))
        state.receive(.init(state: .gone, socket: "", model: HeimdallNames.sharedModel, pid: 2, app: HeimdallApp.personal))
        XCTAssertFalse(state.unavailable, "a change of Heimdall clears the old one's failure")
        XCTAssertEqual(state.socket(for: HeimdallNames.sharedModel), "/p")
        XCTAssertEqual(HeimdallApp.name(app: state.ready?.app), "Heimdall Alpha")
    }

    func testAnotherProcessCannotPoseAsHeimdall() async throws {
        let server = try FakeHeimdallServer(reply: .ok("forged")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.link.acceptAnnouncement = { HeimdallLink.trusted($0) }
        r.bus.ready(server.path)
        XCTAssertEqual(r.link.borrow.label, "absent", "a socket outside Heimdall's folder is ignored")
        XCTAssertFalse(heimdallSocketAcceptable(server.path, expected: server.path + ".other"))
        XCTAssertTrue(heimdallSocketAcceptable(server.path, expected: server.path), "the real socket: user-owned, 0600")
        // A socket whose peer is not the announcing process.
        r.link.acceptAnnouncement = { _ in true }
        r.bus.ready(server.path, pid: 1)
        try await dictate(r)
        XCTAssertEqual(r.lastDictation()?.fallback, "connect")
        XCTAssertEqual(r.model.lastText, "own model text")
    }
    func testALinkToTheSocketIsRefusedJustBeforeConnecting() async throws {
        let server = try FakeHeimdallServer(reply: .ok("via a link")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        let link = "/tmp/vh-link-\(UUID().uuidString.prefix(6)).sock"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: server.path)
        defer { try? FileManager.default.removeItem(atPath: link) }
        r.bus.ready(link)
        try await dictate(r)
        XCTAssertEqual(r.lastDictation()?.fallback, "connect")
        XCTAssertTrue(server.requests.isEmpty)
    }
    func testACrashedHeimdallIsNotReportedPresent() {
        let r = try? rig(); defer { r?.model.shutdown() }
        guard let r else { return XCTFail() }
        r.bus.ready("/tmp/vh-crashed.sock", pid: 999_999) // no such process: it crashed without saying gone
        XCTAssertEqual(r.link.presence, .offline)
        r.bus.ready("/tmp/vh-crashed.sock")
        XCTAssertEqual(r.link.presence, .present)
    }
    /// Toby's history (21 Nov): the running Heimdall first. A personal build that crashed without saying gone gives way
    /// to the running Heimdall T3: present, named, and its socket is the one dictation uses.
    func testACrashedPersonalBuildGivesWayToTheRunningHeimdallT3() {
        let r = try? rig(); defer { r?.model.shutdown() }
        guard let r else { return XCTFail() }
        r.link.processAlive = { $0 != 999_998 }
        r.bus.ready("/tmp/vh-t3.sock", app: HeimdallApp.t3)
        r.bus.ready("/tmp/vh-personal.sock", pid: 999_998)
        XCTAssertEqual(r.link.presence, .present)
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.t3)
        XCTAssertEqual(r.link.borrow.ready?.socket, "/tmp/vh-t3.sock")
        XCTAssertEqual(r.link.borrowLabel, "Parakeet v3 Ultra via Heimdall T3", "the header names the edition that serves")
    }
    /// Review of the T3 handover (21 Nov, neon S7 and opus N5): the personal build crashes after both announced. Reading
    /// the menu header or the row changes nothing (no residency change from a getter); its process exiting hands over at
    /// once, with no request or menu: the header names Heimdall T3, and the crashed one's failure and its reason go
    /// with it.
    func testAPersonalBuildCrashingLaterHandsOverToHeimdallT3OnItsExit() async throws {
        let server = try FakeHeimdallServer(reply: .ok("from t3")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        var personalAlive = true
        r.link.processAlive = { $0 == 999_998 ? personalAlive : true }
        r.bus.ready("/tmp/vh-stale-\(UUID().uuidString.prefix(6)).sock", pid: 999_998)
        try await dictate(r)
        XCTAssertEqual(r.lastDictation()?.fallback, "connect")
        XCTAssertEqual(r.link.borrow.lastFailure, "connect")
        r.bus.ready(server.path, app: HeimdallApp.t3)
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.personal, "both running: the personal build serves")
        XCTAssertEqual(r.link.borrow.label, "unavailable", "T3 announcing leaves the personal build's failure standing")
        XCTAssertEqual(r.watched(), [999_998, Int(getpid())], "each running edition is watched")
        let changes = r.borrowChanges()
        personalAlive = false
        _ = r.link.presence
        _ = r.link.borrowLabel
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.personal, "a getter never changes the borrow")
        XCTAssertEqual(r.borrowChanges(), changes)
        r.exit(999_998)
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.t3)
        XCTAssertEqual(r.link.borrow.label, "ready")
        XCTAssertNil(r.link.borrow.lastFailure, "the crashed edition's failure goes with it")
        XCTAssertEqual(r.link.presence, .present)
        XCTAssertEqual(r.link.borrowLabel, "Parakeet v3 Ultra via Heimdall T3")
        XCTAssertEqual(r.borrowChanges().last, HeimdallNames.sharedModel, "dictation borrows again")
        XCTAssertEqual(r.watched(), [Int(getpid())], "the exited one is no longer watched")
        try await dictate(r)
        XCTAssertEqual(r.model.lastText, "from t3")
        XCTAssertEqual(r.lastDictation()?.path, "heimdall")
    }
    /// Review of the T3 handover (21 Nov, sol S5): the personal build crashes after both announced and nothing else
    /// happens (no exit report, no menu, no dictation). A file request still goes to the running Heimdall T3, not the
    /// crashed build's socket.
    func testAFileRequestAfterThePersonalBuildCrashedGoesToTheRunningHeimdallT3() async throws {
        let server = try FakeHeimdallServer(reply: .ok("file via t3")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        var personalAlive = true
        r.link.processAlive = { $0 == 999_998 ? personalAlive : true }
        r.bus.ready(server.path, app: HeimdallApp.t3)
        r.bus.ready("/tmp/vh-personal-\(UUID().uuidString.prefix(6)).sock", pid: 999_998)
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.personal)
        personalAlive = false
        let shared = APIModel(id: HeimdallNames.sharedModel, name: "Parakeet v3 Ultra", precision: "", path: "")
        XCTAssertEqual(r.link.fileSocket(for: shared, options: TranscriptionOptions(), vocabularyWords: { 0 }), server.path)
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.t3)
        var heimdallOnly = shared; heimdallOnly.heimdallOnly = true
        XCTAssertEqual(r.link.fileSocket(for: heimdallOnly, options: TranscriptionOptions(), vocabularyWords: { nil }), server.path)
        XCTAssertNil(
            r.link.fileSocket(for: shared, options: TranscriptionOptions(), vocabularyWords: { 3 }), "the user's vocabulary: Vella's own model")
        XCTAssertNil(r.link.fileSocket(for: heimdallOnly, options: TranscriptionOptions(words: ["Vella"]), vocabularyWords: { 0 }))
        let text = try await r.link.transcribe(samples: [Float](repeating: 0.1, count: 16_000), socket: server.path, marksFailure: false)
        XCTAssertEqual(text, "file via t3")
        r.link.labRoute = .heimdall
        XCTAssertNil(r.link.fileSocket(for: shared, options: TranscriptionOptions(), vocabularyWords: { 0 }), "never in lab runs")
    }
    /// Review of the T3 handover (21 Nov, sol S6): Heimdall T3 replies busy and the personal build announces during the
    /// pause. The retry still goes to T3's socket with T3's pid as the expected peer, and a failure there is T3's, not
    /// the personal build's. A socket no running edition announces any more is not connected to at all.
    func testABusyRetryKeepsTheSocketAndPidItAskedTogether() async throws {
        let server = try FakeHeimdallServer(reply: .ok("")); defer { server.stop() } // T3's socket file (replies come from `exchange`)
        let r = try rig(); defer { r.model.shutdown() }
        r.link.processAlive = { _ in true }
        let t3 = server.path
        r.bus.ready(t3, app: HeimdallApp.t3)
        var asked: [(socket: String, peer: Int32?)] = []
        var finally: Result<HeimdallTranscript, Error> = .success(.init(text: "after busy"))
        r.link.exchange = { [bus = r.bus] socket, _, peer in
            asked.append((socket, peer))
            if asked.count == 1 {
                bus.ready("/tmp/vh-personal-\(UUID().uuidString.prefix(6)).sock", pid: 999_997)
                throw HeimdallASRError.rejected("busy")
            }
            return try finally.get()
        }
        let samples = [Float](repeating: 0.1, count: 16_000)
        let text = try await r.link.transcribe(samples: samples, socket: t3)
        XCTAssertEqual(text, "after busy")
        XCTAssertEqual(r.link.borrow.ready?.app, HeimdallApp.personal, "the personal build is the one in use now")
        XCTAssertEqual(asked.map(\.socket), [t3, t3])
        XCTAssertEqual(asked.map(\.peer), [getpid(), getpid()], "T3's pid on every attempt")
        // Busy, then T3 fails: the personal build stays available.
        asked = []
        r.bus.ready(t3, app: HeimdallApp.t3)
        finally = .failure(HeimdallASRError.connect("closed"))
        do { _ = try await r.link.transcribe(samples: samples, socket: t3); XCTFail("T3 failed") } catch {}
        XCTAssertEqual(asked.map(\.peer), [getpid(), getpid()])
        XCTAssertEqual(r.link.borrow.label, "ready", "T3's failure does not disable the personal build")
        // Busy, then T3 leaves during the pause: the retry connects nowhere.
        asked = []
        r.link.exchange = { [bus = r.bus] socket, _, peer in
            asked.append((socket, peer))
            bus.gone(app: HeimdallApp.t3)
            throw HeimdallASRError.rejected("busy")
        }
        do { _ = try await r.link.transcribe(samples: samples, socket: t3); XCTFail("T3 left") } catch {
            XCTAssertEqual((error as? HeimdallASRError)?.code, "connect")
        }
        XCTAssertEqual(asked.count, 1, "no attempt at a socket no running edition announces")
        XCTAssertEqual(r.link.borrow.label, "ready")
    }
    /// The real exit watch: a process that exits is reported on the main actor, and one already gone at once.
    func testTheExitWatchReportsAProcessThatExits() async throws {
        try Integration.require()
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        let exited = expectation(description: "exit reported")
        let watch = HeimdallLink.processExitWatch(pid: Int(sleeper.processIdentifier)) { exited.fulfill() }
        sleeper.terminate()
        await fulfillment(of: [exited], timeout: 5)
        sleeper.waitUntilExit()
        let gone = expectation(description: "an exited process is reported at once")
        let late = HeimdallLink.processExitWatch(pid: Int(sleeper.processIdentifier)) { gone.fulfill() }
        await fulfillment(of: [gone], timeout: 5)
        withExtendedLifetime((watch, late)) {}
    }
    func testTestsAndBareBinariesNeverReachARealHeimdall() throws {
        let model = try controller(); defer { model.shutdown() }
        let delegate = AppDelegate(
            model: model,
            shortcutManager: ShortcutManager(
                engine: ShortcutEngine(configuration: .default, sinks: .init(start: {}, finish: {}, cancel: {}, isRecording: { false }, isBusy: { false })),
                store: ShortcutStore(), registrar: TestRegistrar()))
        delegate.startHeimdall(announcesDictation: true)
        let link = try XCTUnwrap(delegate.heimdall)
        XCTAssertTrue(link.bus is SilentHeimdallBus, "under XCTest nothing is posted to the real center")
        XCTAssertNil(link.announcer, "nor announced")
    }
    func testAFailureFromAnEarlierHeimdallLeavesTheNewOneAvailable() async throws {
        let server = try FakeHeimdallServer(reply: .ok("new")); defer { server.stop() }
        let old = try FakeHeimdallServer(reply: .ok("old")); defer { old.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.bus.ready(old.path, pid: Int(getpid()))
        // The request to the old socket fails while the new Heimdall announces.
        var calls = 0
        r.link.exchange = { [bus = r.bus, path = server.path] socket, samples, peer in
            calls += 1
            guard calls > 1 else { bus.ready(path); throw HeimdallASRError.connect("closed") }
            return try await HeimdallASRClient.transcribe(socket: socket, samples: samples, peer: peer)
        }
        try await dictate(r)
        XCTAssertEqual(r.link.borrow.label, "ready", "the newer Heimdall is not marked unavailable")
        XCTAssertEqual(r.lastDictation()?.path, "heimdall", "and it serves the rest of the dictation")
        XCTAssertEqual(r.model.lastText, "new")
    }
    /// Review of 2.2.1 (8 Nov): Vella asked once after a failure; a Heimdall still stuck then was never asked again.
    func testAfterAFailureVellaKeepsAskingHeimdallUntilItAnswers() async throws {
        let server = try FakeHeimdallServer(reply: .error("unavailable")); defer { server.stop() }
        let r = try rig(); defer { r.model.shutdown() }
        r.link.requeryDelay = { _ in 0.1 }
        r.link.laterRequeryDelay = { _ in 0.1 }
        r.bus.ready(server.path)
        func queries() -> Int { r.bus.posts.filter { $0.name == HeimdallNames.asrQuery }.count }
        let before = queries()
        try await dictate(r)
        XCTAssertEqual(r.link.borrow.label, "unavailable")
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertGreaterThanOrEqual(queries(), before + 3, "asked again and again while no ready comes back")
        r.bus.ready(server.path)
        XCTAssertEqual(r.link.borrow.label, "ready")
        let answered = queries()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(queries(), answered, "a ready stops the asking")
        XCTAssertEqual(HeimdallLink(bus: MemoryHeimdallBus(), announcesDictation: false).laterRequeryDelay(1), 300)
        XCTAssertEqual(HeimdallLink(bus: MemoryHeimdallBus(), announcesDictation: false).laterRequeryDelay(5), 600)
    }

    // MARK: Residency

    func testBorrowedFamilyStaysUnloadedButKeepsItsLaunchSetEntry() async throws {
        let f = try TwoFamilyFixture(root); defer { f.close() }
        try await f.load(f.alpha, "BF16")
        XCTAssertEqual(f.runtime.settings.launchSet.map(\.id), ["alpha"])
        var borrowed: String? = "alpha"
        f.runtime.borrowedFamily = { borrowed }
        await f.runtime.releaseBorrowed("alpha")
        XCTAssertFalse(f.runtime.isLoaded("alpha"))
        XCTAssertEqual(f.runtime.settings.launchSet.map(\.id), ["alpha"], "the entry stays for when Heimdall is gone")
        XCTAssertTrue(f.runtime.status.evictions?.last?.reason.hasPrefix("heimdall:") == true)
        await f.runtime.loadLaunchSet()
        XCTAssertFalse(f.runtime.isLoaded("alpha"), "the launch set skips the borrowed family")
        borrowed = nil
        await f.runtime.loadLaunchSet()
        XCTAssertTrue(f.runtime.isLoaded("alpha"), "normal residency returns")
    }
    func testABusyModelIsReleasedOnlyOnceIdle() async throws {
        let f = try TwoFamilyFixture(root); defer { f.close() }
        try await f.load(f.alpha, "BF16")
        f.runtime.borrowReleaseDelay = 0.2
        f.runtime.borrowedFamily = { "alpha" }
        f.runtime.pin("alpha")
        await f.runtime.releaseBorrowed("alpha")
        XCTAssertTrue(f.runtime.isLoaded("alpha"), "never unloaded while it serves")
        f.runtime.unpin("alpha")
        XCTAssertTrue(f.runtime.isLoaded("alpha"), "not at once: an API job's next segment would reload it")
        for _ in 0..<100 where f.runtime.isLoaded("alpha") { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(f.runtime.isLoaded("alpha"))
        XCTAssertEqual(f.runtime.settings.launchSet.map(\.id), ["alpha"])
    }
    func testStatusCarriesHeimdallAndTheLastPath() throws {
        let runtime = try Runtime.isolated(root)
        runtime.heimdall = HeimdallStatus(state: "ready", socket: "/s", model: "parakeet-v3-ultra", borrowing: true)
        runtime.lastDictation = LastDictationStatus(path: "heimdall", at: 1)
        let file = try XCTUnwrap(WorkerStatus.read(runtime.statusURL))
        XCTAssertEqual(file.heimdall?.borrowing, true)
        XCTAssertEqual(file.last_dictation?.path, "heimdall")
    }
    func testSettleWaitsOnlyWhenHeimdallsSocketExists() async throws {
        let link = HeimdallLink(bus: MemoryHeimdallBus(), announcesDictation: false)
        var start = Date()
        await link.settle(socketPaths: ["/tmp/vh-none-\(UUID().uuidString.prefix(6))"], wait: 2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        let server = try FakeHeimdallServer(reply: .ok("")); defer { server.stop() }
        let other = HeimdallLink(bus: MemoryHeimdallBus(), announcesDictation: false)
        start = Date()
        await other.settle(socketPaths: [server.path], wait: 0.3)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.25, "waits for the answer to its query")
    }

    // MARK: Menu

    func testMenuHeaderNamesHeimdallWhileBorrowing() throws {
        let model = try controller(); defer { model.shutdown() }
        let delegate = AppDelegate(
            model: model,
            shortcutManager: ShortcutManager(
                engine: ShortcutEngine(configuration: .default, sinks: .init(start: {}, finish: {}, cancel: {}, isRecording: { false }, isBusy: { false })),
                store: ShortcutStore(), registrar: TestRegistrar()))
        // An isolated Models catalog, so the header never reads this Mac's settings.
        let resources = ModelLibrary.resourceDirectory()
        let registry = root.appendingPathComponent("Support/models-installed.json")
        delegate.modelsMenu = delegate.makeModelsMenu(
            controller: ModelsController(
                dictation: ModelLibrary(
                    mode: .dictation, resources: resources, registryURL: registry,
                    calibration: CalibrationStore(directory: root.appendingPathComponent("Cal"), resources: resources)),
                streaming: ModelLibrary(mode: .streaming, resources: resources, registryURL: registry),
                configURL: root.appendingPathComponent("config.json")))
        let bus = MemoryHeimdallBus()
        delegate.startHeimdall(bus: bus, announcesDictation: false)
        let link = try XCTUnwrap(delegate.heimdall)
        link.findInstalled = { false }
        link.familyName = { _ in "Parakeet v3 Ultra" }
        link.currentConfiguration = { Configuration(model: "") }
        link.acceptAnnouncement = { _ in true }
        bus.ready("/tmp/vh-menu.sock")
        delegate.rebuildMenu()
        XCTAssertTrue(delegate.menu.items.first?.title.hasSuffix(" · Parakeet v3 Ultra via Heimdall") == true, delegate.menu.items.first?.title ?? "")
        bus.gone()
        delegate.rebuildMenu()
        XCTAssertTrue(
            delegate.menu.items.first?.title.hasSuffix(" · Parakeet v3 Ultra · Heimdall offline") == true,
            "still the choice, shown offline: " + (delegate.menu.items.first?.title ?? ""))
    }
}
