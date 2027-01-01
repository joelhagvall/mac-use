#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${BUILD_DIR:-$DIR/build}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
SHARE_DIR="${SHARE_DIR:-$HOME/.local/share/mac-use}"
DEFAULT_VERSION="$(tr -d ' \t\r\n' < "$DIR/VERSION")"
MAC_USE_VERSION="${MAC_USE_VERSION:-$DEFAULT_VERSION}"

# Native-only installs remain available without a Blood toolchain. Never
# silently leave a previously installed Blood server on an older version.
BLOOD_SRC="$DIR/prototypes/blood-mcp"
WITH_BLOOD="${WITH_BLOOD:-auto}"
case "$WITH_BLOOD" in
  0|1|auto) ;;
  *) echo "WITH_BLOOD must be auto, 1 or 0" >&2; exit 1 ;;
esac
if [[ "$WITH_BLOOD" != 0 ]]; then
  required="$(awk -F '"' '/^[[:space:]]*toolchain:/ {print $2}' "$BLOOD_SRC/package.blood")"
  local_blood="$HOME/.local/share/mac-use/toolchains/blood-$required/blood"
  if [[ -z "${BLOOD_BIN:-}" && -x "$local_blood" ]]; then BLOOD_BIN="$local_blood"; fi
  if [[ -z "${BLOOD_BIN:-}" ]]; then BLOOD_BIN="$(command -v blood || true)"; fi
  if [[ -n "$BLOOD_BIN" ]]; then
    export BLOOD_TOOLCHAIN=local
    if [[ "$("$BLOOD_BIN" --version)" != "blood $required "* ]]; then
      echo "Expected Blood $required. Set BLOOD_BIN or WITH_BLOOD=0 for native only." >&2
      exit 1
    fi
    WITH_BLOOD=1
  elif [[ "$WITH_BLOOD" == 1 || ( "${INSTALL:-0}" == 1 && -e "$BIN_DIR/mac-use-mcp-blood" ) ]]; then
    echo "Missing Blood $required. Set BLOOD_BIN or explicitly opt out with WITH_BLOOD=0." >&2
    exit 1
  else
    WITH_BLOOD=0
  fi
fi

mkdir -p "$BUILD_DIR"

printf '#define MAC_USE_VERSION "%s"\n' "$MAC_USE_VERSION" > "$BUILD_DIR/mac-use-version.h"

pids=()

# Compile all 10 native targets in parallel (~7 s on Apple Silicon, dominated by swiftc)
clang -O3 -Wall -Wextra \
  -DCTL_NAME=\"safari-ctl\" \
  -DDAEMON_NAME=\"safari-ctld\" \
  -DNO_DAEMON_ENV=\"SAFARI_CTL_NO_DAEMON\" \
  -DSOCK_DIR_ENV=\"SAFARI_CTL_SOCK_DIR\" \
  "-DDEFAULT_SHARE_DIR=\"$SHARE_DIR\"" \
  -DEXTRA_STAMP_ENV=\"SAFARI_CTL_RUNTIME\" \
  -DEXTRA_STAMP_FILE=\"safari-runtime.js\" \
  "$DIR/src/ctl-client.c" -o "$BUILD_DIR/safari-ctl" &
pids+=($!)

clang -O3 -fobjc-arc -Wall -Wextra \
  "-DDEFAULT_SHARE_DIR=\"$SHARE_DIR\"" \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  -framework Foundation -framework CoreServices -framework CoreGraphics -framework ImageIO -framework ApplicationServices -framework AppKit -framework ScreenCaptureKit \
  "$DIR/src/safari-ctld.m" -o "$BUILD_DIR/safari-ctld" &
pids+=($!)

clang -O3 -Wall -Wextra \
  -DCTL_NAME=\"mac-ax-ctl\" \
  -DDAEMON_NAME=\"mac-ax-ctld\" \
  -DNO_DAEMON_ENV=\"MAC_AX_CTL_NO_DAEMON\" \
  -DSOCK_DIR_ENV=\"MAC_AX_CTL_SOCK_DIR\" \
  "-DDEFAULT_SHARE_DIR=\"$SHARE_DIR\"" \
  "$DIR/src/ctl-client.c" -o "$BUILD_DIR/mac-ax-ctl" &
pids+=($!)

swiftc -O -framework AppKit -framework ApplicationServices -framework Vision -framework ImageIO \
  -import-objc-header "$BUILD_DIR/mac-use-version.h" \
  "$DIR/src/mac-ax-ctl.swift" -o "$BUILD_DIR/mac-ax-ctld" &
pids+=($!)

clang -O3 -Wall -Wextra \
  "-DDEFAULT_SHARE_DIR=\"$SHARE_DIR\"" \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  "$DIR/src/chrome-ctl.c" -o "$BUILD_DIR/chrome-ctl" &
