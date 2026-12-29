import Darwin
import Foundation
import Testing
@testable import NotesCore

final class FakeWriter: NoteWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var created: [(title: String?, html: String, target: NoteTarget)] = []
    var folderExists = true
    var failure: WriteFailure?
    var createdID: String? = "N-NEW"
    let createdModified = Date(timeIntervalSince1970: 1_800_000_000)

    var calls: [(title: String?, html: String, target: NoteTarget)] { lock.withLock { created } }

    func folderExists(_ target: NoteTarget) async throws -> Bool { folderExists }

    func createNote(title: String?, html: String, in target: NoteTarget) async throws -> CreatedNote {
        if let failure { throw failure }
        lock.withLock { created.append((title, html, target)) }
        return CreatedNote(id: createdID, title: title ?? "Untitled", folder: target.folder, modified: createdModified)
    }

    var resolved: ResolvedNote?
    private var lookups: [(id: String, scope: WriteScope, target: NoteTarget)] = []
    private var edits: [(note: ResolvedNote, html: String)] = []

    var lookupCalls: [(id: String, scope: WriteScope, target: NoteTarget)] { lock.withLock { lookups } }
    var editCalls: [(note: ResolvedNote, html: String)] { lock.withLock { edits } }

    func resolveNote(identifier: String, scope: WriteScope, target: NoteTarget) async throws -> ResolvedNote? {
        lock.withLock { lookups.append((identifier, scope, target)) }
        return resolved
    }

    private var trashed: [ResolvedNote] = []
    var trashCalls: [ResolvedNote] { lock.withLock { trashed } }

    func moveToTrash(_ note: ResolvedNote) async throws {
        if let failure { throw failure }
        lock.withLock { trashed.append(note) }
    }

    func replaceBody(of note: ResolvedNote, with html: String) async throws {
        if let failure { throw failure }
        lock.withLock { edits.append((note, html)) }
    }
}

final class FakeConfirmer: WriteConfirmer, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    var answer: Bool? = true
    /// Runs while the owner is being asked, to change something during the wait.
    var whileAsking: @Sendable () -> Void = {}

    var timesAsked: Int { lock.withLock { asked } }

    func confirm(_ request: ConfirmRequest) async -> Bool {
        lock.withLock { asked += 1 }
        whileAsking()
        guard let answer else {
            try? await Task.sleep(for: .seconds(30))
            return false
        }
        return answer
    }
}

func settings(_ change: (inout WriteSettings) -> Void = { _ in }) -> WriteSettings {
    var value = WriteSettings()
    value.enabled = true
    value.targetAccount = "iCloud"
    value.targetFolder = "Agents"
    change(&value)
    return value
}

func service(
    _ value: WriteSettings, writer: FakeWriter = FakeWriter(), confirmer: FakeConfirmer = FakeConfirmer(),
    timeout: Duration = .seconds(60)
) -> NoteWriteService {
    NoteWriteService(settings: { value }, writer: writer, confirmer: confirmer, productName: "Tabieum", timeout: timeout)
}

let createLine = #"{"action":"create","title":"Plan","body":"Ship it"}"#

private func parse(_ reply: String) throws -> (ok: Bool, error: String) {
    let object = try #require(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
    return (object["ok"] as? Bool ?? false, object["error"] as? String ?? "")
}

private func freshSuite() -> UserDefaults {
    let name = "test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@Test func writeSettingsDefaultToOffAndPersist() {
    let defaults = freshSuite()
    let toggles = FeatureToggles(defaults: defaults)
    #expect(toggles.write == WriteSettings())
    #expect(!toggles.write.enabled && !toggles.write.marker)
    #expect(toggles.write.allowedActions == [.create])
    #expect(toggles.write.scope == .targetFolder && toggles.write.consent == .eachTime)
    toggles.write.enabled = true
    toggles.write.allowedActions = [.create, .delete]
    toggles.write.scope = .mcpCreated
    toggles.write.targetAccount = "iCloud"
    toggles.write.targetFolder = "Agents"
    toggles.write.consent = .oncePerSession
    toggles.write.marker = true
    #expect(FeatureToggles(defaults: defaults).write == toggles.write)
}

@Test func refusesWhileTheMasterSwitchIsOff() async throws {
    let writer = FakeWriter()
    let reply = try parse(await service(settings { $0.enabled = false }, writer: writer).handle(createLine, session: WriteSession()))
    #expect(!reply.ok && reply.error.contains("off"))
    #expect(writer.calls.isEmpty)
}

