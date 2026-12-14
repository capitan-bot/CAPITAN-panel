#!/usr/bin/env python3
"""Fetch the recorded engine commits, including from a GitHub-uploaded source ZIP."""

import argparse
import json
import re
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


def git(*args, cwd=None, capture=False):
    return subprocess.run(
        ["git", *args], cwd=cwd, check=True, text=True,
        stdout=subprocess.PIPE if capture else None,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    lock = json.loads((ROOT / "scripts/engine-sources.json").read_text())
    if lock.get("schema") != 1:
        raise SystemExit("Unsupported engine lock schema")
    for engine in lock["engines"]:
        rel = engine["path"]
        commit = engine["commit"]
        repo = engine["repository"]
        if not re.fullmatch(r"third_party/[A-Za-z0-9._-]+", rel):
            raise SystemExit(f"Unsafe engine path: {rel}")
        if not re.fullmatch(r"[a-f0-9]{40}", commit):
            raise SystemExit(f"Engine needs a full immutable commit: {rel}")
        if not re.fullmatch(r"https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
            raise SystemExit(f"Unexpected engine origin: {repo}")
        dest = ROOT / rel
        if dest.is_symlink() or dest.parent.is_symlink():
            raise SystemExit(f"Refusing a symlink engine path: {rel}")
        print(f"{rel}: {repo} @ {commit}", flush=True)
        if args.dry_run:
            continue
        if (dest / ".git").exists():
            head = git("rev-parse", "HEAD", cwd=dest, capture=True).stdout.strip()
            dirty = git("status", "--porcelain", cwd=dest, capture=True).stdout.strip()
            if head != commit or dirty:
                raise SystemExit(
                    f"{rel} contains a different commit or local edits. "
                    "Move it aside deliberately; the build will not overwrite it."
                )
        else:
            if dest.exists() and any(dest.iterdir()):
                raise SystemExit(f"{rel} is nonempty without Git metadata; refusing to replace it")
            dest.mkdir(parents=True, exist_ok=True)
            git("init", "--quiet", str(dest))
            git("remote", "add", "origin", repo, cwd=dest)
            # Never fall back to main/latest if the required commit is unavailable.
            git("-c", "protocol.file.allow=never", "fetch", "--depth=1", "origin", commit, cwd=dest)
            git("checkout", "--quiet", "--detach", "FETCH_HEAD", cwd=dest)
            head = git("rev-parse", "HEAD", cwd=dest, capture=True).stdout.strip()
            if head != commit:
                raise SystemExit(f"Wrong fetched commit in {rel}")
        if not (dest / engine["required_file"]).is_file():
            raise SystemExit(f"Missing engine source in {rel}")
    print("Pinned engines are ready." if not args.dry_run else "Dry run; nothing fetched or written.")


if __name__ == "__main__":
    main()
