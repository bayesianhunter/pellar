import PellarCore

enum ChinaMainlandCompliance {
    struct Check: Sendable {
        let setting: String
        let name: String
        let requirement: String

        var action: String {
            "The Account Holder or Admin must open App Store Connect > Apps > the exact app > General > App Compliance > \(name), "
                + "complete the Yes/No declaration and verify its status is Active. \(requirement) "
                + "No public API reads or submits this declaration or its documents; complete it on the website: https://appstoreconnect.apple.com/."
        }

        var json: JSONValue {
            .object([
                "setting": .string(setting), "territory": "CHN",
                "status": "not_verified_by_public_api",
                "action": .string(action),
                "source": "https://developer.apple.com/help/app-store-connect/manage-compliance-information/view-china-mainland-compliance-information",
            ])
        }
    }

    static let checks: [Check] = [
        .init(setting: "aiGeneratedOrSyntheticContent", name: "AI-Generated or Synthetic Content",
              requirement: "If offered in China mainland, provide approved LLM or algorithm filing details and third-party technology authorization where applicable; otherwise declare No."),
        .init(setting: "securityAssessment", name: "Security Assessment",
              requirement: "If China mainland features require assessment, provide proof of a passed assessment and the assessment report; otherwise declare No."),
    ]
}
