import ArgumentParser

public struct ManagedArtifactOptions: ParsableArguments {
    @Option(name: .customLong("plan"), help: "Explicit sealed plan path; exclusive with managed selectors.") public var planPath: String?
    @Option(name: .customLong("journal"), help: "Explicit journal path with --plan; otherwise the plan's unique default journal.") public var journalPath: String?
    @Option(name: .customLong("plan-hash"), help: "Full managed plan hash; exclusive with --plan and --run-id.") public var planHash: String?
    @Option(name: .customLong("run-id"), help: "Exact original managed run UUID; never selects the latest run.") public var runID: String?
    public init() {}
    func resolve(lane: ManagedArtifacts.Lane, context: [String] = []) throws -> ManagedArtifacts.Location {
        var location = try ManagedArtifacts.resolve(lane: lane, planPath: planPath, journalPath: journalPath, planHash: planHash, runID: runID)
        location.context = context
        return location
    }
}
