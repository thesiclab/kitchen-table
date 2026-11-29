#!/usr/bin/env bash
# install.sh: install kitchen-table for the members listed in a config file.
#   sudo bash install.sh CONFIG.json
#
# Steps: checks -> printed plan -> "Go ahead? [y/N]" -> undo script written first -> apply -> TEST -> verify.
# If any TEST step fails, the script runs its undo at once and says so.
#
# What it installs:
#   a. /usr/local/bin/kitchen (root 0755, a copy of kitchen.py) and two symlinks to it, kitchen-hook and
#      kitchen-wait (the name picks the mode). Nothing runs them until a member adds them to their own Claude Code
#      settings. This script never opens anyone's home.
#   b. /etc/kitchen-table/config.json (root 0644): a copy of CONFIG.json (members, table root, limits).
#   c. The table: <root> (0750 root) with one inbox folder per member and handoffs/, each 1770 root with ACLs:
#      every member may write in every folder and read every note; the sticky bit means each deletes only their
#      own. People who are not members get nothing.
#   TEST: the unit tests; the installed tool, kitchen-hook and kitchen-wait as members on the real folders (one
#   TEST note appears in the first member's inbox for a moment and is removed); the ACLs (write, read, no delete
#   of another member's file, nothing for a non-member).
#
# Needs: Linux, python3 (3.8 or later), inotifywait (package inotify-tools), setfacl and getfacl (package acl), a
# file system with POSIX ACLs. The script checks for them and installs no packages.
# The undo script lands in /var/lib/kitchen-table/. It keeps every note: a folder with notes in it stays.
#
# Simulation (unprivileged, never touches the system): bash sim-install.sh [pass|fail|undo|again|badconfig|no]
# shellcheck disable=SC2015 # ok/fail only echo, so "A && ok || fail" is safe
set -euo pipefail
umask 022
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-}"
SIMULATE="${SIMULATE:-0}"
ASSUME_YES=0
CONF_SRC=""
for arg in "$@"; do
	case "$arg" in
	--yes) ASSUME_YES=1 ;;
	-h | --help) sed -n '2,26p' "$0"; exit 0 ;;
	-*) echo "unknown option: $arg" >&2; exit 2 ;;
	*) [[ -z "$CONF_SRC" ]] && CONF_SRC="$arg" || { echo "one config file only" >&2; exit 2; } ;;
	esac
done
[[ -n "$CONF_SRC" ]] || { echo "usage: sudo bash install.sh CONFIG.json   (see examples/config.example.json)" >&2; exit 2; }

say() { echo "==> $*"; }
info() { echo "    $*"; }
FAILS=0
ok() { info "ok   $*"; }
fail() { info "FAIL $*"; FAILS=$((FAILS + 1)); }
stop_if_failed() { if [[ "$FAILS" -gt 0 ]]; then echo; echo "STOP: $FAILS check(s) failed. Nothing was changed."; exit 1; fi; }

if [[ "$SIMULATE" == 1 ]]; then
	[[ -n "$ROOT" && "$ROOT" != / && -d "$ROOT" ]] || { echo "STOP: SIMULATE=1 needs ROOT=<existing temp dir>" >&2; exit 1; }
	say "SIMULATION: writing under $ROOT; system commands come from the simulation's stubs"
else
	[[ "$ASSUME_YES" == 0 ]] || { echo "STOP: --yes is only for the simulation" >&2; exit 1; }
	[[ -z "$ROOT" ]] || { echo "STOP: ROOT is only for the simulation" >&2; exit 1; }
fi

TS="$(date +%Y%m%dT%H%M%S)"
BIN="$ROOT/usr/local/bin"
ETC="$ROOT/etc/kitchen-table"
CONF="$ETC/config.json"
STATE="$ROOT/var/lib/kitchen-table"
UNDO="$STATE/undo-$TS.sh"
SRC="$HERE/kitchen.py"
LOCK="$ROOT/run/lock/kitchen-table-install.lock"

