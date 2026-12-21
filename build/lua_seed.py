"""Select current application entries from the reusable Lua cache for embedding."""
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile
import yaml


LUA_KINDS = ('library.lua', 'function.lua', 'process.lua', 'workflow.lua')


def link_or_copy(source, destination):
    try:
        os.link(source, destination)
    except OSError as error:
        if error.errno != errno.EXDEV:
            raise
        shutil.copy2(source, destination)


def load_entries(cache):
    directory = Path(cache) / 'v1/entries'
    if not directory.is_dir():
        return {}
    entries = {}
    for path in directory.iterdir():
        meta = path / 'meta.json'
        if not path.is_dir() or not meta.is_file():
            continue
        try:
            entries[path.name] = json.loads(meta.read_text())
        except (FileNotFoundError, NotADirectoryError, json.JSONDecodeError):
            continue
    return entries


def source_metadata(entry, directory=None):
    source = entry.get('source', '')
    if source.startswith('file://'):
        source = (directory / source[7:]).read_bytes().decode()
    method = '' if entry['kind'] == 'library.lua' else entry.get('method', '')
    imports = dict(entry.get('imports') or {})
    imports.update({name: ':' + name for name in entry.get('modules', [])})
    return {'source_hash': hashlib.sha256((source + method).encode()).hexdigest(), 'imports': imports}


def application_sources(root, directories=None):
    sources = {}
    for index in (index for directory in (directories or [root / 'src', *sorted((root / 'modules').glob('*/src'))]) for index in directory.rglob('_index.yaml')):
        document = yaml.safe_load(index.read_text())
        for entry in document.get('entries', []):
            if entry.get('kind') not in LUA_KINDS:
                continue
            sources[document['namespace'] + ':' + entry['name']] = source_metadata(entry, index.parent)
    return sources


def select_entries(entries, sources, application_ids):
    def compatible(meta):
        current = sources.get(meta.get('entry_id'))
        return current is not None and (meta.get('source_hash') == current['source_hash'] and
                                   {dep['alias']: dep['id'] for dep in meta.get('deps', [])} == current['imports'])
    candidates = {key: meta for key, meta in entries.items()
                  if meta.get('entry_id') in application_ids and compatible(meta)}
    while True:
        fingerprints = {meta.get(stage) for meta in candidates.values()
                        for stage in ('compile_fingerprint', 'typecheck_fingerprint') if meta.get(stage)}
        valid = {key: meta for key, meta in candidates.items()
                 if all(dep['id'].startswith(':') or
                        (dep.get('compile_fingerprint') or dep.get('typecheck_fingerprint')) in fingerprints
                        for dep in meta.get('deps', []))}
        if len(valid) == len(candidates):
            return valid
        candidates = valid


def hydrate_cache(source_cache, destination, selections):
    if source_cache is None or Path(source_cache).resolve() == Path(destination).resolve():
        return 0
    source_cache = Path(source_cache)
    destination = Path(destination)
    entries = load_entries(source_cache)
    if not entries:
        return 0
    selected = {}
    for sources, application_ids in selections:
        selected.update(select_entries(entries, sources, application_ids))
    if not selected:
        return 0
    source = source_cache / 'v1/entries'
    target = destination / 'v1/entries'
    target.mkdir(parents=True, exist_ok=True)
    copied = 0
    for key in selected:
        entry_target = target / key
        if entry_target.exists():
            continue
        staging = Path(tempfile.mkdtemp(prefix='.hydrate-', dir=target))
        try:
            shutil.copytree(source / key, staging / key, copy_function=link_or_copy)
            try:
                (staging / key).rename(entry_target)
                copied += 1
            except OSError:
                if not entry_target.exists():
                    raise
        except FileNotFoundError:
            continue
        finally:
            shutil.rmtree(staging, ignore_errors=True)
    return copied


def export_seed(cache, destination, sources, application_ids):
    source = Path(cache) / 'v1/entries'
    entries = load_entries(cache)
    selected = select_entries(entries, sources, application_ids)
    shutil.rmtree(destination, ignore_errors=True)
    target = Path(destination) / 'v1/entries'
    target.mkdir(parents=True)
    size = 0
    for key in selected:
        shutil.copytree(source / key, target / key, copy_function=link_or_copy)
        size += sum(path.stat().st_size for path in (target / key).rglob('*') if path.is_file())
    print(f'Application seed: {len(selected)} current entries, {size} bytes', flush=True)
    if size >= 1 << 30:
        raise ValueError('current application seed exceeds the pinned runtime limit')


def retain_current(cache, selections):
    cache = Path(cache)
    directory = cache / 'v1/entries'
    entries = load_entries(cache)
    selected = {}
    for sources, application_ids in selections:
        selected.update(select_entries(entries, sources, application_ids))
    for key in entries.keys() - selected.keys():
        shutil.rmtree(directory / key, ignore_errors=True)
    if directory.is_dir():
        for path in directory.glob('.hydrate-*'):
            shutil.rmtree(path, ignore_errors=True)
    size = sum(path.stat().st_size for path in directory.rglob('*') if path.is_file()) if directory.is_dir() else 0
    print(f'Reusable Lua cache {cache.name}: {len(selected)} current entries, {size} bytes', flush=True)
