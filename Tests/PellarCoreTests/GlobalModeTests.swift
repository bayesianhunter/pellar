import PellarCore
import Testing

@Suite("Global mode raw-argument scan")
struct GlobalModeTests {
    @Test("flags detected in any position")
    func anyPosition() {
        #expect(GlobalMode(scanning: ["--json", "version"]) == GlobalMode(json: true, nonInteractive: false))
        #expect(GlobalMode(scanning: ["version", "--json"]) == GlobalMode(json: true, nonInteractive: false))
        #expect(
            GlobalMode(scanning: ["doctor", "--non-interactive", "--json"])
                == GlobalMode(json: true, nonInteractive: true)
        )
    }

    @Test("scan stops at the -- terminator")
    func terminator() {
        #expect(
            GlobalMode(scanning: ["version", "--", "--json", "--non-interactive"])
                == GlobalMode(json: false, nonInteractive: false)
        )
    }

    @Test("no flags means human interactive mode")
    func defaults() {
        #expect(GlobalMode(scanning: ["version"]) == GlobalMode(json: false, nonInteractive: false))
    }
}

@Suite("Value-slot-aware token scan")
struct ArgumentScanTests {
    private let valueOptions: Set<String> = ["--key-id", "--cursor"]

    @Test("a global flag in a value slot never toggles the mode")
    func valueSlotDoesNotToggle() {
        #expect(
            GlobalMode(scanning: ["doctor", "--cursor", "--json"], valueTakingOptions: valueOptions)
                == GlobalMode(json: false, nonInteractive: false)
        )
    }

    @Test("the =value form has no value slot and the next token still scans")
    func equalsFormKeepsScanning() {
        #expect(
            GlobalMode(scanning: ["doctor", "--cursor=abc", "--json"], valueTakingOptions: valueOptions)
                == GlobalMode(json: true, nonInteractive: false)
        )
    }

    @Test("scannableTokens drops value slots and stops at --")
    func tokenSelection() {
        #expect(
            ArgumentScan.scannableTokens(
                in: ["builds", "--key-id", "--version", "list", "--", "tail"],
                valueTakingOptions: valueOptions
            ) == ["builds", "--key-id", "list"]
        )
    }

    @Test("a trailing value option with no value left cannot skip past the end")
    func trailingOption() {
        #expect(
            ArgumentScan.scannableTokens(in: ["--key-id"], valueTakingOptions: valueOptions)
                == ["--key-id"]
        )
    }

    @Test("empty registry scans every token")
    func emptyRegistry() {
        #expect(
            ArgumentScan.scannableTokens(in: ["a", "--key-id", "--json"], valueTakingOptions: [])
                == ["a", "--key-id", "--json"]
        )
    }
}
