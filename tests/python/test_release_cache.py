"""Regression tests for worktree-isolated release Lua cache staging and pruning."""
import contextlib
import errno
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import yaml

from build import ci
from build import lua_seed
from build import prepare

ROOT = Path(__file__).resolve().parents[2]
PROFILE_STAGES = {
    'strict': ('compile', 'strict'),
    'nonstrict': ('nonstrict',),
    'default': ('compile', 'default'),
    'fixtures': ('compile', 'default'),
}


def write_cache_entry(cache, key, meta, payload=b'cached'):
    entry = Path(cache) / 'v1/entries' / key
    entry.mkdir(parents=True, exist_ok=True)
    (entry / 'meta.json').write_text(json.dumps(meta))
    (entry / 'payload').write_bytes(payload)


def cache_entry_keys(cache):
    directory = Path(cache) / 'v1/entries'
    return {path.name for path in directory.iterdir() if path.is_dir()} if directory.is_dir() else set()


def seed_keys(tag):
    return {f'{tag}-{stage}-{name}' for stage in ('compile', 'strict', 'nonstrict', 'default') for name in ('base', 'app')}


def make_worktree(root, base_source, app_source='return base.value', fixture_source='return "fixture"'):
    root = Path(root)
    (root / '.wippy/bin').mkdir(parents=True, exist_ok=True)
    app_index = yaml.safe_dump({
        'version': '1.0', 'namespace': 'bee',
        'entries': [
            {'name': 'base', 'kind': 'library.lua', 'source': 'file://base.lua'},
            {'name': 'app', 'kind': 'library.lua', 'source': 'file://app.lua', 'imports': {'base': 'bee:base'}},
        ],
    }, sort_keys=False)
    fixture_index = yaml.safe_dump({
        'version': '1.0', 'namespace': 'bee.tests',
        'entries': [{'name': 'suite', 'kind': 'library.lua', 'source': 'file://suite.lua', 'imports': {'app': 'bee:app'}}],
    }, sort_keys=False)
    files = {
        '.wippy.yaml': "version: '1.0'\nshutdown:\n  timeout: 3s\n",
        'wippy.build.json': json.dumps({'application': {'module': 'bee/bee', 'packs': []}}),
        'wippy.build.packed.json': json.dumps({'application': {'module': 'bee/bee', 'packs': []}}),
        'dist/bee.wapp': 'wapp',
        'src/env/identity/_index.yaml': json.dumps({'version': '1.0', 'namespace': 'bee.env.identity', 'entries': []}),
        'src/app/base.lua': base_source,
        'src/app/app.lua': app_source,
        'src/app/_index.yaml': app_index,
        'tests/.wippy/composition/src/app/base.lua': base_source,
        'tests/.wippy/composition/src/app/app.lua': app_source,
        'tests/.wippy/composition/src/app/_index.yaml': app_index,
        'tests/lua/suite.lua': fixture_source,
        'tests/lua/_index.yaml': fixture_index,
    }
    for rel, content in files.items():
        target = root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)
    return root


def populate_profile(root, cache, tag, profile):
    sources = lua_seed.application_sources(root)
    fixtures = (lua_seed.application_sources(root, [root / 'tests/.wippy/composition/src', root / 'tests/lua'])
                if profile == 'fixtures' else None)
    for stage in PROFILE_STAGES[profile]:
        field = 'compile_fingerprint' if stage == 'compile' else 'typecheck_fingerprint'
        base_fp, app_fp = f'{tag}-{stage}-base', f'{tag}-{stage}-app'
        write_cache_entry(cache, base_fp, {'entry_id': 'bee:base', 'source_hash': sources['bee:base']['source_hash'], field: base_fp})
        write_cache_entry(cache, app_fp, {
            'entry_id': 'bee:app', 'source_hash': sources['bee:app']['source_hash'], field: app_fp,
            'deps': [{'alias': 'base', 'id': 'bee:base', field: base_fp}],
        })
        if fixtures:
            suite_fp = f'{tag}-{stage}-suite'
            write_cache_entry(cache, suite_fp, {
                'entry_id': 'bee.tests:suite', 'source_hash': fixtures['bee.tests:suite']['source_hash'], field: suite_fp,
                'deps': [{'alias': 'app', 'id': 'bee:app', field: app_fp}],
            })


