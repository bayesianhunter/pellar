import PellarASC
@testable import PellarCLI
import PellarCore
import Foundation
import Testing

private actor SetupWire: ASCTransporting {
    enum Shape: Sendable { case empty, existing, manual, foreignGroup, duplicate, wrongBundle, incomplete }
    let shape: Shape
    var methods: [String] = []
    init(_ shape: Shape) { self.shape = shape }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        methods.append(request.method)
        let value: JSONValue
        if request.path == "/v1/apps/app-1" {
            value = ["data": ["type": "apps", "id": "app-1", "attributes": ["bundleId": shape == .wrongBundle ? "com.other.app" : "com.example.app"]]]
        } else if request.path == "/v1/apps/app-1/betaGroups" {
            func group(_ id: String, internalGroup: Bool = false, automatic: Bool = false) -> JSONValue {
                ["type": "betaGroups", "id": .string(id), "attributes": ["name": "Existing group", "isInternalGroup": .bool(internalGroup), "hasAccessToAllBuilds": .bool(automatic)],
                 "relationships": ["app": ["data": ["type": "apps", "id": shape == .foreignGroup ? "another-app" : "app-1"]]]]
            }
            switch shape {
            case .empty: value = ["data": []]
            case .duplicate: value = ["data": [group("external"), group("external")]]
            case .manual: value = ["data": [group("manual-internal", internalGroup: true)]]
            case .incomplete:
                let offset = Int(request.query["cursor"] ?? "0") ?? 0
                value = ["data": .array((offset..<offset+200).map { group("group-\($0)") }),
                         "links": ["next": .string("https://api.appstoreconnect.apple.com/v1/apps/app-1/betaGroups?cursor=\(offset+200)")]]
            default: value = ["data": [group("internal", internalGroup: true, automatic: true), group("external")]]
            }
        } else { throw OpsError(code: .internalError, message: "Unexpected setup request") }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: value))
    }
}
@Suite("TestFlight group setup and owner decisions")
struct BetaGroupSetupTests {
    @Test("first preparation with no groups asks for audience and settings without selecting defaults")
    func firstPreparationRequiresDecision() async throws {
        let wire = SetupWire(.empty), client = ASCClient(transport: wire)
        do {
            try await ReleaseIntentCommand.requireTestFlightGroupDecision(client: client, appID: "app-1", bundleID: "com.example.app", requestedIDs: [])
            Issue.record("First delivery should pause for the owner")
        } catch let error as OpsError {
            #expect(error.code == .interactionRequired)
            guard let details = error.details, case .object(let setup)? = details["betaGroupSetup"],
                  case .array(let questions)? = setup["questions"] else { Issue.record("Missing structured setup decision"); return }
            #expect(setup["state"] == "setup_needed" && setup["requiresUserDecision"] == true)
            #expect(setup["selectedGroupIDs"] == [] && setup["acceptedAsAuthorization"] == false && setup["remoteWrites"] == false)
            #expect(questions.count == 3)
            if case .object(let internalQuestion) = questions[1], case .object(let externalQuestion) = questions[2] {
                #expect(internalQuestion["whenGroupChoice"] == ["create_internal", "create_both"])
                #expect(externalQuestion["whenGroupChoice"] == ["create_external", "create_both"])
                #expect(internalQuestion["automaticAllBuildsConfirmed"] == .null && externalQuestion["access"] == .null)
                #expect(internalQuestion["accessOptions"] == nil)
            } else { Issue.record("Missing conditional settings") }
            for question in questions.dropFirst() {
                guard case .object(let fields) = question else { Issue.record("Malformed question"); continue }
                #expect(fields["name"] == .null)
            }
        }
        #expect(await wire.methods == ["GET", "GET"])
    }
    @Test("valid existing explicit/default IDs avoid setup and repeated questions")
    func selectedGroupsAreReused() async throws {
        let wire = SetupWire(.existing)
        let setup = try await BetaGroupSetup.observe(client: ASCClient(transport: wire), appID: "app-1", bundleID: "com.example.app", requestedIDs: ["external", "internal"])
        #expect(setup.state == "ready" && !setup.requiresUserDecision)
        #expect(setup.payload["questions"] == [] && setup.payload["selectedGroupIDs"] == ["external", "internal"])
        #expect(await wire.methods.allSatisfy { $0 == "GET" })
    }
    @Test("eligible existing groups are choices, not automatic delivery targets")
    func existingGroupsNeedSelection() async throws {
        let setup = try await BetaGroupSetup.observe(client: ASCClient(transport: SetupWire(.existing)), appID: "app-1", bundleID: "com.example.app", requestedIDs: [])
        #expect(setup.state == "selection_needed" && setup.requiresUserDecision)
        #expect(setup.payload["selectedGroupIDs"] == [])
    }
    @Test("manual internal groups and missing groups require a new release selection")
    func unavailableSelection() async throws {
        let manual = try await BetaGroupSetup.observe(client: ASCClient(transport: SetupWire(.manual)), appID: "app-1", bundleID: "com.example.app", requestedIDs: ["manual-internal"])
        #expect(manual.state == "selected_groups_unavailable" && manual.payload["selectedGroupIDs"] == [])
        #expect(manual.payload["unavailableRequestedIDs"] == ["manual-internal"])
        let unselected = try await BetaGroupSetup.observe(client: ASCClient(transport: SetupWire(.manual)),
            appID: "app-1", bundleID: "com.example.app", requestedIDs: [])
        #expect(unselected.state == "no_eligible_groups" && unselected.requiresUserDecision)
        let missing = try await BetaGroupSetup.observe(client: ASCClient(transport: SetupWire(.existing)), appID: "app-1", bundleID: "com.example.app", requestedIDs: ["deleted-id"])
        #expect(missing.state == "selected_groups_unavailable" && missing.payload["selectedGroupIDs"] == [])
    }
    @Test("foreign identity, duplicate resources and incomplete pages never imply first-time setup", arguments: [SetupWire.Shape.foreignGroup, .duplicate, .wrongBundle, .incomplete])
    fileprivate func invalidObservation(shape: SetupWire.Shape) async throws {
        let wire = SetupWire(shape)
        do {
            _ = try await BetaGroupSetup.observe(client: ASCClient(transport: wire), appID: "app-1", bundleID: "com.example.app", requestedIDs: [])
            Issue.record("Invalid observations must fail, not invent an empty app")
        } catch let error as OpsError { #expect(error.code == .remoteStateError) }
        #expect(await wire.methods.allSatisfy { $0 == "GET" })
    }
    @Test("the standalone setup command asks only for unresolved decisions, with no remote mutation", arguments: [false, true])
    func standaloneSetup(selected: Bool) async throws {
        let out = OutputLines(), wire = SetupWire(selected ? .existing : .empty)
        let arguments = ["beta-groups", "setup", "--app", "app-1", "--bundle-identifier", "com.example.app", "--json", "--non-interactive"]
            + (selected ? ["--group", "internal", "--group", "external"] : [])
        let exit = await ASCOverrides.$transport.withValue(wire) {
            await ASCOverrides.$environment.withValue([:]) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments,
                    channels: .init(out: out.append, err: { _ in }))
            }
        }
        let envelope = try out.envelope()
        #expect(exit == 0 && envelope.ok && envelope.command == "pellar beta-groups setup")
        guard case .object(let data)? = envelope.data else { Issue.record("Missing setup payload"); return }
        #expect(data["requiresUserDecision"] == .bool(!selected) && data["mutationsRequireSeparateGrant"] == true)
        #expect(await wire.methods == ["GET", "GET"])
    }
}
