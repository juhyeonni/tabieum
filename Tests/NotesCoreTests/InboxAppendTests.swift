import Foundation
import Testing
@testable import NotesCore

private final class FakeInbox: InboxWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    /// All titled like the model; the lookup returns the first.
    var notes: [InboxNote] = []
    var failure: Error?
    var appendFailure: Error?

    var calls: [String] { lock.withLock { log } }

    func findNote(titled title: String) async throws -> InboxNote? { notes.first }

    func append(html: String, toNote id: String) async throws {
        if let appendFailure { throw appendFailure }
        lock.withLock { log.append("append \(id) \(html)") }
    }

    func createNote(titled title: String, html: String) async throws {
        lock.withLock { log.append("create \(title) \(html)") }
        notes = [plainNote]
    }

    func showNote(titled title: String) async throws -> Bool {
        if let failure { throw failure }
        lock.withLock { log.append("show \(title) \(!notes.isEmpty)") }
        return !notes.isEmpty
    }

    func showNote(id: String) async throws {
        lock.withLock { log.append("show id \(id)") }
    }
}

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func inbox(_ id: String = "n1", html: String = "<div>x</div>", attachments: Int = 0, body: Data? = nil,
                   storedAt: Date = now) -> InboxNote {
    let stored = body.map {
        Note(id: "ID", title: "Inbox", folderID: "F", created: now, modified: storedAt, snippet: nil, body: $0)
    }
    return InboxNote(id: id, html: html, attachmentCount: attachments, modified: now, stored: stored)
}

private func styled(_ style: Int?) -> Data {
    Encode.gzipBody("item\n", [Encode.run(5, paragraph: Encode.paragraph(style))])
}

private func embedded(_ uti: String) -> Data {
    Encode.gzipBody("\u{FFFC}\n", [Encode.run(1, attachment: uti), Encode.run(1)])
}

private let plainNote = inbox()
private let checklistNote = inbox(html: "<ul><li>item</li></ul>", body: styled(103))

@MainActor private func makeModel(_ text: String = "", title: String = "Inbox", openShortcut: String? = nil,
                              writer: FakeInbox, copy: @escaping (String) -> Void = { _ in }) -> AppendModel {
    AppendModel(text: text, title: title, openShortcut: openShortcut, writer: writer, copy: copy)
}

@MainActor @Test(arguments: [inbox(attachments: 1), inbox(body: embedded("public.jpeg")), checklistNote])
func refusesANoteItWouldDamage(note: InboxNote) async {
    let writer = FakeInbox()
    writer.notes = [note]
    let model = makeModel("hi", writer: writer)
    #expect(!(await model.submit()))
    #expect(writer.calls.isEmpty)
    #expect(model.text == "hi")
    #expect(model.error?.contains("attachments or a checklist") == true)
}

@Test(arguments: ["public.jpeg", "com.adobe.pdf", "com.apple.notes.table", "com.apple.notes.inlinetextattachment.link"])
func embeddedObjectsAreAtRisk(uti: String) {
    #expect(inbox(body: embedded(uti)).atRisk)
}

@Test func onlyChecklistLinesAreAtRisk() {
    #expect(checklistNote.atRisk)
    for style in [nil, 0, 1, 2, 4, 100, 101, 102] {
        #expect(!inbox(html: "<ul><li>item</li></ul>", body: styled(style)).atRisk, "style \(style ?? -1)")
    }
}

@Test(arguments: [nil, Data("not a body".utf8)])
func withoutAReadableBodyListsAndObjectsAreAtRisk(body: Data?) {
    #expect(!inbox(html: "<div><h1>Inbox</h1></div><div>hi</div>", body: body).atRisk)
    #expect(inbox(attachments: 1, body: body).atRisk)
    for html in ["<ul><li>a</li></ul>", "<ol><li>a</li></ol>", "<object><table></table></object>", "<IMG src=\"x\">"] {
        #expect(inbox(html: html, body: body).atRisk, "\(html)")
    }
}

@Test func aStoredBodyOlderThanTheNoteIsNotTrusted() {
    let html = "<ul><li>item</li></ul>"
    #expect(inbox(html: html, body: styled(100), storedAt: now.addingTimeInterval(-10)).atRisk)
    #expect(!inbox(html: html, body: styled(100), storedAt: now.addingTimeInterval(-1)).atRisk)
}

@MainActor @Test func openingAfterARefusalCopiesTheLineAndWritesNothing() async {
    let writer = FakeInbox()
    writer.notes = [checklistNote]
    var copied: [String] = []
    let model = makeModel("hi", writer: writer) { copied.append($0) }
    #expect(!(await model.open()))
    #expect(copied.isEmpty)
    #expect(await model.open())
    #expect(copied == ["hi"])
    #expect(writer.calls == ["show id n1"])
}

@MainActor @Test func submittingAgainJudgesTheNoteAgain() async {
    let writer = FakeInbox()
    writer.notes = [checklistNote]
    let model = makeModel("hi", writer: writer)
    #expect(!(await model.submit()))
    writer.notes = [plainNote]
    #expect(await model.submit())
    #expect(writer.calls == ["append n1 <div>hi</div>"])
    #expect(model.error == nil)
}

@MainActor @Test func writesOnlyToTheNoteThatWasJudged() async {
    let plain = inbox("plain"), risky = inbox("risky", attachments: 1)
    let writer = FakeInbox()
    writer.notes = [plain, risky]
    #expect(await makeModel("hi", writer: writer).submit())
    #expect(writer.calls == ["append plain <div>hi</div>"])

    let refusing = FakeInbox()
    refusing.notes = [risky, plain]
    #expect(!(await makeModel("hi", writer: refusing).submit()))
    #expect(refusing.calls.isEmpty)
}

