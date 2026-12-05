import ArgumentParser
import Darwin
import Foundation
import PellarCore
import Security

public struct PlanSetupReviewLoginsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "setup-review-logins",
        abstract: "Store plan-bound review logins with hidden terminal input; existing items are skipped by default.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Sealed release plan defining the exact review accounts and Keychain locators.")
    var planPath: String
    @Flag(name: .customLong("replace"), help: "Offer to replace existing login values after terminal confirmation; preserve their access permissions.")
    var replace = false

    public init() {}

    public func run() throws {
        let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
        let needs = plan.reviewLoginRequirements
        try ReviewLoginWizard.validate(needs)
        var stored: [JSONValue] = [], skipped: [JSONValue] = []
        for need in needs {
            try Task.checkCancellation()
            let present = KeychainPresence.exists(service: need.service, account: need.account)
            if present && !replace {
                skipped.append(.string(need.service))
                continue
            }
            let mode = OpsContext.current.mode
            guard !mode.json, !mode.nonInteractive,
                  ReviewLoginWizard.prompt != nil || (isatty(STDIN_FILENO) != 0 && isatty(STDERR_FILENO) != 0) else {
                throw OpsError(code: .interactionRequired,
                    message: "Run plan setup-review-logins --plan <sealed-plan-path> in an interactive terminal without --json or --non-interactive. Passwords cannot be supplied by arguments or stdin. Previously saved items are retained.")
            }
            let out = OpsContext.current.channels
            out.err("App: \(plan.app.bundleIdentifier) (\(plan.app.id)); plan \(plan.planHash)")
            out.err("Review account: \(Self.display(need.demoAccountName!))")
            out.err("Keychain: \(need.service) / \(need.account)")
            out.err(present
                ? "Replace only this item's value; its existing access permissions stay unchanged."
                : "Create this item trusting /usr/bin/security. Any process running as your user can use that reader while Keychain access is available. This does not authorize a release.")
            let prompt = ReviewLoginWizard.prompt ?? ReviewLoginWizard.terminalInput
            guard try prompt("Type save to continue (anything else stops): ", false) == "save" else {
                throw ReviewLoginWizard.stopped()
            }
            guard let password = try prompt("Review demo password (hidden; empty stops): ", true), !password.isEmpty else {
                throw ReviewLoginWizard.stopped()
            }
            OpsContext.current.secretVault.registerSensitive(password)
            let payload = try ReviewLoginWizard.payload(name: need.demoAccountName!, password: password)
            OpsContext.current.secretVault.register(String(decoding: payload, as: UTF8.self))
            try Task.checkCancellation()
            do {
                try (ReviewLoginWizard.write ?? ReviewLoginCredentialStore.write)(need, payload, present)
            } catch {
                throw OpsError(code: .configurationError,
                    message: "Could not save this Keychain login. Previously saved items are retained; no release was performed.")
            }
            stored.append(.string(need.service))
            out.err("Saved review login; no password is displayed.")
        }
        ASCCommandSupport.emit(subcommand: "plan setup-review-logins", data: [
            "planHash": .string(plan.planHash), "stored": .array(stored), "skipped": .array(skipped),
            "complete": .bool(true),
        ], human: ["Review login setup complete: \(stored.count) saved, \(skipped.count) existing items skipped.",
                   "Existing items were checked for presence only; password validity and sign-in were not verified."])
    }

    private static func display(_ value: String) -> String {
        String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }
}

enum ReviewLoginWizard {
    typealias Prompt = @Sendable (_ question: String, _ hidden: Bool) throws -> String?
    typealias Writer = @Sendable (_ need: ReviewLoginRequirement, _ payload: Data, _ replacing: Bool) throws -> Void
    @TaskLocal static var prompt: Prompt?
    @TaskLocal static var write: Writer?

