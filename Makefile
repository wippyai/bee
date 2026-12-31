# Bee build protocol. Every step is pinned by wippy.build.json (runtime module
# and version) and BUILDER_VERSION. Release CI uses the checked adapter below.
#
#   make tools     install wippy-builder and build the matching wippy toolchain
#   make check     lint, fixture lint, boot checks and the sharded Lua suites
#   make test-tools  vet and test the Go repository tooling in tools/
#   make lint      lint application and fixture source with that toolchain
#   make test      run the Lua suites in tests/ against the application source,
#                  then the drivers module suites
#   make test-drivers  lint and run the bee/drivers module suites in drivers/test
#   make drivers-release  publish drivers/ at the version drivers/wippy.yaml names
#                  and pin wippy.lock and wippy.build.json to the published digest
#   make e2e-self  vet and test the end-to-end harness in e2e/, without a binary
#   make e2e BEE=<binary>  drive that binary through its screen: the journeys of
#                  e2e/journeys, with frames under e2e/.runs
#   make e2e-hub BEE=<binary>  the journeys that reach the Wippy Hub
#   make e2e-upgrade BEE=<binary> BEE_OLD=<previous release>  state of the old
#                  release is refused with its remedy; with BEE_PREV=<previous
#                  release of the same state format> its state also carries on
#   make e2e-docker BEE=<binary>  agents in containers; needs a Docker daemon
#                  holding the base image of the product's coding recipe
#   make e2e-live BEE=<binary> BEE_E2E_LIVE=<config>  the goal journey with the
#                  real agy and its subscription login; spends model turns
#   make build     pack the application, build dist/bee
#   make install   install dist/bee as ~/.local/bin/bee (previous kept as bee.prev)
#   make runtime-pin RUNTIME_VERSION=<commit>  pin the release build to one runtime commit
#   make native-pin NATIVE_VERSION=<commit>    pin the release build's native module to one pushed Bee commit
#
# RUNTIME_SOURCE=<path to a local runtime checkout> builds against that
# checkout's HEAD for unreleased runtime branches, and against this
# repository's HEAD for the native host: the build reads a local manifest
# pinned to those commits, and Go fetches both modules from the local
# checkouts through git URL rewrites scoped to the build's processes.

BUILDER_VERSION ?= 0c58e22a3f242b183298872e770e406d111d3242
SHELL := /bin/bash
.SHELLFLAGS := -eo pipefail -c
VERSION ?= 0.2.0-dev
BIN := .wippy/bin
BUILDER := $(BIN)/wippy-builder
WIPPY := $(BIN)/wippy
# beetool is the repository tooling of tools/, built for the host whatever
# target GOOS and GOARCH select.
BEETOOL := .wippy/build/beetool
BEETOOL_BUILD := cd tools && GOWORK=off GOOS= GOARCH= CGO_ENABLED=0 go build -o ../$(BEETOOL) ./cmd/beetool
# beetest runs the Lua suites and boot checks; it reads SQLite, so it needs cgo.
BEETEST := .wippy/build/beetest
BEETOOL_SOURCES := tools/go.mod tools/go.sum $(shell find tools/cmd tools/internal -type f)
INSTALL_DIR ?= $(HOME)/.local/bin

MANIFEST := wippy.build.json

export GOWORK := off
export GOTOOLCHAIN := go$(shell sed -n 's/^ *"go": *"\([^"]*\)".*/\1/p' wippy.build.json)
export TMPDIR := $(abspath .wippy/tmp)
$(shell mkdir -p .wippy/tmp)

