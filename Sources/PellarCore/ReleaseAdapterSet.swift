import Foundation
public struct ReleaseAdapterSet: Sendable {
    private let adapters: [ReleasePlan.StepKind: any ReleaseExecutionAdapter]

    public init(_ values: [any ReleaseExecutionAdapter]) throws {
        var resolved: [ReleasePlan.StepKind: any ReleaseExecutionAdapter] = [:]
        for adapter in values {
            for kind in adapter.supportedKinds {
                guard resolved[kind] == nil else {
                    throw ReleaseJournalError(issues: [
                        "multiple execution adapters registered for \(kind.rawValue)"
                    ])
                }
                resolved[kind] = adapter
            }
        }
        self.adapters = resolved
    }

    public func adapter(for step: ReleasePlan.ReleaseStep) throws
        -> any ReleaseExecutionAdapter
    {
        guard let adapter = adapters[step.kind] else {
            throw ReleaseJournalError(issues: [
                "no execution adapter registered for \(step.kind.rawValue)"
            ])
        }
        return adapter
    }
}
