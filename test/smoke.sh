#!/usr/bin/env bash
# Everything checkable without a container runtime. CI runs this on macos-latest for bash 3.2.
set -uo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 1
ROOT="$(pwd -P)"
FIX="$HOME/.airlock-smoke" # under $HOME: only $HOME, /Users, /Volumes pass
STUB="$FIX/stub"
fails=0

ok() { printf '  ok    %s\n' "$*"; }
bad() {
  printf '  FAIL  %s\n' "$*"
  fails=$((fails + 1))
}
head_() { printf '\n%s\n' "$*"; }

trap 'rm -rf "$FIX"' EXIT

# Linux CI and Linux contributors would otherwise stop at the platform guard.
mkdir -p "$STUB"
printf '#!/bin/sh\n[ "$1" = -s ] && echo Darwin || exec /usr/bin/uname "$@"\n' > "$STUB/uname"
printf '#!/bin/sh\nexit 1\n' > "$STUB/noengine"
chmod 0755 "$STUB/uname" "$STUB/noengine"
# jq lives in Homebrew, which the stock PATH below drops, so link the caller's copy in.
jq_bin="$(command -v jq 2> /dev/null)" && ln -sf "$jq_bin" "$STUB/jq"
BIN="$STUB:/usr/bin:/bin"

# Stock macOS PATH and no inherited environment, which is how the launcher must survive.
airlock() {
  env -i PATH="$BIN" HOME="$HOME" AIRLOCK_ENGINE=noengine \
    CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" /bin/bash "$ROOT/airlock" "$@" 2>&1
}

expect_die() {
  local want="$1"
  shift
  local out
  out="$(airlock "$@")"
  case "$out" in
    *"$want"*) ok "$* -> $want" ;;
    *) bad "$* -> expected '$want', got: $(printf '%s' "$out" | head -1)" ;;
  esac
}

head_ "syntax"
for f in airlock lib/seed.sh entrypoint.sh install.sh test/smoke.sh; do
  if /bin/bash -n "$f" 2> /dev/null; then ok "$f parses"; else bad "$f does not parse"; fi
done

head_ "platform guard"
# pipefail would report the launcher's own exit status, not grep's, so capture first.
guard="$(env -i PATH=/usr/bin:/bin HOME="$HOME" /bin/bash "$ROOT/airlock" --help 2>&1)"
case "$guard" in
  *"macOS only"*) ok "dies on a non-Darwin uname" ;;
  *"usage: airlock"*) ok "host is Darwin, guard lets it through" ;;
  *) bad "guard: $(printf '%s' "$guard" | head -1)" ;;
esac

head_ "--help"
help="$(airlock --help)"
case "$help" in *'usage: airlock'*) ok "prints usage" ;; *) bad "no usage" ;; esac
for flag in --config --self-update --uninstall --shell --no-yolo --add-dir-rw --add-dir-ro --reset; do
  case "$help" in *"$flag"*) ok "documents $flag" ;; *) bad "$flag undocumented" ;; esac
done

head_ "clone guards"
expect_die "not a clone" --self-update
expect_die "not a clone" --uninstall

head_ "installed layout"
inst="$FIX/home/.airlock"
mkdir -p "$inst/bin" "$inst/lib"
cp "$ROOT/airlock" "$inst/bin/airlock"
cp "$ROOT/lib/seed.sh" "$inst/lib/seed.sh"
out="$(env -i PATH="$BIN" HOME="$FIX/home" AIRLOCK_ENGINE=noengine AIRLOCK_IMAGE=airlock:latest \
  /bin/bash "$inst/bin/airlock" --self-update 2>&1)"
case "$out" in
  *"pulls from GHCR"*) ok "sources the installed seed.sh, refuses a local image" ;;
  *) bad "installed --self-update: $(printf '%s' "$out" | head -1)" ;;
esac

