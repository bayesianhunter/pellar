# Third-party and source notices

Pellar's first-party code and annotations are licensed under
[Apache-2.0](LICENSE). See [NOTICE](NOTICE) for copyright and trademark
information.

| Package | Version | Source | License |
| --- | --- | --- | --- |
| swift-argument-parser | 1.8.2 | [Upstream](https://github.com/apple/swift-argument-parser) | [License text](THIRD_PARTY_LICENSES/swift-argument-parser.txt) |
| swift-subprocess | 1.0.0 | [Upstream](https://github.com/swiftlang/swift-subprocess) | [License text](THIRD_PARTY_LICENSES/swift-subprocess.txt) |
| swift-system | 1.8.0 | [Upstream](https://github.com/apple/swift-system) | [License text](THIRD_PARTY_LICENSES/swift-system.txt) |

Source and binary distributions include the original upstream license texts
and the [Swift license with its Runtime Library Exception](THIRD_PARTY_LICENSES/Swift-Runtime-Library-Exception.txt).
The packages are credited to Apple Inc. and their upstream contributors.
Exact dependency revisions are recorded in `Package.resolved`.

## Apple App Store Connect sources

Pellar downloads the full [App Store Connect OpenAPI specification](https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip)
from Apple on demand. It ships interface metadata and SHA-256 fingerprints
derived from the specification and [App Store Connect Help](https://developer.apple.com/help/app-store-connect/reference/app-information/required-localizable-and-editable-properties).
It also ships the storefront language table from [App Store localizations](https://developer.apple.com/help/app-store-connect/reference/app-information/app-store-localizations)
with Apple's [locale shortcodes](https://developer.apple.com/documentation/appstoreconnectapi/managing-metadata-in-your-app-by-using-locale-shortcodes).
`pellar api summary --json` reports the pinned specification version and
checksum. See the [Apple Developer Program License Agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/)
for use of Apple's services.
