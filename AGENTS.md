# Agent instructions

Instructions for AI coding agents (Claude Code, Codex and others) working in
this repository. People should start with [CONTRIBUTING.md](CONTRIBUTING.md).

Bee is a Wippy application: a terminal workspace where coding-agent CLIs run as
sessions. Lua sources live in `src/`, Go host code in `native/`, and the agent
drivers in `drivers/` (published separately as `bee/drivers`). The README
sections [Repository ownership](README.md#repository-ownership),
[Build](README.md#build) and [Test](README.md#test) are the reference; this file
adds what an agent needs on top.

## Toolchain

- Linux for the full gate. The process guard, `make test-python`, `make test`,
  `make check` and parts of `go test ./...` in `native/` (`ioevents`, `hive`)
  use Linux-only facilities (`os.sched_getaffinity`, `prctl`, `/proc`,
  inotify) and fail on macOS. Docker is needed for the container-placement
  suites.
- macOS can run `make tools`, `make hygiene`, `make lint` and
  `make test-drivers`.
- Python 3.10 or newer with `tests/requirements.txt` installed (CI uses 3.12),
  Go (the pinned version in `wippy.build.json` is fetched automatically), Git,
  Make and a C compiler.

## Commands

Run these from the repository root.

| Task | Command |
| --- | --- |
| Python environment | `python3 -m venv .wippy/venv && . .wippy/venv/bin/activate && python3 -m pip install -r tests/requirements.txt` |
| Build the pinned Wippy toolchain into `.wippy/bin` | `make tools` |
| Install application dependencies | `.wippy/bin/wippy install` |
| Repository hygiene | `make hygiene` |
| Documentation corpus check | `make agent-corpus-check` |
| Lint (hygiene, corpus, fixtures, application) | `make lint` |
| Driver module suites | `make test-drivers` |
| Python unit tests (Linux) | `make test-python` |
| Lua suites (Linux) | `make test` |
| Lua suites whose entry ID contains a substring (Linux) | `make test TESTS=<substring>` |
| Full gate (Linux) | `make check SHARDS=8` |
| Go host tests (Linux) | `cd native && go test ./...` |
| Build `dist/bee` | `make build` |

Run `.wippy/bin/wippy install` once after `make tools`, before `make lint`;
without the installed dependencies the application lint reports hundreds of
`cannot index type` errors.

`make build` rewrites the `bee/bee` `sha256` in `wippy.build.json`. Revert it
with `git checkout -- wippy.build.json` unless the change is a release pin.

## Rules the checks enforce

- `make hygiene` fails on comments in Lua, Python, Go, shell, YAML and
  Makefiles that contain editorial words such as `now`, `previously`,
  `no longer`, `fixed`, `added`, `workaround`, `temporary`, `hack`, `TODO`,
  `FIXME` or `legacy`. Comments describe what the code does, not its history.
- It also fails on commented-out Lua statements, private IP addresses,
  `/home/<user>` paths, and Lua, Python or Go files over 65,536 bytes.
- Exceptions go in `build/hygiene_allowlist.json` with an exact path, text and
  one-line reason. Do not add one to get a change through.
- After editing anything under `src/corpus`, run `make agent-corpus-local` and
  commit the regenerated files.

## Do not change unless a maintainer asks

- Pins: `wippy.build.json`, `wippy.lock`, `drivers/wippy.yaml` versions, and
  `BUILDER_VERSION` in the `Makefile`. Use `make runtime-pin`, `make native-pin`
  and `make drivers-release` when asked.
- Generated or local files: `src/env/identity/_index.yaml`,
  `wippy.build.local.json`, `.wippy/`, `.bee/`, `dist/`.
- Applied migration IDs and persisted registry IDs, even when moving files.
- `.github/workflows/` and `build/` release tooling.

## Commits and pull requests

- Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/)
  with the area as scope, for example `fix(bee): allow placement cleanup to release its lock`
  or `fix(drivers): expose native structured turn output`.
- Keep one logical change per PR, and put the commands you ran and their
  results in the PR description. Say which Linux-only checks you could not run.
- Stage files by name. Do not commit `.wippy/`, `dist/` or local state.

## License and DCO

Bee code and artwork are licensed under the [MIT License](LICENSE).
Contributions are accepted under the same license and the
[Developer Certificate of Origin 1.1](https://github.com/wippyai/.github/blob/main/DCO.md). There is no CLA.

- Every commit needs a `Signed-off-by` trailer (`git commit -s`) from the
  person who certifies the DCO. The DCO check fails the pull request otherwise.
- An agent must not add a `Signed-off-by` for a person. Leave the sign-off to
  the person who reviewed the change and is submitting it.
