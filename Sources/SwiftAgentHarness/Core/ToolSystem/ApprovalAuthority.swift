import Foundation

/// Someone besides the owner whom the operator lets answer approvals.
public struct ApprovalApprover: Codable, Sendable, Equatable {
    /// The principal as inputs name it: `account:<id>`, `sender:<id>`, `api-key:<id>`.
    public var principal: String
    /// The riskiest call they may decide.
    public var ceiling: RiskClass

    public init(principal: String, ceiling: RiskClass) {
        self.principal = principal
        self.ceiling = ceiling
    }
}

/// Who may decide an ask: answer it, supersede it with a steer, or overrule the reviewer's denial of it.
///
/// That is the owner. Where nobody is known to be one, it is the person at the host and the person whose input opened
/// the run. Anyone else needs the operator to list them.
struct ApprovalAuthority: Sendable, Equatable {
    var approvers: [ApprovalApprover] = []

    /// - Parameters:
    ///   - ownerVerdict: Whether `principal` owns the conversation now; `nil` when the host can't tell owners apart.
    ///   - opener: Who opened the run being decided about. For a sub-agent's call that is its root run's opener.
    func covers(principal: String, ownerVerdict: Bool?, opener: RequesterCapture?, risk: RiskClass) -> Bool {
        if ownerVerdict == true || isListed(principal, for: risk) { return true }
        guard ownerVerdict == nil else { return false }
        if principal == InputSubmitter.localPrincipal { return true }
        guard let opener, !opener.isDelegation, opener.ownerVerdict == nil else { return false }
        return principal == opener.principal
    }

    func isListed(_ principal: String, for risk: RiskClass = .read) -> Bool {
        approvers.contains { $0.principal == principal && risk <= $0.ceiling }
    }
}

extension ApprovalPrincipal {
    /// The principal as inputs name it.
    var inputPrincipal: String {
        switch kind {
        case .account: "account:\((id ?? "").lowercased())"
        case .apiKey: "api-key:\(id ?? "")"
        case .host: InputSubmitter.localPrincipal
        }
    }
}