head_ "config folder"
for bad_dir in "$HOME" / relative/path "$(dirname "$HOME")"; do
  out="$(env -i PATH="$BIN" HOME="$HOME" AIRLOCK_CONFIG_DIR="$bad_dir" /bin/bash "$ROOT/airlock" --help 2>&1)"
  case "$out" in *"AIRLOCK_CONFIG_DIR=$bad_dir"*) ok "refuses AIRLOCK_CONFIG_DIR=$bad_dir" ;;
    *) bad "AIRLOCK_CONFIG_DIR=$bad_dir: $(printf '%s' "$out" | head -1)" ;; esac
done
mkdir -p "$FIX/home/cfg/skills"
out="$(env -i PATH="$BIN" HOME="$FIX/home" AIRLOCK_ENGINE=noengine AIRLOCK_CONFIG_DIR="$FIX/home/cfg" \
  /bin/bash "$ROOT/airlock" --reset 2>&1)"
[[ ! -e "$FIX/home/cfg" ]] && ok "--reset removes the config folder" || bad "--reset left $FIX/home/cfg"
mkdir -p "$inst/mount/claude"
out="$(env -i PATH="$BIN" HOME="$FIX/home" /bin/bash "$inst/bin/airlock" --uninstall 2>&1)"
[[ -d "$inst/mount/claude" && ! -e "$inst/bin" ]] && ok "--uninstall keeps mount/" \
  || bad "--uninstall: $(printf '%s' "$out" | head -1)"

# Records the run instead of starting a container.
printf '#!/bin/sh\ncase "$1" in version) echo linux/arm64 ;; run) printf "%%s\\n" "$@" > "$DUMP_ARGS" ;; esac\n' \
  > "$STUB/dumpengine"
chmod 0755 "$STUB/dumpengine"
mkdir -p "$FIX/h2/drive/claude" "$FIX/h2/repo" "$FIX/h2/.airlock/mount"
ln -s "$FIX/h2/drive/claude" "$FIX/h2/.airlock/mount/claude"
(cd "$FIX/h2/repo" && env -i PATH="$BIN" HOME="$FIX/h2" AIRLOCK_ENGINE=dumpengine \
  DUMP_ARGS="$FIX/run-args.txt" /bin/bash "$ROOT/airlock" < /dev/null > "$FIX/run-out.txt" 2>&1)
grep -q "type=bind,src=$(cd "$FIX/h2/drive/claude" && pwd -P),dst=$FIX/h2/.claude" "$FIX/run-args.txt" 2> /dev/null \
  && ok "a symlinked config folder mounts its target" || bad "symlinked config folder: $(tail -1 "$FIX/run-out.txt")"

head_ "--env"
expect_die "is not a variable name" --env "1BAD=x"
expect_die "is not a variable name" --env "a-b=x"
expect_die "needs NAME=value" --env
out="$(airlock --env AIRLOCK_SMOKE_UNSET)"
case "$out" in *"unset on the host, skipped"*) ok "bare --env of an unset var skips" ;;
  *) bad "bare --env: $(printf '%s' "$out" | head -1)" ;; esac

head_ "--add-dir"
mkdir -p "$FIX/repo" "$FIX/conf"
expect_die "not a directory" --add-dir "$FIX/does-not-exist"
expect_die "refusing /" --add-dir /
expect_die "refusing \$HOME" --add-dir "$HOME"
# Own config dir, since a runner has no ~/.claude and the die is on the resolved path.
CLAUDE_CONFIG_DIR="$FIX/conf" expect_die "collides with the config" --add-dir "$FIX/conf"
expect_die "outside the paths" --add-dir /etc
expect_die "needs a directory" --add-dir-ro
out="$(airlock --add-dir-rw "$FIX/repo" --add-dir-ro "$FIX/repo")"
case "$out" in *"cannot reach noengine"*) ok "valid dirs get past parsing" ;;
  *) bad "valid dirs: $(printf '%s' "$out" | head -1)" ;; esac

head_ "seed detection and copy"
if ! tar --no-mac-metadata -cf /dev/null -C "$FIX" . 2> /dev/null; then
  echo "  skip  this tar has no --no-mac-metadata, so it is not the bsdtar airlock targets"
  head_ "result"
  [[ "$fails" == 0 ]] && echo "  all checks passed (seed copy skipped)" || echo "  $fails failed"
  exit $((fails > 0))
