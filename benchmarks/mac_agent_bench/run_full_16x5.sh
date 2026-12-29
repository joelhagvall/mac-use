#!/usr/bin/env bash
# Reproducible 16-task x N-run true ABBA head-to-head harness for PrithviSeran/mac-agent-bench.
# Designed for the dedicated macOS 'benchuser' test account (see SETUP_TEST_ACCOUNT.md).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

BENCH_DIR=""
OUT_DIR="$SCRIPT_DIR/runs/$(date +%Y%m%d-%H%M%S)"
TOOLS="mac-use,hunch-main,peekaboo,cua-driver"
MODEL="sonnet"
RUNS=5
DRY_RUN=0
ALLOW_CURRENT_USER=0
SKIP_REDUCE_MOTION=0
PYTHON_BIN="${PYTHON_BIN:-python3}"

AUTO_TASKS="01,02,03,04,05,09,11,12,13,14,15,16,17,18,19"
MANUAL_RESET_TASK="06"
EXPECTED_ALL_TASKS="01-files-sort,02-notes-list,03-calendar-event,04-clipboard-total,05-mail-draft,06-settings-reduce-motion,09-windows-halves,11-spotify-play,12-file-to-note,13-clipboard-to-reminder,14-web-heading,15-move-conflict,16-inventory-note,17-grocery-edit,18-reminders-per-file,19-dedup-clipboard"
EXPECTED_AUTO_TASKS="01-files-sort,02-notes-list,03-calendar-event,04-clipboard-total,05-mail-draft,09-windows-halves,11-spotify-play,12-file-to-note,13-clipboard-to-reminder,14-web-heading,15-move-conflict,16-inventory-note,17-grocery-edit,18-reminders-per-file,19-dedup-clipboard"

