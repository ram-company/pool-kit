# /// script
# requires-python = ">=3.11"
# ///
import argparse
import json
import re
import sys
from pathlib import Path

NOTICES = "THIRD_PARTY_NOTICES.md"
PACKAGES = re.compile(r"(<!-- packages:begin -->\n).*?(<!-- packages:end -->)", re.S)
FILE = re.compile(r"(<!-- file:begin (\S+) -->\n).*?(<!-- file:end -->)", re.S)
LICENCE_FILE = re.compile(r"^(licen[cs]e|notice|copying)(\.(md|txt))?$", re.I)
FENCE = "````"
# Pool's own packages come under LICENSE.md, so the notices leave them out.
OWN = "https://github.com/ram-company/"


class NoticeError(Exception):
    pass


def spdx(text: str) -> str:
    if "Apache License" in text and "Version 2.0" in text:
        return "Apache-2.0 WITH Swift-exception" if "Runtime Library Exception" in text else "Apache-2.0"
    if "Permission is hereby granted, free of charge" in text:
        return "MIT"
    if "Redistribution and use in source and binary forms" in text:
        return "BSD-3-Clause" if "endorse or promote" in text else "BSD-2-Clause"
    raise NoticeError("a licence text matches no known licence; add it to spdx()")


def fenced(text: str) -> str:
    if FENCE in text:
        raise NoticeError("a licence text contains a four-backtick fence")
    return f"{FENCE}text\n{text.rstrip()}\n{FENCE}\n"


def checkouts(package: Path) -> dict[str, dict]:
    state = package / ".build" / "workspace-state.json"
    if not state.exists():
        raise NoticeError(f"{state} is missing: run `swift package resolve` in {package}")
    dependencies = json.loads(state.read_text())["object"]["dependencies"]
    return {d["packageRef"]["identity"]: d for d in dependencies}


def packages_section(package: Path) -> str:
    pins = sorted(
        (p for p in json.loads((package / "Package.resolved").read_text())["pins"] if not p["location"].startswith(OWN)),
        key=lambda p: p["identity"],
    )
    resolved = checkouts(package)
    parts = [f"{len(pins)} packages, from `Package.resolved`.\n"]
    for pin in pins:
        dependency = resolved.get(pin["identity"])
        revision = pin["state"]["revision"]
        if dependency is None or dependency["state"]["checkoutState"]["revision"] != revision:
            raise NoticeError(f"{pin['identity']} is not checked out at {revision}: run `swift package resolve`")
        root = package / ".build" / "checkouts" / dependency["subpath"]
        files = sorted(
            (f for f in root.iterdir() if f.is_file() and LICENCE_FILE.match(f.name)),
            key=lambda f: (not f.name.upper().startswith("LICEN"), f.name),
        )
        licences = [f for f in files if f.name.upper().startswith("LICEN")]
        identifier = spdx(licences[0].read_text()) if licences else "none found"
        version = pin["state"].get("version")
        parts.append(f"### {dependency['subpath']}{f' {version}' if version else ''}\n")
        parts.append(f"- Source: {pin['location']}\n- Revision: `{revision}`\n- Licence: {identifier}\n")
        if not files:
            parts.append("The checkout has no licence file.\n")
        for f in files:
            parts.append(f"#### {f.name}\n\n{fenced(f.read_text())}")
    return "\n".join(parts)


def render(package: Path) -> str:
    text = (package / NOTICES).read_text()
    if not PACKAGES.search(text):
        raise NoticeError(f"{NOTICES} has no packages block")
    text = PACKAGES.sub(lambda m: m[1] + "\n" + packages_section(package) + "\n" + m[2], text)
    return FILE.sub(lambda m: m[1] + fenced((package / m[2]).read_text()) + m[3], text)


def main() -> int:
    parser = argparse.ArgumentParser(description=f"Regenerates the generated blocks of a package's {NOTICES}.")
    parser.add_argument("package", type=Path, help="the Swift package folder, resolved")
    parser.add_argument("--check", action="store_true", help="fail when the committed file is stale")
    args = parser.parse_args()
    target = args.package / NOTICES
    try:
        rendered = render(args.package)
    except NoticeError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    if args.check:
        if rendered != target.read_text():
            print(f"{target} is stale: run `python3 Notices/notices.py {args.package}` in PoolKit's package", file=sys.stderr)
            return 1
        return 0
    target.write_text(rendered)
    return 0


if __name__ == "__main__":
    sys.exit(main())
