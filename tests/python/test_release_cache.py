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


def write_cache_entry(cache, key, meta, payload=b'cached'):
    entry = Path(cache) / 'v1/entries' / key
    entry.mkdir(parents=True, exist_ok=True)
    (entry / 'meta.json').write_text(json.dumps(meta))
    (entry / 'payload').write_bytes(payload)


def cache_entry_keys(cache):
    directory = Path(cache) / 'v1/entries'
    if not directory.is_dir():
        return set()
    return {path.name for path in directory.iterdir() if path.is_dir()}


def make_worktree(root, base_source, app_source='return base.value', fixture_source='return "fixture"'):
    root = Path(root)
    (root / '.wippy/bin').mkdir(parents=True, exist_ok=True)
    (root / '.wippy.yaml').write_text("version: '1.0'\nshutdown:\n  timeout: 3s\n")
    (root / 'wippy.build.json').write_text(json.dumps({'application': {'module': 'bee/bee', 'packs': []}}))
    (root / 'dist').mkdir(exist_ok=True)
    (root / 'dist/bee.wapp').write_bytes(b'wapp')
    (root / 'src/env/identity').mkdir(parents=True, exist_ok=True)
    (root / 'src/env/identity/_index.yaml').write_text(json.dumps({
        'version': '1.0', 'namespace': 'bee.env.identity', 'entries': []}))
    src = root / 'src/app'
    src.mkdir(parents=True, exist_ok=True)
    (src / 'base.lua').write_text(base_source)
    (src / 'app.lua').write_text(app_source)
    (src / '_index.yaml').write_text(yaml.safe_dump({
        'version': '1.0',
        'namespace': 'bee',
        'entries': [
            {'name': 'base', 'kind': 'library.lua', 'source': 'file://base.lua'},
            {'name': 'app', 'kind': 'library.lua', 'source': 'file://app.lua', 'imports': {'base': 'bee:base'}},
        ],
    }, sort_keys=False))
    comp = root / 'tests/.wippy/composition/src/app'
    comp.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src / 'base.lua', comp / 'base.lua')
    shutil.copy2(src / 'app.lua', comp / 'app.lua')
    shutil.copy2(src / '_index.yaml', comp / '_index.yaml')
    tests_lua = root / 'tests/lua'
    tests_lua.mkdir(parents=True, exist_ok=True)
    (tests_lua / 'suite.lua').write_text(fixture_source)
    (tests_lua / '_index.yaml').write_text(yaml.safe_dump({
        'version': '1.0',
        'namespace': 'bee.tests',
        'entries': [
            {'name': 'suite', 'kind': 'library.lua', 'source': 'file://suite.lua', 'imports': {'app': 'bee:app'}},
        ],
    }, sort_keys=False))
    return root


def entry_metas(root, tag, stage_prefix, include_fixtures=False):
    sources = lua_seed.application_sources(root)
    base_hash = sources['bee:base']['source_hash']
    app_hash = sources['bee:app']['source_hash']
    field = 'compile_fingerprint' if stage_prefix == 'compile' else 'typecheck_fingerprint'
    base_fp = f'{tag}-{stage_prefix}-base'
    app_fp = f'{tag}-{stage_prefix}-app'
    metas = {
        f'{tag}-{stage_prefix}-base': {'entry_id': 'bee:base', 'source_hash': base_hash, field: base_fp},
        f'{tag}-{stage_prefix}-app': {
            'entry_id': 'bee:app',
            'source_hash': app_hash,
            field: app_fp,
            'deps': [{'alias': 'base', 'id': 'bee:base', field: base_fp}],
        },
    }
    if include_fixtures:
        fixture_sources = lua_seed.application_sources(root, [root / 'tests/.wippy/composition/src', root / 'tests/lua'])
        suite_hash = fixture_sources['bee.tests:suite']['source_hash']
        metas[f'{tag}-{stage_prefix}-suite'] = {
            'entry_id': 'bee.tests:suite',
            'source_hash': suite_hash,
            field: f'{tag}-{stage_prefix}-suite',
            'deps': [{'alias': 'app', 'id': 'bee:app', field: app_fp}],
        }
    return metas


