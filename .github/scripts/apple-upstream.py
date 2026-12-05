"""Render public Apple upstream evidence and constrain generated review changes."""

import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path


REVIEW_FILES = frozenset({
    "Sources/PellarCore/Generated/EmbeddedOfficialAPI.swift",
    "Sources/PellarCore/Resources/OfficialAPI/coverage.json",
    "Sources/PellarCore/Resources/OfficialAPI/openapi-lock.json",
    "Sources/PellarCore/Resources/OfficialAPI/universal-verification-policy.json",
    "Vendor/apple-openapi-fingerprints.json",
    "Vendor/apple-openapi-lock.json",
    "Vendor/asc-openapi-paths.txt",
    "Vendor/pellar-api-universal-verification-policy.json",
})
REQUIRED_FILES = {"Vendor/apple-openapi-lock.json", "Vendor/apple-openapi-fingerprints.json"}


def summary(report, baseline):
    if report["provenance"] != "official_https_downloads":
        raise ValueError("Expected an inspection of the official Apple sources")
    digest = report["specificationSHA256"]
    if not re.fullmatch(r"[0-9a-f]{64}", digest) or not re.fullmatch(r"[0-9a-f]{64}", baseline):
        raise ValueError("Invalid upstream fingerprint")
    version = report["candidateVersion"]
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,3}", version):
        version = "Unavailable"
    release = hashlib.sha256(report["releaseEntry"].encode()).hexdigest()
    spec_changed = report["specChanged"]
    help_changed = report["helpChanged"]
    if type(spec_changed) is not bool or type(help_changed) is not bool:
        raise ValueError("Invalid upstream change flags")
    diff = report["diff"]
    body = (
        "## Apple App Store Connect upstream\n\n"
        f"- OpenAPI version: {version}\n"
        f"- OpenAPI differs from the pinned specification: {'yes' if spec_changed else 'no'}\n"
        f"- Operations added / removed / changed: {len(diff['added'])} / {len(diff['removed'])} / {len(diff['changed'])}\n"
        f"- Changed schema fingerprints: {len(diff['changedSchemas'])}\n"
        f"- Affected Pellar workflows: {len(report['affectedWorkflows'])}\n"
        f"- App Store Connect Help differs from the pinned fingerprint: {'yes' if help_changed else 'no'}\n"
        f"- Latest API release note differs from the public baseline: {'yes' if release != baseline else 'no'}\n"
    )
    return body, digest if spec_changed else ""


def git(*args):
    return subprocess.check_output(["git", *args], text=True)


def validate_review(digest, revision):
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise ValueError("Invalid specification fingerprint")
    if revision:
        if not re.fullmatch(r"[0-9a-f]{40}", revision):
            raise ValueError("Invalid review commit")
        parents = git("rev-list", "--parents", "-n", "1", revision).split()
        if len(parents) != 2:
            raise ValueError("Expected one generated review commit")
        changed = git("diff", "--name-only", "--no-renames", "-z", parents[1], revision, "--")
        lock = json.loads(git("show", f"{revision}:Vendor/apple-openapi-lock.json"))
    else:
        changed = git("diff", "--cached", "--name-only", "--no-renames", "-z")
        lock = json.loads(git("show", ":Vendor/apple-openapi-lock.json"))
    files = set(changed.rstrip("\0").split("\0"))
    if not REQUIRED_FILES <= files <= REVIEW_FILES or lock["specSHA256"] != digest:
        raise ValueError("Review does not match the requested public catalog update")


def main():
    command, *arguments = sys.argv[1:]
    if command == "summarize":
        report, baseline, destination, output = map(Path, arguments)
        body, digest = summary(json.loads(report.read_text()), baseline.read_text().strip())
        destination.write_text(body)
        with output.open("a") as stream:
            stream.write(f"spec_digest={digest}\n")
    elif command == "stage":
        git("add", "--update", "--", *sorted(REVIEW_FILES))
        validate_review(arguments[0], None)
    elif command == "validate":
        validate_review(*arguments)
    else:
        raise ValueError("Unknown upstream review command")


if __name__ == "__main__":
    main()