# ------------------------------------------------------------------ 1. checks
say "1/6 checks"
if [[ "$SIMULATE" != 1 ]]; then
	[[ "$(id -u)" -eq 0 ]] && ok "running as root" || fail "run as root (sudo bash install.sh ...)"
fi
[[ "$(uname -s)" == Linux ]] && ok "Linux" || fail "kitchen-table needs Linux (inotify, ACLs, /proc)"
if command -v python3 >/dev/null && python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
	ok "python3 $(python3 -I -c 'import platform; print(platform.python_version())')"
else fail "python3 3.8 or later is missing"; fi
[[ -f "$SRC" && -f "$HERE/tests/test_kitchen.py" ]] && ok "sources: kitchen.py and tests/" || fail "kitchen.py or tests/ missing next to install.sh"
[[ -x /usr/bin/python3 ]] && ok "/usr/bin/python3 exists (the tool's first line)" || fail "/usr/bin/python3 missing (the tool's first line names it)"
for c in setfacl getfacl flock; do
	command -v "$c" >/dev/null && ok "$c found" || fail "$c missing (setfacl and getfacl: package acl; flock: util-linux)"
done
stop_if_failed

TSV="$(python3 -I "$SRC" check-config --tsv "$CONF_SRC" 2>&1)" && ok "the config is valid: $CONF_SRC" \
	|| { fail "the config is not valid: $TSV"; stop_if_failed; }
TABLE="$(awk -F'\t' '$1 == "root" {print $2}' <<<"$TSV")"
IW="$(awk -F'\t' '$1 == "inotifywait" {print $2}' <<<"$TSV")"
NAMES=(); LOGINS=(); INBOXES=()
while IFS=$'\t' read -r kind name login inbox exempt; do
	[[ "$kind" == member ]] || continue
	NAMES+=("$name"); LOGINS+=("$login"); INBOXES+=("$inbox")
	info "     member $name (login $login, inbox $inbox/)$([[ "$exempt" == exempt ]] && echo ", exempt from the note limits")"
done <<<"$TSV"
while IFS=$'\t' read -r kind text; do
	[[ "$kind" == warning ]] && info "WARN $text"
