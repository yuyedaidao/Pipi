#!/usr/bin/env bash
set -euo pipefail

# Scans tracked and untracked non-ignored files (or an explicit file passed via --test-file)
# for accidentally committed private keys, APNs .p8 files, or sensitive tokens.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

FAIL=0

scan_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0

  # Block forbidden filenames
  case "$f" in
    *.p8|*.p12|*.pem|*.key|*/bridge.secret|bridge.secret|*/config.toml|config.toml|*.env|.env.*)
      echo "ERROR: Forbidden secret/config file present in repo: $f" >&2
      FAIL=1
      return 0
      ;;
  esac

  # Skip binary files and this scanner script itself
  [[ "$f" == "scripts/check-secrets.sh" ]] && return 0

  # Detect PEM/PKCS8 private key headers
  if grep -nE -- "-----BEGIN (EC |RSA |OPENSSH )?PRIVATE KEY-----" "$f" >/dev/null 2>&1; then
    echo "ERROR: Private key material detected in: $f" >&2
    FAIL=1
  fi

  # Detect suspicious real-looking Pipi live tokens outside documentation/test-vectors
  case "$f" in
    docs/*|protocol/*|README.md|AGENTS.md)
      ;;
    *)
      if grep -nE -- "pipi_live_[A-Za-z0-9_-]{20,}" "$f" >/dev/null 2>&1; then
        echo "ERROR: Hardcoded Pipi live token detected in: $f" >&2
        FAIL=1
      fi
      ;;
  esac
}

if [[ "${1:-}" == "--test-file" ]]; then
  shift
  for target in "$@"; do
    scan_file "$target"
  done
  exit "$FAIL"
fi

while IFS= read -r -d '' file; do
  scan_file "$file"
done < <(git ls-files -z --cached --others --exclude-standard)

if [[ "$FAIL" -ne 0 ]]; then
  echo "Secret scan FAILED." >&2
  exit 1
fi

echo "PASS: Secret scan clean."
