#!/usr/bin/env bash
set -euo pipefail

BENCH_ENV_DIR="${BENCH_ENV_DIR:-$HOME/.cache/mac-use-bench}"
DEFAULT_CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
CHROME_APP="${CHROME_BIN:-$DEFAULT_CHROME}"
WITH_ALL=0
WITH_KITSUVO=0

for arg in "$@"; do
  case "$arg" in
    --all) WITH_ALL=1 ;;
    --kitsuvo) WITH_KITSUVO=1 ;;
    -h|--help)
      echo "Usage: ./tests/setup_bench_env.sh [--all] [--kitsuvo]"
      echo "Installs pinned benchmark dependencies into \$BENCH_ENV_DIR (default ~/.cache/mac-use-bench)."
      echo "  --all      Also fetch macOS ARM64 FGP Browser (v0.1.0), PinchTab (v0.15.2), and build browser-ai (Go 1.27.5)."
      echo "  --kitsuvo  Also extract pinned Kitsuvo 0.2.40 ARM64 into \$BENCH_ENV_DIR/apps/Kitsuvo.app (never touches /Applications)."
      exit 0
      ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  echo "ERROR: Node.js 22.12+ and npm are required." >&2
  exit 1
fi

if ! node -e 'const [maj, min] = process.versions.node.split(".").map(Number); process.exit(maj > 22 || (maj === 22 && min >= 12) ? 0 : 1);'; then
  echo "ERROR: Node.js 22.12.0 or newer is required (found $(node -v))." >&2
  exit 1
fi

if [[ ! -x "$CHROME_APP" ]]; then
  echo "ERROR: Google Chrome not found at $CHROME_APP (override with CHROME_BIN)." >&2
  exit 1
fi

mkdir -p "$BENCH_ENV_DIR"
BENCH_ENV_DIR="$(cd "$BENCH_ENV_DIR" && pwd)"
if [[ ! -f "$BENCH_ENV_DIR/package.json" ]]; then
  (cd "$BENCH_ENV_DIR" && npm init -y >/dev/null)
fi

PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 \
PUPPETEER_SKIP_DOWNLOAD=1 \
AGENT_BROWSER_SKIP_BROWSER_DOWNLOAD=1 \
npm --prefix "$BENCH_ENV_DIR" install --no-audit --no-fund \
  playwright-core@1.66.1 \
  puppeteer-core@26.3.0 \
  agent-browser@0.45.1 \
  chrome-devtools-mcp@1.17.0 \
  react@19.3.1 \
  react-dom@19.3.1 \
  esbuild@0.28.2

if [[ "$WITH_ALL" == "1" ]]; then
  if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "ERROR: --all prebuilt binaries require macOS arm64." >&2
    exit 1
  fi
  mkdir -p "$BENCH_ENV_DIR/bin"
  REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
  FGP_VER="0.1.0"
  PT_VER="0.15.2"
  GO_VER="1.27.5"
  BAI_COMMIT="ef5e27fb732a1d978401427702f42b80880219aa"
  tmp_fgp=""
  tmp_pt=""
  tmp_go=""
  tmp_bai=""
  trap 'rm -rf "${tmp_fgp:-}" "${tmp_pt:-}" "${tmp_go:-}" "${tmp_bai:-}"' EXIT
  fgp_cur="$("$BENCH_ENV_DIR/bin/browser-gateway" --version 2>/dev/null | awk 'NR==1{print $NF}' || true)"
  if [[ ! -x "$BENCH_ENV_DIR/bin/browser-gateway" || "$fgp_cur" != "$FGP_VER" ]]; then
    tmp_fgp="$(mktemp -d "$BENCH_ENV_DIR/bin/.fgp.XXXXXX")"
    curl -fsSL "https://github.com/fast-gateway-protocol/browser/releases/download/v${FGP_VER}/browser-gateway-macos-arm64.tar.gz" \
      | tar -xz -C "$tmp_fgp"
    chmod +x "$tmp_fgp/browser-gateway"
    mv -f "$tmp_fgp/browser-gateway" "$BENCH_ENV_DIR/bin/browser-gateway"
    rm -rf "$tmp_fgp"; tmp_fgp=""
  fi
  pt_cur="$("$BENCH_ENV_DIR/bin/pinchtab-darwin-arm64" --version 2>/dev/null | awk 'NR==1{print $NF}' || true)"
  if [[ ! -x "$BENCH_ENV_DIR/bin/pinchtab-darwin-arm64" || "$pt_cur" != "$PT_VER" ]]; then
    tmp_pt="$BENCH_ENV_DIR/bin/.pinchtab-darwin-arm64.tmp.$$"
    curl -fsSL -o "$tmp_pt" \
      "https://github.com/pinchtab/pinchtab/releases/download/v${PT_VER}/pinchtab-darwin-arm64"
    chmod +x "$tmp_pt"
    mv -f "$tmp_pt" "$BENCH_ENV_DIR/bin/pinchtab-darwin-arm64"
    tmp_pt=""
  fi
  worker_src="$REPO_DIR/tests/browser_ai_worker.go"
  worker_sha="$(shasum -a 256 "$worker_src" | awk '{print $1}')"
  bai_stamp="$BENCH_ENV_DIR/bin/.browser-ai-worker.stamp"
  want_stamp="${BAI_COMMIT}:${GO_VER}:${worker_sha}"
  if [[ ! -x "$BENCH_ENV_DIR/bin/browser-ai-worker" || "$(cat "$bai_stamp" 2>/dev/null || true)" != "$want_stamp" ]]; then
    GO_DIR="$BENCH_ENV_DIR/go-${GO_VER}"
    GO_BIN="$GO_DIR/bin/go"
    if [[ ! -x "$GO_BIN" ]]; then
      tmp_go="$(mktemp -d "$BENCH_ENV_DIR/.go.XXXXXX")"
      curl -fsSL "https://go.dev/dl/go${GO_VER}.darwin-arm64.tar.gz" | tar -xz -C "$tmp_go"
      mv -f "$tmp_go/go" "$GO_DIR"
      rm -rf "$tmp_go"; tmp_go=""
    fi
    bai_dir="$BENCH_ENV_DIR/src/browser-ai"
    mkdir -p "$BENCH_ENV_DIR/src"
    if [[ ! -d "$bai_dir/.git" ]]; then
      git clone --no-checkout "https://github.com/phanngoc/browser-ai.git" "$bai_dir"
    fi
    git -C "$bai_dir" fetch --depth 1 origin "$BAI_COMMIT"
    git -C "$bai_dir" checkout --force "$BAI_COMMIT"
    mkdir -p "$bai_dir/cmd/benchworker"
    cp "$worker_src" "$bai_dir/cmd/benchworker/main.go"
    tmp_bai="$BENCH_ENV_DIR/bin/.browser-ai-worker.tmp.$$"
    (cd "$bai_dir" && "$GO_BIN" build -o "$tmp_bai" ./cmd/benchworker)
    chmod +x "$tmp_bai"
    mv -f "$tmp_bai" "$BENCH_ENV_DIR/bin/browser-ai-worker"
    tmp_bai=""
    printf '%s\n' "$want_stamp" > "$bai_stamp"
  fi
