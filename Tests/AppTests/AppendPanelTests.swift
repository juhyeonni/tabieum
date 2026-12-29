import AppKit
import NotesCore
import Testing

@testable import App

private struct RefusingInbox: InboxWriter {
    func findNote(titled title: String) async throws -> InboxNote? {
        InboxNote(id: "n1", html: "", attachmentCount: 1, modified: .now, stored: nil)
    }
    func append(html: String, toNote id: String) async throws {}
    func createNote(titled title: String, html: String) async throws {}
    func showNote(titled title: String) async throws -> Bool { true }
    func showNote(id: String) async throws {}
}

@MainActor
struct AppendPanelTests {
    @Test func refusalFitsOneLineWithTheWidestShortcut() async throws {
        let widest = Shortcut(keyCode: 49, modifiers: [.control, .option, .shift, .command]).display
        let model = AppendModel(text: "hi", title: "Inbox", openShortcut: widest, writer: RefusingInbox()) { _ in }
        #expect(!(await model.submit()))
        let refusal = try #require(model.error)
        #expect(refusal.contains("attachments or a checklist"))
        #expect(refusal.contains("\(widest) again copies the line and opens the note"))
        let width = (refusal as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .caption1)]).width
        #expect(width <= AppendView.width - 2 * AppendView.inset)
    }
}