@Test func refusesWhenCreateIsNotAllowedOrConsentIsNever() async throws {
    let writer = FakeWriter()
    let notAllowed = try parse(await service(settings { $0.allowedActions = [] }, writer: writer).handle(createLine, session: WriteSession()))
    let never = try parse(await service(settings { $0.consent = .never }, writer: writer).handle(createLine, session: WriteSession()))
    #expect(!notAllowed.ok && !never.ok)
    #expect(writer.calls.isEmpty)
}

@Test func refusesWithoutAUsableTargetFolder() async throws {
    let writer = FakeWriter()
    let confirmer = FakeConfirmer()
    let none = try parse(await service(settings { $0.targetFolder = "" }, writer: writer, confirmer: confirmer)
        .handle(createLine, session: WriteSession()))
    #expect(!none.ok && none.error.contains("No target folder"))
    writer.folderExists = false
    let gone = try parse(await service(settings(), writer: writer, confirmer: confirmer).handle(createLine, session: WriteSession()))
    #expect(!gone.ok && gone.error.contains("does not exist"))
    #expect(writer.calls.isEmpty && confirmer.timesAsked == 0)
}

@Test func eachTimeAsksForEveryCreateAndHonorsARefusal() async throws {
    let writer = FakeWriter()
    let confirmer = FakeConfirmer()
    let target = service(settings(), writer: writer, confirmer: confirmer)
    let session = WriteSession()
    let approved = try parse(await target.handle(createLine, session: session))
    _ = try parse(await target.handle(createLine, session: session))
    #expect(approved.ok && confirmer.timesAsked == 2 && writer.calls.count == 2)
    #expect(writer.calls.first?.title == "Plan" && writer.calls.first?.html == "<div>Ship it</div>")
    #expect(writer.calls.first?.target == NoteTarget(account: "iCloud", folder: "Agents"))
    confirmer.answer = false
    let declined = try parse(await target.handle(createLine, session: session))
    #expect(!declined.ok && declined.error.contains("declined") && writer.calls.count == 2)
}

@Test func oncePerSessionAsksOnlyOnTheFirstCreateOfAConnection() async throws {
    let writer = FakeWriter()
    let confirmer = FakeConfirmer()
    let target = service(settings { $0.consent = .oncePerSession }, writer: writer, confirmer: confirmer)
    let first = WriteSession()
    _ = await target.handle(createLine, session: first)
    _ = await target.handle(createLine, session: first)
    #expect(confirmer.timesAsked == 1 && writer.calls.count == 2)
    _ = await target.handle(createLine, session: WriteSession())
    #expect(confirmer.timesAsked == 2)
}

@Test func alwaysAllowNeverAsks() async throws {
    let writer = FakeWriter()
    let confirmer = FakeConfirmer()
    let reply = try parse(await service(settings { $0.consent = .always }, writer: writer, confirmer: confirmer)
        .handle(createLine, session: WriteSession()))
    #expect(reply.ok && confirmer.timesAsked == 0 && writer.calls.count == 1)
}

@Test func anUnansweredConfirmationIsRefusedAsATimeout() async throws {
    let writer = FakeWriter()
    let confirmer = FakeConfirmer()
    confirmer.answer = nil
    let reply = try parse(await service(settings(), writer: writer, confirmer: confirmer, timeout: .milliseconds(50))
        .handle(createLine, session: WriteSession()))
    #expect(!reply.ok && reply.error.contains("in time"))
    #expect(writer.calls.isEmpty)
}

@Test func theMarkerEndsTheBodyOnlyWhenOn() async throws {
    let on = FakeWriter()
    let off = FakeWriter()
    _ = await service(settings { $0.consent = .always; $0.marker = true }, writer: on).handle(createLine, session: WriteSession())
    _ = await service(settings { $0.consent = .always }, writer: off).handle(createLine, session: WriteSession())
    #expect(on.calls.first?.html.hasSuffix("Created by an AI agent through Tabieum.</div>") == true)
    #expect(off.calls.first?.html == "<div>Ship it</div>")
}

@Test func deniedAutomationTellsTheOwnerToAllowIt() async throws {
    let writer = FakeWriter()
    writer.failure = .automationDenied
    let reply = try parse(await service(settings { $0.consent = .always }, writer: writer).handle(createLine, session: WriteSession()))
    #expect(!reply.ok && reply.error.contains("Automation"))
}

