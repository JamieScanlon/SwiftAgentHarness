import EasyJSON
import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("TUI questions from MCP servers")
struct TUIElicitationTests {
    private final class Answers: Sendable {
        private let sent = Mutex<[(card: String, answer: ElicitationAnswer)]>([])
        func add(_ card: ElicitationCard, _ answer: ElicitationAnswer) { sent.withLock { $0.append((card.id, answer)) } }
        var ids: [String] { sent.withLock { $0.map(\.card) } }
        var all: [ElicitationAnswer] { sent.withLock { $0.map(\.answer) } }
    }

    private func makeApp() async -> (TUIApp, Answers) {
        let answers = Answers()
        let app = TUIApp(terminal: VirtualTerminal(columns: 120, rows: 30))
        await app.setHost(ClosureTUIAppHost(submit: { _ in nil }, answerElicitation: { answers.add($0, $1) }))
        return (app, answers)
    }

    private func card(_ id: String = "e1", fields: [ElicitationCard.Field] = [], url: String? = nil) -> ElicitationCard {
        ElicitationCard(
            id: id, serverName: "tracker", heading: "The MCP server \"tracker\" asks for your input.",
            untrustedMessage: "Pick\u{1B}[2J one", fields: fields, url: url
        )
    }

    private let form = [
        ElicitationCard.Field(name: "team", label: "Team", type: .string, required: true, options: [
            ElicitationCard.Option(value: "t1", label: "Payments"), ElicitationCard.Option(value: "t2", label: "Search"),
        ]),
        ElicitationCard.Field(name: "points", label: "Points", type: .integer, defaultValue: .int(3)),
        ElicitationCard.Field(name: "urgent", label: "Urgent", type: .boolean),
        ElicitationCard.Field(name: "note", label: "Note"),
    ]

    private func type(_ dialog: ElicitationDialogComponent, _ text: String) {
        dialog.handleInput(text)
        dialog.handleInput("\r")
    }

    @Test("The dialog names the server and shows its words apart, with escape sequences gone")
    func rendering() {
        let text = ElicitationDialogComponent(card: card(fields: form)).render(width: 100).joined(separator: "\n")
        #expect(text.contains("The MCP server \"tracker\" asks for your input."))
        #expect(text.contains("The server says:"))
        #expect(!text.contains("\u{1B}[2J"))
        #expect(text.contains("1. Payments"))
        #expect(text.contains("Team (1 of 4)"))
    }

    @Test("The form is filled one field at a time; what doesn't fit is asked again, defaults and blanks are honored")
    func filling() {
        let dialog = ElicitationDialogComponent(card: card(fields: form))
        type(dialog, "")
        type(dialog, "9")
        #expect(dialog.takeAnswer() == nil)
        #expect(dialog.render(width: 100).joined().contains("That doesn't fit"))
        dialog.handleInput("\u{7F}")
        type(dialog, "2")
        type(dialog, "")
        type(dialog, "yes")
        #expect(dialog.takeAnswer() == nil)
        type(dialog, "")
        let expected: JSON = .object(["team": .string("t2"), "points": .integer(3), "urgent": .boolean(true)])
        #expect(dialog.takeAnswer() == ElicitationAnswer(action: .accept, content: expected))
        #expect(dialog.takeAnswer() == nil)
    }

    @Test("Several choices are typed as a list")
    func multiselect() {
        let field = ElicitationCard.Field(name: "l", label: "Labels", type: .multiselect, options: [
            ElicitationCard.Option(value: "a", label: "A"), ElicitationCard.Option(value: "b", label: "B"),
        ])
        let dialog = ElicitationDialogComponent(card: card(fields: [field]))
        type(dialog, "1, b")
        #expect(dialog.takeAnswer() == ElicitationAnswer(action: .accept, content: .object(["l": .array([.string("a"), .string("b")])])))
    }

    @Test("A link is shown to open, and Enter says it's done")
    func link() {
        let dialog = ElicitationDialogComponent(card: card(url: "https://login.example.com/x"))
        #expect(dialog.render(width: 100).joined().contains("https://login.example.com/x"))
        dialog.handleInput("\r")
        #expect(dialog.takeAnswer() == ElicitationAnswer(action: .accept))
    }

    @Test("A second question waits its turn, one shown twice appears once, and Esc declines")
    func queueAndDecline() async {
        let (app, answers) = await makeApp()
        let first = card("e1", url: "https://a.example"), second = card("e2", url: "https://b.example")
        for card in [first, second, first, second] {
            await app.ingest(.surfaceIntent(.elicitationRequired(card)))
        }
        await app.handleKey(.escape)
        await app.handleKey(.enter)
        #expect(answers.ids == ["e1", "e2"])
        #expect(answers.all == [ElicitationAnswer(action: .decline), ElicitationAnswer(action: .accept)])
        #expect(await !app.hasOverlay())
    }

    @Test("A question answered elsewhere closes without an answer from here")
    func cleared() async {
        let (app, answers) = await makeApp()
        await app.ingest(.surfaceIntent(.elicitationRequired(card("e1", url: "https://a.example"))))
        await app.ingest(.surfaceIntent(.elicitationRequired(card("e2", url: "https://b.example"))))
        await app.ingest(.surfaceIntent(.elicitationCleared(id: "e2", outcome: .expired)))
        await app.ingest(.surfaceIntent(.elicitationCleared(id: "e1", outcome: .answered)))
        #expect(await !app.hasOverlay())
        #expect(answers.ids.isEmpty)
    }
}
