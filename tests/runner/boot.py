"""Boot the application with strict security and fresh node state.

The ordinary suite composition disables owner scheduling. This workspace
loads only the boot/residency tests, so real backlog probes run without those
seams or the suite's synthetic contract owners.
"""
from pathlib import Path
import json
import os
import sqlite3
import shutil
import subprocess
import sys
import uuid

import yaml

REPO = Path(__file__).resolve().parents[2]
ROOT = REPO / "tests/.wippy/boot" / uuid.uuid4().hex


def check_restarted_attachment(toolchain, root, workspace, application, environment):
    with sqlite3.connect(root / "bee.db") as database:
        assert database.execute("SELECT 1 FROM _migrations WHERE id = 'bee.persist:state_writer'").fetchone()
        assert database.execute("SELECT 1 FROM bee_node_desktops").fetchone()
    index_path = workspace / "lua/_index.yaml"
    unbound = index_path.read_text()
    index = yaml.safe_load(unbound)
    dependency = next(entry for entry in index["entries"] if entry["name"] == "dependency")
    dependency["parameters"] = [{"name": "seams", "value": "bee.tests.support:seam"}]
    index_path.write_text(yaml.safe_dump(index, sort_keys=False))
    try:
        result = subprocess.run([str(toolchain), "-c", "test", "--host", "bee:terminal",
                                 "--set", "security.strict_mode=true",
                                 "-o", "bee:terminal:hide_logs=false",
                                 "-o", "bee:gateway_listener:addr=127.0.0.1:0",
                                 "bee.tests.node:attach_restart_test"],
                                cwd=workspace, env=environment, capture_output=True, text=True, timeout=60)
    finally:
        index_path.write_text(unbound)
    output = result.stdout + result.stderr
    (root / "attach-restart.log").write_text(output)
    assert result.returncode == 0, output
    print("PASS: display attaches after its first watched owner exits on a restarted node")