ifdef RUNTIME_SOURCE
MANIFEST := wippy.build.local.json
export GONOSUMDB := github.com/wippyai/runtime,github.com/wippyai/bee
export GOPRIVATE := github.com/wippyai/runtime,github.com/wippyai/bee
export GIT_CONFIG_COUNT := 2
export GIT_CONFIG_KEY_0 := url.file://$(abspath $(RUNTIME_SOURCE)).insteadOf
export GIT_CONFIG_VALUE_0 := https://github.com/wippyai/runtime
export GIT_CONFIG_KEY_1 := url.file://$(abspath .).insteadOf
export GIT_CONFIG_VALUE_1 := https://github.com/wippyai/bee
ifneq ($(shell ($(BEETOOL_BUILD)) && $(BEETOOL) local-manifest $(RUNTIME_SOURCE) . && echo pinned),pinned)
$(error the local build manifest for RUNTIME_SOURCE=$(RUNTIME_SOURCE) could not be written)
endif
endif

CACHE_ROOT := $(if $(XDG_CACHE_HOME),$(XDG_CACHE_HOME),$(HOME)/.cache)
LUA_CACHE ?= $(CACHE_ROOT)/bee-lua/$(shell ($(BEETOOL_BUILD)) && $(BEETOOL) toolchain --manifest $(MANIFEST) --builder $(BUILDER_VERSION) --key)
RELEASE_LUA_CACHE ?= $(abspath .wippy/release-lua-cache)
LINT_FLAGS := --memory-limit 1G --set lua.cache.dir=$(LUA_CACHE) --set lua.cache.max_bytes=4294967296

.PHONY: tools tools-key builder-version \
	compose binary-identity locked-packs build release-pack release-prepare release-compile install \
	runtime-pin native-pin drivers-release hub-publish \
	lint hygiene agent-corpus-local agent-corpus-check fixture-install fixture-lint \
	check test test-shard test-prepare test-tools test-native test-drivers boot-check budgets \
	e2e e2e-hub e2e-upgrade e2e-docker e2e-live e2e-live-stub e2e-self \
	ci-tools ci-tools-outputs ci-profile ci-assemble ci-import ci-lint ci-stamp ci-require ci-warm ci-plan ci-gate \
	release-package release-rosetta release-verify release-publish

# --- tools ---

tools: $(BEETOOL)
	$(BEETOOL) toolchain --manifest $(MANIFEST) --builder $(BUILDER_VERSION) --bin $(BIN)

$(BEETOOL): $(BEETOOL_SOURCES)
	@$(BEETOOL_BUILD)

$(BEETEST): $(BEETOOL_SOURCES)
	@cd tools && GOWORK=off GOOS= GOARCH= CGO_ENABLED=1 go build -o ../$@ ./cmd/beetest

tools-key: $(BEETOOL)
	@$(BEETOOL) toolchain --manifest $(MANIFEST) --builder $(BUILDER_VERSION) --key

builder-version:
	@printf '%s\n' '$(BUILDER_VERSION)'

$(BUILDER) $(WIPPY): | tools

# --- build ---

# beetool compose writes the copy of src the suites load; it never
# changes src or a pack. Test-only seams come from the bee.process:seams
# requirement, which tests/lua binds to bee.tests.support:seam.
compose: binary-identity $(BEETOOL)
	$(BEETOOL) compose

binary-identity: tools $(BEETOOL)
	$(BEETOOL) binary-identity --manifest $(MANIFEST) --toolchain $(WIPPY) --version $(VERSION) $(if $(REVISION),--revision $(REVISION))

# The application's locked module packs. A vendor directory that matches
# wippy.lock makes this a no-op.
locked-packs: tools
	@awk '$$2 == "name:" { name = $$3 } $$1 == "version:" { version = $$2 } $$1 == "hash:" { print $$2 "  .wippy/vendor/" name "-" version ".wapp" }' wippy.lock \
		| shasum -a 256 -c --status 2>/dev/null || $(WIPPY) install

# The builder records pack checksums in the manifest it packs, and resolves pack
# paths and wippy.lock beside it, so it packs a copy of the pinned manifest.
PACKED_MANIFEST = $(MANIFEST:.json=.packed.json)

