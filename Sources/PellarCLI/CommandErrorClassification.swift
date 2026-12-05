import PellarCore
import Foundation

enum CommandErrorClassification {
    static func configurationError(
        for error: any Error,
        action: String
    ) -> OpsError? {
        if let schema = error as? UnsupportedReleasePlanSchemaError {
            return OpsError(
                code: .configurationError,
                message: "Could not \(action): \(schema.localizedDescription)",
                details: [
                    "schemaVersion": .string(schema.schemaVersion),
                    "currentSchemaVersion": .string(schema.currentSchemaVersion),
                    "document": .string(schema.document),
                    "recoverySuggestion": .string(schema.recoverySuggestion),
                ]
            )
        }

        let cocoa = error as NSError
        let missingInputCodes: Set<Int> = [
            CocoaError.Code.fileNoSuchFile.rawValue,
            CocoaError.Code.fileReadNoSuchFile.rawValue,
        ]
        guard cocoa.domain == NSCocoaErrorDomain,
              missingInputCodes.contains(cocoa.code) else { return nil }
        return OpsError(
            code: .configurationError,
            message: "Could not \(action): a required local input does not exist.",
            details: ["reason": .string(error.localizedDescription)]
        )
    }
}
