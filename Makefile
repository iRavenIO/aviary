GO ?= /opt/homebrew/bin/go
export GOTOOLCHAIN = local
export CGO_ENABLED = 0

GO_MODULES := gateway guest/linux imagebuilder
SWIFT_DIRS := shared daemon apps cli tools

XCODEBUILD := xcodebuild -project Aviary.xcodeproj -scheme Aviary -configuration Debug \
	-derivedDataPath .build/xcode CODE_SIGN_IDENTITY=-

.PHONY: build build-go build-swift test test-go test-swift lint lint-swift lint-go schemas schemas-write package bootstrap app test-xcode m0-gate

build: build-go build-swift app

test: test-go test-swift test-xcode

build-go:
	mkdir -p .build/go/check
	@set -e; for m in $(GO_MODULES); do \
		echo "go build $$m"; (cd $$m && $(GO) build -trimpath -o $(CURDIR)/.build/go/check/ ./...); \
	done
	cd guest/linux && GOOS=linux GOARCH=arm64 $(GO) build -trimpath -o ../../.build/go/ ./cmd/...
	cd gateway && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -o ../.build/go/ ./cmd/...
	cd imagebuilder && GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -o ../.build/go/ ./cmd/...

test-go:
	@set -e; for m in $(GO_MODULES); do \
		echo "go test $$m"; (cd $$m && $(GO) test ./...); \
	done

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

app:
	xcodegen generate
	$(XCODEBUILD) build

test-xcode:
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