define PACK_APPLICATION
cp $(MANIFEST) $(PACKED_MANIFEST)
$(BUILDER) pack $(PACKED_MANIFEST) --toolchain $(WIPPY) --version $(VERSION)
endef

build: lint
	+$(MAKE) release-prepare release-compile VERSION=$(VERSION)

# Release pack and ordinary builder entrypoints.
release-pack: locked-packs binary-identity
	$(PACK_APPLICATION)

install: build
	@if [ -e $(INSTALL_DIR)/bee ]; then cp $(INSTALL_DIR)/bee $(INSTALL_DIR)/bee.prev; fi
	install -m 755 dist/bee $(INSTALL_DIR)/bee

# One preparation path supplies CI consumers and the version-stamped release.
release-prepare: tools $(BEETOOL)
	LUA_CACHE=$(LUA_CACHE) RELEASE_LUA_CACHE=$(RELEASE_LUA_CACHE) VERSION=$(VERSION) MANIFEST=$(MANIFEST) $(BEETOOL) prepare

release-compile: ci-tools $(BEETOOL)
	BEE_RELEASE_SOURCE=$(abspath .wippy/release-module) .wippy/bin/bee-release-builder build $(PACKED_MANIFEST) -o dist/bee
	GOOS=$(if $(GOOS),$(GOOS),$(shell go env GOHOSTOS)) GOARCH=$(if $(GOARCH),$(GOARCH),$(shell go env GOHOSTARCH)) $(BEETOOL) verify-target dist/bee

TARGET ?= linux/amd64

ci-tools: tools $(BEETOOL)
	$(BEETOOL) release-builder

# --- pins and publish ---

# runtime-pin moves the release build to one runtime commit: the manifest's
# runtime version and the native module's runtime requirement together.
runtime-pin: $(BEETOOL)
	@test -n "$(RUNTIME_VERSION)" || { echo "set RUNTIME_VERSION=<runtime commit>"; exit 2; }
	$(BEETOOL) runtime-pin $(RUNTIME_VERSION)
	cd native && GOFLAGS=-mod=mod go get github.com/wippyai/runtime@$(RUNTIME_VERSION) && go mod tidy
	cd tools && GOFLAGS=-mod=mod go get github.com/wippyai/runtime@$(RUNTIME_VERSION) github.com/wippyai/go-lua@$$(cd ../native && go list -m -f '{{.Version}}' github.com/wippyai/go-lua) && go mod tidy

# native-pin moves the release build's native module to one pushed Bee commit
# that holds the native packages the manifest names.
native-pin: $(BEETOOL)
	@test -n "$(NATIVE_VERSION)" || { echo "set NATIVE_VERSION=<pushed bee commit>"; exit 2; }
	$(BEETOOL) native-pin $(NATIVE_VERSION)

hub-publish: $(BEETOOL)
	$(BEETOOL) hub-publish --version "$(VERSION)" --wippy "$(abspath $(WIPPY))"

# drivers-release publishes drivers/ at the version drivers/wippy.yaml names
# and pins wippy.lock and wippy.build.json to the published digest.
drivers-release: tools
	set -eo pipefail; version=$$(sed -n 's/^version: //p' drivers/wippy.yaml); \
	digest=$$(cd drivers && TMPDIR=$(abspath .wippy) $(abspath $(WIPPY)) publish --version $$version 2>&1 | tee /dev/stderr | sed -n 's/.*Digest: sha256://p'); \
	test -n "$$digest"; \
	sed -i -E "/- name: bee\/drivers/{n;s/version: .*/version: $$version/;n;s/hash: .*/hash: $$digest/}" wippy.lock; \
	jq --indent 2 --arg v "$$version" --arg d "$$digest" '(.application.packs[] | select(.module == "bee/drivers")) |= (.version = $$v | .path = ".wippy/vendor/bee/drivers-\($$v).wapp" | .sha256 = $$d)' wippy.build.json > wippy.build.json.next; \
	mv wippy.build.json.next wippy.build.json

