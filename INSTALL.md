# Install

Prebuilt Pellar packages target Apple silicon (arm64) Macs with macOS 13 or
later; Homebrew and the release archive install the same build. The `pellar`
executable runs by itself without Python, a Swift compiler, a resource
bundle or an installation script.
App archive/export/upload workflows still need Xcode and its selected SDK.
For projects with Swift package build plugins, review trusted plugins in Xcode
before running an archive.

## Homebrew

```sh
brew install bayesianhunter/tap/pellar
pellar version --json
```

The formula installs the executable into `bin`, the skill and examples into
`$(brew --prefix pellar)/share/pellar`, and documentation/legal notices alongside
them. Run `pellar skill --json` to locate the installed skill using `data.path`.
The same command works from the source checkout and the unpacked distribution.
Upgrade with `brew upgrade pellar`.

Installation needs only Homebrew. Archive, export and upload workflows need
Xcode. See [Uninstall completely](#uninstall-completely) for removal.

## Run from source

Building from source needs Swift 6.2 or later and the macOS SDK from Xcode 26 or later:

```sh
swift package resolve
swift run pellar version --json
swift run pellar guide --json
swift run pellar projects list --registry-directory "$PWD/Examples/projects" --json
```

These discovery commands are offline and read no credentials. The synthetic
`sample-app` is release-disabled. To configure your own app and credentials,
follow `pellar guide --topic setup`.

## Use a distribution

Each GitHub release publishes `pellar-<version>-darwin-<arch>.tar.gz` and a
`SHA256SUMS` file, where `<arch>` is what `uname -m` prints. Releases currently
include `arm64` (Apple silicon) only; on an Intel Mac, [run from
source](#run-from-source). For a browser download, see
[Archives downloaded with a browser](#archives-downloaded-with-a-browser).
For a scheduled job, [check first launch in Terminal](#first-launch-before-automation).

Start in an empty download directory and use the same shell for each step.
This looks up the latest GitHub release once and downloads both files from
that tag. To pin a version, replace the first two lines with `tag=vX.Y.Z &&`,
using the tag from [Releases](https://github.com/bayesianhunter/pellar/releases).

```sh
tag=$(curl -fsSL https://api.github.com/repos/bayesianhunter/pellar/releases/latest |
  plutil -extract tag_name raw - | grep -Ex 'v[0-9]+\.[0-9]+\.[0-9]+') &&
  package="pellar-${tag#v}-darwin-$(uname -m)" &&
  base="https://github.com/bayesianhunter/pellar/releases/download/$tag" &&
  curl -fLO "$base/$package.tar.gz" &&
  curl -fLO "$base/SHA256SUMS"
```

If a command fails, stop and retry the download. If you used a browser,
put both files from the same release in this directory, set `package` to
the archive name without `.tar.gz`, and follow [Archives downloaded with a
browser](#archives-downloaded-with-a-browser) before continuing.

Then verify the archive, install it under your home directory and check it:

```sh
(
  install_dir="$HOME/.local/share/pellar/$package"
  launcher="$HOME/.local/bin/pellar"
  if [ -e "$launcher" ] || [ -L "$launcher" ] ||
     [ -e "$install_dir" ] || [ -L "$install_dir" ]; then
    printf '%s\n' 'The Pellar install path or command already exists. Inspect both paths before continuing.' >&2
    exit 1
  fi
  shasum -a 256 --check --ignore-missing SHA256SUMS &&
  mkdir -p "$HOME/.local/share/pellar" "$HOME/.local/bin" &&
  mkdir "$install_dir" &&
  tar -xzf "$package.tar.gz" --strip-components 1 -C "$install_dir" &&
  "$install_dir/pellar" version --json &&
  "$install_dir/pellar" skill --json &&
  ln -sh "$install_dir/pellar" "$launcher"
) && export PATH="$HOME/.local/bin:$PATH"
```

Keep the extracted directory together so `pellar skill` can locate the guide
that matches the binary. If `~/.local/bin` is new to your PATH, add the export
line to your shell profile for future sessions. Keep LICENSE, NOTICE and the
third-party notices when redistributing the package.

### First launch before automation

Run the installation checks in Terminal as the user who will run the job.
The first launch of a browser-downloaded, quarantined binary can hang under
`launchd` even when `spctl` accepts its notarized signature. A background
job may show no prompt. macOS can [request approval on first
open](https://support.apple.com/guide/security/gatekeeper-and-runtime-protection-sec5599b66df/web).

For an already verified and extracted archive, run these offline checks
from the directory containing the executable. Configure the job with the
absolute path to that same executable.

```sh
"$PWD/pellar" version --json &&
"$PWD/pellar" skill --json
```

Confirm both exit successfully and the skill path belongs to this installation
before scheduling work. Repeat for a newly installed copy. If the job hangs,
pause automatic retries and record the macOS version, Pellar version and which
check stalled. If possible, take a process sample in Activity Monitor while
the process is still running. Review the sample for sensitive information
before sharing it. If macOS blocks the executable, stop and verify the download.

### Archives downloaded with a browser

A browser can mark the archive with the `com.apple.quarantine` attribute, and
`tar` can copy it to the extracted files. For a notarized release, use the
normal checksum and installation steps in Terminal, including the
[first-launch checks](#first-launch-before-automation).

For an archive that has not been notarized, macOS can block `version` or
`skill` before they print anything.
The shell may report a killed process or exit status 137. Verify the archive
against the `SHA256SUMS` from the same release first. Then remove quarantine
from that archive before running the install block:

```sh
xattr -d com.apple.quarantine "$package.tar.gz"
```

If you already extracted it, clear quarantine from the archive as shown above
and from the extracted directory. Uninstall uses a fresh copy from the same
archive.

```sh
xattr -dr com.apple.quarantine "$HOME/.local/share/pellar/$package"
```

If a launch check stopped installation, verify the installed copy against the
archive and rerun its `version --json` and `skill --json` checks. Once both
pass, create the launcher with the same `ln -sh` command in the install block.
If macOS still blocks the retry, set the incomplete installation directory
aside and use [Homebrew](#homebrew). macOS can keep blocking the original
install path after you replace its contents. To run the archive directly,
download a fresh copy with `curl`, verify its checksum and extract it into
a new directory. Run the extracted `pellar version --json` and
`pellar skill --json` by path from there.

### Upgrade a distribution

Repeat the [download step](#use-a-distribution) in a new empty directory.
The following commands verify the new version, install it beside the current
one and update the launcher.

```sh
(
  install_dir="$HOME/.local/share/pellar/$package"
  launcher="$HOME/.local/bin/pellar"
  if [ -e "$install_dir" ] || [ -L "$install_dir" ] || [ ! -L "$launcher" ]; then
    printf '%s\n' 'This version is already installed, or the command is not the link created above.' >&2
    exit 1
  fi
  shasum -a 256 --check --ignore-missing SHA256SUMS &&
  mkdir "$install_dir" &&
  tar -xzf "$package.tar.gz" --strip-components 1 -C "$install_dir" &&
  "$install_dir/pellar" version --json &&
  ln -shf "$install_dir/pellar" "$launcher"
)
```

Once the new version works, compare the previous installation against its
verified release archive. Remove the matching files and then the empty folders.

## Uninstall completely

Run the cleanup while the executable is still installed:

```sh
pellar uninstall
```

The preview lists verified files and any blockers. `pellar uninstall --purge`
removes the verified files and the demo logins Pellar created in Keychain.
Move private keys and unrecognized files to a location you own. For each
unfinished run, follow the next action shown in the preview. An untouched
release preparation can be cancelled locally before you retry. Runs with
execution history need to be inspected or reconciled. Copy any data you want
to keep before purging. The preview lists build products and Pellar-named
Xcode DerivedData it will retain. If an interrupted purge leaves a
`.pellar-uninstall-*` directory, inspect it before retrying.

For Homebrew, run `pellar uninstall --purge && brew uninstall pellar`.

For a standalone installation, use the same release archive and
`SHA256SUMS` that you used to install. The archive supplies the exact files to
remove. In the original download directory, set `package` to the installed
archive name without `.tar.gz`. Keep using that release even if a newer
version is available.

```sh
(
  set -e
  root="$HOME/.local/share/pellar"
  launcher="$HOME/.local/bin/pellar"
  install_dir="$root/$package"
  archive="$package.tar.gz"
  case "$package" in pellar-*-darwin-*) ;; *) exit 1 ;; esac
  case "$package" in *[^A-Za-z0-9.-]*) exit 1 ;; esac
  if [ -L "$root" ] || [ -L "$install_dir" ] || [ ! -d "$install_dir" ] ||
     [ ! -L "$launcher" ] || [ "$(readlink "$launcher")" != "$install_dir/pellar" ]; then
    printf '%s\n' 'Inspect the Pellar installation and launcher paths.' >&2
    exit 1
  fi
  expected="$(awk -v archive="$archive" '$2 == archive {print $1}' SHA256SUMS)"
  actual="$(shasum -a 256 "$archive")"
  [ -n "$expected" ] && [ "${actual%% *}" = "$expected" ] || exit 1
  scratch="$(mktemp -d)"
  trap 'find "$scratch" -depth -delete' EXIT
  tar -xzf "$archive" -C "$scratch"
  payload="$scratch/$package"
  unexpected="$(find "$install_dir" ! -type d ! -type f -print)"
  if [ -n "$unexpected" ] || ! diff -qr "$payload" "$install_dir"; then
    printf '%s\n' 'The installation differs from the release archive. Inspect it before retrying.' >&2
    exit 1
  fi
  "$payload/pellar" uninstall --purge

  held="$(mktemp -d "$root/.pellar-uninstall-XXXXXXXX")"
  bin_held="$(mktemp -d "${launcher%/*}/.pellar-uninstall-XXXXXXXX")"
  printf 'If removal stops, inspect %s and %s.\n' "$held" "$bin_held" >&2
  /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$install_dir" "$held/package"
  /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$launcher" "$bin_held/launcher"
  [ -L "$bin_held/launcher" ] && [ "$(readlink "$bin_held/launcher")" = "$install_dir/pellar" ] || exit 1
  [ -d "$held/package" ] && [ ! -L "$held/package" ] || exit 1
  unexpected="$(find "$held/package" ! -type d ! -type f -print)"
  [ -z "$unexpected" ] && diff -qr "$payload" "$held/package" || exit 1
  find "$payload" -type f -exec /usr/bin/perl -MFile::Compare -e '
    my ($payload, $held, @files) = @ARGV;
    for my $file (@files) {
      my $source = "$held/package/" . substr($file, length($payload) + 1);
      my $item = "$held/item";
      die "Inspect $item\n" if -e $item || -l $item;
      rename($source, $item) or die "rename: $!\n";
      die "Inspect $item\n" unless !-l $item && -f $item && compare($file, $item) == 0;
      unlink($item) or die "unlink: $!\n";
    }
  ' "$payload" "$held" {} +
  find "$payload" -depth -type d -exec sh -c '
    set -e
    payload="$1"; held="$2"; shift 2
    for dir do rmdir "$held/package${dir#"$payload"}"; done
  ' sh "$payload" "$held" {} +
  unlink "$bin_held/launcher"
  rmdir "$bin_held" "$held"
  rmdir "$root" 2>/dev/null || printf '%s\n' "Other files or versions remain under $root." >&2
)
```

If you chose custom output or storage paths, remove any Pellar data you put
there separately. Apple keys referenced in place, Keychain items supplied by
you, Git checkouts and shell profiles can be used by other tools. Remove any
downloaded archives or copies of the Skill that you saved separately. If you
added a PATH line solely for Pellar, remove that line from your shell profile.

Use the [Agent quickstart](README.md#agent-quickstart) to configure a selected
app and run preflight. Installing or upgrading leaves credential files,
Keychain, machine configuration and shell profiles unchanged.

## Build a distribution

This is a maintainer workflow, not an end-user installation step. Resolve the
pinned dependencies into a new build directory outside the repository, then
build the same standalone executable used by either distribution channel:

```sh
swift package --scratch-path /absolute/private/pellar-build resolve
swift run pellar-dev package \
  --scratch-path /absolute/private/pellar-build \
  --output-directory /absolute/new/release-candidate
swift run pellar-dev verify \
  --distribution /absolute/release-candidate/pellar-VERSION-darwin-ARCH
swift run pellar-dev homebrew \
  --distribution /absolute/release-candidate/pellar-VERSION-darwin-ARCH \
  --formula-output /absolute/new/tap/Formula/pellar.rb
swift run pellar-dev offline \
  --binary /absolute/release-candidate/pellar-VERSION-darwin-ARCH/pellar \
  --evidence-directory /absolute/new/offline-evidence
```

Output must be new and outside the source tree. Packaging checks the generated
catalog, builds and ad-hoc signs the executable, smoke-tests its embedded
catalog, copies the legal notices and skill, then writes file hashes and the
archive checksum. Verification rejects extra, missing, changed and special
files. These local hashes establish artifact consistency, not publisher identity.
The offline check runs a relocated executable alone with an empty HOME and
PATH, denies network and private credential reads, and verifies both denials.
For source-isolation acceptance, copy the maintainer verifier outside its build
directory, run from a separate temporary directory, and pass repeated
`--deny-read /absolute/source-or-build-directory` options to the offline check.
The runtime sandbox also refuses Python and Swift interpreter execution.
It verifies an empty setup, then configures a synthetic key with `--no-probe`,
checks mode 0600, inspects profiles, and repeats init without another write or
question. These fixtures do not establish real Apple permissions.

The standalone package excludes the full Apple OpenAPI specification; the
first schema-dependent command fetches and caches a verified copy, and
`PELLAR_OPENAPI_SPEC_PATH` supplies a local one. See
[dependencies](docs/dependencies.md#apple-specification-source).

The local packaging default is an ad-hoc signature. Check the signature and
notarization status of the actual distribution, and check browser-download quarantine (see
[Archives downloaded with a browser](#archives-downloaded-with-a-browser)) and
new-machine acceptance separately with the published files. Preparing a
formula does not publish a release, create a remote tap, or change repository
visibility.