done <<<"$TSV"
FOLDERS=("${INBOXES[@]}" handoffs)
if [[ "$SIMULATE" == 1 ]]; then
	# the simulation's config points the table into the temp root; anything else would touch the live system
	[[ "$TABLE" == "$ROOT"/* ]] && ok "the table root lies under the simulation root" || fail "SIMULATE: the config's root must lie under $ROOT"
else
	case "$TABLE" in
	/srv/* | /var/* | /opt/* | /home/* | /data/* | /mnt/*) ok "table root $TABLE" ;;
	*) fail "table root $TABLE: put it under /srv, /var, /opt, /home, /data or /mnt" ;;
	esac
fi
[[ -d "$(dirname "$TABLE")" ]] && ok "$(dirname "$TABLE") exists" || fail "$(dirname "$TABLE") does not exist"
for i in "${!LOGINS[@]}"; do
	getent passwd "${LOGINS[$i]}" >/dev/null 2>&1 && ok "user ${LOGINS[$i]} exists (${NAMES[$i]})" || fail "no user ${LOGINS[$i]} (${NAMES[$i]})"
done
[[ -x "$IW" ]] && ok "inotifywait at $IW" || fail "$IW missing (install inotify-tools, or set inotifywait in the config)"
for p in "$BIN/kitchen" "$BIN/kitchen-hook" "$BIN/kitchen-wait" "$CONF" "$TABLE"; do
	[[ -e "$p" || -L "$p" ]] && fail "$p exists already (installed before? run its undo first)" || ok "$p not present"
done
mkdir -p "$(dirname "$LOCK")"
exec 9>>"$LOCK"
flock -n 9 && ok "took the install lock" || fail "another kitchen-table install is running"
stop_if_failed

# ------------------------------------------------------------------ 2. plan
say "2/6 plan"
echo "    a. $BIN/kitchen (root 0755) and symlinks $BIN/kitchen-hook, $BIN/kitchen-wait"
echo "    b. $CONF (root 0644), a copy of $CONF_SRC"
echo "    c. $TABLE (0750) and, each 1770 with ACLs for ${#LOGINS[@]} members: ${FOLDERS[*]}"
echo "    TEST: unit tests, the tool and both hooks as members, the ACLs. One TEST note appears in"
echo "    ${INBOXES[0]}/ for a moment and is removed. Nobody's home or Claude Code settings are changed."
echo "    Undo script (written before any change): $UNDO"
if [[ "$ASSUME_YES" != 1 ]]; then
	printf "Go ahead? [y/N] "
	read -r ans || ans=""
	[[ "$ans" == y || "$ans" == Y ]] || { echo "Stopped. Nothing was changed."; exit 0; }
fi

# ------------------------------------------------------------------ 3. undo script first
say "3/6 writing the undo script first"
mkdir -p "$STATE"
chmod 0700 "$STATE"
SRC_SUM="$(sha256sum "$SRC" | cut -d' ' -f1)"
CONF_SUM="$(sha256sum "$CONF_SRC" | cut -d' ' -f1)"
ETC_NEW=0; [[ -d "$ETC" ]] || ETC_NEW=1
q() { printf '%q' "$1"; }
{
	cat <<EOF
#!/usr/bin/env bash
# Undo of the kitchen-table install of $TS (written by install.sh). Self-contained.
set -uo pipefail
echo "Will: remove $(q "$BIN")/kitchen, kitchen-hook and kitchen-wait and $(q "$CONF") (when they are still the"
echo "      ones installed), and the table folders under $(q "$TABLE") that hold no files. Every note stays:"
echo "      a folder with files in it is kept, with its permissions. Nobody's home is touched."
if [[ "\${1:-}" != --yes ]]; then printf "Go ahead? [y/N] "; read -r ans; [[ "\$ans" == y || "\$ans" == Y ]] || { echo "Stopped. Nothing was changed."; exit 0; }; fi
B=$(q "$BIN")
for l in kitchen-hook kitchen-wait; do
	if [[ -L "\$B/\$l" && "\$(readlink "\$B/\$l")" == kitchen ]]; then rm -f "\$B/\$l"; echo "removed \$B/\$l"
	elif [[ -e "\$B/\$l" || -L "\$B/\$l" ]]; then echo "KEPT \$B/\$l: not the symlink install.sh made"; fi
done
if [[ -f "\$B/kitchen" ]]; then
	if [[ "\$(sha256sum "\$B/kitchen" | cut -d' ' -f1)" == $SRC_SUM ]]; then rm -f "\$B/kitchen"; echo "removed \$B/kitchen"
	else echo "KEPT \$B/kitchen: changed since it was installed"; fi
fi
C=$(q "$CONF")
if [[ -f "\$C" ]]; then
	if [[ "\$(sha256sum "\$C" | cut -d' ' -f1)" != $CONF_SUM ]]; then
		cp -a "\$C" $(q "$STATE/config.json.changed-$TS"); echo "the config had been changed: a copy is in $(q "$STATE/config.json.changed-$TS")"
	fi
	rm -f "\$C"; echo "removed \$C"
fi
[[ $ETC_NEW == 1 ]] && rmdir $(q "$ETC") 2>/dev/null && echo "removed $(q "$ETC")"
T=$(q "$TABLE")
for f in$(printf ' %q' "${FOLDERS[@]}"); do
	d="\$T/\$f"
	[[ -d "\$d" ]] || continue
	n="\$(find "\$d" -mindepth 1 -maxdepth 1 | wc -l)"
	if [[ "\$n" == 0 ]]; then rmdir "\$d" && echo "removed \$d"; else echo "KEPT \$d: it holds \$n file(s) (notes are the record)"; fi
done
if [[ -d "\$T" ]]; then
	if rmdir "\$T" 2>/dev/null; then echo "removed \$T"
	else echo "KEPT \$T (it still holds folders with notes). Check them, then remove the folder by hand if wanted."; fi
fi
echo "Members remove kitchen-hook and kitchen-wait from their own Claude Code settings; this undo does not touch them."
echo "Undone: kitchen-table ($TS)."
EOF
} >"$UNDO"
chmod 0700 "$UNDO"
bash -n "$UNDO" || { echo "STOP: the undo script does not parse (nothing was changed)" >&2; exit 1; }
info "wrote $UNDO"
APPLIED=0
undo_now() {
	if [[ "$APPLIED" == 1 ]]; then
		APPLIED=0
		echo "    undoing now: bash $UNDO --yes"
		bash "$UNDO" --yes 2>&1 | sed 's/^/    /' || echo "    WARN the undo did not finish: sudo bash $UNDO"
	fi
}
die() { echo "STOP: $*" >&2; undo_now; exit 1; }
on_exit() { local rc=$?; [[ $rc -ne 0 ]] && undo_now; exit "$rc"; }
trap on_exit EXIT
trap 'exit 130' INT TERM

# ------------------------------------------------------------------ 4. apply
say "4/6 apply"
APPLIED=1
mkdir -p "$BIN"
cp "$SRC" "$BIN/kitchen.new.$$"
chown root:root "$BIN/kitchen.new.$$"
chmod 0755 "$BIN/kitchen.new.$$"
mv -f "$BIN/kitchen.new.$$" "$BIN/kitchen"
ln -s kitchen "$BIN/kitchen-hook"
ln -s kitchen "$BIN/kitchen-wait"
info "a. $BIN/kitchen, kitchen-hook, kitchen-wait"
[[ -d "$ETC" ]] || { mkdir -p "$ETC"; chown root:root "$ETC"; chmod 0755 "$ETC"; }
cp "$CONF_SRC" "$CONF.new.$$"
chown root:root "$CONF.new.$$"
chmod 0644 "$CONF.new.$$"
mv -f "$CONF.new.$$" "$CONF"
info "b. $CONF"
mkdir "$TABLE"
chown root:root "$TABLE"
chmod 0750 "$TABLE"
RX=""; RWX=""
for l in "${LOGINS[@]}"; do RX+=",u:$l:rx"; RWX+=",u:$l:rwx"; done
setfacl -m "g::---${RX}" "$TABLE"
for f in "${FOLDERS[@]}"; do
	mkdir "$TABLE/$f"
	chown root:root "$TABLE/$f"
	chmod 1770 "$TABLE/$f"
	setfacl -m "g::---${RWX}" "$TABLE/$f"
	setfacl -d -m "u::rwx,g::---,o::---${RX}" "$TABLE/$f"
done
info "c. $TABLE and ${#FOLDERS[@]} folders, with ACLs for ${#LOGINS[@]} members"

# ------------------------------------------------------------------ 5. TEST
say "5/6 TEST"
TF=0
t_ok() { info "ok   $*"; }
t_fail() { info "FAIL $*"; TF=$((TF + 1)); }
as() { local u="$1"; shift; runuser -u "$u" -- "$@" >/dev/null 2>&1; }
LOG="$STATE/test-$TS"
mkdir -p "$LOG"
info "unit tests (about half a minute)"
if (cd "$HERE" && KITCHEN_TEST_INOTIFYWAIT="$IW" python3 -I -m unittest discover -s tests -t . ) >"$LOG/unittest.out" 2>&1 \
	&& ! grep -q 'skipped' "$LOG/unittest.out"; then
	t_ok "unit tests pass, none skipped ($(grep -E '^Ran ' "$LOG/unittest.out"))"
else t_fail "unit tests failed or skipped some: see $LOG/unittest.out"; fi
KA=(--config "$CONF")
out="$("$BIN/kitchen" "${KA[@]}" members 2>&1)" && t_ok "kitchen members reads the installed config" || t_fail "kitchen members: $out"
for i in "${!LOGINS[@]}"; do
	want="Kitchen table for "; [[ "$SIMULATE" == 1 ]] || want+="${NAMES[$i]}:"
	out="$(runuser -u "${LOGINS[$i]}" -- "$BIN/kitchen" "${KA[@]}" inbox 2>&1 || true)"
	[[ "$out" == "$want"* ]] && t_ok "kitchen inbox as ${LOGINS[$i]}: ${out%%$'\n'*}" || t_fail "kitchen inbox as ${LOGINS[$i]}: ${out%%$'\n'*}"
	hook_out="$(printf '{"hook_event_name":"UserPromptSubmit","session_id":"kitchen-test"}' \
		| runuser -u "${LOGINS[$i]}" -- "$BIN/kitchen-hook" "${KA[@]}" 2>"$LOG/hook.err")" && hook_rc=0 || hook_rc=$?
	if [[ "$hook_rc" == 0 && ! -s "$LOG/hook.err" ]] && { [[ -z "$hook_out" ]] || printf '%s' "$hook_out" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)["hookSpecificOutput"]
assert d["hookEventName"] == "UserPromptSubmit" and d["additionalContext"].startswith("Kitchen table: ")'; }; then
		t_ok "kitchen-hook as ${LOGINS[$i]}: exit 0, $([[ -z "$hook_out" ]] && echo "silent" || echo "one additionalContext line")"
	else t_fail "kitchen-hook as ${LOGINS[$i]}: rc $hook_rc or output not the expected shape (see $LOG/hook.err)"; fi
done
out="$(runuser -u "${LOGINS[0]}" -- "$BIN/kitchen" "${KA[@]}" write --to "${NAMES[1]}" --subject x </dev/null 2>&1 || true)"
[[ "$out" == *"has no body"* ]] && t_ok "kitchen write refuses an empty note (nothing written)" || t_fail "kitchen write with no body: $out"
# kitchen-wait on the real folder, with a throw-away home so no real read or wake state is touched
A="${LOGINS[0]}"
TH="$(runuser -u "$A" -- mktemp -d /tmp/kitchen-test-home.XXXXXX)"
rc=0; printf '{"hook_event_name":"SessionStart","session_id":"kitchen-test"}' | runuser -u "$A" -- "$BIN/kitchen-wait" \
	"${KA[@]}" --home "$TH" --timeout 2 >/dev/null 2>"$LOG/wait-arm.err" || rc=$?
[[ "$rc" == 0 && ! -s "$LOG/wait-arm.err" ]] && t_ok "kitchen-wait as $A: a SessionStart arm times out quietly" \
	|| t_fail "kitchen-wait as $A: rc $rc on a quiet timeout (see $LOG/wait-arm.err)"
WN="$TABLE/${INBOXES[0]}/$(date +%Y-%m-%d)-kitchen-install-test-$TS.md"
{ printf '{"hook_event_name":"Stop","session_id":"kitchen-test"}' | runuser -u "$A" -- "$BIN/kitchen-wait" \
	"${KA[@]}" --home "$TH" --timeout 20 >/dev/null 2>"$LOG/wait-wake.err" \
	&& echo 0 >"$LOG/wait-wake.rc" || echo $? >"$LOG/wait-wake.rc"; } &
WPID=$!
sleep 2
printf 'From: install TEST\nSubject: kitchen-wait install TEST (removed at once)\n\nTEST-BODY-MUST-NOT-SHOW\n' >"$TABLE/${INBOXES[0]}/.kitchen-install-test.tmp"
mv "$TABLE/${INBOXES[0]}/.kitchen-install-test.tmp" "$WN"
wait "$WPID" || true
rc="$(cat "$LOG/wait-wake.rc" 2>/dev/null || echo none)"
rm -f "$WN"
rm -rf "$TH"
if [[ "$rc" == 2 ]] && grep -q 'Kitchen table: new note from .*kitchen-wait install TEST' "$LOG/wait-wake.err" && ! grep -q 'TEST-BODY' "$LOG/wait-wake.err"; then
	t_ok "kitchen-wait as $A: a new note woke it with exit 2 and one line, no body (TEST note removed)"
else t_fail "kitchen-wait as $A: rc $rc, stderr: $(head -c 200 "$LOG/wait-wake.err" 2>/dev/null)"; fi
# the ACLs: B writes in A's inbox, A (and C) read it, A cannot delete it, B can
B="${LOGINS[1]}"
f="$TABLE/${INBOXES[0]}/.kitchen-acl-test-$TS"
as "$B" touch "$f" && t_ok "$B writes in ${INBOXES[0]}" || t_fail "$B cannot write in ${INBOXES[0]}"
as "$A" test -r "$f" && t_ok "$A reads $B's file in ${INBOXES[0]}" || t_fail "$A cannot read $B's file in ${INBOXES[0]}"
if [[ "${#LOGINS[@]}" -ge 3 ]]; then
	C="${LOGINS[2]}"
	as "$C" test -r "$f" && t_ok "$C reads $B's file in ${INBOXES[0]}" || t_fail "$C cannot read $B's file in ${INBOXES[0]}"
fi
as "$A" rm -f "$f" || true
[[ -e "$f" ]] && t_ok "$A cannot delete $B's file" || t_fail "$A deleted $B's file (sticky bit missing?)"
as "$B" rm -f "$f" || true
[[ -e "$f" ]] && t_fail "$B cannot delete their own file" || t_ok "$B deletes their own file"
rm -f "$f"
as "$A" touch "$TABLE/handoffs/.kitchen-acl-test-$TS" && t_ok "$A writes in handoffs" || t_fail "$A cannot write in handoffs"
rm -f "$TABLE/handoffs/.kitchen-acl-test-$TS"
if getent passwd nobody >/dev/null 2>&1 && [[ " ${LOGINS[*]} " != *" nobody "* ]]; then
	as nobody test -x "$TABLE" && t_fail "nobody (not a member) can enter $TABLE" || t_ok "a non-member (nobody) cannot enter $TABLE"
fi
[[ "$TF" -eq 0 ]] || die "$TF TEST step(s) failed; the change is undone"
APPLIED=0

# ------------------------------------------------------------------ 6. verify
say "6/6 verify"
VF=0
vok() { info "ok   $*"; }
vfail() { info "FAIL $*"; VF=$((VF + 1)); }
mode_owner_is() { [[ "$(stat -c %a "$1" 2>/dev/null)" == "$2" ]] && { [[ "$SIMULATE" == 1 ]] || [[ "$(stat -c %U "$1")" == root ]]; }; }
mode_owner_is "$BIN/kitchen" 755 && vok "$BIN/kitchen 0755 root" || vfail "$BIN/kitchen mode or owner wrong"
for l in kitchen-hook kitchen-wait; do
	[[ "$(readlink "$BIN/$l")" == kitchen ]] && vok "$BIN/$l -> kitchen" || vfail "$BIN/$l is not the symlink to kitchen"
done
mode_owner_is "$CONF" 644 && vok "$CONF 0644 root" || vfail "$CONF mode or owner wrong"
[[ "$(sha256sum "$BIN/kitchen" | cut -d' ' -f1)" == "$SRC_SUM" ]] && vok "installed kitchen matches kitchen.py" || vfail "installed kitchen differs from kitchen.py"
mode_owner_is "$TABLE" 750 && vok "$TABLE 0750 root" || vfail "$TABLE mode or owner wrong"
for f in "${FOLDERS[@]}"; do
	missing=""
	for l in "${LOGINS[@]}"; do getfacl -p "$TABLE/$f" 2>/dev/null | grep -q "^user:$l:rwx" || missing+=" $l"; done
	mode_owner_is "$TABLE/$f" 1770 && [[ -z "$missing" ]] && vok "$f/: 1770, every member rwx" || vfail "$f/: mode wrong or no rwx for:$missing"
done
left=0
for f in "$TABLE"/*/.kitchen-acl-test-* "$TABLE"/*/*-kitchen-install-test-*; do [[ -e "$f" ]] && left=1; done
[[ "$left" == 0 ]] && vok "no TEST files left on the table" || vfail "a TEST file is left on the table"
say "done"
if [[ "$VF" -gt 0 ]]; then echo "$VF verify step(s) failed. Undo: sudo bash $UNDO"; exit 1; fi
echo "kitchen-table is in. Each member adds the hooks to their own Claude Code settings (see README.md)."
echo "Undo: sudo bash $UNDO"