# --- lint ---

agent-corpus-local: $(BEETOOL)
	$(BEETOOL) corpus

agent-corpus-check: $(BEETOOL)
	$(BEETOOL) corpus --check

fixture-install: compose $(BEETOOL)
	$(BEETOOL) locked --cwd tests exclusive tests/.wippy/composition.lock $(abspath $(WIPPY)) install

fixture-lint: fixture-install $(BEETOOL)
	$(BEETOOL) locked --cwd tests shared tests/.wippy/composition.lock $(abspath $(WIPPY)) lint $(LINT_FLAGS)

hygiene: $(BEETOOL)
	$(BEETOOL) hygiene

lint: hygiene locked-packs binary-identity fixture-lint $(BEETOOL)
	$(BEETOOL) corpus --check
	$(WIPPY) lint $(LINT_FLAGS)

# --- tests ---

# The tests workspace loads bee/bee from the composed copy of src through its
# workspace replacement, so suites never ship in the application pack. Each
# shard starts from its own copied workspace, fixture executables, node and
# suite databases, HOME, XDG directories, temporary directory and gateway
# port. Only immutable installed vendor packs are shared. A clean
# environment: the harness and placement suites resolve the fixture
# executables in tests/fixtures/harness/bin by name and never reach the
# person's home, PATH or provider credentials. Provider variables a developer
# shell carries are set to fixture values the drivers must not read. Gateway,
# activation and inbox forwarding drains are disabled by their seam points:
# the store suites queue, reserve, claim and drain that work themselves.
# TESTS keeps the native runner's substring filters. SHARDS defaults to four
# or fewer on small machines; each process receives its share of Go CPUs.
# beetest run --measure regenerates the balancing map from native runner logs.
# Copied metadata uses measured entry costs within existing deadline ceilings:
# twice the entry's 95th-percentile cost plus 5s, or for an entry declaring
# `latency: external` (Docker, real CLIs) the top of at least ten samples of its
# own distribution. Entries with too few samples keep their declared ceiling
# (30s by default); each shard shares one measured suite_timeout among entries
# in the same named suite. make budgets RUNS=n measures n runs under declared
# ceilings and appends each passing shard's costs to tests/runner/data/budgets.json.
TEST_FIXTURES := $(abspath tests/fixtures)
TESTS ?=

$(TEST_FIXTURES)/harness/bin/gateway-client: $(TEST_FIXTURES)/harness/gateway_client.go
	go build -o $@ $<

SHARDS ?= $(shell n=$$(($$(nproc) / 4)); echo $$((n < 1 ? 1 : n > 4 ? 4 : n)))
TEST_CACHE_MODE ?= readwrite

boot-check: test-prepare $(BEETEST)
	$(BEETEST) boot-lifecycle $(abspath $(WIPPY))
	$(BEETEST) boot $(abspath $(WIPPY)) $(LUA_CACHE) $(TEST_CACHE_MODE)

test-prepare: $(if $(CI_TESTS),fixture-install,fixture-lint test-tools) $(TEST_FIXTURES)/harness/bin/gateway-client

test: boot-check test-drivers test-native $(BEETEST)
	$(BEETEST) run --wippy $(abspath $(WIPPY)) --lua-cache $(LUA_CACHE) --lua-cache-mode $(TEST_CACHE_MODE) --shards $(SHARDS) --tests $(TESTS)

RUNS ?= 5
budgets: boot-check $(BEETEST)
	for run in $$(seq $(RUNS)); do $(BEETEST) run --wippy $(abspath $(WIPPY)) --lua-cache $(LUA_CACHE) --lua-cache-mode $(TEST_CACHE_MODE) --shards $(SHARDS) --ceilings --record-budgets --tests $(TESTS) || exit 1; done

check:
	+$(MAKE) --no-print-directory -j1 lint fixture-lint boot-check test TESTS=