def check_future_writer(toolchain, root, workspace, application, environment):
    database = root / "bee.db"
    with sqlite3.connect(database) as connection:
        writer = json.loads(connection.execute(
            "SELECT description FROM _migrations WHERE id = 'bee.persist:state_writer'").fetchone()[0])
        writer["version"] = "0.2.0-dev"
        connection.execute("UPDATE _migrations SET description = ? WHERE id = 'bee.persist:state_writer'",
                           (json.dumps(writer),))
        connection.execute("INSERT INTO _migrations(id, description) VALUES (?, ?)",
                           ("future.schema:unknown", "future state schema"))
    index_path = application / "src/persist/_index.yaml"
    index = yaml.safe_load(index_path.read_text())
    reporter = next(entry for entry in index["entries"] if entry["name"] == "state_refusal")
    reporter["modules"].append("time")
    index_path.write_text(yaml.safe_dump(index, sort_keys=False))
    script = application / "src/persist/state_refusal.lua"
    script.write_text('local time = require("time")\n' + script.read_text().replace(
        '    assert(io.eprint(message))', '    time.sleep("50ms")\n    assert(io.eprint(message))'))
    command = [str(toolchain), "run", "--silent", "-x", "bee.node:headless", "--host", "bee:terminal",
               "--set", "security.strict_mode=true", "-o", "bee:gateway_listener:addr=127.0.0.1:0"]
    try:
        result = subprocess.run(command, cwd=workspace, env=environment,
                                capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired as error:
        (root / "future-refusal.log").write_bytes((error.stdout or b"") + (error.stderr or b""))
        raise AssertionError("future-writer refusal must finish cleanup and exit within 10 seconds") from error
    output = result.stdout + result.stderr
    (root / "future-refusal.log").write_text(output)
    assert result.returncode == 1, f"future-writer refusal exit={result.returncode}: {output}"
    assert "Bee refuses to start:" in output, output
    assert str(database.parent) in output, output
    assert "was written by Bee 0.2.0-dev" in output, output
    assert "Install Bee containing schema future.schema:unknown or newer" in output, output
    assert "is running" not in output and "no such table" not in output, output
    print("PASS: future writer prints its refusal before clean non-zero shutdown")



DAMAGE = {"corrupt": "a corrupt diagnostics file", "read-only": "a read-only diagnostics folder",
          "file": "a file at the diagnostics folder path",
          "linked-inside": "a diagnostics file linked to another file in the folder",
          "linked-outside": "a diagnostics file linked out of the folder",
          "linked-folder": "a link to a folder at the diagnostics folder path"}

EMPTY_RING = '{"last":0,"opened":0,"entries":[]}'


def link_target(root, damaged):
    """The file or folder a damage's link names."""
    return {"linked-inside": root / "diagnostics" / "other.json", "linked-outside": root / "linked.json",
            "linked-folder": root / "linked"}.get(damaged)


def damage(directory, damaged):
    """Leave the node a diagnostics folder it cannot use, or a damaged state folder."""
    if damaged == "file":
        directory.write_text("not a folder")
        return
    target = link_target(directory.parent, damaged)
    if damaged == "linked-folder":
        target.mkdir(mode=0o700)
        directory.symlink_to(target, target_is_directory=True)
        return
    directory.mkdir()
    if target:
        target.write_text(EMPTY_RING)
        (directory / "ring.json").symlink_to(os.path.relpath(target, directory))
        return
    if damaged == "corrupt":
        (directory / "ring.json").write_bytes(b"not a ring" * 512)
    else:
        directory.chmod(0o500)


def add_unavailable_suite(source, damaged):
    """Load the case that keeps and reads a cause on the booted node."""
    index = yaml.safe_load((REPO / "tests/lua/diagnostics/_index.yaml").read_text())
    entries = [entry for entry in index["entries"] if entry["name"] in ("unavailable_test_policy", "unavailable_test")]
    assert len(entries) == 2
    diagnostics = source / "diagnostics"
    diagnostics.mkdir()
    shutil.copy2(REPO / "tests/lua/diagnostics/unavailable_test.lua", diagnostics)
    suite = next(entry for entry in entries if entry["name"] == "unavailable_test")
    suite["meta"]["type"] = "test"
    suite["method"] = "run_" + damaged.replace("-", "_")
    (diagnostics / "_index.yaml").write_text(yaml.safe_dump(
        {"version": "1.0", "namespace": "bee.tests.diagnostics", "entries": entries}, sort_keys=False))


def run(toolchain, fault, damaged=None):
    root = ROOT / (damaged or ("failing-probe" if fault else "healthy"))
    shutil.rmtree(root, ignore_errors=True)
    application = root / "application"
    shutil.copytree(REPO / "src", application / "src")
    shutil.copy2(REPO / "wippy.yaml", application / "wippy.yaml")
    if fault:
        gateway_index = application / "src/gateway/service/_index.yaml"
        document = yaml.safe_load(gateway_index.read_text())
        backlog = next(entry for entry in document["entries"] if entry["name"] == "backlog")
        backlog["source"] = "file://boot_backlog_probe.lua"
        backlog.setdefault("modules", []).append("sql")
        shutil.copy2(REPO / "tests/lua/node/boot_backlog_probe.lua", gateway_index.parent)
        gateway_index.write_text(yaml.safe_dump(document, sort_keys=False))
    workspace = root / "workspace"
    source = workspace / "lua"
    source.mkdir(parents=True)
    index = yaml.safe_load((REPO / "tests/lua/node/_index.yaml").read_text())
    entries = [entry for entry in index["entries"] if entry["name"] in
               ("boot_residency_test", "idle_services_test", "attach_restart_test", "seams")]
    assert len(entries) == 4
    for entry in entries:
        shutil.copy2(REPO / "tests/lua/node" / entry["source"].removeprefix("file://"), source)
        # The display boot case runs only in this fresh runtime; it must not
        # claim a desktop in the shared application suites' node.
        entry["meta"]["type"] = "test"
        if fault and entry["name"] == "boot_residency_test":
            entry["method"] = "run_fault"
        if damaged and entry["name"] == "boot_residency_test":
            entry["method"] = "run_unkept"
    entries.append({"name": "dependency", "kind": "ns.dependency", "component": "bee/bee", "version": "*"})
    (source / "_index.yaml").write_text(yaml.safe_dump(
        {"version": "1.0", "namespace": "bee.tests.node", "entries": entries}, sort_keys=False))
    # The restarted-attachment check binds the application's seams to the
    # suites' binding over the node points; every other boot runs unbound.
    support = yaml.safe_load((REPO / "tests/lua/support/_index.yaml").read_text())
    support["entries"] = [entry for entry in support["entries"] if entry["name"] in ("seam", "controllers", "boot_seam_areas")]
    assert len(support["entries"]) == 3
    support_source = source / "support"
    support_source.mkdir()
    for entry in support["entries"]:
        shutil.copy2(REPO / "tests/lua/support" / entry["source"].removeprefix("file://"), support_source)
        if entry["name"] == "seam":
            entry["imports"] = {"areas": "bee.tests.support:boot_seam_areas"}
    (support_source / "_index.yaml").write_text(yaml.safe_dump(support, sort_keys=False))
    gateway = yaml.safe_load((REPO / "tests/lua/gateway/_index.yaml").read_text())
    gateway["entries"] = [entry for entry in gateway["entries"] if entry["name"] in
                          ("effects_scope_probe", "effects_scope_test")]
    assert len(gateway["entries"]) == 2
    gateway_source = source / "gateway"
    gateway_source.mkdir()
    for entry in gateway["entries"]:
        shutil.copy2(REPO / "tests/lua/gateway" / entry["source"].removeprefix("file://"), gateway_source)
        if entry["meta"]["type"] == "boot_test":
            entry["meta"]["type"] = "test"
    (gateway_source / "_index.yaml").write_text(yaml.safe_dump(gateway, sort_keys=False))
    if damaged and damaged != "file":
        add_unavailable_suite(source, damaged)
    shutil.copy2(REPO / "tests/wippy.lock", workspace / "wippy.lock")
    (workspace / ".wippy.yaml").write_text(yaml.safe_dump(
        {"version": "1.0",
         "registry": {"dispatch_internal_kinds": [
             "registry.entry", "ns.dependency", "ns.requirement", "ns.definition", "security.scope"]},
         "workspace": {"replacements": {"bee/bee": str(application), "bee/drivers": str(REPO / "drivers/src")}},
         "cluster": {"name": "bee-boot-" + root.parent.name + "-" + root.name},
         "lua": {"cache": {"dir": str(Path(sys.argv[2]).resolve()),
                           "mode": sys.argv[3] if len(sys.argv) > 3 else 'readwrite'}} if len(sys.argv) > 2 else {}}, sort_keys=False))
    (workspace / ".wippy").mkdir()
    (workspace / ".wippy/vendor").symlink_to(REPO / "tests/.wippy/vendor", target_is_directory=True)
    home = root / "home"
    temporary = root / "tmp"
    home.mkdir()
    temporary.mkdir()
    if fault:
        with sqlite3.connect(root / "bee.db") as fixture:
            fixture.execute("CREATE TABLE bee_test_boot_probe (attempt INTEGER NOT NULL)")
    environment = {"HOME": str(home), "XDG_CONFIG_HOME": str(home / ".config"),
                   "XDG_DATA_HOME": str(home / ".local/share"), "XDG_CACHE_HOME": str(home / ".cache"),
                   "TMPDIR": str(temporary), "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8",
                   "BEE_DB": str(root / "bee.db"), "BEE_DIAGNOSTICS_ROOT": str(root / "diagnostics"), "BEE_ENV": str(root / "bee.env"),
                   "WIPPY_CACHE_DIR": str(REPO / ".wippy/cache/boot"), "GOMAXPROCS": "2", "GOMEMLIMIT": "1GiB"}
    if damaged:
        damage(root / "diagnostics", damaged)
    suites = ["bee.tests.node:boot_residency_test"] + (
        ["bee.tests.diagnostics:unavailable_test"] if damaged and damaged != "file"
        else ["bee.tests.node:idle_services_test", "bee.tests.gateway:effects_scope_test"])
    result = subprocess.run([str(toolchain), "-c", "test", "--host", "bee:terminal",
                             "--set", "security.strict_mode=true",
                             "-o", "bee:terminal:hide_logs=false",
                             "-o", "bee:gateway_listener:addr=127.0.0.1:0",
                             *suites],
                            cwd=workspace, env=environment, capture_output=True, text=True, timeout=60)
    log = result.stdout + result.stderr
    (root / "output.log").write_text(log)
    if fault and not result.returncode:
        assert log.count("Demand backlog probe failed") >= 2, "probe failures were not reported"
        assert "bee.gateway.service:external_service" in log and "injected Gateway boot backlog failure" in log
    if damaged == "read-only":
        (root / "diagnostics").chmod(0o700)
    if damaged == "file":
        assert result.returncode != 0, "the node booted over a file at the diagnostics folder path:\n" + log
        assert "bee:diagnostics_files" in log and "not a directory" in log, log
        assert (root / "diagnostics").read_text() == "not a folder"
        print("PASS: a node with " + DAMAGE[damaged] + " refuses to boot and leaves the file as it is")
        return 0
    if result.returncode:
        print(result.stdout + result.stderr)
    elif damaged:
        target = link_target(root, damaged)
        if damaged == "linked-folder":
            held = target / "ring.json"
            assert held.stat().st_mode & 0o777 == 0o600 and "unavailable-one" in held.read_text(), held
        elif target:
            assert (root / "diagnostics" / "ring.json").is_symlink()
            assert target.read_text() == EMPTY_RING, "a write followed the link"
        assert "answers keeping and reading with what the damage leaves" in log, log
        if damaged == "corrupt":
            assert log.count("The diagnostics file could not be used and was replaced") == 1, log
            assert "not a ring" not in log, log
        print("PASS: a node boots with " + DAMAGE[damaged] + " and answers for its diagnostics")
    else:
        ring = root / "diagnostics" / "ring.json"
        if ring.exists():
            assert ring.stat().st_mode & 0o777 == 0o600, oct(ring.stat().st_mode)
            assert ring.parent.stat().st_mode & 0o777 == 0o700, oct(ring.parent.stat().st_mode)
        else:
            assert fault, "the healthy node kept its boot cause in no file"
        print("PASS: " + ("failing probe retries without restarting Hive or losing its display" if fault else "fresh strict boot retains resident names, serves a display desktop and dispatches Gateway effects"))
        if not fault:
            check_restarted_attachment(toolchain, root, workspace, application, environment)
            check_future_writer(toolchain, root, workspace, application, environment)
    return result.returncode


def main():
    toolchain = Path(sys.argv[1]).resolve()
    return max(run(toolchain, False), run(toolchain, True),
               *(run(toolchain, False, damaged) for damaged in DAMAGE))


if __name__ == "__main__":
    sys.exit(main())
