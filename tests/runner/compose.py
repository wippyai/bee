"""Compose the application copy and fixtures the Lua suites load; seams come from the bee.process:seams binding."""
from pathlib import Path
import fcntl
import gzip
import shutil
import sys

import yaml

from build import composition

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests"
COMPOSITION = TESTS / ".wippy/composition"
# bee/drivers, composed beside Bee from the repository's drivers module.
DRIVERS_COMPOSITION = TESTS / ".wippy/composition-drivers"
# The state directory the unit host names: the tests workspace's own. A shard
# rewrites it to its copy of the workspace.
STATE = TESTS / ".wippy"


def host_environment():
    """The unit host facts, with the Claude fixture as the installed claude."""
    document = yaml.safe_load((ROOT / composition.HOST).read_text())
    environment = next(entry for entry in document["entries"] if entry["name"] == "environment")
    environment["data"]["values"]["claude"] = str(TESTS / "fixtures/harness/bin/claude")
    environment["data"]["values"]["opencode"] = str(TESTS / "fixtures/harness/bin/opencode")
    environment["data"]["values"]["state_dir"] = str(STATE)
    target = COMPOSITION / "src/harness/host/_index.yaml"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(yaml.safe_dump(document, sort_keys=False))


def compose_packages():
    """Expand the immutable published package snapshots for the Lua inspection suites."""
    for name, snapshot in composition.SNAPSHOTS.items():
        encoded = gzip.decompress((ROOT / snapshot).read_bytes()).decode()
        assert "]====]" not in encoded
        (TESTS / f"lua/hub/{name}_data.lua").write_text(
            "return {encoded = [====[" + encoded + "]====]}\n")


def compose():
    compose_packages()
    shutil.rmtree(COMPOSITION, ignore_errors=True)
    shutil.rmtree(DRIVERS_COMPOSITION, ignore_errors=True)
    for source, destination in composition.COPIES.items():
        origin, target = ROOT / source, TESTS / ".wippy" / destination
        if origin.is_dir():
            shutil.copytree(origin, target)
        else:
            shutil.copy(origin, target)
    host_environment()


def main():
    (TESTS / ".wippy").mkdir(exist_ok=True)
    with (TESTS / ".wippy/composition.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        compose()


if __name__ == "__main__":
    sys.exit(main())
