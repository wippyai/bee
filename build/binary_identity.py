#!/usr/bin/env python3
"""Write the Bee pack identity from the pinned toolchain's resolved modules."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import re

ROOT = Path(__file__).resolve().parents[1]
NATIVE = "github.com/wippyai/bee/native"


def state_format():
    """The state format revision and writer row, as the native host declares them."""
    source = (ROOT / "native/host/state_format.go").read_text()
    revision = re.search(r"\bStateFormatRevision\s*=\s*(\d+)", source)
    row = re.search(r'\bStateWriterRow\s*=\s*"([^"]+)"', source)
    if not revision or not row:
        raise ValueError("the native host does not declare the state format")
    return int(revision.group(1)), row.group(1)


def generate(manifest, provenance, go_mod, version, revision):
    if not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?", version):
        raise ValueError("pack version must be a semantic version")
    recorded = provenance.get("manifest", {})
    if (provenance.get("schema") != 1 or provenance.get("mode") != "toolchain"
            or recorded.get("runtime") != manifest["runtime"]
            or recorded.get("native") != manifest["native"]):
        raise ValueError("toolchain provenance does not match the runtime and native pins")
    if hashlib.sha256(go_mod).hexdigest() != provenance["artifacts"]["go.mod"]:
        raise ValueError("resolved go.mod does not match toolchain provenance")
    text = re.sub(r"//[^\n]*", "", go_mod.decode())
    if re.search(r"^\s*replace\b", text, re.M):
        raise ValueError("module replacements do not provide a release binary identity")
    modules = {}
    requiring = False
    for line in text.splitlines():
        words = line.split()
        if words == ["require", "("]:
            requiring = True
        elif words == [")"]:
            requiring = False
        elif requiring and len(words) == 2:
            modules[words[0]] = words[1]
        elif len(words) == 3 and words[0] == "require":
            modules[words[1]] = words[2]
    native = sorted({row["module"] for row in manifest["native"]})
    if NATIVE not in native or any(name not in modules for name in native + [manifest["runtime"]["module"]]):
        raise ValueError("toolchain does not resolve all pinned modules")
    runtime_pin = manifest["runtime"]["version"]
    resolved_runtime = modules[manifest["runtime"]["module"]]
    if re.fullmatch(r"[0-9a-f]{40}", runtime_pin) and not resolved_runtime.endswith("-" + runtime_pin[:12]):
        raise ValueError("resolved runtime does not match the pinned commit")
    return {"name": "binary_identity", "kind": "registry.entry", "meta": {"type": "bee.binary_identity"},
            "data": {"version": version, "build": revision, "source": "https://github.com/wippyai/bee",
                     "source_revision": revision, "runtime": "https://github.com/wippyai/runtime",
                     "runtime_commit": modules[manifest["runtime"]["module"]], "native": NATIVE,
                     "native_version": modules[NATIVE], "website": "https://bee.wippy.ai",
                     "native_components": [{"package": name, "version": modules[name]} for name in native]}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=ROOT / "wippy.build.json")
    parser.add_argument("--toolchain", type=Path, default=ROOT / ".wippy/bin/wippy")
    parser.add_argument("--version", required=True)
    parser.add_argument("--revision")
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_text())
    provenance = json.loads(Path(str(args.toolchain) + ".provenance.json").read_text())
    go_mod = Path(str(args.toolchain) + ".go.mod").read_bytes()
    revision = "unknown"
    if args.revision:
        revision = args.revision
    elif (ROOT / ".git").exists():
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, stderr=subprocess.DEVNULL, text=True).strip()
    entry = generate(manifest, provenance, go_mod, args.version, revision)
    target = ROOT / "src/env/identity/_index.yaml"
    target.parent.mkdir(parents=True, exist_ok=True)
    format_revision, writer_row = state_format()
    writer = {"name": "state_writer_version", "kind": "library.lua",
              "source": "return {version = " + json.dumps(args.version) + ", build = " + json.dumps(revision) + ", format_revision = " + str(format_revision) + ", row = " + json.dumps(writer_row) + "}"}
    content = json.dumps({"version": "1.0", "namespace": "bee.env.identity", "entries": [entry, writer]}, indent=2) + "\n"
    if not target.exists() or target.read_text() != content:
        target.write_text(content)
    print(f"bee.binary_identity: runtime {entry['data']['runtime_commit']}, native {entry['data']['native_version']}")


if __name__ == "__main__":
    main()
