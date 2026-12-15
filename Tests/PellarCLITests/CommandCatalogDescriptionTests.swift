import ArgumentParser
import PellarCore
import PellarExecution
import Testing

@testable import PellarCLI

/// Agents discover parameters through `commands --path … --json`; a parameter
/// with no description there is a parameter an agent has to guess at.
@Suite("command catalog describes every parameter")
struct CommandCatalogDescriptionTests {
    /// ArgumentParser's own surface, which Pellar does not author.
    private static let builtInNames: Set<String> = ["--help", "-h", "--version"]

    private static func undescribed(_ command: CommandCatalog.Command, path: [String]) -> [String] {
        let own = (command.arguments ?? [])
            .filter { $0.shouldDisplay != false }
            .filter { parameter in
                !(parameter.names ?? []).contains { builtInNames.contains($0.flag) }
            }
            .filter { ($0.abstract ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { parameter in
                let name = (parameter.names ?? []).map(\.flag).joined(separator: "/")
                return "\(path.joined(separator: " ")) \(name.isEmpty ? "<\(parameter.valueName ?? "argument")>" : name)"
            }
        return own + command.children
            .filter { $0.commandName != "help" }
            .flatMap { undescribed($0, path: path + [$0.commandName]) }
    }

    @Test("every displayed parameter has a non-empty description")
    func everyParameterDescribed() throws {
        let root = try CommandCatalog.load(root: PellarCommand.self)
        #expect(!root.children.isEmpty)
        let missing = Self.undescribed(root, path: ["pellar"])
        #expect(missing.isEmpty, "Parameters without help: \(missing.joined(separator: ", "))")
    }

    @Test("fixed-value options mirror the values the engine accepts")
    func fixedValuesMirrorEngineTypes() {
        #expect(PhasedReleaseActionOption.allCases.allSatisfy { PhasedReleaseAction(rawValue: $0.rawValue) != nil })
        #expect(MetadataAuthoringOption.allCases.allSatisfy {
            ReleasePlan.AppStoreIntent.MetadataAuthoring(rawValue: $0.rawValue) != nil
        })
        #expect(AppStoreSubmissionOption.allCases.allSatisfy {
            ReleasePlan.AppStoreIntent.Submission(rawValue: $0.rawValue) != nil
        })
        #expect(AssetLibraryFeatureOption.allCases.map(\.rawValue) == AssetLibraryParent.allCases.map(\.rawValue))
        #expect(ReportResumePolicyOption.allCases.allSatisfy { ReportResumePolicy(rawValue: $0.rawValue) != nil })
        #expect(APIIntegrationOption.allCases.map(\.rawValue) == OfficialAPICatalog.integrationStates)
        #expect(APIVerificationOption.allCases.map(\.rawValue) == OfficialAPICatalog.verificationStates)
        #expect(APIAccessOption.allCases.map(\.rawValue) == OfficialAPICatalog.accessStates)
        #expect(APIVerificationStageOption.allCases.map(\.rawValue)
            == OfficialAPICatalog.VerificationStage.allCases.map(\.rawValue))
    }

    @Test("fixed-value options publish their spellings as allowedValues")
    func allowedValuesPublished() throws {
        let root = try CommandCatalog.load(root: PellarCommand.self)
        func allowed(_ path: [String], _ flag: String) throws -> [String] {
            let command = try CommandCatalog.resolve(path, in: root)
            let parameter = (command.arguments ?? []).first { ($0.names ?? []).contains { $0.flag == flag } }
            return parameter?.allValues ?? []
        }
        #expect(try allowed(["release"], "--channel") == ["testflight", "app-store"])
        #expect(try allowed(["aso", "listing"], "--platform") == ["IOS", "MAC_OS", "TV_OS", "VISION_OS"])
        #expect(try allowed(["release"], "--stage")
            == ["preflight", "inspect", "prepare", "status", "authorization-template", "reconcile", "resume"])
        #expect(try allowed(["release"], "--beta-review") == ["none", "submit"])
        #expect(try allowed(["plan", "scaffold"], "--metadata-authoring") == ["disabled", "enabled"])
        #expect(try allowed(["phased-releases", "prepare"], "--action")
            == ["configure_inactive", "pause", "resume", "complete", "cancel_unstarted"])
    }
}