# The bee/drivers module's suites run in its standalone harness, drivers/test,
# against drivers/src alone. Its lock pins the harness dependencies. The runner
# starts from a clean environment and empty harness value storages; provider
# variables carry fixture values the drivers must not read. It fails when the
# harness finds no cases.
DRIVERS_TEST := $(abspath drivers/test)
DRIVERS_STATE := $(DRIVERS_TEST)/.wippy

# test-tools runs the Go tests of the repository tooling.
test-tools: $(BEETOOL)
	cd tools && go vet ./... && go test -count=1 ./...

# test-native runs the Go tests of the native host, including the idle-timer guard.
test-native:
	cd native && go test ./...

test-drivers: tools
	cd $(DRIVERS_TEST) && $(abspath $(WIPPY)) install
	cd $(DRIVERS_TEST) && $(abspath $(WIPPY)) lint --memory-limit 1G
	rm -rf $(DRIVERS_STATE)/home $(DRIVERS_STATE)/shell $(DRIVERS_STATE)/tmp $(DRIVERS_STATE)/host-environment.env $(DRIVERS_STATE)/entered-values.env
	mkdir -p $(DRIVERS_STATE)/home $(DRIVERS_STATE)/tmp
	cd $(DRIVERS_TEST) && env -i PATH=/usr/bin:/bin LANG=C.UTF-8 NO_COLOR= HOME=$(DRIVERS_STATE)/home \
		TMPDIR=$(DRIVERS_STATE)/tmp ANTHROPIC_API_KEY=fixture-shell-value-not-a-key \
		CLAUDE_CONFIG_DIR=$(DRIVERS_STATE)/shell/claude CODEX_HOME=$(DRIVERS_STATE)/shell/codex \
		$(abspath $(WIPPY)) test --memory-limit 1G | tee $(DRIVERS_STATE)/test.log
	! grep -q "No tests found" $(DRIVERS_STATE)/test.log

test-shard: test-prepare $(BEETEST)
	@test -n "$(SHARD)" || { echo "set SHARD=<1-based shard>"; exit 2; }
	$(BEETEST) run --wippy $(abspath $(WIPPY)) --lua-cache $(LUA_CACHE) --lua-cache-mode $(TEST_CACHE_MODE) --shards $(SHARDS) --shard $(SHARD) --tests $(TESTS)

# --- e2e ---

# The end-to-end harness is its own Go module. Its journeys run the given
# binary in isolated run directories with stub agent CLIs and need git, sqlite3
# and unprivileged user namespaces on the host.
e2e-self:
	cd e2e && for tags in hub upgrade upgrade,previous docker live; do go vet -tags $$tags ./... || exit 1; done && env -u BEE go test -count=1 ./...

e2e:
	@test -n "$(BEE)" || { echo "set BEE=<bee binary>"; exit 2; }
	cd e2e && BEE=$(abspath $(BEE)) go test -count=1 -v -timeout 30m ./journeys

# The Hub journeys install from the public Wippy Hub and need the network.
e2e-hub:
	@test -n "$(BEE)" || { echo "set BEE=<bee binary>"; exit 2; }
	cd e2e && BEE=$(abspath $(BEE)) go test -tags hub -count=1 -v -run '^TestHub' ./journeys

# BEE_OLD is the binary of a release whose state format the binary under test
# refuses. BEE_PREV, when set, is the previous release of the same format, whose
# state the binary under test carries on with.
e2e-upgrade:
	@test -n "$(BEE)" -a -n "$(BEE_OLD)" || { echo "set BEE=<bee binary> BEE_OLD=<older format release binary> [BEE_PREV=<same format release binary>]"; exit 2; }
	cd e2e && BEE=$(abspath $(BEE)) BEE_OLD=$(abspath $(BEE_OLD)) BEE_PREV=$(abspath $(BEE_PREV)) go test -tags 'upgrade$(if $(BEE_PREV), previous)' -count=1 -v -run '^TestUpgrade' ./journeys