usage() {
  cat <<'EOF'
Usage: run_full_16x5.sh [options]

Options:
  --bench-dir <dir>       Path to PrithviSeran/mac-agent-bench checkout (required unless --dry-run)
  --tools <csv>           Comma-separated adapter names (default: mac-use,hunch-main,peekaboo,cua-driver)
  --runs <N>              Trials per task (default: 5)
  --model <name>          Claude CLI model alias (default: sonnet)
  --out-dir <dir>         Directory for sanitized JSON + Markdown summary
  --python <bin>          Python executable with pyobjc-framework-quartz installed (default: python3)
  --skip-reduce-motion    Skip 06-settings-reduce-motion (runs 15 automated tasks instead of 16)
  --allow-current-user    Bypass the dedicated 'benchuser' test-account safety check (use with caution!)
  --dry-run               Print the exact alternating ABBA command schedule without running preflight or trials
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bench-dir) BENCH_DIR="${2:-}"; shift 2 ;;
    --tools) TOOLS="${2:-}"; shift 2 ;;
    --runs) RUNS="${2:-}"; shift 2 ;;
    --model) MODEL="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --python) PYTHON_BIN="${2:-}"; shift 2 ;;
    --skip-reduce-motion) SKIP_REDUCE_MOTION=1; shift ;;
    --allow-current-user) ALLOW_CURRENT_USER=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if ! [[ "$RUNS" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: --runs must be a positive integer (got: $RUNS)" >&2
  exit 2
fi

IFS=',' read -r -a TOOL_LIST <<< "$TOOLS"
if [[ "${#TOOL_LIST[@]}" -eq 0 ]]; then
  echo "ERROR: --tools must list at least one adapter" >&2
  exit 2
fi

# Safety guard: tasks 05, 06, 09, 11 mutate live Mail, Reduce Motion, TextEdit, and Spotify state.
CURRENT_USER="$(id -un)"
if [[ "$ALLOW_CURRENT_USER" -eq 0 && "$DRY_RUN" -eq 0 ]]; then
  if [[ "$CURRENT_USER" != "benchuser" ]]; then
    cat >&2 <<EOF
REFUSING TO RUN DESTRUCTIVE/STATEFUL 16-TASK SWEEP ON ACCOUNT '$CURRENT_USER'.
Tasks 05 (Mail), 06 (Reduce Motion), 09 (quits TextEdit saving no), and 11 (Spotify audio)
mutate live macOS state.

Run this inside the dedicated 'benchuser' macOS account (see SETUP_TEST_ACCOUNT.md),
or pass --allow-current-user if you intentionally accept mutating this account's state.
EOF
    exit 2
  fi
fi

# Build reversed tool order for true alternating ABBA balancing on every round.
REV_TOOL_LIST=()
for (( idx=${#TOOL_LIST[@]}-1; idx>=0; idx-- )); do
  REV_TOOL_LIST+=("${TOOL_LIST[$idx]}")
done

if [[ "$SKIP_REDUCE_MOTION" -eq 1 ]]; then
  TASK_COUNT=15
  EXPECTED_TASKS="$EXPECTED_AUTO_TASKS"
else
  TASK_COUNT=16
  EXPECTED_TASKS="$EXPECTED_ALL_TASKS"
fi

# Populate ROUND_TOOLS array directly (never redirects stdin, so interactive read -r stays bound to terminal).
ROUND_TOOLS=()
set_round_tools() {
  local round_num="$1"
  if (( round_num % 2 == 1 )); then
    ROUND_TOOLS=("${TOOL_LIST[@]}")
  else
    ROUND_TOOLS=("${REV_TOOL_LIST[@]}")
  fi
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "=== DRY RUN (schedule only; no preflight or trials executed) ==="
  echo "User:      $CURRENT_USER"
  echo "Model:     $MODEL"
  echo "Runs:      $RUNS"
  echo "Tasks:     $TASK_COUNT ($((TASK_COUNT * RUNS)) trials/tool)"
  echo "Tools:     ${TOOL_LIST[*]}"
  echo "Bench dir: ${BENCH_DIR:-<not set>}"
  echo "Out dir:   $OUT_DIR"
  echo ""
  echo "Planned alternating ABBA execution order (odd rounds forward, even rounds reversed):"
  for (( r=1; r<=RUNS; r++ )); do
    set_round_tools "$r"
    for t in "${ROUND_TOOLS[@]}"; do
      echo "  [Auto round $r/$RUNS] caffeinate -i $PYTHON_BIN run.py --tool $t --model $MODEL --tasks $AUTO_TASKS --runs 1"
    done
  done
  if [[ "$SKIP_REDUCE_MOTION" -eq 0 ]]; then
    for (( r=1; r<=RUNS; r++ )); do
      set_round_tools "$r"
      for t in "${ROUND_TOOLS[@]}"; do
        echo "  [Task 06 round $r/$RUNS] (verify reduceMotion==0) caffeinate -i $PYTHON_BIN run.py --tool $t --model $MODEL --tasks $MANUAL_RESET_TASK --runs 1"
      done
    done
  fi
  echo "  [Summary] $PYTHON_BIN $SCRIPT_DIR/summarize_results.py <run-jsonls> --expected-runs $RUNS --expected-tools $TOOLS --expected-tasks $EXPECTED_TASKS --strict-complete --json-out $OUT_DIR/head_to_head_${TASK_COUNT}x${RUNS}.json --md-out $OUT_DIR/scorecard.md"
  exit 0
fi

if [[ -z "$BENCH_DIR" || ! -f "$BENCH_DIR/run.py" ]]; then
  echo "ERROR: --bench-dir must point to a PrithviSeran/mac-agent-bench checkout containing run.py" >&2
  exit 2
fi

read_reduce_motion() {
  local out rc=0
  out="$(defaults read com.apple.universalaccess reduceMotion 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    printf '%s\n' "$out"
    return 0
  fi
  if [[ "$out" == *"does not exist"* ]]; then
    printf '0\n'
    return 0
  fi
  echo "ERROR: Failed to read com.apple.universalaccess reduceMotion (rc=$rc): $out" >&2
  return 1
}

# Preflight checks
echo "=== Preflight checks ==="
command -v claude >/dev/null || { echo "ERROR: claude CLI not on PATH" >&2; exit 2; }
command -v mac-use-mcp >/dev/null || { echo "ERROR: mac-use-mcp not on PATH (run INSTALL=1 ./build.sh)" >&2; exit 2; }
"$PYTHON_BIN" -c "import Quartz" 2>/dev/null || {
  echo "ERROR: $PYTHON_BIN cannot import Quartz (install pyobjc-framework-quartz so cursor tracking is active)" >&2
  exit 2
}

# Sync latest mac-use adapter into mac-agent-bench
mkdir -p "$BENCH_DIR/adapters" "$BENCH_DIR/results"
cp "$SCRIPT_DIR/adapter.json" "$BENCH_DIR/adapters/mac-use.json"

# Validate every selected adapter exists and its MCP command is resolvable (no unexpanded '~')
for t in "${TOOL_LIST[@]}"; do
  adapter_file="$BENCH_DIR/adapters/$t.json"
  if [[ ! -f "$adapter_file" ]]; then
    echo "ERROR: Missing adapter $adapter_file" >&2
    exit 2
  fi
  "$PYTHON_BIN" - "$adapter_file" <<'PY'
import json, os, shutil, sys
p = sys.argv[1]
cfg = json.loads(open(p, encoding="utf-8").read())
servers = cfg.get("mcp", {}).get("mcpServers", {})
if not servers:
    sys.exit(f"ERROR: {p} defines no mcp.mcpServers")
for name, srv in servers.items():
    cmd = str(srv.get("command", ""))
    if not cmd:
        sys.exit(f"ERROR: {p} server '{name}' has empty command")
    if cmd.startswith("~"):
        sys.exit(f"ERROR: {p} server '{name}' uses unexpanded '~' in command ({cmd}); use an absolute path")
    if os.path.isabs(cmd):
        if not (os.path.isfile(cmd) and os.access(cmd, os.X_OK)):
            sys.exit(f"ERROR: {p} server '{name}' command is not executable: {cmd}")
    elif shutil.which(cmd) is None:
        sys.exit(f"ERROR: {p} server '{name}' command not found on PATH: {cmd}")
PY
done

# Verify Reduce Motion starts OFF before beginning
if [[ "$SKIP_REDUCE_MOTION" -eq 0 ]]; then
  RM_VAL="$(read_reduce_motion)" || exit 2
  if [[ "$RM_VAL" != "0" ]]; then
    echo "ERROR: Reduce Motion is currently ON ($RM_VAL). Turn it OFF in System Settings > Accessibility > Display first." >&2
    exit 2
  fi
fi

mkdir -p "$OUT_DIR"
COLLECTED=()
FAILED_SLICES=()

run_slice() {
  local tool="$1"
  local tasks="$2"
  local n="$3"
  local label="$4"
  local before after rc=0
  before="$(ls -1 "$BENCH_DIR/results/"*-"$tool".jsonl 2>/dev/null | grep -v '\.stream\.jsonl$' || true)"
  echo ">>> [$label] tool=$tool tasks=$tasks runs=$n"
  (cd "$BENCH_DIR" && PATH="$HOME/.local/bin:$PATH" caffeinate -i "$PYTHON_BIN" run.py --tool "$tool" --model "$MODEL" --tasks "$tasks" --runs "$n" </dev/null) || rc=$?
  after="$(ls -1 "$BENCH_DIR/results/"*-"$tool".jsonl 2>/dev/null | grep -v '\.stream\.jsonl$' || true)"
  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    if ! printf '%s\n' "$before" | grep -Fxq "$f"; then
      COLLECTED+=("$tool=$f")
    fi
  done <<< "$after"
  if [[ "$rc" -ne 0 ]]; then
    echo "WARNING: slice [$label] tool=$tool exited with code $rc; continuing sweep and preserving any written JSONL." >&2
    FAILED_SLICES+=("$label:$tool:rc=$rc")
  fi
}

echo "=== Phase 1: Alternating ABBA automated rounds ($AUTO_TASKS, n=$RUNS) ==="
for (( r=1; r<=RUNS; r++ )); do
  set_round_tools "$r"
  for t in "${ROUND_TOOLS[@]}"; do
    run_slice "$t" "$AUTO_TASKS" 1 "auto-$r/$RUNS"
  done
done

if [[ "$SKIP_REDUCE_MOTION" -eq 0 ]]; then
  echo "=== Phase 2: Alternating ABBA Task 06 (Reduce Motion, n=$RUNS, manual TCC reset between trials) ==="
  for (( r=1; r<=RUNS; r++ )); do
    set_round_tools "$r"
    for t in "${ROUND_TOOLS[@]}"; do
      while true; do
        RM_VAL="$(read_reduce_motion)" || exit 2
        [[ "$RM_VAL" == "0" ]] && break
        echo "Action required: turn OFF Reduce Motion (System Settings > Accessibility > Display), then press Enter (round $r/$RUNS for $t)..."
        if ! read -r _; then
          echo "ERROR: EOF while waiting for manual Reduce Motion reset (round $r/$RUNS for $t)." >&2
          exit 2
        fi
      done
      run_slice "$t" "$MANUAL_RESET_TASK" 1 "task06-$r/$RUNS"
    done
  done
fi

BENCH_SHA="$(git -C "$BENCH_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
CHIP="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'Apple Silicon')"

echo "=== Summarizing & sanitizing ${#COLLECTED[@]} result files ==="
SUM_RC=0
if [[ "${#COLLECTED[@]}" -eq 0 ]]; then
  echo "ERROR: No result JSONL files were collected." >&2
  exit 1
fi
"$PYTHON_BIN" "$SCRIPT_DIR/summarize_results.py" \
  "${COLLECTED[@]}" \
  --machine "$CHIP" \
  --model "$MODEL" \
  --bench-commit "$BENCH_SHA" \
  --expected-runs "$RUNS" \
  --expected-tools "$TOOLS" \
  --expected-tasks "$EXPECTED_TASKS" \
  --strict-complete \
  --json-out "$OUT_DIR/head_to_head_${TASK_COUNT}x${RUNS}.json" \
  --md-out "$OUT_DIR/scorecard.md" || SUM_RC=$?

echo "Sanitized summary written to:"
echo "  $OUT_DIR/head_to_head_${TASK_COUNT}x${RUNS}.json"
echo "  $OUT_DIR/scorecard.md"

if [[ "${#FAILED_SLICES[@]}" -gt 0 ]]; then
  echo "WARNING: ${#FAILED_SLICES[@]} slice(s) exited non-zero: ${FAILED_SLICES[*]}" >&2
  exit 1
fi
exit "$SUM_RC"