def populate_profile(root, cache, tag, profile):
    if profile == 'strict':
        for stage in ('compile', 'strict'):
            for key, meta in entry_metas(root, tag, stage).items():
                write_cache_entry(cache, key, meta)
    elif profile == 'nonstrict':
        for key, meta in entry_metas(root, tag, 'nonstrict').items():
            write_cache_entry(cache, key, meta)
    elif profile == 'default':
        for stage in ('compile', 'default'):
            for key, meta in entry_metas(root, tag, stage).items():
                write_cache_entry(cache, key, meta)
    elif profile == 'fixtures':
        for stage in ('compile', 'default'):
            for key, meta in entry_metas(root, tag, stage, include_fixtures=True).items():
                write_cache_entry(cache, key, meta)


def fake_registry_output(root):
    app_inventory = [{'id': 'bee:base', 'kind': 'library.lua'}, {'id': 'bee:app', 'kind': 'library.lua'}]
    fixture_inventory = app_inventory + [{'id': 'bee.tests:suite', 'kind': 'library.lua'}]

    def check_output(command, **kwargs):
        cwd = Path(kwargs['cwd']).resolve()
        if command[1:4] == ['registry', 'list', '--json']:
            return json.dumps(fixture_inventory if cwd == (root / 'tests').resolve() else app_inventory)
        raise AssertionError(f'unexpected check_output: {command}')

    return check_output


