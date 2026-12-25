GO ?= go
DIST_DIR ?= dist
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo 0.1.0-dev)
LDFLAGS := -s -w -X main.Version=$(VERSION)
PLATFORMS := darwin/arm64 linux/amd64 linux/arm64
INSTALL_BIN_DIR ?= $(HOME)/.local/bin

.PHONY: help verify verify-base verify-secrets verify-go verify-ts verify-ios setup-hooks \
	build build-pipid build-relay build-all install-pipid clean

help:
	@echo "Pipi Unified Build & Verification Harness"
	@echo "  make build           - Build pipid and pipi-relay for current host OS/arch into $(DIST_DIR)/"
	@echo "  make build-all       - Cross-compile static binaries for darwin/arm64, linux/amd64, linux/arm64 + SHA256SUMS"
	@echo "  make install-pipid   - Build and install pipid for current host into $(INSTALL_BIN_DIR)/pipid"
	@echo "  make clean           - Remove $(DIST_DIR)/ build artifacts"
	@echo "  make verify          - Run all applicable quality gates (secrets, protocol, docs, Go/TS/iOS)"
	@echo "  make verify-base     - Run secrets scan, protocol schema/vector checks, and doc link checks"
	@echo "  make verify-secrets  - Scan repository for leaked secrets/keys"
	@echo "  make verify-go       - Run Go vet, race tests, and golangci-lint for relay/ and daemon/"
	@echo "  make verify-ts       - Run typecheck and tests for pi-extension/"
	@echo "  make verify-ios      - Run SwiftLint and Swift/Xcode tests for ios-app/"
	@echo "  make setup-hooks     - Configure git core.hooksPath to .githooks"

build: build-pipid build-relay

build-pipid:
	@mkdir -p "$(DIST_DIR)"
	@echo "==> Building pipid ($(VERSION)) for host platform..."
	@cd daemon && CGO_ENABLED=0 $(GO) build -trimpath -ldflags="$(LDFLAGS)" -o "../$(DIST_DIR)/pipid" ./cmd/pipid

build-relay:
	@mkdir -p "$(DIST_DIR)"
	@echo "==> Building pipi-relay ($(VERSION)) for host platform..."
	@cd relay && CGO_ENABLED=0 $(GO) build -trimpath -ldflags="$(LDFLAGS)" -o "../$(DIST_DIR)/pipi-relay" ./cmd/pipi-relay

build-all:
	@mkdir -p "$(DIST_DIR)"
	@for target in $(PLATFORMS); do \
		os="$${target%/*}"; \
		arch="$${target#*/}"; \
		echo "==> Cross-compiling pipid & pipi-relay ($(VERSION)) for $${os}/$${arch}..."; \
		(cd daemon && CGO_ENABLED=0 GOOS="$$os" GOARCH="$$arch" $(GO) build -trimpath -ldflags="$(LDFLAGS)" -o "../$(DIST_DIR)/pipid-$${os}-$${arch}" ./cmd/pipid); \
		(cd relay && CGO_ENABLED=0 GOOS="$$os" GOARCH="$$arch" $(GO) build -trimpath -ldflags="$(LDFLAGS)" -o "../$(DIST_DIR)/pipi-relay-$${os}-$${arch}" ./cmd/pipi-relay); \
	done
	@if command -v shasum >/dev/null 2>&1; then \
		(cd "$(DIST_DIR)" && shasum -a 256 pipid-*-* pipi-relay-*-* > SHA256SUMS); \
	elif command -v sha256sum >/dev/null 2>&1; then \
		(cd "$(DIST_DIR)" && sha256sum pipid-*-* pipi-relay-*-* > SHA256SUMS); \
	else \
		echo "WARN: neither shasum nor sha256sum found; skipping SHA256SUMS"; \
	fi
	@echo "==> Artifacts written to $(DIST_DIR)/"

install-pipid: build-pipid
	@mkdir -p "$(INSTALL_BIN_DIR)"
	@install -m 0755 "$(DIST_DIR)/pipid" "$(INSTALL_BIN_DIR)/pipid"
	@echo "==> Installed $(INSTALL_BIN_DIR)/pipid"

clean:
	@rm -rf "$(DIST_DIR)"

verify:
	@./scripts/verify.sh all

verify-base:
	@./scripts/verify.sh base

verify-secrets:
	@./scripts/check-secrets.sh

verify-go:
	@./scripts/verify.sh go

verify-ts:
	@./scripts/verify.sh ts

verify-ios:
	@./scripts/verify.sh ios

setup-hooks:
	@git config core.hooksPath .githooks
	@echo "Configured git core.hooksPath -> .githooks"