    static func validate(_ needs: [ReviewLoginRequirement]) throws {
        var names: [String: String] = [:]
        for need in needs {
            guard need.service.count <= 128,
                  need.service.range(of: #"^[A-Za-z][A-Za-z0-9_-]*(\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}$"#, options: .regularExpression) != nil,
                  need.account == "pellar",
                  let name = need.demoAccountName, !name.isEmpty, name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
                  names[need.service] == nil || names[need.service] == name else {
                throw OpsError(code: .configurationError, message: "Plan review logins must name one exact account per Keychain item.")
            }
            names[need.service] = name
        }
    }

    static func payload(name: String, password: String) throws -> Data {
        guard !name.isEmpty, !password.isEmpty else { throw stopped() }
        let data = try JSONEncoder().encode(["name": name, "password": password])
        guard data.count <= 16_384 else {
            throw OpsError(code: .configurationError, message: "Review login exceeds the 16 KiB runtime limit; this item was not saved.")
        }
        return data
    }

    static func terminalInput(_ question: String, hidden: Bool) throws -> String? {
        var buffer = [CChar](repeating: 0, count: 16_386)
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        guard readpassphrase(question, &buffer, buffer.count, RPP_REQUIRE_TTY | (hidden ? RPP_ECHO_OFF : RPP_ECHO_ON)) != nil else {
            throw stopped()
        }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        guard length < buffer.count - 1,
              let value = String(bytes: buffer.prefix(length).map { UInt8(bitPattern: $0) }, encoding: .utf8) else {
            throw OpsError(code: .configurationError, message: "Terminal input is too long or not UTF-8; this item was not saved.")
        }
        return value
    }

    static func stopped() -> OpsError {
        .init(code: .interactionRequired, message: "Review login setup stopped. Previously saved items are retained; no release was performed.")
    }
}

/// Uses the deprecated file-keychain ACL API on purpose: it is the only way to
/// let `/usr/bin/security` read the item later without a prompt.
enum ReviewLoginCredentialStore {
    static let creationMarker = Data("com.pellar.created-review-login".utf8)

    static func purgeCreated(searchList: [SecKeychain]? = nil) throws {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrAccount: "pellar",
            kSecAttrGeneric: creationMarker, kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll,
            kSecUseAuthenticationUI: kSecUseAuthenticationUIFail,
        ]
        if let searchList { query[kSecMatchSearchList] = searchList }
        var result: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &result)
        if found == errSecItemNotFound { return }
        guard found == errSecSuccess, let items = result as? [SecKeychainItem] else { throw purgeFailure() }
        for item in items {
            let status = SecKeychainItemDelete(item)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw purgeFailure() }
        }
    }

    private static func purgeFailure() -> OpsError {
        .init(code: .configurationError,
              message: "Could not remove Pellar's review logins from Keychain. Unlock your login keychain and retry pellar uninstall --purge.")
    }

    static func write(_ need: ReviewLoginRequirement, payload: Data, replacing: Bool) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: need.service,
            kSecAttrAccount: need.account, kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitOne,
            kSecUseAuthenticationUI: kSecUseAuthenticationUIFail,
        ]
        var item: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &item)
        if replacing {
            guard found == errSecSuccess, let item,
                  CFGetTypeID(item) == SecKeychainItemGetTypeID() else { throw failure() }
            let status = payload.withUnsafeBytes {
                SecKeychainItemModifyAttributesAndData(unsafeDowncast(item, to: SecKeychainItem.self), nil, UInt32($0.count), $0.baseAddress)
            }
            guard status == errSecSuccess else { throw failure() }
        } else {
            guard found == errSecItemNotFound else { throw failure() }
            var trusted: SecTrustedApplication?
            var access: SecAccess?
            guard SecTrustedApplicationCreateFromPath("/usr/bin/security", &trusted) == errSecSuccess, let trusted,
                  SecAccessCreate(need.service as CFString, [trusted] as CFArray, &access) == errSecSuccess,
                  let access else { throw failure() }
            let attributes: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword, kSecAttrService: need.service,
                kSecAttrAccount: need.account, kSecAttrLabel: need.service,
                kSecAttrAccess: access, kSecAttrGeneric: creationMarker, kSecValueData: payload,
            ]
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw failure() }
        }
    }

    private static func failure() -> OpsError {
        .init(code: .configurationError, message: "Keychain login storage failed.")
    }
}
