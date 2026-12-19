import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: what a revocation stops")
struct DeviceAuthorityTests {
    private func submitter(_ identity: DeviceSessionIdentity) -> InputSubmitter {
        InputSubmitter(
            principal: identity.principal,
            inputTrustRaw: TrustLevel.userDirect.rawValue,
            senderIsOwner: true,
            origin: .interactive,
            authSource: .deviceSession(identity.sessionId)
        )
    }

    @Test("Revoking a device withdraws its queued messages and leaves other devices' alone")
    func withdrawsQueue() async throws {
        let fixture = try await InputAdmissionHost.make()
        let devices = fixture.host.devices
        let phone = try await devices.enrolled(name: "Phone", deviceClass: .phone)
        let mac = try await devices.enrolled()
        let run = try await fixture.append("hold the first", from: submitter(phone.identity))
        await fixture.awaitModelCallInFlight()
        _ = try await fixture.append("from the phone", from: submitter(phone.identity), delivery: .followup)
        _ = try await fixture.append("from the mac", from: submitter(mac.identity), delivery: .followup)

        let work = try await fixture.runtime.openWork(deviceID: phone.identity.deviceId)
        #expect(work.runs.map(\.runId) == [try #require(run.response.runId)])
        #expect(work.runs.allSatisfy { !$0.parked })
        #expect(work.queuedInputs.count == 1)

        try await devices.revokeDevice(phone.identity.deviceId, principal: InputSubmitter.localPrincipal)
        #expect(await fixture.pending().map(\.content.text) == ["from the mac"])
        let withdrawn = await fixture.inputEvents(.inputWithdrawn)
        #expect(withdrawn.count == 1)
        await fixture.llm.release()
        await fixture.awaitIdle()
    }

    @Test("A device's authority holds while its token lapses and ends when it is revoked")
    func authority() async throws {
        let fixture = try await InputAdmissionHost.make()
        let devices = fixture.host.devices
        let phone = try await devices.enrolled(name: "Phone", deviceClass: .phone)
        let conversation = try #require(await fixture.runtime.modelConversation(id: fixture.conversationID))
        let capture = RequesterCapture(submitter: submitter(phone.identity))

        #expect(await fixture.runtime.checkRequesterAuthority(capture, conversation: conversation) == .holds(ownerVerdict: true))
        try await devices.revokeSession(phone.identity.sessionId, principal: InputSubmitter.localPrincipal)
        #expect(await fixture.runtime.checkRequesterAuthority(capture, conversation: conversation) == .revoked(reason: "session_revoked"))

        let unknown = RequesterCapture(
            principal: InputSubmitter.localPrincipal, trustLevel: nil, originSurface: "interactive",
            authSource: .deviceSession("ds_gone"), ownerVerdict: true, origin: .interactive
        )
        #expect(await fixture.runtime.checkRequesterAuthority(unknown, conversation: conversation) == .revoked(reason: "unknown_session"))

        // An account's own token names the account, not a session, and still goes to the host's check.
        let account = RequesterCapture(
            principal: "account:\(UUID().uuidString.lowercased())", trustLevel: nil, originSurface: "interactive",
            authSource: InputAuthSource(kind: .session, ref: UUID().uuidString), ownerVerdict: nil, origin: .interactive
        )
        guard case .holds = await fixture.runtime.checkRequesterAuthority(account, conversation: conversation) else {
            Issue.record("expected an account session to hold")
            return
        }
    }
}
