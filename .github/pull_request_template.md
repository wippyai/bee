## What changed

<!-- What this PR does and why. Link the issue: Closes #123 -->

## How it was tested

<!-- List the commands you ran and their results, for example `make lint`,
`make test-drivers`, `make test TESTS=<substring>`. Name any check you could
not run (for example Linux-only or Docker suites) and why. -->

## Checklist

- [ ] The PR title follows Conventional Commits, for example `fix(bee): ...` or `fix(drivers): ...`
- [ ] Lua suites cover the changed behavior
- [ ] `make lint` passes, including `make hygiene`
- [ ] `make agent-corpus-local` was run if `src/corpus` changed
- [ ] No pins (`wippy.build.json`, `wippy.lock`) or generated files changed unless intended
- [ ] I reviewed every line of this change, including code written by an AI agent
- [ ] Every commit is signed off (`git commit -s`) under the [DCO 1.1](https://github.com/wippyai/.github/blob/main/DCO.md), and I license this contribution under the MIT License
