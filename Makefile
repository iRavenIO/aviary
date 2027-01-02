GO ?= /opt/homebrew/bin/go
export GOTOOLCHAIN = local
export CGO_ENABLED = 0

GO_MODULES := gateway guest/linux imagebuilder helpers/av-diff
# Modules that others fetch. They stand outside go.work and are built with GOWORK=off and the Go
# version of their own go.mod, so that a newer one there changes nothing in the modules above.
GO_ALONE := go/record go/recordsqlite go/policy go/link go/line go/files go/run go/core go/kinds go/operator go/keeper go/client go/defaults go/events go/agentdef go/together
SWIFT_DIRS := shared daemon apps cli tools tests

# Versions. A release is a commit with a tag N.N.N: the version is that number. Any other commit gets
# the number in project.yml, the next release. The build number is the commit count, eight digits.
# Both can be given on the command line.
VERSION ?= $(or $(shell git describe --tags --exact-match --match '[0-9]*.[0-9]*.[0-9]*' HEAD 2>/dev/null),$(shell sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' project.yml))
# Builds made before this repository began had numbers below 2000.
BUILD_NUMBER ?= $(shell printf '%08d' $$((2000 + $$(git rev-list --count HEAD 2>/dev/null || echo 0))))
# The version stamped into the guest (it reports it in hello, which is only logged).
# It stays fixed: the base image's key holds the guest binary's digest, so a new stamp in each
# release would make every base image out of date. Change it only with the guest's protocol.
APP_VERSION := 0.0.0

XCODEBUILD := xcodebuild -project Aviary.xcodeproj -scheme Aviary -configuration Debug \
	-derivedDataPath .build/xcode CODE_SIGN_IDENTITY=- \
	-skipPackagePluginValidation MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$(BUILD_NUMBER)

.PHONY: geo-data envtest test-api test-build-files build build-go build-swift test test-go test-swift test-integration integration-build lint lint-swift lint-go lint-readmes lint-agent-names lint-design-values schemas schemas-write vectors vectors-write package bootstrap app test-xcode m0-gate check-release-network m1-gate m1-fuzz m1-integration m2-gate m2-integration m6-gate m2b-gate m2b-integration m3-gate m3-integration m4-gate m4-integration cli-reference cli-reference-check

build: build-go build-swift app

test: test-go test-build-files test-swift test-xcode

# The empty -tags= wins over a tag in GOFLAGS (the environment or `go env -w`), so a shipped program
# is never another build of itself.
build-go:
	mkdir -p .build/go/check
	@set -e; for m in $(GO_MODULES); do \
		echo "go build $$m"; (cd $$m && $(GO) build -trimpath -o $(CURDIR)/.build/go/check/ ./...); \
	done
	@set -e; for m in $(GO_ALONE); do \
		echo "go build $$m"; \
		if [ -d $$m/cmd ]; then out="-o $(CURDIR)/.build/go/ ./cmd/..."; else out=./...; fi; \
		(cd $$m && GOWORK=off $(GO) build -trimpath -tags= $$out); \
	done
	cd guest/linux && GOOS=linux GOARCH=arm64 $(GO) build -trimpath -tags= \
		-ldflags "-X main.version=$(APP_VERSION)" -o ../../.build/go/ ./cmd/...
	cd guest/linux && GOOS=linux GOARCH=arm64 $(GO) build -trimpath -tags aviary_health \
		-ldflags "-X main.version=$(APP_VERSION)" -o ../../.build/go/aviary-guest-health ./cmd/aviary-guest
	cd gateway && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -tags= -o ../.build/go/ ./cmd/...
	cd imagebuilder && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -tags= -o ../.build/go/ ./cmd/...
	cd go/client && GOWORK=off GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -tags= -o ../../.build/go/ ./cmd/av-remote
	cd helpers/av-diff && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -tags= -o ../../.build/go/ ./cmd/...

# The build files of the cluster's images and the chart's own repository. Nothing is built.
test-build-files:
	python3 -I images/test_check.py
	python3 -I images/test_build.py
	python3 -I images/check.py --dockerfile images/services.Dockerfile
	python3 -I images/check.py --modules images/base.Dockerfile
	python3 -I scripts/test_chart_release.py
	python3 -I scripts/test_update_pins.py

# The kinds, the rules and the rights of the chart against a real API server on this Mac, without a kubelet.
ENVTEST ?= $(HOME)/Library/Caches/aviary-m1/downloads/envtest/1.37.0-darwin-arm64

envtest:
	scripts/fetch-envtest.sh

test-api:
	@if [ -x "$(ENVTEST)/kube-apiserver" ] && [ -x "$(ENVTEST)/etcd" ]; then \
		cd go/operator && GOWORK=off KUBEBUILDER_ASSETS="$(ENVTEST)" go test -count=1 -tags envtest ./apitest ./runs && \
		cd ../together && GOWORK=off KUBEBUILDER_ASSETS="$(ENVTEST)" go test -count=1 -tags envtest -run OnAnAPIServer .; \
	else echo "test-api: SKIPPED, no kube-apiserver and etcd in $(ENVTEST). Run 'make envtest' (about 51 MB)."; fi

test-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "go test $$m"; (cd $$m && $(GO) test ./...); \
	done
	@# -count=1: their vectors lie outside the module, so a cached answer would miss a change there.
	@set -e; for m in $(GO_ALONE); do \
		echo "go test $$m"; (cd $$m && GOWORK=off $(GO) test -count=1 ./...); \
	done
	@# What the product links, asked again each time: no cached answer and no tag from GOFLAGS.
	@# Left out when GO_MODULES does not name gateway, as in a job that runs on Linux.
	$(if $(filter gateway,$(GO_MODULES)),cd gateway && $(GO) test -count=1 -tags= ./cmd/av-injector)

build-swift:
	swift build

test-swift:
	swift test

lint: lint-swift lint-go lint-readmes lint-agent-names lint-design-values cli-reference-check

lint-swift:
	swift format lint --strict --recursive $(SWIFT_DIRS) Package.swift

# Every directory has a README.md, and every relative link in one resolves.
lint-readmes:
	python3 -I scripts/check-readmes.py --self-test
	python3 -I scripts/check-readmes.py

# Names of agents and model providers outside the places that may have them.
lint-agent-names:
	python3 -I scripts/check-agent-names.py --self-test
	python3 -I scripts/check-agent-names.py

# Raw colours, fonts and radii outside the token table, and values of the look before the iRaven design.
lint-design-values:
	python3 -I scripts/check-design-values.py --self-test
	python3 -I scripts/check-design-values.py

# golangci-lint reads code of the Go version of go.mod, not of a newer installed Go.
LINT_GOTOOLCHAIN ?= go$(shell sed -n 's/^go //p' gateway/go.mod)

lint-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "golangci-lint $$m"; (cd $$m && GOTOOLCHAIN=$(LINT_GOTOOLCHAIN) golangci-lint run); \
	done
	@# These tests run on a real Linux only (guest/linux/internal/pod/podroot), so nothing else here compiles them.
	@set -e; for a in arm64 amd64; do \
		echo "go vet guest/linux for linux/$$a"; \
		(cd guest/linux && CGO_ENABLED=0 GOOS=linux GOARCH=$$a go vet -tags podroot ./...); \
	done
	@# golangci-lint 2.13 cannot read the packages of Go 1.27, which go/record needs for ML-DSA. Until a
	@# newer one is installed, go vet and gofmt stand in for it.
	@set -e; for m in $(GO_ALONE); do \
		echo "go vet and gofmt $$m"; (cd $$m && GOWORK=off $(GO) vet ./...); \
		bad=$$(gofmt -l $$m); test -z "$$bad" || { echo "gofmt: $$bad" >&2; exit 1; }; \
	done

# The CLI reference: `aviary reference` walks the command tree and prints every
# command's help. `cli-reference` writes it to docs/cli-reference.md; `cli-reference-check`
# fails when that file is not what the command prints.
CLI_REFERENCE := docs/cli-reference.md
CLI_REFERENCE_SCRATCH := .build/cli-reference/cli-reference.md

cli-reference:
	swift build --product aviary
	@mkdir -p $(dir $(CLI_REFERENCE_SCRATCH))
	"$$(swift build --show-bin-path)/aviary" reference > $(CLI_REFERENCE_SCRATCH)
	cp $(CLI_REFERENCE_SCRATCH) $(CLI_REFERENCE)

cli-reference-check:
	swift build --product aviary
	@mkdir -p $(dir $(CLI_REFERENCE_SCRATCH))
	"$$(swift build --show-bin-path)/aviary" reference > $(CLI_REFERENCE_SCRATCH)
	@diff -u $(CLI_REFERENCE) $(CLI_REFERENCE_SCRATCH) || { \
		echo "cli-reference: $(CLI_REFERENCE) is out of date; run make cli-reference" >&2; exit 1; }
	@echo "cli-reference: $(CLI_REFERENCE) is up to date"

# VM scenarios. `make test` never boots a VM. The runner needs the virtualization
# entitlement, so it is signed ad hoc with the daemon's entitlements.
# The runner starts the Go helpers from .build/go, so they are rebuilt first: a helper left
# from before a pin change fails the build it serves.
integration-build: build-go
	cd gateway && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -tags aviary_standin \
		-o ../.build/go/av-injector-standin ./cmd/av-injector
	swift build --product aviary-integration
	codesign --force --sign - --entitlements packaging/aviaryd.entitlements \
		"$$(swift build --show-bin-path)/aviary-integration"

test-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "test-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	"$$(swift build --show-bin-path)/aviary-integration" $(SCENARIO)

# Configuration types and schema checks generated from schemas/ by tools/schemagen. `schemas` generates
# into scratch files under .build/schemagen and fails when a checked-in file differs; `schemas-write`
# overwrites the checked-in files. The generated files are linted like any other Swift file.
SCHEMA_TYPES := shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift
SCHEMA_CHECKS := daemon/aviaryd/Config/Generated/SchemaChecks.swift
SCHEMA_GO := go/agentdef/definition_gen.go
SCHEMA_SCRATCH := .build/schemagen
SCHEMA_DIR ?= schemas

schemas:
	swift build --product aviary-schemagen
	"$$(swift build --show-bin-path)/aviary-schemagen" --schemas $(SCHEMA_DIR) \
		--types-out $(SCHEMA_SCRATCH)/ConfigTypes.swift \
		--checks-out $(SCHEMA_SCRATCH)/SchemaChecks.swift \
		--go-out $(SCHEMA_SCRATCH)/definition_gen.go
	@status=0; \
	if ! diff -u $(SCHEMA_TYPES) $(SCHEMA_SCRATCH)/ConfigTypes.swift; then \
		echo "schemas: $(SCHEMA_TYPES) is not what schemas/ generates; run make schemas-write" >&2; \
		status=1; \
	fi; \
	if ! diff -u $(SCHEMA_CHECKS) $(SCHEMA_SCRATCH)/SchemaChecks.swift; then \
		echo "schemas: $(SCHEMA_CHECKS) is not what schemas/ generates; run make schemas-write" >&2; \
		status=1; \
	fi; \
	if ! diff -u $(SCHEMA_GO) $(SCHEMA_SCRATCH)/definition_gen.go; then \
		echo "schemas: $(SCHEMA_GO) is not what schemas/ generates; run make schemas-write" >&2; \
		status=1; \
	fi; \
	exit $$status
	@echo "schemas: the generated types and checks are up to date"

schemas-write:
	swift build --product aviary-schemagen
	"$$(swift build --show-bin-path)/aviary-schemagen" --schemas $(SCHEMA_DIR) \
		--types-out $(SCHEMA_TYPES) --checks-out $(SCHEMA_CHECKS) \
		--go-out $(SCHEMA_GO)

# The vectors of the log (docs/record-contract.md, section 16), written by the Swift code for every
# language that reads or writes a log. `vectors` runs all of them in Swift and in Go
# (scripts/check-vectors.sh). It fails when the code of either language and a checked-in file differ;
# Swift leaves the new file in .build/record-vectors. `vectors-write` writes the files again. The
# same tests are part of `make test-swift` and `make test-go`.
# The vectors of a policy (docs/policy-contract.md, section 8) go the same way, with
# .build/policy-vectors; `vectors-write` also writes the key table in that contract.
VECTOR_SUITE := '^AviaryCLITests\.RecordVectorTests/'
POLICY_VECTOR_SUITE := '^AviaryConfigTests\.PolicyVectorTests/'
# The files and arguments of each agent's start, with
# .build/agent-start.
AGENT_START_SUITE := '^AviaryRunsTests\.AgentStartGoldenTests/'

# The built-in values (shared/defaults, go/defaults) and the rows of the events (go/events).
START_PLAN_SUITE := '^AviaryRunsTests\.RunStartPlanVectorTests/'
# The files of root of an agent (go/agentdef).
AGENT_FILES_SUITE := '^AviaryRunsTests\.AgentFilesVectorTests/'
DEFAULTS_VECTOR_SUITE := '^AviaryConfigTests\.DefaultsVectorTests/'
EVENT_VECTOR_SUITE := '^AviaryGatewayTests\.EventVectorTests/'

vectors:
	scripts/check-vectors.sh

vectors-write:
	AVIARY_WRITE_VECTORS=1 swift test --filter $(VECTOR_SUITE)theCodeStillWritesTheVectors \
		--filter $(POLICY_VECTOR_SUITE)theCodeStillWritesTheVectors \
		--filter $(AGENT_START_SUITE)theCodeStillWritesTheVectors \
		--filter $(START_PLAN_SUITE)theCodeStillWritesTheVectors \
		--filter $(AGENT_FILES_SUITE) \
		--filter $(DEFAULTS_VECTOR_SUITE)the --filter $(EVENT_VECTOR_SUITE)
	cd go/record && AVIARY_WRITE_VECTORS=1 GOWORK=off $(GO) test -count=1 -run '^TestVectorsOfThisModule$$' .
	scripts/check-vectors.sh

package:
	@echo "there is no package target; a release is made with make release" >&2
	@exit 1

# A signed installer package of the app that `make app` built (scripts/make-package.sh).
# It does not build the app and does not notarize the package.
.PHONY: package-preview
package-preview:
	scripts/make-package.sh

.PHONY: dmg-preview
dmg-preview:
	scripts/make-dmg.sh

# A release. Every released build is signed and notarized.
# Run it on a clean main at a pushed tag N.N.N. It builds the app, makes Aviary-<version>.dmg,
# sends it to Apple's notary service, staples the ticket and prints its SHA-256.
.PHONY: update-pins check-pins
# The downloads of the base image (Ubuntu, Node.js, the agents, the browser): `update-pins`
# writes the newest versions with their checksums, `check-pins` only compares. Both need the network.
update-pins:
	python3 -I scripts/update-pins.py

check-pins:
	python3 -I scripts/update-pins.py --check

.PHONY: release
release:
	scripts/release.sh

bootstrap:
	@if [ -f project.yml ]; then xcodegen generate; else echo "no project.yml yet, nothing to generate"; fi

app: build-go
	xcodegen generate
	$(XCODEBUILD) build

# The city file of the Network tab's map (DB-IP City Lite, CC BY 4.0; about 89 MB). It is not in git.
# `make geo-data` downloads the pinned month, checks its SHA-256 and builds
# apps/Aviary/Resources/geocity.bin; `make app` and `make install-preview` then bundle it, because
# that folder is a source of the app target. Without the file the map shows countries.
# To use a newer month, change both values (see tools/geo/README.md).
GEO_MONTH := 2026-12
GEO_CITY_SHA256 := 2abbd3e236894e0ac2e4c618da9a9eb107409a9a672dc6cdb23537bb08882584
GEO_CITY_FILE := apps/Aviary/Resources/geocity.bin

geo-data:
	tools/geo/fetch.sh $(GEO_MONTH) $(GEO_CITY_SHA256) $(GEO_CITY_FILE)

# Installs the preview build as /Applications/Aviary.app. No sudo.
.PHONY: install-preview
install-preview: app
	scripts/install-preview.sh

test-xcode: build-go
	xcodegen generate
	$(XCODEBUILD) -destination platform=macOS test

# The first gate: lint, build, test (which includes test-xcode and so the render
# tests), schemas, then a check that the render tests wrote their PNGs. A person looks at the
# PNGs; this target only proves they are fresh and non-empty.
RENDER_DIR := .build/render
RENDER_NAMES := sidebar menubar dashboard-nobase dashboard-ready dashboard-unreachable review-list \
	runs-empty runs-list runs-pinned runs-selected images-nobase images-ready images-building settings \
	timeline-empty timeline-live network-live network-blocked \
	runs-trace-host runs-trace-context runs-trace-agent runs-detail-request runs-detail-tool runs-detail-response-stream runs-session-settings runs-session-settings-open runs-network-map runs-trace-selection runs-trace-gaps runs-memory-tab runs-changes-tab runs-changes-live runs-diff-numbers runs-file-history runs-terminal-tab runs-disk-use
RENDER_FILES := $(foreach n,$(RENDER_NAMES),$(n)-dark $(n)-light)

m0-gate:
	rm -f $(RENDER_DIR)/*.png
	$(MAKE) lint build test schemas
	@set -e; for f in $(RENDER_FILES); do \
		test -s $(RENDER_DIR)/$$f.png || { echo "m0-gate: $(RENDER_DIR)/$$f.png is missing or empty" >&2; exit 1; }; \
	done
	@echo "m0-gate: passed"

# Release network guard: no NAT or bridged attachment in any aviaryd build, and no
# development relay in the Release av-netstack.
check-release-network:
	tests/security/release-network.sh --self-test
	tests/security/release-network.sh

# The second gate. Everything the m0-gate runs, with the Go module proxy off (the
# modules are pinned and in the cache), then the release network guard, the integration runner
# build, its self-test and its one scenario that boots nothing, and fuzzing of each Go parser.
# It never boots a VM and never sets AVIARY_ALLOW_VM. The scenario writes under
# ~/Library/Caches/aviary-m1/; this target removes that folder, the projects folder beside it and
# .build/release-check afterwards, also when a step failed.
M1_CACHE := $(HOME)/Library/Caches/aviary-m1
M1_PROJECTS := $(HOME)/Library/Caches/aviary-m1-projects
FUZZTIME ?= 30s
# Each entry is module:package:target.
FUZZ_TARGETS := guest/linux:./internal/proto:FuzzFrame guest/linux:./internal/proto:FuzzControl guest/linux:./internal/proto:FuzzTerminal \
	imagebuilder:./internal/sums:FuzzSums imagebuilder:./internal/seed:FuzzReadISO \
	imagebuilder:./internal/verify:FuzzVerify imagebuilder:./internal/qcow:FuzzOpen \
	go/record:.:FuzzParse go/record:.:FuzzRoundTrip go/record:.:FuzzChain \
	go/record:.:FuzzExport go/record:.:FuzzSeal go/link:.:FuzzFrame go/link:.:FuzzPeer go/run:.:FuzzParseRequest go/link:.:FuzzMessage go/link:.:FuzzFiles \
	go/line:./sign:FuzzAsk go/policy:.:FuzzRead go/files:./archive:FuzzUnpack go/core:./crypt:FuzzReader

m1-gate:
	@status=0; \
	{ GOPROXY=off $(MAKE) m0-gate \
	&& GOPROXY=off $(MAKE) check-release-network \
	&& GOPROXY=off $(MAKE) integration-build \
	&& "$$(swift build --show-bin-path)/aviary-integration" --self-test \
	&& "$$(swift build --show-bin-path)/aviary-integration" config-validate \
	&& GOPROXY=off $(MAKE) m1-fuzz; } || status=$$?; \
	rm -rf "$(M1_CACHE)" "$(M1_PROJECTS)" .build/release-check; \
	if [ $$status -eq 0 ]; then echo "m1-gate: passed"; else echo "m1-gate: failed" >&2; fi; \
	exit $$status

# Go fuzzing runs one target at a time. Each Go parser gets FUZZTIME. Without the limit for making an
# input smaller, one long input takes the whole time.
m1-fuzz:
	@set -e; for t in $(FUZZ_TARGETS); do \
		mod=$${t%%:*}; rest=$${t#*:}; pkg=$${rest%%:*}; name=$${rest##*:}; \
		echo "fuzz $$mod $$pkg $$name $(FUZZTIME)"; \
		work=; for m in $(GO_ALONE); do if [ "$$m" = "$$mod" ]; then work=off; fi; done; \
		(cd $$mod && GOWORK=$$work $(GO) test -run '^$$' -fuzz "^$$name$$" -fuzztime $(FUZZTIME) -fuzzminimizetime 1s $$pkg); \
	done

# The VM scenarios, in order. They boot VMs, so this target refuses
# without AVIARY_ALLOW_VM=1.
M1_SCENARIOS := smoke build-base boot-hello stop-deletes vsock-a1 two-boots seal-digest golden \
	failures status-sequence retention rebuild-timing rosetta

m1-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m1-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M1_SCENARIOS); do \
		echo "m1-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m1-integration: passed"

# m2-gate: the m1-gate (which already runs every Swift test, the runner self-test and the Go fuzz
# targets FuzzFrame, FuzzControl and FuzzTerminal for the terminal frames), then the terminal
# filter property test and the Swift frame fuzz tests by name, and a dry run of every scenario.
# It never boots a VM and never sets AVIARY_ALLOW_VM, so it creates no scenario root.
m2-gate:
	@status=0; \
	{ GOPROXY=off $(MAKE) m1-gate \
	&& swift test --filter 'TerminalFilterTests|GuestFrameFuzzTests|XPCRunTests' \
	&& "$$(swift build --show-bin-path)/aviary-integration" --dry-run all >/dev/null; } || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m2-gate: passed"; else echo "m2-gate: failed" >&2; fi; \
	exit $$status

# The m6-gate: the m2-gate, which runs the m0-gate and so the render
# tests and the check of every render file, then the app core tests. It never boots a VM and
# never starts the app.
m6-gate:
	@status=0; \
	{ $(MAKE) m2-gate && swift test --filter AviaryAppCoreTests; } || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m6-gate: passed"; else echo "m6-gate: failed" >&2; fi; \
	exit $$status

# The VM scenarios, in order. They boot VMs, so this target refuses without
# AVIARY_ALLOW_VM=1. They need the built aviary and aviaryd: `swift build --product aviary
# --product aviaryd` first.
M2_SCENARIOS := run-version run-shell run-resize run-pipe run-workspace run-boundary run-stop \
	run-filter

m2-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m2-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M2_SCENARIOS); do \
		echo "m2-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m2-integration: passed"

# The m2b-gate: the m6-gate, which runs every Swift test, the runner
# self-test and a dry run of every scenario. It never boots a VM.
m2b-gate:
	@status=0; \
	$(MAKE) m6-gate || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m2b-gate: passed"; else echo "m2b-gate: failed" >&2; fi; \
	exit $$status

# The VM scenarios. They boot VMs, so this target refuses without
# AVIARY_ALLOW_VM=1.
M2B_SCENARIOS := run-attach run-cast image-xpc run-state

m2b-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m2b-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M2B_SCENARIOS); do \
		echo "m2b-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m2b-integration: passed"

# The m3-gate: the m2b-gate, the gateway's Go tests with the race detector,
# its fuzz targets for FUZZTIME each, and the four sandbox tests. It never boots a VM.
M3_FUZZ_TARGETS := gateway:./internal/wire:FuzzFrame gateway:./internal/wire:FuzzDecodeStart \
	gateway:./internal/wire:FuzzDecodeInjectorConfig gateway:./internal/wire:FuzzDecodeAllowRule \
	gateway:./internal/wire:FuzzDecodeStop gateway:./internal/wire:FuzzDecodeConnection \
	gateway:./internal/wire:FuzzDecodeExchange gateway:./internal/wire:FuzzDecodeDropCounters \
	gateway:./internal/wire:FuzzDecodeAlert gateway:./internal/wire:FuzzDecodeCACertificate \
	gateway:./internal/modelcheck:FuzzCheck gateway:./internal/httpcanon:FuzzReadRequest \
	gateway:./internal/httpcanon:FuzzChunked gateway:./internal/proxy:FuzzInjectorHeader \
	gateway:./internal/sniff:FuzzSniff gateway:./internal/dnsgate:FuzzAnswer \
	gateway:./internal/netstack:FuzzClassifyFrame gateway:./internal/policy:FuzzDecide \
	gateway:./internal/netstack/handoff:FuzzUnmarshal
M3_SANDBOX_TESTS := netstack proxy injector imagebuilder

m3-gate:
	@status=0; \
	{ $(MAKE) m2b-gate \
	&& (cd gateway && GOPROXY=off $(GO) vet ./... && GOPROXY=off $(GO) test -race ./...) \
	&& GOPROXY=off $(MAKE) m1-fuzz FUZZ_TARGETS="$(M3_FUZZ_TARGETS)" \
	&& for t in $(M3_SANDBOX_TESTS); do bash tests/security/sandbox-$$t.sh || exit 1; done; } || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m3-gate: passed"; else echo "m3-gate: failed" >&2; fi; \
	exit $$status

# The m4-gate: the m3-gate (every Swift, Go and Xcode test, lint), av-diff with the race
# detector and the sandbox profile of av-diff. The real VM scenarios are `m4-integration`.
m4-gate:
	@status=0; \
	{ $(MAKE) m3-gate \
	&& (cd helpers/av-diff && GOPROXY=off $(GO) vet ./... && GOPROXY=off $(GO) test -race ./...) \
	&& bash tests/security/sandbox-diff.sh; } || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m4-gate: passed"; else echo "m4-gate: failed" >&2; fi; \
	exit $$status

# The VM scenario. It boots VMs, so this target refuses without
# AVIARY_ALLOW_VM=1.
m3-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m3-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	"$$(swift build --show-bin-path)/aviary-integration" gateway
	@echo "m3-integration: passed"

# The VM scenarios. They boot VMs, so this target refuses without
# AVIARY_ALLOW_VM=1.
M4_SCENARIOS := run-checkpoint run-apply-undo run-hostile-workspace

m4-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m4-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M4_SCENARIOS); do \
		echo "m4-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m4-integration: passed"