@Test func aCreateWithoutATitleSendsTheBodyAlone() async throws {
    let writer = FakeWriter()
    let line = ##"{"action":"create","body":"# Plan"}"##
    let reply = try parse(await service(settings { $0.consent = .always }, writer: writer).handle(line, session: WriteSession()))
    #expect(reply.ok && writer.calls.count == 1)
    #expect(writer.calls.first?.title == nil && writer.calls.first?.html == "<h1>Plan</h1>")
}

@Test func malformedRequestsGetAnErrorReply() async throws {
    let target = service(settings())
    for line in ["not json", #"{"action":"nope"}"#, #"{"action":"create","title":""}"#, #"{"action":"create","body":" "}"#,
                 #"{"action":"delete","id":"x"}"#] {
        #expect(try !parse(await target.handle(line, session: WriteSession())).ok)
    }
}

// MARK: socket

func shortSocketURL() -> URL {
    URL(fileURLWithPath: "/tmp/tb-\(UUID().uuidString.prefix(8))/write.sock")
}

private final class SocketClient {
    private let descriptor: Int32

    init(path: String) throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in path.utf8CString.withUnsafeBytes { buffer.copyMemory(from: $0) } }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(connected == 0)
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close(descriptor) }

    func sendWithoutWaiting(_ line: String) {
        let bytes = Array((line + "\n").utf8)
        write(descriptor, bytes, bytes.count)
    }

    func send(_ line: String) -> String {
        let bytes = Array((line + "\n").utf8)
        write(descriptor, bytes, bytes.count)
        var reply: [UInt8] = []
        var byte: UInt8 = 0
        while read(descriptor, &byte, 1) == 1, byte != 10 { reply.append(byte) }
        return String(decoding: reply, as: UTF8.self)
    }
}

@Test func socketAnswersEveryLineAndSurvivesAMalformedOne() async throws {
    let url = shortSocketURL()
    let server = WriteSocketServer(path: url, service: service(settings { $0.consent = .always }))
    try server.start()
    defer {
        server.stop()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
    let client = try SocketClient(path: url.path)
    #expect(try !parse(client.send("garbage")).ok)
    #expect(try parse(client.send(createLine)).ok)
}

@Test func aClientThatHangsUpBeforeTheReplyDoesNotKillTheServer() async throws {
    let url = shortSocketURL()
    let server = WriteSocketServer(path: url, service: service(settings { $0.consent = .always }))
    try server.start()
    defer {
        server.stop()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
    for _ in 0..<5 {
        try SocketClient(path: url.path).sendWithoutWaiting(createLine)
    }
    try await Task.sleep(for: .milliseconds(300))
    let client = try SocketClient(path: url.path)
    #expect(try parse(client.send(createLine)).ok)
}

@Test func socketIsPrivateAndReplacesAStaleFile() throws {
    let url = shortSocketURL()
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: url)
    let server = WriteSocketServer(path: url, service: service(settings()))
    try server.start()
    defer {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }
    func mode(_ path: String) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int ?? -1) & 0o777
    }
    #expect(try mode(url.path) == 0o600)
    #expect(try mode(directory.path) == 0o700)
}

private final class WriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}

@Test func notifyingWriterSignalsAfterEachSuccessfulWriteOnly() async throws {
    let base = FakeWriter()
    let counter = WriteCounter()
    let writer = NotifyingNoteWriter(base) { counter.bump() }
    let target = NoteTarget(account: "iCloud", folder: "Agents")
    let note = ResolvedNote(handle: "h", title: "t", folder: "Agents", modified: Date(timeIntervalSince1970: 1), hasAttachments: false)

    _ = try await writer.folderExists(target)
    _ = try await writer.resolveNote(identifier: "N-1", scope: .targetFolder, target: target)
    #expect(counter.value == 0)

    _ = try await writer.createNote(title: "a", html: "x", in: target)
    #expect(counter.value == 1)
    try await writer.replaceBody(of: note, with: "y")
    #expect(counter.value == 2)
    try await writer.moveToTrash(note)
    #expect(counter.value == 3)

    base.failure = .failed("no")
    await #expect(throws: WriteFailure.self) { try await writer.createNote(title: "b", html: "z", in: target) }
    await #expect(throws: WriteFailure.self) { try await writer.moveToTrash(note) }
    #expect(counter.value == 3)
}
