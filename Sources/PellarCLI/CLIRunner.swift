import ArgumentParser
import PellarCore
import PellarASC
import Foundation

/// Returns the exit code instead of exiting, so tests can run the whole CLI
/// in-process with injected channels.
public enum CLIRunner {
    public static func run(
        root: ParsableCommand.Type,
        toolName: String,
        arguments: [String],
        channels: OutputChannels = .standard
    ) async -> Int32 {
        let mode = GlobalMode(scanning: arguments, valueTakingOptions: KnownValueOptions.all)
        // Every output line passes the vault, so secrets registered below cannot leak.
        let vault = SecretVault()
        let context = OpsContextValue(
            toolName: toolName,
            mode: mode,
            channels: channels.redacting(with: vault),
            capabilities: (root as? any OpsRootCommand.Type)?.capabilities ?? [:],
            secretVault: vault
        )
        let environment = ASCOverrides.environment ?? ProcessInfo.processInfo.environment
        let records = environment["PELLAR_RECORDS_DIRECTORY"] ?? ProcessInfo.processInfo.environment["PELLAR_RECORDS_DIRECTORY"] ?? environment["HOME"].map { $0 + "/" + ReleaseRecordArchive.defaultRelativeRoot }
        return await ReleaseRecordArchive.$root.withValue(records.map(ReleaseRecordArchive.resolvedLocation)) {
        await OpsContext.$current.withValue(context) {
            // `--help` and `--version` work in any position, `--help` winning; the
            // scan skips option values so `--key-id --version` is not `version`.
            let scanned = scannableTokens(in: arguments)
            if scanned.contains("--help") || scanned.contains("-h") {
                let resolution = resolveTarget(root: root, toolName: toolName, arguments: arguments)
                let text = resolution.target == root
                    ? root.helpMessage()
                    : root.helpMessage(for: resolution.target)
                if context.mode.json {
                    let envelope = Envelope.success(
                        command: resolution.path,
                        data: ["help": .string(text)]
                    )
                    context.channels.out(EnvelopeEncoding.encode(envelope))
                } else {
                    context.channels.out(text)
                }
                return 0
            }
            if scanned.contains("--version") {
                SharedEmit.version()
                return 0
            }
            do {
                let command = try root.parseAsRoot(arguments)
                if needsOfficialSpecification(command) {
                    let source = try await OfficialSpecificationDownload.load()
                    try await OfficialAPIOverrides.$catalog.withValue(source.catalog) {
                        try await OfficialAPIOverrides.$downloaded.withValue(source.downloaded) {
                            try await execute(command)
                        }
                    }
                } else {
                    try await execute(command)
                }
                return 0
            } catch let error as OpsError {
                // Throw sites leave `command` nil; the runner attributes the error.
                let commandPath = error.command
                    ?? resolveTarget(root: root, toolName: toolName, arguments: arguments).path
                report(
                    code: error.code,
                    message: error.message,
                    command: commandPath,
                    details: error.details,
                    usageText: nil,
                    context: context
                )
                return error.code.exitCode
            } catch {
                let commandPath = resolveTarget(
                    root: root,
                    toolName: toolName,
                    arguments: arguments
                ).path
                let argumentParserExit = root.exitCode(for: error)
                if argumentParserExit.isSuccess {
                    let text = root.fullMessage(for: error)
                    if context.mode.json {
                        let envelope = Envelope.success(
                            command: commandPath,
                            data: ["help": .string(text)]
                        )
                        context.channels.out(EnvelopeEncoding.encode(envelope))
                    } else if !text.isEmpty {
                        context.channels.out(text)
                    }
                    return 0
                }
                let code: OpsErrorCode = argumentParserExit.rawValue == 64 ? .usageError : .internalError
                // ArgumentParser can reject a pasted key as an unknown flag before the command validates it.
                let message = root.message(for: error)
                let containsSecret = LocalConfiguration.containsSecretMaterial(message)
                report(
                    code: code,
                    message: containsSecret ? "Invalid option containing secret material. Supply a key file path." : message,
                    command: commandPath,
                    details: nil,
                    usageText: containsSecret ? nil : root.fullMessage(for: error),
                    context: context
                )
                return code.exitCode
            }
        }
        }
    }

    private static func execute(_ command: any ParsableCommand) async throws {
        if var asynchronous = command as? any AsyncParsableCommand {
            try await asynchronous.run()
        } else {
            var synchronous = command
            try synchronous.run()
        }
    }

    private static func needsOfficialSpecification(_ command: any ParsableCommand) -> Bool {
        switch command {
        case is OfficialAPIShowCommand, is OfficialAPISchemaCommand, is OfficialAPIValidateCommand,
             is OfficialAPIReadCommand, is OfficialAPIPlanCreateCommand, is OfficialAPIPlanShowCommand,
             is OfficialAPIAuthorizationTemplateCommand, is OfficialAPIRunStartCommand,
             is OfficialAPIRunObserveCommand,
             is OfficialAPIRunApplyCommand, is ProtectedAPIPlanPrepareCommand, is PhasedReleasesPrepareCommand,
             is PPOPromotionPrepareCommand, is PPOPromotionStatusCommand, is AppStoreDraftPrepareCommand,
             is ProductReviewMetadataPrepareCommand, is AppleSettingsListCommand, is AppleSettingsGapsCommand,
             is AppleSettingsDiffCommand:
            return true
        default:
            return false
        }
    }

    private static func scannableTokens(in arguments: [String]) -> [String] {
        ArgumentScan.scannableTokens(in: arguments, valueTakingOptions: KnownValueOptions.all)
    }

    /// The deepest subcommand reachable from the positional tokens. A leading
    /// `help` is dropped so attribution lands on the command whose help is shown.
    private static func resolveTarget(
        root: ParsableCommand.Type,
        toolName: String,
        arguments: [String]
    ) -> (path: String, target: ParsableCommand.Type) {
        var positionals = scannableTokens(in: arguments).filter { !$0.hasPrefix("-") }
        if positionals.first == "help" {
            positionals.removeFirst()
        }
        var target: ParsableCommand.Type = root
        var path = toolName
        for token in positionals {
            guard
                let next = target.configuration.subcommands
                    .first(where: { $0.configuration.commandName == token })
            else { break }
            target = next
            path += " \(token)"
        }
        return (path, target)
    }

    private static func report(
        code: OpsErrorCode,
        message: String,
        command: String,
        details: [String: JSONValue]?,
        usageText: String?,
        context: OpsContextValue
    ) {
        if context.mode.json {
            let envelope = Envelope.failure(
                command: command,
                code: code,
                message: message,
                details: details
            )
            context.channels.out(EnvelopeEncoding.encode(envelope))
            // A mirror for logs; agents parse only stdout.
            context.channels.err("error(\(code.rawValue)): \(message)")
        } else {
            if let usageText, !usageText.isEmpty {
                context.channels.err(usageText)
            } else {
                context.channels.err("error(\(code.rawValue)): \(message)")
            }
        }
    }
}
