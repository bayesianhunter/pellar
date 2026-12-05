import ArgumentParser
import PellarCLI
import Testing

@Suite("PPO promotion CLI exact selectors")
struct PPOPromotionCommandTests {
    @Test("prepare retains exact target selectors and managed output is optional")
    func prepare() throws {
        let command = try PPOPromotionsCommand.parseAsRoot(["prepare", "--project", "project", "--experiment", "experiment-1",
                                                          "--treatment", "treatment-1", "--version-id", "version-1"])
        let prepare = try #require(command as? PPOPromotionPrepareCommand)
        #expect(prepare.project == "project" && prepare.experiment == "experiment-1")
        #expect(prepare.treatment == "treatment-1" && prepare.versionID == "version-1" && prepare.output == nil)
    }

    @Test("status supports an exact existing managed run without asking for mutation input")
    func status() throws {
        let command = try PPOPromotionsCommand.parseAsRoot(["status", "--run-id", "c51c58af-e259-462c-a189-5c6ad5d052b9"])
        let status = try #require(command as? PPOPromotionStatusCommand)
        #expect(status.runID == "c51c58af-e259-462c-a189-5c6ad5d052b9" && status.plan == nil && status.journal == nil)
    }

    @Test("a marketing version cannot stand in for the required version-id selector")
    func missingTarget() {
        #expect(throws: (any Error).self) {
            _ = try PPOPromotionsCommand.parseAsRoot(["prepare", "--project", "project", "--experiment", "experiment-1", "--treatment", "treatment-1"])
        }
    }
}
