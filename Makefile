GO ?= /opt/homebrew/bin/go
export GOTOOLCHAIN = local
export CGO_ENABLED = 0

GO_MODULES := gateway guest/linux imagebuilder
SWIFT_DIRS := shared daemon apps cli tools tests

XCODEBUILD := xcodebuild -project Aviary.xcodeproj -scheme Aviary -configuration Debug \
	-derivedDataPath .build/xcode CODE_SIGN_IDENTITY=-

# The app version stamped into the guest (spec 14.3: the guest reports its version in hello).
APP_VERSION ?= $(shell sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' project.yml)

.PHONY: build build-go build-swift test test-go test-swift test-integration integration-build lint lint-swift lint-go schemas schemas-write package bootstrap app test-xcode m0-gate check-release-network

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
	# The development netstack carries the Debug-only relay (plan ruling Q1). Release builds
	# use the plain one above; tests/security/release-network.sh checks that.
	cd gateway && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -tags aviary_devrelay \
		-o ../.build/go/av-netstack-dev ./cmd/av-netstack
	cd imagebuilder && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -o ../.build/go/ ./cmd/...

test-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "go test $$m"; (cd $$m && $(GO) test ./...); \
	done
	cd gateway && $(GO) test -tags aviary_devrelay ./...

build-swift:
	swift build

test-swift:
	swift test

lint: lint-swift lint-go

lint-swift:
	swift format lint --strict --recursive $(SWIFT_DIRS) Package.swift

lint-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "golangci-lint $$m"; (cd $$m && golangci-lint run); \
	done
	cd gateway && golangci-lint run --build-tags aviary_devrelay

# VM scenarios (plan R2). `make test` never boots a VM. The runner needs the virtualization
# entitlement, so it is signed ad hoc with the daemon's entitlements.
integration-build:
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

bootstrap:
	@if [ -f project.yml ]; then xcodegen generate; else echo "no project.yml yet, nothing to generate"; fi

app: build-go
	xcodegen generate
	$(XCODEBUILD) build

test-xcode: build-go
	xcodegen generate
	$(XCODEBUILD) -destination platform=macOS test

# The M0 gate (plan task 31): lint, build, test (which includes test-xcode and so the render
# tests), schemas, then a check that the render tests wrote their PNGs. A person looks at the
# PNGs; this target only proves they are fresh and non-empty.
RENDER_DIR := .build/render
RENDER_FILES := sidebar-dark sidebar-light runs-empty-dark runs-empty-light menubar-dark menubar-light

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
