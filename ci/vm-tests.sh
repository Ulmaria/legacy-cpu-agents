#!/usr/bin/env bash
# Runs inside a VM whose CPU is an emulated Core 2 (workflow "6. Whole system"), after install.sh: uses bun,
# opencode and cline the way a person would, including the separate programs they start. Any illegal instruction,
# in any process, also lands in the kernel log, which the workflow checks afterwards.
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH" OPENCODE_DISABLE_AUTOUPDATE=1 CLINE_NO_AUTO_UPDATE=1
failed=0
step() { echo; echo "=== $*"; }
check() {   # check <what> <command...>
  local what=$1 rc=0; shift
  "$@" || rc=$?
  if [ $rc -eq 0 ]; then echo "PASS  $what"; else echo "FAIL  $what (exit $rc)"; failed=1; fi
}
# tui <seconds> <program...>: a full-screen program in a pseudo-terminal; it must still be running when stopped
# (exit 124) and must have drawn something.
tui() {
  local secs=$1 log rc bytes; shift
  log=$(mktemp)
  TERM=xterm-256color setsid --wait timeout --signal=TERM --kill-after=20 "$secs" \
    script -qefc "stty cols 120 rows 40; exec $*" /dev/null >"$log" 2>&1 < <(sleep $((secs + 40)))
  rc=$?
  bytes=$(wc -c <"$log")
  echo "exit $rc, $bytes bytes drawn"
  tr -d '\033' <"$log" | sed 's/\[[0-9;?]*[a-zA-Z]//g' | tr -s ' \n' | tail -c 600; echo
  ! grep -qE 'Illegal instruction|SIGILL|panic\(' "$log" && { [ $rc -eq 124 ] || [ $rc -eq 0 ]; } && [ "$bytes" -ge 200 ]
}

# STRESS=<n>: an intermittent abort, "Unexpected code block in DFG->FTL tier-up", was seen here in both apps, even in
# `opencode --version`. Start each program n times with JavaScriptCore's top optimizing tier (FTL) on and n times with
# it off and count the failures, and do the same with the previous builds (Bun 1.4.4) to see whether it is new.
if [ "${STRESS:-0}" -gt 0 ]; then
  step "stress: $STRESS starts each, FTL on and off"
  old=$(mktemp -d)
  base=https://github.com/Ulmaria/legacy-cpu-agents/releases/download
  curl -fsSL "$base/opencode-v1.19.4-legacy/opencode-linux-x64-legacy.tar.gz" | tar -xz -C "$old" || true
  curl -fsSL "$base/cline-v3.0.73-legacy/cline-linux-x64-legacy.tar.gz" | tar -xz -C "$old" || true
  # On a CPU that can run them, the official builds too: if they fail the same way here, the cause is not our rebuild.
  official=()
  if grep -qw avx2 /proc/cpuinfo; then
    mkdir -p "$old/official" && cd "$old/official" || exit 1
    curl -fsSL https://github.com/anomalyco/opencode/releases/download/v2.4.2/opencode-linux-x64.tar.gz | tar -xz || true
    curl -fsSL -o bun.zip https://github.com/oven-sh/bun/releases/download/bun-v1.4.5/bun-linux-x64.zip && python3 -c "import zipfile;zipfile.ZipFile('bun.zip').extractall('.')" && chmod +x bun-linux-x64/bun
    oc=$(find . -name opencode -type f | head -1)
    [ -n "$oc" ] && chmod +x "$oc" && official+=("$PWD/$oc")
    [ -x bun-linux-x64/bun ] && official+=("$PWD/bun-linux-x64/bun")
    cd - >/dev/null || exit 1
    echo "official builds for comparison: ${official[*]}"
  fi
  for app in opencode cline bun "$old/opencode" "$old/cli-linux-x64/bin/cline" "${official[@]}"; do
    [ -x "$(command -v "$app")" ] || { echo "STRESS  $app  missing"; continue; }
    for ftl in 1 0; do
      bad=0 aborts=0
      for i in $(seq 1 "$STRESS"); do
        if ! BUN_JSC_useFTLJIT=$ftl timeout 120 "$app" --version >/tmp/stress.log 2>&1; then
          bad=$((bad + 1))
          grep -q 'tier-up' /tmp/stress.log && aborts=$((aborts + 1))
          [ $bad -le 3 ] && { grep -aE 'panic|error|Segmentation|tier-up|Illegal|abort' /tmp/stress.log | head -5; tail -c 500 /tmp/stress.log; echo; }
        fi
      done
      echo "STRESS  $app  FTL=$ftl  failed $bad of $STRESS (tier-up aborts: $aborts)"
    done
  done
  exit 0