fi

if [[ "$WITH_KITSUVO" == "1" ]]; then
  if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "ERROR: --kitsuvo requires macOS arm64." >&2
    exit 1
  fi
  mkdir -p "$BENCH_ENV_DIR/apps"
  KITSUVO_VER="0.2.40"
  KITSUVO_TEAM="E2L636Z97D"
  KITSUVO_DMG_URL="https://y956byctt60pkqej.public.blob.vercel-storage.com/releases/${KITSUVO_VER}/Kitsuvo-${KITSUVO_VER}-mac-apple-silicon.dmg"
  KITSUVO_APP="$BENCH_ENV_DIR/apps/Kitsuvo.app"
  k_cur=""
  if [[ -x "$KITSUVO_APP/Contents/MacOS/kitsuvo" && -f "$KITSUVO_APP/Contents/Info.plist" ]]; then
    k_cur="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$KITSUVO_APP/Contents/Info.plist" 2>/dev/null || true)"
  fi
  if [[ "$k_cur" != "$KITSUVO_VER" ]]; then
    tmp_kdmg="$(mktemp -d "$BENCH_ENV_DIR/apps/.kitsuvo.XXXXXX")"
    mnt_k="$tmp_kdmg/mnt"
    mkdir -p "$mnt_k"
    cleanup_k() {
      hdiutil detach "$mnt_k" -quiet >/dev/null 2>&1 || true
      rm -rf "$tmp_kdmg"
    }
    trap cleanup_k EXIT
    curl -fsSL -L -o "$tmp_kdmg/Kitsuvo.dmg" "$KITSUVO_DMG_URL"
    hdiutil attach -nobrowse -readonly -mountpoint "$mnt_k" "$tmp_kdmg/Kitsuvo.dmg" >/dev/null
    ditto "$mnt_k/Kitsuvo.app" "$tmp_kdmg/Kitsuvo.app"
    hdiutil detach "$mnt_k" -quiet >/dev/null 2>&1 || true
    got_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$tmp_kdmg/Kitsuvo.app/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$got_ver" != "$KITSUVO_VER" ]]; then
      echo "ERROR: expected Kitsuvo ${KITSUVO_VER}, got ${got_ver:-unknown}" >&2
      exit 1
    fi
    codesign --verify --deep --strict "$tmp_kdmg/Kitsuvo.app"
    got_team="$(codesign -dv "$tmp_kdmg/Kitsuvo.app" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2}')"
    if [[ "$got_team" != "$KITSUVO_TEAM" ]]; then
      echo "ERROR: unexpected Kitsuvo TeamIdentifier: ${got_team:-unknown} (expected ${KITSUVO_TEAM})" >&2
      exit 1
    fi
    spctl --assess --type execute "$tmp_kdmg/Kitsuvo.app"
    rm -rf "$KITSUVO_APP"
    mv "$tmp_kdmg/Kitsuvo.app" "$KITSUVO_APP"
    rm -rf "$tmp_kdmg"
    trap - EXIT
  fi
fi

echo "Benchmark environment ready at $BENCH_ENV_DIR"
echo "Run:"
if [[ "$CHROME_APP" != "$DEFAULT_CHROME" ]]; then
  echo "  export CHROME_BIN=\"$CHROME_APP\""
fi
echo "  python3 tests/bench_competitors.py --bench-env \"$BENCH_ENV_DIR\" --runs 100"
echo "  python3 tests/bench_holdout.py --bench-env \"$BENCH_ENV_DIR\" --runs 50"
echo "  python3 tests/bench_tail_1000.py --bench-env \"$BENCH_ENV_DIR\" --runs 1000"
echo "  python3 tests/bench_10k_realworld.py --bench-env \"$BENCH_ENV_DIR\" --workflows 10000 --workers 6"