def fake_registry_output(root):
    app_inventory = [{'id': 'bee:base', 'kind': 'library.lua'}, {'id': 'bee:app', 'kind': 'library.lua'}]
    fixture_inventory = app_inventory + [{'id': 'bee.tests:suite', 'kind': 'library.lua'}]

    def check_output(command, **kwargs):
        if command[1:4] == ['registry', 'list', '--json']:
            cwd = Path(kwargs['cwd']).resolve()
            return json.dumps(fixture_inventory if cwd == (root / 'tests').resolve() else app_inventory)
        raise AssertionError(f'unexpected check_output: {command}')

    return check_output


def fake_builder_run(command, **kwargs):
    if 'bee-release-builder' in str(command[0]):
        export_dir = Path(kwargs['env']['BEE_RELEASE_EXPORT'])
        export_dir.mkdir(parents=True, exist_ok=True)
        (export_dir / 'main.go').write_text('package main\n')
    return subprocess.CompletedProcess(command, 0)


@contextlib.contextmanager
def patched_prepare(root, env=None):
    with contextlib.ExitStack() as stack:
        stack.enter_context(patch.object(prepare, 'ROOT', root))
        if env is not None:
            stack.enter_context(patch.dict(os.environ, env, clear=True))
        stack.enter_context(patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(root)))
        stack.enter_context(patch.object(prepare.subprocess, 'run', side_effect=fake_builder_run))
        yield


def run_prepare(root, env, tag, argv=(), fingerprint='fp'):
    calls = []

    def on_profile(name, command, cores=None, cache=None):
        calls.append((name, command, cache))
        populate_profile(root, cache, tag, name)

    with patched_prepare(root, env), \
         patch.object(sys, 'argv', ['prepare.py', *argv]), \
         patch.object(prepare.ci, 'application_key', return_value=fingerprint), \
         patch.object(prepare, 'check_profile', side_effect=on_profile), \
         contextlib.redirect_stdout(io.StringIO()):
        prepare.main()
    return calls


class PrepareManifestTests(unittest.TestCase):
    def test_assembles_with_the_manifest_the_build_selected(self):
        with patch.dict(os.environ, {"MANIFEST": "wippy.build.local.json"}):
            self.assertEqual(prepare.manifest(), "wippy.build.local.json")
            self.assertEqual(prepare.packed_manifest(), "wippy.build.local.packed.json")
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(prepare.manifest(), "wippy.build.json")
            self.assertEqual(prepare.packed_manifest(), "wippy.build.packed.json")


