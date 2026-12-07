GO ?= /opt/homebrew/bin/go
export GOTOOLCHAIN = local
export CGO_ENABLED = 0

GO_MODULES := gateway guest/linux imagebuilder helpers/av-diff
SWIFT_DIRS := shared daemon apps cli tools tests

# Versions, as Preen does them (owner's request, 7 December 2026). A release is a commit with a
# tag vN.N.N: the version is that number. Any other commit gets the number in project.yml, the
# next release. The build number is the commit count, eight digits. Both can be given on the
# command line.
VERSION ?= $(or $(shell git describe --tags --exact-match --match 'v[0-9]*.[0-9]*.[0-9]*' HEAD 2>/dev/null | sed 's/^v//'),$(shell sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' project.yml))
BUILD_NUMBER ?= $(shell printf '%08d' $$(git rev-list --count HEAD 2>/dev/null || echo 0))
# The version stamped into the guest (spec 14.3: it reports it in hello, which is only logged).
# It stays fixed: the base image's key holds the guest binary's digest, so a new stamp in each
# release would make every base image out of date. Change it only with the guest's protocol.
APP_VERSION := 0.0.0

XCODEBUILD := xcodebuild -project Aviary.xcodeproj -scheme Aviary -configuration Debug \
	-derivedDataPath .build/xcode CODE_SIGN_IDENTITY=- \
	-skipPackagePluginValidation MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$(BUILD_NUMBER)

.PHONY: geo-data build build-go build-swift test test-go test-swift test-integration integration-build lint lint-swift lint-go schemas schemas-write package bootstrap app test-xcode m0-gate check-release-network m1-gate m1-fuzz m1-integration m2-gate m2-integration m6-gate m2b-gate m2b-integration m3-gate m3-integration m4-gate m4-integration cli-reference cli-reference-check

build: build-go build-swift app

test: test-go test-swift test-xcode

build-go:
	mkdir -p .build/go/check
	@set -e; for m in $(GO_MODULES); do \
		echo "go build $$m"; (cd $$m && $(GO) build -trimpath -o $(CURDIR)/.build/go/check/ ./...); \
	done
	cd guest/linux && GOOS=linux GOARCH=arm64 $(GO) build -trimpath \
		-ldflags "-X main.version=$(APP_VERSION)" -o ../../.build/go/ ./cmd/...
	cd guest/linux && GOOS=linux GOARCH=arm64 $(GO) build -trimpath -tags aviary_health \
		-ldflags "-X main.version=$(APP_VERSION)" -o ../../.build/go/aviary-guest-health ./cmd/aviary-guest
	cd gateway && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -o ../.build/go/ ./cmd/...
	cd imagebuilder && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -o ../.build/go/ ./cmd/...
	cd helpers/av-diff && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -o ../../.build/go/ ./cmd/...

test-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "go test $$m"; (cd $$m && $(GO) test ./...); \
	done

build-swift:
	swift build

test-swift:
	swift test

lint: lint-swift lint-go cli-reference-check

lint-swift:
	swift format lint --strict --recursive $(SWIFT_DIRS) Package.swift

lint-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "golangci-lint $$m"; (cd $$m && golangci-lint run); \
	done

# The CLI reference (ruling L4): `aviary reference` walks the command tree and prints every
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

# VM scenarios (plan R2). `make test` never boots a VM. The runner needs the virtualization
# entitlement, so it is signed ad hoc with the daemon's entitlements.
# The runner starts the Go helpers from .build/go, so they are rebuilt first: a helper left
# from before a pin change fails the build it serves.
integration-build: build-go
	swift build --product aviary-integration
	codesign --force --sign - --entitlements packaging/aviaryd.entitlements \
		"$$(swift build --show-bin-path)/aviary-integration"

test-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "test-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	"$$(swift build --show-bin-path)/aviary-integration" $(SCENARIO)

# Configuration types and schema checks generated from schemas/ by tools/schemagen (spec 15.6,
# 13.7). `schemas` generates into scratch files under .build/schemagen and fails when a
# checked-in file differs; `schemas-write` overwrites the checked-in files. The generated files
# are linted like any other Swift file.
SCHEMA_TYPES := shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift
SCHEMA_CHECKS := daemon/aviaryd/Config/Generated/SchemaChecks.swift
SCHEMA_SCRATCH := .build/schemagen
SCHEMA_DIR ?= schemas

schemas:
	swift build --product aviary-schemagen
	"$$(swift build --show-bin-path)/aviary-schemagen" --schemas $(SCHEMA_DIR) \
		--types-out $(SCHEMA_SCRATCH)/ConfigTypes.swift \
		--checks-out $(SCHEMA_SCRATCH)/SchemaChecks.swift
	@status=0; \
	if ! diff -u $(SCHEMA_TYPES) $(SCHEMA_SCRATCH)/ConfigTypes.swift; then \
		echo "schemas: $(SCHEMA_TYPES) is not what schemas/ generates; run make schemas-write" >&2; \
		status=1; \
	fi; \
	if ! diff -u $(SCHEMA_CHECKS) $(SCHEMA_SCRATCH)/SchemaChecks.swift; then \
		echo "schemas: $(SCHEMA_CHECKS) is not what schemas/ generates; run make schemas-write" >&2; \
		status=1; \
	fi; \
	exit $$status
	@echo "schemas: the generated types and checks are up to date"

schemas-write:
	swift build --product aviary-schemagen
	"$$(swift build --show-bin-path)/aviary-schemagen" --schemas $(SCHEMA_DIR) \
		--types-out $(SCHEMA_TYPES) --checks-out $(SCHEMA_CHECKS)

package:
	@echo "release packaging is milestone M11" >&2
	@exit 1

# A signed installer package of the app that `make app` built (scripts/make-package.sh).
# It does not build the app and does not notarize the package.
.PHONY: package-preview
package-preview:
	scripts/make-package.sh

.PHONY: dmg-preview
dmg-preview:
	scripts/make-dmg.sh

# A release (owner's rule, 7 December 2026): every released build is signed and notarized.
# Run it on a clean main at a pushed tag vN.N.N. It builds the app, makes Aviary-<version>.dmg,
# sends it to Apple's notary service, staples the ticket and prints its SHA-256.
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

# Installs the preview build in ~/Applications (plan M6 part b, ruling P1). No sudo.
.PHONY: install-preview
install-preview: app
	scripts/install-preview.sh

test-xcode: build-go
	xcodegen generate
	$(XCODEBUILD) -destination platform=macOS test

# The M0 gate (plan task 31): lint, build, test (which includes test-xcode and so the render
# tests), schemas, then a check that the render tests wrote their PNGs. A person looks at the
# PNGs; this target only proves they are fresh and non-empty.
RENDER_DIR := .build/render
RENDER_NAMES := sidebar menubar dashboard-nobase dashboard-ready dashboard-unreachable review-empty review-list \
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

# Release network guard (plan task 21): no NAT or bridged attachment in any aviaryd build, and no
# development relay in the Release av-netstack.
check-release-network:
	tests/security/release-network.sh --self-test
	tests/security/release-network.sh

# The M1 gate (plan task 28). Everything the M0 gate runs, with the Go module proxy off (the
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
	imagebuilder:./internal/verify:FuzzVerify imagebuilder:./internal/qcow:FuzzOpen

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

# Go fuzzing runs one target at a time. Each Go parser gets FUZZTIME.
m1-fuzz:
	@set -e; for t in $(FUZZ_TARGETS); do \
		mod=$${t%%:*}; rest=$${t#*:}; pkg=$${rest%%:*}; name=$${rest##*:}; \
		echo "fuzz $$mod $$pkg $$name $(FUZZTIME)"; \
		(cd $$mod && $(GO) test -run '^$$' -fuzz "^$$name$$" -fuzztime $(FUZZTIME) $$pkg); \
	done

# The VM scenarios of plan tasks 29 to 31, in order. They boot VMs, so this target refuses
# without AVIARY_ALLOW_VM=1. The managing session runs it at the approval points B1 to B3.
M1_SCENARIOS := smoke build-base boot-hello stop-deletes vsock-a1 two-boots seal-digest golden \
	failures status-sequence retention rebuild-timing rosetta

m1-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m1-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M1_SCENARIOS); do \
		echo "m1-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m1-integration: passed"

# M2 gate: the M1 gate (which already runs every Swift test, the runner self-test and the Go fuzz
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

# The M6 part a gate (plan m6 task 8): the M2 gate, which runs the M0 gate and so the render
# tests and the check of every render file, then the app core tests. It never boots a VM and
# never starts the app.
m6-gate:
	@status=0; \
	{ $(MAKE) m2-gate && swift test --filter AviaryAppCoreTests; } || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m6-gate: passed"; else echo "m6-gate: failed" >&2; fi; \
	exit $$status

# The VM scenarios of M2 plan task 17, in order. They boot VMs, so this target refuses without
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

# The M2b gate (plan m2b task 9): the M6 part a gate, which runs every Swift test, the runner
# self-test and a dry run of every scenario. It never boots a VM.
m2b-gate:
	@status=0; \
	$(MAKE) m6-gate || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m2b-gate: passed"; else echo "m2b-gate: failed" >&2; fi; \
	exit $$status

# The VM scenarios of M2b plan task 9. They boot VMs, so this target refuses without
# AVIARY_ALLOW_VM=1.
M2B_SCENARIOS := run-attach run-cast image-xpc run-state

m2b-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m2b-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M2B_SCENARIOS); do \
		echo "m2b-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m2b-integration: passed"

# The M3 gate (plan m3 task 24): the M2b gate, the gateway's Go tests with the race detector,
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

# The M4 gate: the M3 gate (every Swift, Go and Xcode test, lint), av-diff with the race
# detector and the sandbox profile of av-diff. The real VM scenarios are `m4-integration`.
m4-gate:
	@status=0; \
	{ $(MAKE) m3-gate \
	&& (cd helpers/av-diff && GOPROXY=off $(GO) vet ./... && GOPROXY=off $(GO) test -race ./...) \
	&& bash tests/security/sandbox-diff.sh; } || status=$$?; \
	if [ $$status -eq 0 ]; then echo "m4-gate: passed"; else echo "m4-gate: failed" >&2; fi; \
	exit $$status

# The VM scenario of M3 plan task 22. It boots VMs, so this target refuses without
# AVIARY_ALLOW_VM=1.
m3-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m3-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	"$$(swift build --show-bin-path)/aviary-integration" gateway
	@echo "m3-integration: passed"

# The VM scenarios of M4 plan tasks 10 and 14. They boot VMs, so this target refuses without
# AVIARY_ALLOW_VM=1.
M4_SCENARIOS := run-checkpoint run-apply-undo run-hostile-workspace

m4-integration:
	@test "$$AVIARY_ALLOW_VM" = 1 || { echo "m4-integration: refusing to boot VMs; set AVIARY_ALLOW_VM=1" >&2; exit 1; }
	$(MAKE) integration-build
	@set -e; for s in $(M4_SCENARIOS); do \
		echo "m4-integration: $$s"; "$$(swift build --show-bin-path)/aviary-integration" $$s; \
	done
	@echo "m4-integration: passed"