fi

# The layout that breaks naive implementations: symlinks into a flat dir, plus a dangling one.
mkdir -p "$FIX/flat/skills/a" "$FIX/dot"
printf '{"statusLine":{"command":"%s/flat/status.sh"}}' "$FIX" > "$FIX/flat/settings.json"
printf '#!/bin/sh\necho hi\n' > "$FIX/flat/status.sh"
chmod 0755 "$FIX/flat/status.sh"
printf '# md\n' > "$FIX/flat/CLAUDE.md"
printf 'x\n' > "$FIX/flat/skills/a/SKILL.md"
printf '{"mcpServers":{"one":{"command":"npx"}},"userID":"must-not-travel"}' > "$FIX/dot/.claude.json"
for n in settings.json CLAUDE.md skills; do ln -s "$FIX/flat/$n" "$FIX/dot/$n"; done
ln -s "$FIX/flat/gone" "$FIX/dot/hooks"            # top level: never offered at all
ln -s "$FIX/flat/gone" "$FIX/flat/skills/a/broken" # nested under a symlinked dir: must be excluded

seed_out="$(
  exec 2>&1 # log() and die() write to stderr
  export PATH="$BIN"
  cd "$ROOT" || exit 1
  log() { echo "airlock: $*" >&2; }
  die() {
    log "$*"
    exit 1
  }
  HOST_CLAUDE="$FIX/dot" HOST_CLAUDE_JSON="$FIX/dot/.claude.json"
  CONFIG_FILE="$FIX/prefs" CONFIG_MOUNT="$FIX/x" BOX_CLAUDE="$HOME/.claude"
  MOUNT_GIT=0 MOUNT_KUBE=0 MOUNT_SSH=0 MOUNT_DOCKER_SOCK=0
  . lib/seed.sh
  CONFIG_FILE="$FIX/prefs"
  seed_load_prefs
  CONFIG_FILE="$FIX/prefs"
  HOST_CLAUDE="$FIX/dot"
  HOST_CLAUDE_JSON="$FIX/dot/.claude.json"
  seed_detect
  for ((i = 0; i < ${#i_name[@]}; i++)); do
    [[ "${i_kind[$i]}" == mount ]] || i_on[i]=1 # everything copyable, including MCP
  done
  seed_apply
)"

case "$seed_out" in *"dangling symlink skills/a/broken"*) ok "nested dangling link excluded" ;;
  *) bad "nested dangling link not excluded" ;; esac
case "$seed_out" in *"dangling symlink hooks"*) bad "top-level dangling link was offered" ;;
  *) ok "top-level dangling link not offered" ;; esac

if [[ -d "$FIX/x" ]]; then
  for want in settings.json CLAUDE.md skills/a/SKILL.md host-scripts/status.sh .mcp-seed.json; do
    [[ -e "$FIX/x/$want" ]] && ok "copied $want" || bad "missing $want"
  done
  [[ -z "$(find "$FIX/x" -type l)" ]] && ok "no symlinks survived" || bad "a symlink survived"
  [[ -e "$FIX/x/skills/a/broken" ]] && bad "the broken link was copied" || ok "broken link left out"
  grep -q '"one"' "$FIX/x/.mcp-seed.json" && ok "mcpServers carried" || bad "mcpServers missing"
  grep -q 'must-not-travel' "$FIX/x/.mcp-seed.json" \
    && bad "the rest of .claude.json leaked" || ok "only mcpServers copied"
  grep -q "$HOME/.claude/host-scripts/status.sh" "$FIX/x/settings.json" \
    && ok "statusLine path rewritten" || bad "statusLine path not rewritten"
else
  bad "nothing copied into the config folder"
fi

grep -q 'mcpServers' "$FIX/prefs" && ok "answers saved" || bad "answers not saved"

head_ "result"
if [[ "$fails" == 0 ]]; then echo "  all checks passed"; else echo "  $fails failed"; fi
exit $((fails > 0))