pids+=($!)

clang -O3 -fobjc-arc -Wall -Wextra -framework Foundation -framework AppKit \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  "$DIR/src/clip-ctl.m" -o "$BUILD_DIR/clip-ctl" &
pids+=($!)

clang -O3 -fobjc-arc -Wall -Wextra -framework Foundation \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  "$DIR/src/mac-files-ctl.m" -o "$BUILD_DIR/mac-files-ctl" &
pids+=($!)

clang -O3 -fobjc-arc -Wall -Wextra -framework Foundation -framework EventKit -lsqlite3 \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  "$DIR/src/mac-apps-ctl.m" -o "$BUILD_DIR/mac-apps-ctl" &
pids+=($!)

clang -O3 -fobjc-arc -Wall -Wextra -framework Foundation -framework AppKit \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  "$DIR/src/mac-notify.m" -o "$BUILD_DIR/mac-notify" &
pids+=($!)

clang -O3 -Wall -Wextra \
  "-DMAC_USE_VERSION=\"$MAC_USE_VERSION\"" \
  "$DIR/src/mac-use-mcp.c" -o "$BUILD_DIR/mac-use-mcp" &
pids+=($!)

rc=0
for pid in "${pids[@]}"; do
  if ! wait "$pid"; then
    rc=1
  fi
done
if [[ "$rc" -ne 0 ]]; then
  exit "$rc"
fi

cp "$DIR/src/safari-runtime.js" "$BUILD_DIR/safari-runtime.js"
chmod +x "$BUILD_DIR/safari-ctl" "$BUILD_DIR/safari-ctld" "$BUILD_DIR/mac-ax-ctl" "$BUILD_DIR/mac-ax-ctld" \
         "$BUILD_DIR/clip-ctl" "$BUILD_DIR/mac-files-ctl" "$BUILD_DIR/mac-apps-ctl" "$BUILD_DIR/mac-notify" \
         "$BUILD_DIR/chrome-ctl" "$BUILD_DIR/mac-use-mcp"

if [[ "$WITH_BLOOD" == 1 ]]; then
  python3 "$BLOOD_SRC/build.py" "$BLOOD_BIN" "$BUILD_DIR" "$MAC_USE_VERSION"
fi

if [[ "${INSTALL:-0}" == "1" ]]; then
  mkdir -p "$BIN_DIR" "$SHARE_DIR"
  "$BIN_DIR/safari-ctl" daemon stop >/dev/null 2>&1 || true
  "$BIN_DIR/mac-ax-ctl" daemon stop >/dev/null 2>&1 || true

  install_tmp_files=()
  cleanup_install_tmps() {
    for f in "${install_tmp_files[@]:-}"; do
      [[ -n "$f" ]] && rm -f "$f"
    done
  }
  trap cleanup_install_tmps EXIT

  atomic_install() {
    local src="$1" dest_dir="$2" name="$3" mode="${4:-}"
    local tmp
    tmp="$(mktemp "$dest_dir/.${name}.tmp.XXXXXX")"
    install_tmp_files+=("$tmp")
    cp "$src" "$tmp"
    if [[ -n "$mode" ]]; then
      chmod "$mode" "$tmp"
    fi
    mv -f "$tmp" "$dest_dir/$name"
  }

  atomic_install "$DIR/src/safari-runtime.js" "$SHARE_DIR" "safari-runtime.js" "0644"
  atomic_install "$DIR/lib/safari_ctl_client.py" "$SHARE_DIR" "safari_ctl_client.py" "0644"

  for d in safari-ctld mac-ax-ctld; do
    atomic_install "$BUILD_DIR/$d" "$SHARE_DIR" "$d" "0755"
  done

  for bin in safari-ctl mac-ax-ctl chrome-ctl clip-ctl mac-files-ctl mac-apps-ctl mac-notify mac-use-mcp; do
    atomic_install "$BUILD_DIR/$bin" "$BIN_DIR" "$bin" "0755"
  done

  if [[ "$WITH_BLOOD" == 1 ]]; then
    atomic_install "$BUILD_DIR/mac-use-mcp-blood" "$BIN_DIR" "mac-use-mcp-blood" "0755"
    echo "Installed mac-use-mcp-blood $MAC_USE_VERSION to $BIN_DIR"
  fi
  echo "Installed mac-use (safari-ctl+safari-ctld, safari_ctl_client.py, chrome-ctl, mac-ax-ctl+mac-ax-ctld, clip-ctl, mac-files-ctl, mac-apps-ctl, mac-notify, mac-use-mcp) to $BIN_DIR"
else
  echo "Built mac-use staging binaries in $BUILD_DIR (pass INSTALL=1 to install to $BIN_DIR)"
fi
