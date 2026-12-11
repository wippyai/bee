# Contributing to Bee

Thanks for helping. This guide covers the short path from an issue to a merged
pull request. If you work through an AI coding agent,
point it at [AGENTS.md](AGENTS.md); it has the exact commands and the rules the
checks enforce.

## Pick something to work on

- Issues labeled [`good first issue`](https://github.com/wippyai/bee/labels/good%20first%20issue)
  are small and self-contained.
- Issues labeled [`agent-ready`](https://github.com/wippyai/bee/labels/agent-ready)
  name the files to read, the change to make and the command that must pass.
  They are written so a coding agent can finish them with a person reviewing.
- For anything larger, open an issue or start a
  [discussion](https://github.com/orgs/wippyai/discussions) first so we can
  agree on the approach before you write code.
- Support for another agent CLI usually belongs in a driver under `drivers/`.

Comment on the issue to say you are taking it.

## Set up

Follow [Build](README.md#build) in the README. In short, on Linux or macOS with
Git, Make, Go, a C compiler and Python 3.10 or newer:

```sh
python3 -m venv .wippy/venv
. .wippy/venv/bin/activate
python3 -m pip install -r tests/requirements.txt
make tools
.wippy/bin/wippy install
```

## Test

```sh
make lint
make test-drivers
make check SHARDS=8   # Linux, with Docker
```

The full gate runs on Linux. On macOS, run `make lint` and `make test-drivers`
and let CI run the rest. See [Test](README.md#test) for details.

## Pull requests

1. Branch from `main` and keep the change focused.
2. Add or update Lua suites in `tests/lua/` for changed behavior.
3. Use a [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/)
   title such as `fix(bee): ...` or `fix(drivers): ...`.
4. Fill in the pull request template, including the commands you ran.
5. CI must pass. A maintainer reviews and merges.

Contributions are accepted under the [MIT License](LICENSE) and the
[Developer Certificate of Origin 1.1](https://github.com/wippyai/.github/blob/main/DCO.md). There is no CLA. Sign off
every commit with `git commit -s`, which adds a `Signed-off-by` trailer with
your name and email; the DCO check fails a pull request with an unsigned commit.
To sign off commits already on your branch, run `git rebase --signoff main`.

## Response times

[PENDING JD/JOHN] Maintainers aim to reply to issues within 24 hours and review
PRs within 48 hours.

## Security

Do not report vulnerabilities in public issues. See [SECURITY.md](SECURITY.md).

## Conduct

This project follows the
[Wippy code of conduct](https://github.com/wippyai/.github/blob/main/.github/CODE_OF_CONDUCT.md).
