"""Install a candidate in a disposable Homebrew checkout using a local tap.

Usage: rehearse-homebrew.py BREW PELLAR_DEV PRODUCT EVIDENCE [CREDENTIAL_PATH ...]
The credential paths come from OfflineVerifier.credentialPaths, passed by `pellar-dev rehearse`.
"""

from contextlib import ExitStack
from fcntl import flock, LOCK_EX, LOCK_NB
from functools import partial
from hashlib import sha256
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
import json
import subprocess
import sys


def verify(brew, tool, product, evidence, credential_paths):
    prefix = brew.parent.parent
    shared = [Path("/private/tmp"), Path("/opt/homebrew"), Path("/usr/local"), Path.home() / "homebrew"]
    if (brew.parent.name != "bin" or not (prefix / ".git").is_dir()
            or any(base == prefix or base in prefix.parents for base in shared)):
        raise ValueError("Use a dedicated Homebrew checkout outside the default prefixes and /tmp")

    with ExitStack() as stack:
        lock = stack.enter_context((prefix / ".git/pellar-rehearsal.lock").open("a"))
        flock(lock, LOCK_EX | LOCK_NB)
        work = Path(stack.enter_context(TemporaryDirectory(prefix="brew-", dir=evidence)))
        home = work / "home"
        home.mkdir()
        config = home / ".config/pellar/config.json"
        config.parent.mkdir(parents=True)
        contents = b'{"schemaVersion":"pellar/1.0.0","profiles":{},"projects":{},"registryDirectories":[],"capabilityProfiles":{}}\n'
        config.write_bytes(contents)
        config.chmod(0o600)
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(home), "CFFIXED_USER_HOME": str(home),
               "PELLAR_CONFIG": str(config), "HOMEBREW_CACHE": str(work / "cache"),
               "HOMEBREW_LOGS": str(work / "logs"), "HOMEBREW_TEMP": str(work),
               "HOMEBREW_NO_INSTALL_FROM_API": "1", "HOMEBREW_NO_ANALYTICS": "1",
               "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1",
               "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1", "HOMEBREW_NO_GITHUB_API": "1",
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}

        def run(*args, capture=False):
            return subprocess.run(args, check=True, cwd=work, env=env, text=True,
                                  stdout=subprocess.PIPE if capture else None).stdout

        if Path(run(brew, "--prefix", capture=True).strip()).resolve() != prefix:
            raise ValueError("Homebrew reported a different prefix")
        if (prefix / "Cellar/pellar").exists() or (prefix / "Library/Taps/local/homebrew-pellar-rehearsal").exists():
            raise ValueError("The isolated prefix already contains a Pellar install or rehearsal tap")

        tap = work / "tap"
        formula = tap / "Formula/pellar.rb"
        formula.parent.mkdir(parents=True)
        handler = partial(SimpleHTTPRequestHandler, directory=product.parent)
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            target = "local/pellar-rehearsal/pellar"
            try:
                run(tool, "homebrew", "--distribution", product, "--formula-output", formula,
                    "--archive-base-url", f"http://127.0.0.1:{server.server_port}")
                run("/usr/bin/git", "-C", tap, "init", "--quiet", "--template=")
                run("/usr/bin/git", "-C", tap, "add", "Formula/pellar.rb")
                run("/usr/bin/git", "-C", tap, "-c", "user.name=Pellar", "-c",
                    "user.email=fixture@example.invalid", "commit", "-qm", "Local verification formula")
                run(brew, "tap", "local/pellar-rehearsal", tap.as_uri())
                run(brew, "install", target)
                run(brew, "test", target)
                installed = Path(run(brew, "--prefix", target, capture=True).strip()).resolve()
                binary = installed / "bin/pellar"
                if sha256(binary.read_bytes()).digest() != sha256((product / "pellar").read_bytes()).digest():
                    raise ValueError("Homebrew installed a different binary")
                skill = json.loads(run(binary, "skill", "--json", capture=True))["data"]["path"]
                expected_skill = installed / "share/pellar/Skills/pellar/SKILL.md"
                if Path(skill) != expected_skill or expected_skill.read_bytes() != (product / "Skills/pellar/SKILL.md").read_bytes():
                    raise ValueError("Installed CLI did not resolve its packaged skill")
                denied = [arg for path in credential_paths for arg in ("--deny-read", path)]
                run(tool, "offline", "--binary", binary, "--evidence-directory", evidence / "homebrew-offline", *denied)
            finally:
                active_error = sys.exc_info()[0]
                cleanups = [("Cellar/pellar", ("uninstall", target)),
                            ("Library/Taps/local/homebrew-pellar-rehearsal", ("untap", "local/pellar-rehearsal"))]
                failures = []
                for directory, arguments in cleanups:
                    if (prefix / directory).exists():
                        try:
                            run(brew, *arguments)
                        except subprocess.CalledProcessError as error:
                            print(f"Homebrew fixture cleanup failed: {error}", file=sys.stderr)
                            failures.append(error)
                server.shutdown()
                if not active_error and failures:
                    raise failures[0]
            if config.read_bytes() != contents or config.stat().st_mode & 0o777 != 0o600:
                raise ValueError("Homebrew changed the existing configuration")


if __name__ == "__main__":
    brew_path, tool_path, product_path, evidence_path = (Path(arg).resolve() for arg in sys.argv[1:5])
    verify(brew_path, tool_path, product_path, evidence_path, sys.argv[5:])
