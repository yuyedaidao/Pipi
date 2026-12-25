#!/usr/bin/env bash
# macOS LaunchAgent 一键安装 / 更新 / 卸载脚本（com.wyq.pipid）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_PATH="${SCRIPT_DIR}/com.wyq.pipid.plist"
LABEL="com.wyq.pipid"
TARGET_DIR="${HOME}/Library/LaunchAgents"
TARGET_PLIST="${TARGET_DIR}/${LABEL}.plist"
LOG_DIR="${HOME}/Library/Logs/pipi"
PIPID_BIN="${PIPID_BIN:-}"
DRY_RUN=0
ACTION="install"

usage() {
  cat <<'EOF'
Usage: install-macos.sh [--bin <path>] [--dry-run] [--uninstall]

Options:
  --bin <path>   指定 pipid 二进制绝对路径（默认优先 ~/.local/bin/pipid，其次 PATH 中的 pipid）
  --dry-run      仅打印渲染后的 plist 内容，不写入也不调用 launchctl
  --uninstall    停止并卸载 ~/Library/LaunchAgents/com.wyq.pipid.plist
  -h, --help     显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin)
      [[ $# -ge 2 ]] || { echo "ERROR: --bin requires a path argument" >&2; exit 2; }
      PIPID_BIN="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --uninstall)
      ACTION="uninstall"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: install-macos.sh only supports macOS (Darwin)." >&2
  exit 1
fi

UID_NUM="$(id -u)"
DOMAIN_TARGET="gui/${UID_NUM}"

if [[ "$ACTION" == "uninstall" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] launchctl bootout ${DOMAIN_TARGET}/${LABEL}"
    echo "[dry-run] rm -f ${TARGET_PLIST}"
    exit 0
  fi
  launchctl bootout "${DOMAIN_TARGET}/${LABEL}" 2>/dev/null || true
  rm -f "${TARGET_PLIST}"
  echo "Uninstalled ${LABEL} (${TARGET_PLIST})."
  exit 0
fi

if [[ ! -f "$TEMPLATE_PATH" ]]; then
  echo "ERROR: template not found at ${TEMPLATE_PATH}" >&2
  exit 1
fi

if [[ -z "$PIPID_BIN" ]]; then
  if [[ -x "${HOME}/.local/bin/pipid" ]]; then
    PIPID_BIN="${HOME}/.local/bin/pipid"
  elif command -v pipid >/dev/null 2>&1; then
    PIPID_BIN="$(command -v pipid)"
  else
    echo "ERROR: pipid binary not found. Run 'make install-pipid' or pass --bin <path>." >&2
    exit 1
  fi
fi

if [[ ! -x "$PIPID_BIN" ]]; then
  echo "ERROR: pipid binary is not executable: ${PIPID_BIN}" >&2
  exit 1
fi

# 组装包含常用 CLI 目录（~/.local/bin、Homebrew、系统路径）的去重 PATH，确保 launchd 能找到 pi / plannotator / node。
RAW_PATH="${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
if [[ -n "${PATH:-}" ]]; then
  RAW_PATH="${RAW_PATH}:${PATH}"
fi
LAUNCHD_PATH="$(python3 -c '
import sys
seen = set()
out = []
for part in sys.argv[1].split(":"):
    p = part.strip()
    if p and p not in seen:
        seen.add(p)
        out.append(p)
print(":".join(out))
' "$RAW_PATH")"

RENDERED="$(python3 -c '
from pathlib import Path
import sys
tpl = Path(sys.argv[1]).read_text(encoding="utf-8")
tpl = tpl.replace("__PIPID_BIN__", sys.argv[2])
tpl = tpl.replace("__HOME__", sys.argv[3])
tpl = tpl.replace("__PATH__", sys.argv[4])
sys.stdout.write(tpl)
' "$TEMPLATE_PATH" "$PIPID_BIN" "$HOME" "$LAUNCHD_PATH")"

if [[ "$DRY_RUN" -eq 1 ]]; then
  printf '%s\n' "$RENDERED"
  exit 0
fi

mkdir -p "$TARGET_DIR" "$LOG_DIR"
chmod 700 "$LOG_DIR"

TMP_PLIST="$(mktemp "${TARGET_DIR}/.${LABEL}.plist.XXXXXX")"
trap 'rm -f "$TMP_PLIST"' EXIT
printf '%s\n' "$RENDERED" > "$TMP_PLIST"
chmod 600 "$TMP_PLIST"

if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$TMP_PLIST" >/dev/null
fi

mv "$TMP_PLIST" "$TARGET_PLIST"
trap - EXIT

# 若已有旧实例先优雅卸载，再重新 bootstrap 并立即拉起。
launchctl bootout "${DOMAIN_TARGET}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "${DOMAIN_TARGET}" "${TARGET_PLIST}"
launchctl enable "${DOMAIN_TARGET}/${LABEL}" 2>/dev/null || true
launchctl kickstart -k "${DOMAIN_TARGET}/${LABEL}"

echo "Installed and started ${LABEL}:"
echo "  Plist : ${TARGET_PLIST}"
echo "  Binary: ${PIPID_BIN}"
echo "  Logs  : ${LOG_DIR}/pipid.{out,err}.log"
echo "  Status: launchctl print ${DOMAIN_TARGET}/${LABEL}"
