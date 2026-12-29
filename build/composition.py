"""What the composed test workspace is made of, as repository paths.

tests/runner/compose.py reads these and the CI fingerprint covers them. This
module needs only the standard library: CI fingerprints before it installs the
test requirements.
"""

# Source tree or file to its place under tests/.wippy. The composition is a
# module root like the repository: its manifest lies beside src, so
# module-relative directories resolve as they do in a pack. A tree comes before
# the trees composed inside it.
COPIES = {
    'src': 'composition/src',
    'drivers/src': 'composition-drivers',
    'wippy.yaml': 'composition/wippy.yaml',
    'tests/fixtures/memory': 'composition/src/test_memory',
    'tests/fixtures/persist/retained': 'composition/src/test_retained',
}
HOST = 'tests/fixtures/harness/host.yaml'
# Published package snapshots the Lua inspection suites load, by library name.
SNAPSHOTS = {name: f'tests/fixtures/hub/{name}.json.gz' for name in ('root_pack', 'libraries')}
SOURCES = (*COPIES, HOST, *SNAPSHOTS.values())
