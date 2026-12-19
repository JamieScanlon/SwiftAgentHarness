import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Effort markers")
struct EffortMarkerTests {
    private func message(_ role: MessageRole, _ text: String) -> Message { Message(id: UUID(), role: role, content: text, timestamp: Date(), toolCalls: []) }

    private func pin(effort: String?) -> PromptSeriesPin {
        PromptSeriesPin(text: "P", sections: ["identity": "I"], order: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, reason: .newConversation, tools: nil, effort: effort)
    }

    @Test("Levels name the thinking configuration")
    func labels() {
        #expect(EffortMarkers.label(for: .disabled) == "off")
        #expect(EffortMarkers.label(for: .adaptive) == "adaptive")
        #expect(EffortMarkers.label(for: .level(.high, budgetTokens: 8000)) == "high")
    }

    @Test("Each historical reply is preceded by the level it was generated at, and the request ends at the current level")
    func markers() throws {
        let replyA = message(.assistant, "A")
        let replyB = message(.assistant, "B")
        var change = ContextUpdate()
        change.effort = "high"
        let history = [
            try #require(PromptSeriesPinMessage.message(pin(effort: "low"))),
            message(.user, "one"), replyA,
            ContextUpdateMessage.message(change),
            message(.user, "two"), replyB,
            message(.user, "three"),
        ]
        let marked = EffortMarkers.apply(to: history, current: "medium")
        let markers = marked.filter(EffortMarkers.isMarker)
        #expect(markers.map(\.content) == [
            #"<effort-marker level="low"/>"#,
            #"<effort-marker level="high"/>"#,
            #"<effort-marker level="medium"/>"#,
        ])
        let indexA = try #require(marked.firstIndex { $0.id == replyA.id })
        #expect(EffortMarkers.isMarker(marked[indexA - 1]))
        #expect(EffortMarkers.isMarker(marked.last!))
        let again = EffortMarkers.apply(to: history, current: "medium")
        #expect(Array(again.dropLast()).map(\.id) == Array(marked.dropLast()).map(\.id))
        #expect(InHistoryNoteEncoding.isInHistoryNote(markers[0]))
        #expect(HarnessInjectedMessageMetadata.isHarnessInjected(markers[0]))
    }

    @Test("A level change is recorded as an update; it breaks the cache only on bindings without markers")
    func recording() throws {
        let history = [message(.user, "hi"), try #require(PromptSeriesPinMessage.message(pin(effort: "low"))), message(.assistant, "ok")]
        let same = PromptSeriesPlanner.plan(history: history, freshText: "P", freshSections: ["identity": "I"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .note, effort: "low")
        #expect(same.update == nil)
        let breaking = PromptSeriesPlanner.plan(history: history, freshText: "P", freshSections: ["identity": "I"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .note, effort: "high", effortEncoding: .breaksCache)
        let update = try #require(breaking.update)
        #expect(ContextUpdateMessage.parse(update.content)?.effort == "high")
        #expect(ContextUpdateMessage.parse(update.content)?.sections.isEmpty == true)
        #expect(breaking.effortChangeBreaksCache)
        let marked = PromptSeriesPlanner.plan(history: history, freshText: "P", freshSections: ["identity": "I"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .collapse, effort: "high", effortEncoding: .marker)
        #expect(marked.update != nil)
        #expect(!marked.effortChangeBreaksCache)
        let pinned = PromptSeriesPlanner.plan(history: [message(.user, "hi")], freshText: "P", freshSections: [:], freshOrder: [], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .note, effort: "medium")
        #expect(pinned.newPin.flatMap(PromptSeriesPinMessage.parse)?.effort == "medium")
    }
}