# Needs a Docker daemon the person may use, the coding recipe's base image on
# the host and the bee-coding network or permission to create it. It removes the
# containers, images and volumes it creates. The daemon binds host paths, so
# frames show the run's paths with the home folder redacted.
e2e-docker:
	@test -n "$(BEE)" || { echo "set BEE=<bee binary>"; exit 2; }
	cd e2e && BEE=$(abspath $(BEE)) BEE_E2E_DOCKER=daemon go test -tags docker -count=1 -v -run '^TestDocker(Agent|RefusedImage)$$' ./journeys
	cd e2e && BEE=$(abspath $(BEE)) BEE_E2E_DOCKER=unreachable go test -tags docker -count=1 -v -run '^TestDockerUnreachable$$' ./journeys

# The live journey with the harness's agy stub standing in for agy and its
# model: it finds faults of the journey without spending turns.
e2e-live-stub:
	@test -n "$(BEE)" || { echo "set BEE=<bee binary>"; exit 2; }
	cd e2e && BEE=$(abspath $(BEE)) BEE_E2E_LIVE_STUB=1 go test -tags live -count=1 -v -run '^TestLive' ./journeys

# BEE_E2E_LIVE names a file outside the repository with agy, account, model
# (gemini-helium-high) and turn_budget.
e2e-live:
	@test -n "$(BEE)" -a -n "$(BEE_E2E_LIVE)" || { echo "set BEE=<bee binary> BEE_E2E_LIVE=<config>"; exit 2; }
	cd e2e && BEE=$(abspath $(BEE)) BEE_E2E_LIVE=$(abspath $(BEE_E2E_LIVE)) go test -tags live -count=1 -v -timeout 45m -run '^TestLive' ./journeys

# --- CI ---

ci-tools-outputs: $(BEETOOL)
	@$(BEETOOL) ci tools-outputs --target $(TARGET)

ci-profile: tools $(BEETOOL)
	LUA_CACHE=$(LUA_CACHE) RELEASE_LUA_CACHE=$(RELEASE_LUA_CACHE) VERSION=$(VERSION) MANIFEST=$(MANIFEST) $(BEETOOL) prepare --profile $(PROFILE) --revision prepared

ci-assemble: tools $(BEETOOL)
	$(BEETOOL) ci record-inputs
	LUA_CACHE=$(LUA_CACHE) $(BEETOOL) ci merge-profiles
	LUA_CACHE=$(LUA_CACHE) RELEASE_LUA_CACHE=$(LUA_CACHE) VERSION=$(VERSION) MANIFEST=$(MANIFEST) $(BEETOOL) prepare --assemble --revision prepared
	LUA_CACHE=$(LUA_CACHE) $(BEETOOL) ci export

ci-import: $(BEETOOL)
	$(BEETOOL) ci import

ci-lint: hygiene agent-corpus-check test-tools

ci-stamp: $(BEETOOL)
	$(BEETOOL) release-version $(VERSION)
	+$(MAKE) release-prepare RELEASE_LUA_CACHE=$(LUA_CACHE) VERSION=$(VERSION)
	LUA_CACHE=$(LUA_CACHE) $(BEETOOL) ci export

ci-require: $(BEETOOL)
	$(BEETOOL) ci require-ci

ci-warm: $(BEETOOL)
	$(BEETOOL) ci warm --target $(TARGET)

ci-plan: $(BEETOOL)
	$(BEETOOL) ci plan-warm

ci-gate: $(BEETOOL)
	$(BEETOOL) ci gate

# --- release ---

release-rosetta: $(BEETOOL)
	$(BEETOOL) ci rosetta

release-verify: $(BEETOOL)
	$(BEETOOL) ci verify-release

release-publish: $(BEETOOL)
	$(BEETOOL) ci publish --version $(VERSION)

release-package: $(BEETOOL)
	$(BEETOOL) ci package --target $(TARGET) --version $(VERSION)
