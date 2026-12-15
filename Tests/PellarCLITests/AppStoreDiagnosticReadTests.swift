import ArgumentParser
import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

@testable import PellarCLI

private func runDiagnosticRead(
    _ arguments: [String], transport: any ASCTransporting
) async throws -> (Int32, Envelope) {
    let output = OutputLines()
    let error = OutputLines()
    let code = await ASCOverrides.$transport.withValue(transport) {
        await CLIRunner.run(
            root: PellarCommand.self, toolName: "pellar", arguments: arguments,
            channels: .init(out: { output.append($0) }, err: { error.append($0) })
        )
    }
    return (code, try JSONDecoder().decode(Envelope.self, from: Data(output.lines.joined().utf8)))
}

@Suite("App Store diagnostic read commands")
struct AppStoreDiagnosticReadTests {
    @Test("store-copy exposes promotional text, both listing URLs and the app info each listing row belongs to")
    func storeCopyExposesFullLocalizedAuthoringSurface() async throws {
        let transport = ScriptedTransport(bodies: [
            #"{"data":[{"type":"appInfos","id":"info-1","attributes":{"state":"PREPARE_FOR_SUBMISSION"}}]}"#,
            #"{"data":[{"type":"appInfoLocalizations","id":"listing-1","attributes":{"locale":"en-US","name":"PellarSample","subtitle":"Move","privacyPolicyUrl":"https://example.com/privacy"}}]}"#,
            #"{"data":[{"type":"appStoreVersions","id":"version-1","attributes":{"platform":"IOS","versionString":"1.8.1","appVersionState":"PREPARE_FOR_SUBMISSION"},"relationships":{"build":{"data":{"type":"builds","id":"build-1"}}}}]}"#,
            #"{"data":[{"type":"appStoreVersionLocalizations","id":"locale-1","attributes":{"locale":"en-US","keywords":"training","whatsNew":"Faster","description":"Train smarter","promotionalText":"New challenge","supportUrl":"https://example.com/support","marketingUrl":"https://example.com/marketing"}}]}"#,
            #"{"data":[{"type":"appStoreVersions","id":"version-1","attributes":{"platform":"IOS","versionString":"1.8.1","appVersionState":"PREPARE_FOR_SUBMISSION"},"relationships":{"build":{"data":{"type":"builds","id":"build-1"}}}}]}"#,
            #"{"data":{"type":"appStoreReviewDetails","id":"review-1","attributes":{"demoAccountRequired":false,"notes":"Review notes"}}}"#,
            #"{"data":[]}"#,
        ])

        let result = try await runDiagnosticRead(
            [
                "app-store-versions", "store-copy", "--app", "app-1",
                "--marketing-version", "1.8.1", "--json",
            ],
            transport: transport
        )
        #expect(result.0 == 0)
        #expect(result.1.command == "pellar app-store-versions store-copy")
        guard case .object(let data)? = result.1.data,
              case .array(let version)? = data["version"],
              case .object(let row)? = version.first
        else { Issue.record("missing store-copy version row"); return }
        #expect(row["promotionalText"] == .string("New challenge"))
        #expect(row["supportUrl"] == .string("https://example.com/support"))
        #expect(row["marketingUrl"] == .string("https://example.com/marketing"))
        guard case .array(let listing)? = data["listing"], case .object(let info)? = listing.first
        else { Issue.record("missing store-copy listing row"); return }
        #expect(info["appInfoID"] == .string("info-1"))
        #expect(info["appInfoState"] == .string("PREPARE_FOR_SUBMISSION"))
        #expect(info["appInfoRole"] == .string("editable"))
    }

    @Test("screenshots reports delivery errors and warnings as structured values")
    func screenshotsExposeDeliveryDiagnostics() async throws {
        let transport = ScriptedTransport(bodies: [
            #"{"data":[{"type":"appStoreVersions","id":"version-1","attributes":{"platform":"IOS","versionString":"1.8.1","appStoreState":"PREPARE_FOR_SUBMISSION"}}]}"#,
            #"{"data":[{"type":"appStoreVersionLocalizations","id":"locale-1","attributes":{"locale":"en-US"}}]}"#,
            #"{"data":[{"type":"appScreenshotSets","id":"set-1","attributes":{"screenshotDisplayType":"APP_IPHONE_67"}}]}"#,
            #"{"data":[{"type":"appScreenshots","id":"shot-1","attributes":{"fileName":"01.png","fileSize":123,"sourceFileChecksum":"abc123","imageAsset":{"width":1290,"height":2796},"assetDeliveryState":{"state":"FAILED","errors":[{"code":"INVALID_DIMENSIONS","description":"Expected a supported size"}],"warnings":[{"code":"ALPHA_CHANNEL","description":"Transparency is ignored"}]}}}]}"#,
        ])

        let result = try await runDiagnosticRead(
            [
                "app-store-versions", "screenshots", "--app", "app-1",
                "--marketing-version", "1.8.1", "--json",
            ],
            transport: transport
        )
        #expect(result.0 == 0)
        guard case .object(let data)? = result.1.data,
              case .array(let versions)? = data["versions"],
              case .object(let version)? = versions.first,
              case .array(let localizations)? = version["localizations"],
              case .object(let localization)? = localizations.first,
              case .array(let sets)? = localization["screenshotSets"],
              case .object(let set)? = sets.first,
              case .array(let screenshots)? = set["screenshots"],
              case .object(let screenshot)? = screenshots.first,
              case .array(let errors)? = screenshot["deliveryErrors"],
              case .array(let warnings)? = screenshot["deliveryWarnings"]
        else { Issue.record("missing screenshot delivery diagnostics"); return }
        #expect(screenshot["deliveryState"] == .string("FAILED"))
        #expect(screenshot["width"] == .int(1290))
        #expect(screenshot["height"] == .int(2796))
        #expect(errors == [.object([
            "code": .string("INVALID_DIMENSIONS"),
            "description": .string("Expected a supported size"),
        ])])
        #expect(warnings == [.object([
            "code": .string("ALPHA_CHANNEL"),
            "description": .string("Transparency is ignored"),
        ])])
    }
}
