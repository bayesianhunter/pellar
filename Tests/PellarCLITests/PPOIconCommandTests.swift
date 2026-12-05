import ArgumentParser
import PellarCLI
import PellarCore
import Testing

@Suite("Native icon command and exact preview")
struct PPOIconCommandTests {
    @Test("icon preparation requires no handwritten operation file or output path")
    func parse() throws {
        let parsed = try PPOIconPrepareCommand.parseAsRoot(["--app", "app-1", "--experiment", "experiment-1", "--treatment", "treatment-1", "--icon-name", "Blue"])
        let command = try #require(parsed as? PPOIconPrepareCommand)
        #expect(command.iconName == "Blue" && command.output == nil)
    }
}
