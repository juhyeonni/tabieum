import Combine
import Foundation

/// Writes to Notes for the person typing; unlike `NoteWriter` it is not gated by the AI agent settings.
public protocol InboxWriter: Sendable {
    /// Nil when no note has this title. Reads only.
    func findNote(titled title: String) async throws -> InboxNote?
    /// Rewrites the whole body, so call it only for a note that is not `atRisk`.
    func append(html: String, toNote id: String) async throws
    func createNote(titled title: String, html: String) async throws
    /// Brings Notes to the front on the note; false when no note has this title.
    func showNote(titled title: String) async throws -> Bool
    func showNote(id: String) async throws
}

/// The note a line would be added to, and whether rewriting its body would destroy something in it.
public struct InboxNote: Sendable {
    public let id: String
    public let atRisk: Bool

    /// `modified` is the date Notes reports: the database can lag behind Notes, and an older stored body proves nothing.
    public init(id: String, html: String, attachmentCount: Int, modified: Date, stored: Note?) {
        self.id = id
        let current = stored.flatMap { abs($0.modified.timeIntervalSince(modified)) <= 1.5 ? $0 : nil }
        let document = current.flatMap { try? NoteBodyDecoder.decode($0.body) }
        atRisk = attachmentCount > 0 || document?.losesContentWhenRewritten ?? Self.hasListOrObject(html)
    }

    /// Notes' HTML shows a checklist as an ordinary list, so without the stored body any list counts.
    private static func hasListOrObject(_ html: String) -> Bool {
        ["<ul", "<ol", "<li", "<img", "<object", "<table"].contains { html.range(of: $0, options: .caseInsensitive) != nil }
    }
}

extension NoteDocument {
    /// Setting a note's body as HTML drops or copies embedded objects and turns checklists into bullets.
    var losesContentWhenRewritten: Bool {
        text.contains("\u{FFFC}") || runs.contains { $0.attachment != nil || $0.paragraph.kind == .checklist }
    }
}

/// The one-line input: nothing is written until `submit` or `open`.
@MainActor
public final class AppendModel: ObservableObject {
    @Published public var text: String
    @Published public private(set) var error: String?
    public let title: String
    public let openShortcut: String?
    private let writer: InboxWriter
    private let copy: (String) -> Void
    private var refusedNoteID: String?

    private struct Refusal: Error { let noteID: String }

    public init(text: String = "", title: String, openShortcut: String? = nil, writer: InboxWriter,
                copy: @escaping (String) -> Void) {
        self.text = text
        self.title = title.allSatisfy(\.isWhitespace) ? "Inbox" : title
        self.openShortcut = openShortcut
        self.writer = writer
        self.copy = copy
    }

    public var caption: String {
        let adds = "Adds to \"\(title)\""
        guard let openShortcut else { return adds }
        return "\(adds) · \(openShortcut) again to open"
    }

    private var refusal: String {
        "Not added: this note has attachments or a checklist. \(openShortcut ?? "The shortcut") again copies the line and opens the note."
    }

    private var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    /// True when the line was written.
    public func submit() async -> Bool {
        guard !isBlank else { return false }
        return await attempt { try await self.appendLine() }
    }

    /// Appends any typed line, then shows the Inbox note, creating it when missing. After a refusal it copies the line
    /// instead of appending it. True when the note was shown.
    public func open() async -> Bool {
        await attempt {
            if let id = self.refusedNoteID {
                if !self.isBlank { self.copy(self.text) }
                return try await self.writer.showNote(id: id)
            }
            if !self.isBlank { try await self.appendLine() }
            if try await self.writer.showNote(titled: self.title) { return }
            try await self.writer.createNote(titled: self.title, html: "")
            _ = try await self.writer.showNote(titled: self.title)
        }
    }

    private func appendLine() async throws {
        let html = NoteHTML.line(text)
        refusedNoteID = nil
        guard let note = try await writer.findNote(titled: title) else {
            return try await writer.createNote(titled: title, html: html)
        }
        guard !note.atRisk else { throw Refusal(noteID: note.id) }
        try await writer.append(html: html, toNote: note.id)
    }

    private func attempt(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            error = nil
            return true
        } catch let refused as Refusal {
            refusedNoteID = refused.noteID
            error = refusal
        } catch WriteFailure.automationDenied {
            error = "Allow Tabieum to control Notes under Automation in System Settings."
        } catch let failure {
            error = "Notes could not take the line: \(failure)"
        }
        return false
    }
}