@MainActor @Test func appendsToAnExistingNote() async {
    let writer = FakeInbox()
    writer.notes = [plainNote]
    #expect(await makeModel("hi", writer: writer).submit())
    #expect(writer.calls == ["append n1 <div>hi</div>"])
}

@MainActor @Test func createsTheNoteWhenItIsMissing() async {
    let writer = FakeInbox()
    #expect(await makeModel("hi", title: "Notes to file", writer: writer).submit())
    #expect(writer.calls == ["create Notes to file <div>hi</div>"])
}

@MainActor @Test func blankLinesWriteNothing() async {
    let writer = FakeInbox()
    #expect(!(await makeModel(" \t", writer: writer).submit()))
    #expect(!(await makeModel(writer: writer).submit()))
    #expect(writer.calls.isEmpty)
}

@MainActor @Test func openingWithBlankTextOnlyShowsTheNote() async {
    let writer = FakeInbox()
    writer.notes = [plainNote]
    #expect(await makeModel(" ", writer: writer).open())
    #expect(writer.calls == ["show Inbox true"])
}

@MainActor @Test func openingAppendsTheTypedLineFirst() async {
    let writer = FakeInbox()
    #expect(await makeModel("hi", writer: writer).open())
    #expect(writer.calls == ["create Inbox <div>hi</div>", "show Inbox true"])
}

@MainActor @Test func openingCreatesAnEmptyNoteWhenItIsMissing() async {
    let writer = FakeInbox()
    #expect(await makeModel(title: "Capture", writer: writer).open())
    #expect(writer.calls == ["show Capture false", "create Capture ", "show Capture true"])
}

@MainActor @Test func openingFailureKeepsTheText() async {
    let writer = FakeInbox()
    writer.failure = WriteFailure.automationDenied
    let model = makeModel("hi", writer: writer)
    #expect(!(await model.open()))
    #expect(model.text == "hi")
    #expect(model.error?.contains("Automation") == true)
}

@MainActor @Test func openingStopsWhenTheAppendFails() async {
    let writer = FakeInbox()
    writer.notes = [plainNote]
    writer.appendFailure = WriteFailure.failed("busy")
    let model = makeModel("hi", writer: writer)
    #expect(!(await model.open()))
    #expect(model.text == "hi")
    #expect(model.error != nil)
    #expect(writer.calls.isEmpty)
}

@MainActor @Test func captionNamesTheSecondPress() {
    let writer = FakeInbox()
    #expect(makeModel(writer: writer).caption == "Adds to \"Inbox\"")
    let model = makeModel(title: "Inbox", openShortcut: Shortcut.append.display, writer: writer)
    #expect(model.caption == "Adds to \"Inbox\" · ⌃⌥⌘I again to open")
}

@Test func lineHTMLIsEscaped() {
    #expect(NoteHTML.line("<b>x</b> & y") == "<div>&lt;b&gt;x&lt;/b&gt; &amp; y</div>")
}

@Test func parsesUrlActions() {
    let id = "0F8B1A7C-2D3E-4F50-8A9B-1C2D3E4F5A6B"
    func parse(_ string: String) -> TabieumAction? { URL(string: string).flatMap(TabieumURL.parse) }
    #expect(parse("tabieum://search?q=a%20b") == .search("a b"))
    #expect(parse("tabieum://open?id=\(id)") == .open(id))
    #expect(parse("tabieum://append?text=hi") == .append("hi"))
    #expect(parse("tabieum://nope?q=a") == nil)
    #expect(parse("tabieum://search") == nil)
    #expect(parse("tabieum://append?text=") == nil)
    #expect(parse("tabieum://open?id=123") == nil)
    #expect(parse("other://search?q=a") == nil)
    #expect(parse("tabieum://append?text=" + String(repeating: "a", count: 3000)) == .append(String(repeating: "a", count: 2000)))
}

@MainActor @Test func appendUrlFillsTheInputWithoutWriting() async {
    let writer = FakeInbox()
    guard case .append(let text)? = URL(string: "tabieum://append?text=hi").flatMap(TabieumURL.parse) else {
        Issue.record("not an append action")
        return
    }
    let model = makeModel(text, writer: writer)
    #expect(model.text == "hi")
    #expect(writer.calls.isEmpty)
    _ = await model.submit()
    #expect(writer.calls == ["create Inbox <div>hi</div>"])
}

@Test func inboxSettingsPersist() {
    let name = "test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    let toggles = FeatureToggles(defaults: defaults)
    #expect(toggles.inboxTitle == "Inbox")
    #expect(toggles.appendShortcut.display == "⌃⌥⌘I")
    toggles.inboxTitle = "Capture"
    toggles.appendShortcut = Shortcut(keyCode: 1, modifiers: [.command, .shift])
    let reloaded = FeatureToggles(defaults: defaults)
    #expect(reloaded.inboxTitle == "Capture")
    #expect(reloaded.appendShortcut == Shortcut(keyCode: 1, modifiers: [.command, .shift]))
}

@Test func defaultShortcutsUseDifferentKeys() {
    let codes = [
        Shortcut.default.keyCode, Shortcut.copyMarkdown.keyCode, Shortcut.copyLink.keyCode, Shortcut.dailyNote.keyCode,
        Shortcut.append.keyCode, UInt32(HotKey.aiDefault.keyCode),
    ]
    #expect(Set(codes).count == codes.count)
}
