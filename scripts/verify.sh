#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MODE="${1:-all}"

verify_base() {
  echo "==> [base] Running secret scan..."
  ./scripts/check-secrets.sh

  echo "==> [base] Validating protocol JSON schemas, golden test vectors & markdown links..."
  python3 - <<'PY'
import json
import os
import re
import sys
from pathlib import Path

root = Path(".")

# 1. Validate all JSON files under protocol/
json_files = sorted(root.glob("protocol/**/*.json"))
if not json_files:
    print("ERROR: No JSON files found under protocol/", file=sys.stderr)
    sys.exit(1)

loaded = {}
for jf in json_files:
    try:
        loaded[str(jf)] = json.loads(jf.read_text(encoding="utf-8"))
    except Exception as e:
        print(f"ERROR: Invalid JSON in {jf}: {e}", file=sys.stderr)
        sys.exit(1)

# 2. Structural sanity check on golden vectors vs envelope schema enum
schema = loaded["protocol/schemas/envelope.schema.json"]
allowed_types = set(schema["$defs"]["innerEnvelope"]["properties"]["type"]["enum"])

e2ee = loaded["protocol/test-vectors/e2ee_v1.json"]
assert e2ee["version"] == 1, "e2ee_v1.json version must be 1"
assert len(e2ee["frames"]) >= 2, "e2ee_v1.json must contain c2h and h2c frames"
assert len(e2ee["negativeCases"]) >= 3, "e2ee_v1.json must contain negative cases"
for f in e2ee["frames"]:
    env = f["envelope"]
    for req in ("v", "kind", "from", "to", "epoch", "counter", "ciphertext"):
        assert req in env, f"Missing {req} in e2ee frame {f['name']}"
    inner = json.loads(f["plaintext"])
    assert inner["type"] in allowed_types, f"Unknown inner message type in e2ee_v1.json: {inner['type']}"

frames = loaded["protocol/test-vectors/protocol_frames.json"]
qr = frames["qrPairing"]
assert re.fullmatch(r"[A-Za-z0-9_-]{43}", qr["hostPubKey"]), "qrPairing.hostPubKey must be 43-char base64url"
assert re.fullmatch(r"[0-9a-fA-F]{64}", qr["pairCode"]), "qrPairing.pairCode must be 64-char hex"
for item in frames["innerMessages"]:
    msg = item["message"]
    assert msg["v"] == 1, f"{item['name']}: v must be 1"
    assert msg["type"] in allowed_types, f"{item['name']}: type {msg['type']} not in envelope.schema.json"

jsonl = loaded["protocol/test-vectors/jsonl_framing.json"]
assert len(jsonl["cases"]) >= 3, "jsonl_framing.json must contain framing edge cases"
assert "\u2028" in jsonl["cases"][0]["rawInput"], "jsonl_framing.json must include U+2028"
assert "\u2029" in jsonl["cases"][0]["rawInput"], "jsonl_framing.json must include U+2029"

# 3. Validate relative Markdown links in root, docs/, protocol/
md_files = [root / "README.md", root / "AGENTS.md", root / "CLAUDE.md"]
md_files += sorted(root.glob("docs/**/*.md"))
md_files += sorted(root.glob("protocol/**/*.md"))

link_re = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
broken = []
for mf in md_files:
    if not mf.exists():
        continue
    text = mf.read_text(encoding="utf-8")
    for m in link_re.finditer(text):
        target = m.group(1).strip()
        if target.startswith(("http://", "https://", "mailto:", "pipi://", "#")):
            continue
        path_only = target.split("#", 1)[0]
        if not path_only:
            continue
        resolved = (mf.parent / path_only).resolve()
        if not resolved.exists():
            broken.append(f"{mf} -> {target}")

if broken:
    print("ERROR: Broken relative markdown links:", file=sys.stderr)
    for b in broken:
        print(f"  - {b}", file=sys.stderr)
    sys.exit(1)

print(f"PASS: Validated {len(json_files)} protocol JSON files and {len(md_files)} Markdown files.")
PY
}

verify_go() {
  local ran=0
  for mod in relay daemon; do
    if [[ -f "$mod/go.mod" ]]; then
      ran=1
      echo "==> [go] Verifying $mod..."
      (
        cd "$mod"
        go vet ./...
        go test -race ./...
        if command -v golangci-lint >/dev/null 2>&1; then
          golangci-lint run --config ../.golangci.yml ./...
        else
          echo "INFO: golangci-lint not installed locally; skipping lint for $mod (enforced in CI)."
        fi
      )
    fi
  done
  if [[ "$ran" -eq 0 ]]; then
    echo "INFO: [go] Neither relay/go.mod nor daemon/go.mod initialized yet; skipping Go checks."
  fi
}

verify_ts() {
  if [[ -f "pi-extension/package.json" ]]; then
    echo "==> [ts] Verifying pi-extension..."
    (
      cd pi-extension
      npm run typecheck
      npm test
    )
  else
    echo "INFO: [ts] pi-extension/package.json not initialized yet; skipping TS checks."
  fi
}

verify_ios() {
  if [[ -d "ios-app" ]] && { [[ -f "ios-app/Package.swift" ]] || compgen -G "ios-app/*.xcodeproj" >/dev/null; }; then
    if [[ "$(uname -s)" != "Darwin" ]]; then
      echo "INFO: [ios] Non-macOS host detected ($(uname -s)); skipping iOS verification."
      return 0
    fi

    echo "==> [ios] Verifying ios-app..."
    if command -v swiftlint >/dev/null 2>&1; then
      swiftlint lint --config .swiftlint.yml
    elif [[ "${CI:-false}" == "true" ]]; then
      echo "ERROR: [ios] swiftlint is required in CI but not installed." >&2
      return 1
    else
      echo "INFO: [ios] swiftlint not installed locally; skipping lint (enforced in CI)."
    fi

    if [[ -f "ios-app/Package.swift" ]]; then
      echo "==> [ios] Running Swift Package tests (PipiCore)..."
      (cd ios-app && swift test)
    fi

    if [[ -d "ios-app/Pipi.xcodeproj" ]]; then
      echo "==> [ios] Building Pipi.xcodeproj for iOS Simulator..."
      if command -v xcbeautify >/dev/null 2>&1; then
        set -o pipefail
        xcodebuild \
          -project ios-app/Pipi.xcodeproj \
          -scheme Pipi \
          -destination 'generic/platform=iOS Simulator' \
          CODE_SIGNING_ALLOWED=NO \
          build | xcbeautify --quieter --is-ci --disable-colored-output --disable-logging
      else
        xcodebuild \
          -project ios-app/Pipi.xcodeproj \
          -scheme Pipi \
          -destination 'generic/platform=iOS Simulator' \
          CODE_SIGNING_ALLOWED=NO \
          build
      fi
    fi
  else
    echo "INFO: [ios] ios-app/ project not initialized yet; skipping iOS checks."
  fi
}

case "$MODE" in
  base)
    verify_base
    ;;
  go)
    verify_go
    ;;
  ts)
    verify_ts
    ;;
  ios)
    verify_ios
    ;;
  all)
    verify_base
    verify_go
    verify_ts
    verify_ios
    echo "ALL APPLICABLE GATES PASSED."
    ;;
  *)
    echo "Usage: $0 [all|base|go|ts|ios]" >&2
    exit 2
    ;;
esac
