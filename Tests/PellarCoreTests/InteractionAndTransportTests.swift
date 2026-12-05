import PellarASC
import PellarCore
import Testing

@Suite("Non-interactive guard")
struct InteractionTests {
    @Test("throws interaction_required when non-interactive")
    func blocksPrompting() {
        let context = OpsContextValue(
            toolName: "pellar",
            mode: GlobalMode(json: false, nonInteractive: true),
            channels: OutputChannels(out: { _ in }, err: { _ in })
        )
        OpsContext.$current.withValue(context) {
            #expect {
                try Interaction.requireAllowed(feature: "credential entry", command: "pellar login")
            } throws: { error in
                (error as? OpsError)?.code == .interactionRequired
            }
        }
    }

    @Test("passes when interactive")
    func allowsPrompting() throws {
        let context = OpsContextValue(
            toolName: "pellar",
            mode: GlobalMode(json: false, nonInteractive: false),
            channels: OutputChannels(out: { _ in }, err: { _ in })
        )
        try OpsContext.$current.withValue(context) {
            try Interaction.requireAllowed(feature: "credential entry", command: "pellar login")
        }
    }
}

@Suite("ASC transport seam")
struct ASCTransportTests {
    @Test("placeholder transport fails with not_implemented")
    func unimplementedTransport() async {
        let transport: any ASCTransporting = UnimplementedASCTransport()
        await #expect {
            _ = try await transport.send(ASCRequest(path: "/v1/apps"))
        } throws: { error in
            (error as? OpsError)?.code == .notImplemented
        }
    }
}
