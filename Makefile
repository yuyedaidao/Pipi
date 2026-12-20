.PHONY: help verify verify-base verify-secrets verify-go verify-ts verify-ios setup-hooks

help:
	@echo "Pipi Unified Verification Harness"
	@echo "  make verify          - Run all applicable quality gates (secrets, protocol, docs, Go/TS/iOS)"
	@echo "  make verify-base     - Run secrets scan, protocol schema/vector checks, and doc link checks"
	@echo "  make verify-secrets  - Scan repository for leaked secrets/keys"
	@echo "  make verify-go       - Run Go vet, race tests, and golangci-lint for relay/ and daemon/"
	@echo "  make verify-ts       - Run typecheck and tests for pi-extension/"
	@echo "  make verify-ios      - Run SwiftLint and Swift/Xcode tests for ios-app/"
	@echo "  make setup-hooks     - Configure git core.hooksPath to .githooks"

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