fi

step "versions"
check "bun --version" bun --version
check "opencode --version" opencode --version
check "cline --version" cline --version

step "bun: run a script, install a package, bundle"
work=$(mktemp -d) && cd "$work" || exit 1
cat > t.ts <<'EOF'
import { Database } from "bun:sqlite"
const db = new Database(":memory:"); db.run("create table t(x)"); db.run("insert into t values (1),(2)")
const hash = new Bun.CryptoHasher("sha256").update("legacy").digest("hex")
const zipped = Bun.gzipSync(Buffer.from("x".repeat(100000)))
console.log(db.query("select sum(x) s from t").get(), hash.slice(0, 12), zipped.length, Math.round(2.5), [3, 1, 2].sort())
const r = await fetch("https://example.com"); console.log("fetch", r.status)
EOF
check "bun run (sqlite, hashing, gzip, TLS fetch)" bun run t.ts
check "bun add" bun add --silent is-odd
check "bun build" bun build t.ts --outdir out --target bun

step "opencode: commands"
check "opencode models" bash -c 'opencode models --standalone | head -3'
check "opencode debug paths" opencode debug paths

step "opencode: the file finder (fff) and the terminal service (opencode-pty), which opencode embeds"
# Their published packages, the same versions opencode 2.x embeds.
check "fetch the packages" bun add --silent @ff-labs/fff-bun @ff-labs/fff-bin-linux-x64-gnu @opencode/pty-linux-x64-gnu
cat > fff.ts <<'EOF'
import { FileFinder } from "@ff-labs/fff-bun"
const made = FileFinder.create({ basePath: "/usr/share/doc" })
if (!made.ok) throw new Error(made.error)
const picker = made.value
for (let i = 0; i < 300 && picker.isScanning(); i++) await Bun.sleep(100)
const found = picker.fileSearch("copyright")
if (!found.ok) throw new Error(found.error)
console.log("fff found", found.value.items.length, "files, first:", found.value.items[0]?.relativePath)
if (found.value.items.length === 0) throw new Error("fff found nothing")
picker.destroy()
EOF
check "fff: index a folder and search it" bun run fff.ts
pty=$(find node_modules -name opencode-pty -type f | head -1)
if [ -n "$pty" ]; then
  chmod +x "$pty"
  # The playground starts the daemon (a second process), opens a terminal in it, lists, and stops everything.
  check "opencode-pty: daemon + a terminal" bash -c "printf 'demo\nlist\nquit\n' | timeout 180 '$pty' play --name vmtest"
else
  echo "FAIL  opencode-pty not found in its package"; failed=1
fi

step "opencode: background service (a separate process the full-screen interface talks to)"
check "opencode service start" timeout 300 opencode service start
sleep 30
check "opencode service status" timeout 120 opencode service status
find "$HOME/.local/share/opencode" "$HOME/.local/state/opencode" -name '*.log' 2>/dev/null | head -5 | while read -r f; do
  echo "--- $f"; tail -25 "$f"
done

step "opencode: full-screen interface"
check "opencode TUI stays up and draws (background service)" tui 150 opencode
check "opencode TUI stays up and draws (--standalone)" tui 150 opencode --standalone
timeout 120 opencode service stop || true

step "cline: hub daemon and full-screen interface"
check "cline hub start" cline hub start
sleep 20
check "cline hub status" bash -c 'cline hub status | tee /dev/stderr | grep -q "\"running\": *true"'
cline hub stop || true
mkdir -p "$work/proj" && cd "$work/proj" || exit 1
check "cline TUI stays up and draws" tui 150 cline

echo
[ $failed -eq 0 ] && echo "ALL PASSED" || echo "SOME FAILED"
exit $failed