class ReleaseCacheIsolationTests(unittest.TestCase):
    def test_divergent_worktrees_isolate_release_staging_and_preserve_shared_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            shared = tmp / 'shared-lua-cache'
            wt_a = make_worktree(tmp / 'worktree-a', 'return {value = "branch-a"}')
            wt_b = make_worktree(tmp / 'worktree-b', 'return {value = "branch-b"}')

            for wt, tag in ((wt_a, 'a'), (wt_b, 'b')):
                populate_profile(wt, shared, tag, 'default')
                populate_profile(wt, shared, tag, 'fixtures')
            shared_before = cache_entry_keys(shared)
            env_shared = {'LUA_CACHE': str(shared)}

            with patched_prepare(wt_b, env_shared):
                cache_b, base_b = prepare.resolve_caches()
                self.assertEqual(cache_b, (wt_b / '.wippy/release-lua-cache').resolve())
                self.assertEqual(base_b, shared.resolve())
                self.assertGreater(lua_seed.hydrate_cache(base_b, cache_b, prepare.selections(False)), 0)
                populate_profile(wt_b, cache_b, 'b', 'strict')
                populate_profile(wt_b, cache_b, 'b', 'nonstrict')

            # Run a full release prepare (including retain_current) in worktree A while B is mid-build.
            original_yaml_a = (wt_a / '.wippy.yaml').read_bytes()
            seen_a = run_prepare(wt_a, env_shared, 'a', fingerprint='fp-a')
            cache_a = (wt_a / '.wippy/release-lua-cache').resolve()
            self.assertEqual({cache for _, _, cache in seen_a}, {cache_a})
            self.assertNotEqual(cache_a, cache_b)
            self.assertEqual((wt_a / '.wippy.yaml').read_bytes(), original_yaml_a)

            # Finish worktree B's default pass and assembly; its strict/nonstrict staging entries must survive.
            with patched_prepare(wt_b, env_shared), contextlib.redirect_stdout(io.StringIO()):
                populate_profile(wt_b, cache_b, 'b', 'default')
                prepare.assemble(cache_b, False)

            self.assertEqual(cache_entry_keys(wt_a / '.wippy/application-seed'), seed_keys('a'))
            self.assertEqual(cache_entry_keys(wt_b / '.wippy/application-seed'), seed_keys('b'))
            self.assertEqual(cache_entry_keys(shared), shared_before)

    def test_warm_incremental_build_hydrates_only_matching_entries_and_prunes_only_staging(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            shared = tmp / 'shared-lua-cache'
            wt = make_worktree(tmp / 'worktree', 'return {value = "v1"}')
            other = make_worktree(tmp / 'other', 'return {value = "other"}')

            populate_profile(wt, shared, 'v1', 'default')
            populate_profile(other, shared, 'other', 'default')
            (shared / 'v1/entries/not-a-dir').write_text('ignore me')
            (shared / 'v1/entries/incomplete').mkdir(parents=True)
            (shared / 'v1/entries/corrupt').mkdir(parents=True)
            (shared / 'v1/entries/corrupt/meta.json').write_text('{bad json')

            stage = wt / '.wippy/release-lua-cache'
            with patched_prepare(wt):
                self.assertEqual(lua_seed.hydrate_cache(shared, stage, prepare.selections(False)), 4)
                self.assertEqual(cache_entry_keys(stage), {
                    'v1-compile-base', 'v1-compile-app', 'v1-default-base', 'v1-default-app'})
                populate_profile(wt, stage, 'v1', 'strict')
                populate_profile(wt, stage, 'v1', 'nonstrict')

                # Edit only bee:app so bee:base entries stay warm across incremental hydration and pruning.
                (wt / 'src/app/app.lua').write_text('return base.value .. "!"')
                app_hash = lua_seed.application_sources(wt)['bee:app']['source_hash']
                for stage_name, field in (('compile', 'compile_fingerprint'), ('default', 'typecheck_fingerprint')):
                    write_cache_entry(shared, f'v2-{stage_name}-app', {
                        'entry_id': 'bee:app', 'source_hash': app_hash, field: f'v2-{stage_name}-app',
                        'deps': [{'alias': 'base', 'id': 'bee:base', field: f'v1-{stage_name}-base'}],
                    })

                selected_v2 = prepare.selections(False)
                self.assertEqual(lua_seed.hydrate_cache(shared, stage, selected_v2), 2)
                self.assertTrue({'v1-strict-base', 'v1-nonstrict-base'} <= cache_entry_keys(stage))

                with contextlib.redirect_stdout(io.StringIO()):
                    lua_seed.retain_current(stage, selected_v2)
                self.assertEqual(cache_entry_keys(stage), {
                    'v1-compile-base', 'v1-default-base', 'v1-strict-base', 'v1-nonstrict-base',
                    'v2-compile-app', 'v2-default-app',
                })
                self.assertTrue({'v1-compile-app', 'other-compile-base'} <= cache_entry_keys(shared))

    def test_hydrate_cache_handles_exdev_missing_source_and_concurrent_vanish(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            shared, stage, stage2 = tmp / 'shared', tmp / 'stage', tmp / 'stage2'
            wt = make_worktree(tmp / 'wt', 'return 1')
            populate_profile(wt, shared, 't', 'default')
            selection = [(lua_seed.application_sources(wt), {'bee:base', 'bee:app'})]

            for source, dest in ((None, stage), (tmp / 'missing', stage), (shared, shared)):
                self.assertEqual(lua_seed.hydrate_cache(source, dest, selection), 0)

            with patch.object(lua_seed.os, 'link', side_effect=OSError(errno.EXDEV, 'cross-device')):
                self.assertEqual(lua_seed.hydrate_cache(shared, stage, selection), 4)
            self.assertEqual(cache_entry_keys(stage), {'t-compile-base', 't-compile-app', 't-default-base', 't-default-app'})

            real_copytree = shutil.copytree

            def flaky_copytree(src, dst, **kwargs):
                if Path(src).name == 't-default-app':
                    raise FileNotFoundError(src)
                return real_copytree(src, dst, **kwargs)

            with patch.object(lua_seed.shutil, 'copytree', side_effect=flaky_copytree):
                self.assertEqual(lua_seed.hydrate_cache(shared, stage2, selection), 3)
            self.assertFalse(list((stage2 / 'v1/entries').glob('.hydrate-*')))

            (stage2 / 'v1/entries/.hydrate-leftover').mkdir(parents=True)
            with contextlib.redirect_stdout(io.StringIO()):
                lua_seed.retain_current(stage2, selection)
                lua_seed.retain_current(tmp / 'empty-cache', selection)
            self.assertFalse(list((stage2 / 'v1/entries').glob('.hydrate-*')))

    def test_ci_profile_export_merge_assemble_and_export_preserved(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            ci_restored = tmp / 'ci-restored-lua-cache'
            wt = make_worktree(tmp / 'ci-workspace', 'return {value = "ci"}')
            populate_profile(wt, ci_restored, 'ci', 'default')
            stale = {'entry_id': 'bee:base', 'source_hash': 'stale', 'compile_fingerprint': 'stale'}
            write_cache_entry(ci_restored, 'stale-old-commit', stale)
            restored_before = cache_entry_keys(ci_restored)

            profiles_dir = wt / '.wippy/profiles'
            profiles_dir.mkdir(parents=True, exist_ok=True)
            stage = (wt / '.wippy/release-lua-cache').resolve()
            for profile in ('strict', 'nonstrict', 'fixtures'):
                seen = run_prepare(
                    wt, {'LUA_CACHE': str(ci_restored)}, 'ci',
                    ('--profile', profile, '--revision', 'prepared'), fingerprint='ci-fp',
                )
                self.assertEqual((seen[0][0], seen[0][2]), (profile, stage))
                if profile in ('strict', 'fixtures'):
                    self.assertIn('LUA_CACHE=' + str(stage), seen[0][1])
                if profile == 'fixtures':
                    self.assertTrue({'-o', 'fixture-install'} <= set(seen[0][1]))
                self.assertEqual(cache_entry_keys(ci_restored), restored_before)
                shutil.move(wt / f'.wippy/{profile}.tar', profiles_dir / f'{profile}.tar')
                shutil.rmtree(stage)

            assemble_cache = tmp / 'ci-assemble-lua-cache'
            write_cache_entry(assemble_cache, 'stale-old-commit', stale)
            ci_env = {'LUA_CACHE': str(assemble_cache), 'RELEASE_LUA_CACHE': str(assemble_cache)}

            with patch.object(ci, 'ROOT', wt), patch.object(ci, 'application_key', return_value='ci-fp'), \
                 patch.dict(os.environ, ci_env, clear=True), contextlib.redirect_stdout(io.StringIO()):
                ci.merge_profiles()

            seen = run_prepare(wt, ci_env, 'ci', ('--assemble', '--revision', 'prepared'), fingerprint='ci-fp')
            self.assertEqual([(name, cache) for name, _, cache in seen], [('default', assemble_cache.resolve())])

            self.assertEqual(cache_entry_keys(wt / '.wippy/application-seed'), seed_keys('ci'))
            assembled_keys = cache_entry_keys(assemble_cache)
            self.assertNotIn('stale-old-commit', assembled_keys)
            self.assertTrue({'ci-default-suite', 'ci-nonstrict-app'} <= assembled_keys)

            prepared_tar = wt / '.wippy/prepared.tar'
            with patch.object(ci, 'ROOT', wt), patch.object(ci, 'PREPARED', prepared_tar), \
                 patch.dict(os.environ, ci_env, clear=True):
                ci.export()
            with tarfile.open(prepared_tar) as archive:
                names = set(archive.getnames())
            self.assertTrue({
                '.wippy/lua-cache/v1/entries/ci-nonstrict-app/meta.json',
                '.wippy/lua-cache/v1/entries/ci-default-suite/meta.json',
            } <= names)
            self.assertNotIn('.wippy/lua-cache/v1/entries/stale-old-commit/meta.json', names)

    def test_makefile_release_staging_isolation_and_ci_contracts(self):
        stage = str((ROOT / '.wippy/release-lua-cache').resolve())

        def dry_run(*args):
            return subprocess.check_output(['make', '--no-print-directory', '-n', '-o', 'tools', *args], cwd=ROOT, text=True)

        default_tokens = dry_run('release-prepare').split()
        self.assertIn(f'RELEASE_LUA_CACHE={stage}', default_tokens)
        self.assertNotIn(f'LUA_CACHE={stage}', default_tokens)

        cases = [
            (('release-prepare', 'LUA_CACHE=/tmp/dev-lua-cache'), ('LUA_CACHE=/tmp/dev-lua-cache', f'RELEASE_LUA_CACHE={stage}')),
            (('release-prepare', 'RELEASE_LUA_CACHE=/tmp/custom-release-stage'), ('RELEASE_LUA_CACHE=/tmp/custom-release-stage',)),
            (('ci-profile', 'PROFILE=fixtures', 'LUA_CACHE=/tmp/ci-restored'), ('LUA_CACHE=/tmp/ci-restored', f'RELEASE_LUA_CACHE={stage}')),
            *(((target, 'LUA_CACHE=/tmp/ci-lua-cache'), ('RELEASE_LUA_CACHE=/tmp/ci-lua-cache',))
              for target in ('ci-assemble', 'ci-stamp')),
        ]
        for args, expected in cases:
            tokens = dry_run(*args).split()
            for token in expected:
                self.assertIn(token, tokens, args)

        for target in ('lint', 'test', 'budgets'):
            output = dry_run(target, 'LUA_CACHE=/tmp/dev-lua-cache')
            self.assertIn('/tmp/dev-lua-cache', output, target)
            self.assertNotIn('release-lua-cache', output, target)

    def test_requirements_inject_only_imports_their_entries_declare(self):
        """The release seed selects a cached module by its declared imports."""
        documents = [yaml.safe_load(path.read_text()) for path in (ROOT / 'src').rglob('_index.yaml')]
        entries = {f"{document['namespace']}:{entry['name']}": entry for document in documents for entry in document['entries']}
        undeclared = [f"{name} -> {target['entry']}{target['path']}" for name, entry in entries.items()
                      if entry['kind'] == 'ns.requirement' for target in entry.get('targets', [])
                      if target['path'].startswith('.imports.') and target['entry'] in entries
                      and target['path'].split('.')[2] not in entries[target['entry']].get('imports', {})]
        self.assertEqual(undeclared, [])


if __name__ == '__main__':
    unittest.main()