class ReleaseCacheIsolationTests(unittest.TestCase):
    def test_divergent_worktrees_isolate_release_staging_and_preserve_shared_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            shared = tmp / 'shared-lua-cache'
            wt_a = make_worktree(tmp / 'worktree-a', 'return {value = "branch-a"}')
            wt_b = make_worktree(tmp / 'worktree-b', 'return {value = "branch-b"}')

            # Shared developer cache has lint/fixture entries from both worktrees.
            populate_profile(wt_a, shared, 'a', 'default')
            populate_profile(wt_a, shared, 'a', 'fixtures')
            populate_profile(wt_b, shared, 'b', 'default')
            populate_profile(wt_b, shared, 'b', 'fixtures')
            shared_before = cache_entry_keys(shared)

            env_shared = {'LUA_CACHE': str(shared)}

            # Step 1: Worktree B starts its release build and completes strict + nonstrict.
            with patch.object(prepare, 'ROOT', wt_b), \
                 patch.dict(os.environ, env_shared, clear=True), \
                 patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(wt_b)):
                cache_b, base_b = prepare.resolve_caches()
                self.assertEqual(cache_b, (wt_b / '.wippy/release-lua-cache').resolve())
                self.assertEqual(base_b, shared.resolve())
                hydrated_b = lua_seed.hydrate_cache(base_b, cache_b, prepare.selections(False))
                self.assertGreater(hydrated_b, 0)
                populate_profile(wt_b, cache_b, 'b', 'strict')
                populate_profile(wt_b, cache_b, 'b', 'nonstrict')

            # Step 2: While Worktree B is mid-build, Worktree A runs a full prepare.main()
            # including retain_current. Previously this deleted Worktree B's nonstrict entries.
            seen_a_caches = {}

            def run_check_a(name, command, cores=None, cache=None):
                seen_a_caches[name] = cache
                populate_profile(wt_a, cache, 'a', name)

            def fake_run_a(command, **kwargs):
                if 'bee-release-builder' in str(command[0]):
                    Path(kwargs['env']['BEE_RELEASE_EXPORT']).mkdir(parents=True, exist_ok=True)
                return subprocess.CompletedProcess(command, 0)

            original_yaml_a = (wt_a / '.wippy.yaml').read_bytes()
            with patch.object(prepare, 'ROOT', wt_a), \
                 patch.dict(os.environ, env_shared, clear=True), \
                 patch.object(sys, 'argv', ['prepare.py']), \
                 patch.object(prepare.ci, 'application_key', return_value='fp-a'), \
                 patch.object(prepare, 'check_profile', side_effect=run_check_a), \
                 patch.object(prepare.subprocess, 'run', side_effect=fake_run_a), \
                 patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(wt_a)), \
                 contextlib.redirect_stdout(io.StringIO()):
                prepare.main()

            cache_a = (wt_a / '.wippy/release-lua-cache').resolve()
            self.assertEqual(set(seen_a_caches.values()), {cache_a})
            self.assertNotEqual(cache_a, cache_b)
            self.assertEqual((wt_a / '.wippy.yaml').read_bytes(), original_yaml_a)

            # Step 3: Worktree B finishes default + assemble; its nonstrict entries must survive.
            def fake_run_b(command, **kwargs):
                if 'bee-release-builder' in str(command[0]):
                    Path(kwargs['env']['BEE_RELEASE_EXPORT']).mkdir(parents=True, exist_ok=True)
                return subprocess.CompletedProcess(command, 0)

            with patch.object(prepare, 'ROOT', wt_b), \
                 patch.dict(os.environ, env_shared, clear=True), \
                 patch.object(prepare.subprocess, 'run', side_effect=fake_run_b), \
                 patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(wt_b)), \
                 contextlib.redirect_stdout(io.StringIO()):
                populate_profile(wt_b, cache_b, 'b', 'default')
                prepare.assemble(cache_b, False)

            seed_a = cache_entry_keys(wt_a / '.wippy/application-seed')
            seed_b = cache_entry_keys(wt_b / '.wippy/application-seed')
            self.assertEqual(seed_a, {
                'a-compile-base', 'a-compile-app',
                'a-strict-base', 'a-strict-app',
                'a-nonstrict-base', 'a-nonstrict-app',
                'a-default-base', 'a-default-app',
            })
            self.assertEqual(seed_b, {
                'b-compile-base', 'b-compile-app',
                'b-strict-base', 'b-strict-app',
                'b-nonstrict-base', 'b-nonstrict-app',
                'b-default-base', 'b-default-app',
            })
            # Shared developer cache (including fixture entries and both branches) stays intact.
            self.assertEqual(cache_entry_keys(shared), shared_before)

    def test_warm_incremental_build_hydrates_only_matching_entries_and_prunes_only_staging(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            shared = tmp / 'shared-lua-cache'
            wt = make_worktree(tmp / 'worktree', 'return {value = "v1"}')
            other = make_worktree(tmp / 'other', 'return {value = "other"}')

            # Shared cache has current v1 entries, divergent other-worktree entries, and stray noise.
            populate_profile(wt, shared, 'v1', 'default')
            populate_profile(other, shared, 'other', 'default')
            (shared / 'v1/entries/not-a-dir').write_text('ignore me')
            (shared / 'v1/entries/incomplete').mkdir(parents=True)
            (shared / 'v1/entries/corrupt').mkdir(parents=True)
            (shared / 'v1/entries/corrupt/meta.json').write_text('{bad json')

            stage = wt / '.wippy/release-lua-cache'
            with patch.object(prepare, 'ROOT', wt), \
                 patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(wt)):
                selected_v1 = prepare.selections(False)
                hydrated_1 = lua_seed.hydrate_cache(shared, stage, selected_v1)
                self.assertEqual(hydrated_1, 4)
                self.assertEqual(cache_entry_keys(stage), {
                    'v1-compile-base', 'v1-compile-app', 'v1-default-base', 'v1-default-app'})
                # Build 1 adds strict + nonstrict into staging.
                populate_profile(wt, stage, 'v1', 'strict')
                populate_profile(wt, stage, 'v1', 'nonstrict')

                # Incremental edit: only bee:app changes (bee:base remains v1!).
                (wt / 'src/app/app.lua').write_text('return base.value .. "!"')
                # Developer ran `make lint` into shared cache before incremental `make build`.
                sources_v2 = lua_seed.application_sources(wt)
                write_cache_entry(shared, 'v2-compile-app', {
                    'entry_id': 'bee:app',
                    'source_hash': sources_v2['bee:app']['source_hash'],
                    'compile_fingerprint': 'v2-compile-app',
                    'deps': [{'alias': 'base', 'id': 'bee:base', 'compile_fingerprint': 'v1-compile-base'}],
                })
                write_cache_entry(shared, 'v2-default-app', {
                    'entry_id': 'bee:app',
                    'source_hash': sources_v2['bee:app']['source_hash'],
                    'typecheck_fingerprint': 'v2-default-app',
                    'deps': [{'alias': 'base', 'id': 'bee:base', 'typecheck_fingerprint': 'v1-default-base'}],
                })

                selected_v2 = prepare.selections(False)
                hydrated_2 = lua_seed.hydrate_cache(shared, stage, selected_v2)
                # Only the 2 new app entries are hydrated; unchanged base entries were already warm in stage.
                self.assertEqual(hydrated_2, 2)
                self.assertIn('v1-strict-base', cache_entry_keys(stage))
                self.assertIn('v1-nonstrict-base', cache_entry_keys(stage))

                # Pruning staging drops stale v1 app entries, preserves warm unchanged v1 base entries,
                # and never prunes shared.
                with contextlib.redirect_stdout(io.StringIO()):
                    lua_seed.retain_current(stage, selected_v2)
                self.assertEqual(cache_entry_keys(stage), {
                    'v1-compile-base', 'v1-default-base', 'v1-strict-base', 'v1-nonstrict-base',
                    'v2-compile-app', 'v2-default-app',
                })
                self.assertIn('v1-compile-app', cache_entry_keys(shared))
                self.assertIn('other-compile-base', cache_entry_keys(shared))

    def test_hydrate_cache_handles_exdev_missing_source_and_concurrent_vanish(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            shared = tmp / 'shared'
            stage = tmp / 'stage'
            wt = make_worktree(tmp / 'wt', 'return 1')
            populate_profile(wt, shared, 't', 'default')
            sources = lua_seed.application_sources(wt)
            selection = [(sources, {'bee:base', 'bee:app'})]

            # Missing or identical source returns 0 cleanly.
            self.assertEqual(lua_seed.hydrate_cache(None, stage, selection), 0)
            self.assertEqual(lua_seed.hydrate_cache(tmp / 'missing', stage, selection), 0)
            self.assertEqual(lua_seed.hydrate_cache(shared, shared, selection), 0)

            # Cross-device link (EXDEV) falls back to copy2 cleanly.
            with patch.object(lua_seed.os, 'link', side_effect=OSError(errno.EXDEV, 'cross-device')):
                copied = lua_seed.hydrate_cache(shared, stage, selection)
            self.assertEqual(copied, 4)
            self.assertEqual(cache_entry_keys(stage), {
                't-compile-base', 't-compile-app', 't-default-base', 't-default-app'})

            # Concurrent disappearance during copytree is skipped with no leftover staging dir.
            stage2 = tmp / 'stage2'
            real_copytree = shutil.copytree

            def flaky_copytree(src, dst, **kwargs):
                if Path(src).name == 't-default-app':
                    raise FileNotFoundError(src)
                return real_copytree(src, dst, **kwargs)

            with patch.object(lua_seed.shutil, 'copytree', side_effect=flaky_copytree):
                copied = lua_seed.hydrate_cache(shared, stage2, selection)
            self.assertEqual(copied, 3)
            self.assertFalse(list((stage2 / 'v1/entries').glob('.hydrate-*')))

            # Leftover .hydrate-* directories are cleaned up by retain_current, and missing cache is safe.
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
            write_cache_entry(ci_restored, 'stale-old-commit', {
                'entry_id': 'bee:base', 'source_hash': 'stale', 'compile_fingerprint': 'stale'})
            restored_before = cache_entry_keys(ci_restored)

            # 1. Run each CI profile job (--profile strict / nonstrict / fixtures).
            profiles_dir = wt / '.wippy/profiles'
            profiles_dir.mkdir(parents=True, exist_ok=True)
            for profile in ('strict', 'nonstrict', 'fixtures'):
                seen_commands = []

                def run_profile(name, command, cores=None, cache=None):
                    seen_commands.append((name, command, cache))
                    populate_profile(wt, cache, 'ci', name)

                with patch.object(prepare, 'ROOT', wt), \
                     patch.dict(os.environ, {'LUA_CACHE': str(ci_restored)}, clear=True), \
                     patch.object(sys, 'argv', ['prepare.py', '--profile', profile, '--revision', 'prepared']), \
                     patch.object(prepare.ci, 'application_key', return_value='ci-fp'), \
                     patch.object(prepare, 'check_profile', side_effect=run_profile), \
                     patch.object(prepare.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)), \
                     patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(wt)), \
                     contextlib.redirect_stdout(io.StringIO()):
                    prepare.main()

                stage = (wt / '.wippy/release-lua-cache').resolve()
                self.assertEqual(seen_commands[0][0], profile)
                self.assertEqual(seen_commands[0][2], stage)
                if profile in ('strict', 'fixtures'):
                    self.assertIn('LUA_CACHE=' + str(stage), seen_commands[0][1])
                if profile == 'fixtures':
                    self.assertIn('-o', seen_commands[0][1])
                    self.assertIn('fixture-install', seen_commands[0][1])
                # Profile run never mutates the restored shared cache.
                self.assertEqual(cache_entry_keys(ci_restored), restored_before)
                shutil.move(wt / f'.wippy/{profile}.tar', profiles_dir / f'{profile}.tar')
                shutil.rmtree(stage)

            # 2. Run CI assemble: merge_profiles -> prepare --assemble --fixtures (in-place on CI cache) -> export.
            assemble_cache = tmp / 'ci-assemble-lua-cache'
            write_cache_entry(assemble_cache, 'stale-old-commit', {
                'entry_id': 'bee:base', 'source_hash': 'stale', 'compile_fingerprint': 'stale'})
            ci_env = {'LUA_CACHE': str(assemble_cache), 'RELEASE_LUA_CACHE': str(assemble_cache)}

            with patch.object(ci, 'ROOT', wt), \
                 patch.object(ci, 'application_key', return_value='ci-fp'), \
                 patch.dict(os.environ, ci_env, clear=True), \
                 contextlib.redirect_stdout(io.StringIO()):
                ci.merge_profiles()

            def run_default(name, command, cores=None, cache=None):
                self.assertEqual(name, 'default')
                self.assertEqual(cache, assemble_cache.resolve())
                populate_profile(wt, cache, 'ci', 'default')

            def fake_assemble_run(command, **kwargs):
                if 'bee-release-builder' in str(command[0]):
                    export_dir = Path(kwargs['env']['BEE_RELEASE_EXPORT'])
                    export_dir.mkdir(parents=True, exist_ok=True)
                    (export_dir / 'main.go').write_text('package main\n')
                return subprocess.CompletedProcess(command, 0)

            with patch.object(prepare, 'ROOT', wt), \
                 patch.dict(os.environ, ci_env, clear=True), \
                 patch.object(sys, 'argv', ['prepare.py', '--assemble', '--fixtures', '--revision', 'prepared']), \
                 patch.object(prepare.ci, 'application_key', return_value='ci-fp'), \
                 patch.object(prepare, 'check_profile', side_effect=run_default), \
                 patch.object(prepare.subprocess, 'run', side_effect=fake_assemble_run), \
                 patch.object(prepare.subprocess, 'check_output', side_effect=fake_registry_output(wt)), \
                 contextlib.redirect_stdout(io.StringIO()):
                prepare.main()

            # Application seed has all 3 profiles + compile, without fixtures or stale entries.
            self.assertEqual(cache_entry_keys(wt / '.wippy/application-seed'), {
                'ci-compile-base', 'ci-compile-app',
                'ci-strict-base', 'ci-strict-app',
                'ci-nonstrict-base', 'ci-nonstrict-app',
                'ci-default-base', 'ci-default-app',
            })
            # CI cache was pruned of stale entries while keeping both application and fixture entries.
            self.assertNotIn('stale-old-commit', cache_entry_keys(assemble_cache))
            self.assertIn('ci-default-suite', cache_entry_keys(assemble_cache))
            self.assertIn('ci-nonstrict-app', cache_entry_keys(assemble_cache))

            # ci.export() packages the pruned CI cache into prepared.tar.
            prepared_tar = wt / '.wippy/prepared.tar'
            with patch.object(ci, 'ROOT', wt), \
                 patch.object(ci, 'PREPARED', prepared_tar), \
                 patch.dict(os.environ, ci_env, clear=True):
                ci.export()
            with tarfile.open(prepared_tar) as archive:
                names = set(archive.getnames())
            self.assertIn('.wippy/lua-cache/v1/entries/ci-nonstrict-app/meta.json', names)
            self.assertIn('.wippy/lua-cache/v1/entries/ci-default-suite/meta.json', names)
            self.assertNotIn('.wippy/lua-cache/v1/entries/stale-old-commit/meta.json', names)

    def test_makefile_release_staging_isolation_and_ci_contracts(self):
        expected_stage = str((ROOT / '.wippy/release-lua-cache').resolve())

        def dry_run(*args, env=None):
            return subprocess.check_output(
                ['make', '--no-print-directory', '-n', '-o', 'tools', *args],
                cwd=ROOT, env=env, text=True,
            )

        # Default local release-prepare isolates RELEASE_LUA_CACHE per worktree.
        release_cmd = dry_run('release-prepare')
        release_tokens = release_cmd.split()
        self.assertIn(f'RELEASE_LUA_CACHE={expected_stage}', release_tokens)
        self.assertNotIn(f'LUA_CACHE={expected_stage}', release_tokens)

        # Even with custom LUA_CACHE, release-prepare keeps RELEASE_LUA_CACHE isolated by default.
        custom_dev = dry_run('release-prepare', 'LUA_CACHE=/tmp/dev-lua-cache').split()
        self.assertIn('LUA_CACHE=/tmp/dev-lua-cache', custom_dev)
        self.assertIn(f'RELEASE_LUA_CACHE={expected_stage}', custom_dev)

        # Explicit RELEASE_LUA_CACHE override is honored.
        custom_stage = dry_run('release-prepare', 'RELEASE_LUA_CACHE=/tmp/custom-release-stage').split()
        self.assertIn('RELEASE_LUA_CACHE=/tmp/custom-release-stage', custom_stage)

        # ci-profile keeps RELEASE_LUA_CACHE isolated from LUA_CACHE.
        ci_profile = dry_run('ci-profile', 'PROFILE=fixtures', 'LUA_CACHE=/tmp/ci-restored').split()
        self.assertIn('LUA_CACHE=/tmp/ci-restored', ci_profile)
        self.assertIn(f'RELEASE_LUA_CACHE={expected_stage}', ci_profile)

        # ci-assemble, ci-prepare, and ci-stamp operate in-place on CI's LUA_CACHE.
        for target in ('ci-assemble', 'ci-prepare', 'ci-stamp'):
            tokens = dry_run(target, 'LUA_CACHE=/tmp/ci-lua-cache').split()
            self.assertIn('RELEASE_LUA_CACHE=/tmp/ci-lua-cache', tokens, target)

        # Developer lint, test, and budgets keep using LUA_CACHE directly.
        for target in ('lint', 'test', 'budgets'):
            output = dry_run(target, 'LUA_CACHE=/tmp/dev-lua-cache')
            self.assertIn('/tmp/dev-lua-cache', output, target)
            self.assertNotIn('release-lua-cache', output, target)


if __name__ == '__main__':
    unittest.main()
