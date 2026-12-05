import Foundation

public enum HomebrewFormula {
    public static func write(distribution: URL, output: URL, archiveBaseURL: String? = nil) throws {
        try DistributionBuilder.verify(distribution: distribution)
        let parent = distribution.deletingLastPathComponent()
        let manifest = try DevelopmentIO.object(DevelopmentIO.read(parent.appendingPathComponent("manifest.json"), maximum: 8 * 1024 * 1024))
        let pattern = #"^pellar-([0-9]+\.[0-9]+\.[0-9]+)-darwin-(arm64|x86_64)$"#
        guard let version = try DevelopmentIO.matches(pattern, distribution.lastPathComponent).first,
              let architecture = try DevelopmentIO.matches(pattern, distribution.lastPathComponent, group: 2).first,
              let archive = manifest["archive"] as? [String: Any],
              let hash = archive["sha256"] as? String,
              archive["name"] as? String == distribution.lastPathComponent + ".tar.gz" else {
            throw DevelopmentError("Homebrew requires a versioned distribution and archive manifest")
        }
        let archiveName = distribution.lastPathComponent + ".tar.gz"
        let bytes = try DevelopmentIO.read(parent.appendingPathComponent(archiveName), maximum: 256 * 1024 * 1024)
        try DevelopmentIO.require(DevelopmentIO.hash(bytes) == hash && archive["bytes"] as? Int == bytes.count, "Distribution archive differs from manifest")
        let base = archiveBaseURL ?? "https://github.com/bayesianhunter/pellar/releases/download/v\(version)"
        guard let url = URLComponents(string: base), url.host != nil,
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost"].contains(url.host)),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              base.range(of: #"[\s'"\\]|#\{"#, options: .regularExpression) == nil else {
            throw DevelopmentError("Archive base URL must be HTTPS or loopback HTTP without credentials, query or fragment")
        }
        try DevelopmentIO.require(output.path.hasPrefix("/") && !FileManager.default.fileExists(atPath: output.path)
            && (try? output.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true, "Formula output must be new and absolute")
        let formula = """
        class Pellar < Formula
          desc "App Store Connect release workflows for agents and developers"
          homepage "https://github.com/bayesianhunter/pellar"
          url "\(base.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/\(archiveName)"
          version "\(version)"
          sha256 "\(hash)"
          license "Apache-2.0"

          depends_on :macos
          on_macos do
            depends_on macos: :ventura
          end
          depends_on arch: :\(architecture == "arm64" ? "arm64" : "x86_64")

          def install
            bin.install "pellar"
            pkgshare.install "Skills", "Examples", "docs", "THIRD_PARTY_LICENSES"
            pkgshare.install "README.md", "README.zh-Hans.md", "INSTALL.md", "SECURITY.md", "CHANGELOG.md"
            pkgshare.install "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md"
            prefix.install_symlink pkgshare/"LICENSE", pkgshare/"NOTICE", pkgshare/"THIRD_PARTY_NOTICES.md"
            doc.install_symlink pkgshare.children
          end

          test do
            require "json"
            isolated_home = testpath/"home"
            isolated_home.mkpath
            ENV["HOME"] = isolated_home.to_s
            ENV["CFFIXED_USER_HOME"] = isolated_home.to_s
            ENV["PELLAR_CONFIG"] = (isolated_home/".config/pellar/config.json").to_s
            ENV.delete_if { |key, _| key.start_with?("ASC_", "APP_STORE_CONNECT_", "API_PRIVATE_KEYS_") }
            assert_equal "\(version)", JSON.parse(shell_output("#{bin}/pellar version --json")).fetch("data").fetch("version")
            summary = JSON.parse(shell_output("#{bin}/pellar api summary --json")).fetch("data")
            assert_equal false, summary.fetch("credentialAccess")
            assert_equal false, summary.fetch("networkRequests")
            data = JSON.parse(shell_output("#{bin}/pellar init --no-probe --json --non-interactive")).fetch("data")
            assert_equal false, data.fetch("configurationWritten")
            assert_equal false, data.fetch("secretsWritten")
            setup = data.fetch("setup")
            assert_equal "configure", setup.fetch("goal")
            assert_equal "credentials", setup.fetch("stage")
            assert_equal "needs_answer", setup.fetch("status")
            action = setup.fetch("nextAction")
            assert_equal "answer", action.fetch("kind")
            refute_empty action.fetch("questions")
            assert_equal ["pellar", "init"], action.fetch("command").first(2)
            assert_includes action.fetch("command"), "--no-probe"
            assert_includes setup.fetch("notValidated"), "mutation_permissions"
            %w[complete keySetupComplete projectSetup questions nextCommand].each { |field| refute data.key?(field) }
            refute_path_exists isolated_home/".config/pellar/config.json"
            skill = JSON.parse(shell_output("#{bin}/pellar skill --json")).fetch("data").fetch("path")
            assert_equal (pkgshare/"Skills/pellar/SKILL.md").realpath.to_s, skill
            assert_path_exists pkgshare/"Skills/pellar/SKILL.md"
            assert_path_exists doc/"Skills/pellar/SKILL.md"
            assert_path_exists doc/"docs/contract.md"
            assert_path_exists doc/"docs/engine.md"
          end
        end

        """
        try DevelopmentIO.write(Data(formula.utf8), output)
    }
}
