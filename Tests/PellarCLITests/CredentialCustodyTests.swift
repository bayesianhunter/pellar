import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarCLI

@Suite("Credential custody and honest permission boundaries")
struct CredentialCustodyTests {
    @Test("read evidence never claims Admin role or request-creation permission", arguments: ["verified", "denied", "unverified"])
    func permissionBoundary(status: String) {
        let access = CredentialPresentation.analyticsPermissions(readStatus: status)
        guard case .object(let fields) = access, case .object(let read)? = fields["reportRequestRead"],
              case .object(let create)? = fields["reportRequestCreation"] else { Issue.record("Missing boundary"); return }
        #expect(read["status"] == .string(status))
        #expect(create["requiredRole"] == "Admin" && create["status"] == "unverified")
        #expect(fields["roleStatus"] == "unverified" && fields["writeProbePerformed"] == false)
        var probe = KeyAccess()
        probe.capabilities[.analyticsReports] = .verified
        guard case .object(let json) = probe.json else { Issue.record("Missing probe"); return }
        #expect(json["permissionScope"] == CredentialPresentation.analyticsPermissions(readStatus: "verified"))
    }

    @Test("an explicit import uses the standard key name and refuses occupied paths", arguments: [false, true])
    func canonicalImport(danglingLink: Bool) throws {
        let root = URL(fileURLWithPath: "/private/tmp/custody-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("AuthKey_KEYIMPORT1_SyntheticLabel.p8")
        let bytes = Data("synthetic fixture; never used to sign".utf8)
        try bytes.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        let key = FoundKey(keyID: "KEYIMPORT1", kind: .team, path: source.path, label: "SyntheticLabel", exposed: false, stray: true)
        let target = root.path + "/.appstoreconnect/private_keys/AuthKey_KEYIMPORT1.p8"
        if danglingLink {
            try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: target, withDestinationPath: root.path + "/missing")
            #expect(throws: OpsError.self) { try KeySetup.move(key, home: root.path) }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target) == root.path + "/missing")
        } else {
            #expect(try KeySetup.move(key, home: root.path) == target)
            #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == bytes)
            try Data("second source".utf8).write(to: source)
            #expect(throws: OpsError.self) { try KeySetup.move(key, home: root.path) }
            #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == bytes)
        }
    }
}
