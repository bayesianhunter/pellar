import PellarCLI
import Foundation

exit(
    await CLIRunner.run(
        root: PellarCommand.self,
        toolName: "pellar",
        arguments: Array(CommandLine.arguments.dropFirst())
    )
)
