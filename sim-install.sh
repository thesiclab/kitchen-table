#!/usr/bin/env bash
# sim-install.sh: run install.sh against a temp root, unprivileged. Never touches the live system.
#   bash sim-install.sh [MODE]      MODE is one of:
#   pass       tool, symlinks, config, table folders and ACLs; every TEST step passes
#   fail       SIM_FLIP lets the first member delete the second member's file: the TEST fails, and the output shows
#              that the undo ran and left nothing behind
#   undo       pass, then a fake note lands in one inbox and the written undo script runs: files gone, empty
#              folders gone, the folder with the note kept
#   undofail   pass, the installed config is changed and its backup cannot be saved: the undo keeps the config
#   replay     pass, undo, install again, then the FIRST undo runs again: it refuses, the second install stays
#   again      pass, then a second run: refused, the first install untouched
#   badconfig  a config with two members on one login: refused at the checks, nothing changed
#   untrusted  a copy of the checkout with a kitchen.py others can write: refused at the checks, nothing changed
#   badparent  the table's parent folder is writable by others: refused at the checks, nothing changed
#   nowakes    a config with max_wakes_per_window 0 (no wakes at all) installs and passes its TEST
#   no         the answer to "Go ahead?" is n: nothing changed
# The members are alice-agent (your own login, so the tool and hooks really run), bob-agent and human (fake
# logins the stubs know). kitchen-wait needs a real inotifywait: SIM_INOTIFYWAIT=<path> or one on PATH.
# Commands that change the system (chown, setfacl) are stubs that log to <temp>/calls.log and <temp>/acl.log;
# runuser answers from sim/runuser-model.py.
set -euo pipefail
MODE="${1:-pass}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
IW="${SIM_INOTIFYWAIT:-$(command -v inotifywait || true)}"
[[ -n "$IW" && -x "$IW" ]] || { echo "STOP: no inotifywait for the simulation (install inotify-tools or set SIM_INOTIFYWAIT)"; exit 1; }
T="$(mktemp -d "${TMPDIR:-/tmp}/kitchen-table-sim.XXXXXX")"
R="$T/root"; S="$T/stubs"
mkdir -p "$R/srv" "$S"
: >"$T/calls.log"; : >"$T/acl.log"; : >"$T/owners.tsv"
ME="$(id -un)"
TABLE="$R/srv/kitchen-table"
echo "== simulation root: $T"

BOB_LOGIN=kt-sim-bob
[[ "$MODE" == badconfig ]] && BOB_LOGIN="$ME"
WAKES=6
[[ "$MODE" == nowakes ]] && WAKES=0
cat >"$T/config.json" <<JSON
{
  "_comment": "simulation config",
  "root": "$TABLE",
  "inotifywait": "$IW",
  "members": [
    {"name": "alice-agent", "login": "$ME"},
    {"name": "bob-agent", "login": "$BOB_LOGIN"},
    {"name": "human", "login": "kt-sim-human", "exempt": true}
  ],
  "limits": {"window_hours": 6, "max_notes_per_window": 6, "max_wakes_per_window": $WAKES,
             "wake_cooldown_minutes": 10, "max_body_kib": 16}
}
JSON

cat >"$S/chown" <<STUB
#!/usr/bin/env bash
echo "chown \$*" >>"$T/calls.log"
STUB
cat >"$S/setfacl" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$(printf '%s\t' "\$@")" >>"$T/acl.log"
for a in "\$@"; do case "\$a" in /*) [[ -e "\$a" ]] || { echo "setfacl: \$a: No such file" >&2; exit 1; } ;; esac; done
STUB
cat >"$S/getfacl" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in -*) continue ;; esac
	grep -F "	\$a	" "$T/acl.log" | grep -v '	-d	' | tr '\t,' '\n\n' | grep -E '^u:[^:]+:' | sed 's/^u:/user:/' || true
done
STUB
cat >"$S/getent" <<STUB
#!/usr/bin/env bash
[[ "\$1" == passwd ]] || exit 2
case "\$2" in
$ME | kt-sim-bob | kt-sim-human | nobody) echo "\$2:x:4242:4242::/nonexistent:/usr/sbin/nologin" ;;
*) exit 2 ;;
esac
STUB
cat >"$S/runuser" <<STUB
#!/usr/bin/env bash
exec python3 -I "$HERE/sim/runuser-model.py" "$T" "\$@"
STUB
chmod 0755 "$S"/*

INSTALL="$HERE/install.sh"
run_install() {   # extra args go to install.sh; the output is also kept in $T/install.out
	set +e
	SIMULATE=1 ROOT="$R" PATH="$S:$PATH" bash "$INSTALL" "$T/config.json" "$@" 2>&1 | tee "$T/install.out"
	rc=${PIPESTATUS[0]}
	set -e
	echo "== exit code: $rc"
}
run_undo() {   # the undo script $1, with --yes
	set +e
	PATH="$S:$PATH" bash "$1" --yes 2>&1 | tee "$T/undo.out"
	urc=${PIPESTATUS[0]}
	set -e
	echo "== undo exit code: $urc"
}
show() {
	echo "== bin: $(cd "$R/usr/local/bin" 2>/dev/null && shopt -s nullglob && for f in kitchen*; do [[ -L $f ]] && printf '%s -> %s; ' "$f" "$(readlink "$f")" || printf '%s (%s); ' "$f" "$(stat -c %a "$f")"; done || echo none)"
	echo "== config: $([[ -f "$R/etc/kitchen-table/config.json" ]] && echo present || echo absent)"
	echo "== table: $([[ -d "$TABLE" ]] && (cd "$TABLE" && find . -mindepth 1 | sort | tr '\n' ' ') || echo absent)"
	echo "== setfacl calls: $(wc -l <"$T/acl.log")"
}
nothing_installed() { [[ ! -e "$R/usr/local/bin/kitchen" && ! -L "$R/usr/local/bin/kitchen-hook" && ! -L "$R/usr/local/bin/kitchen-wait" && ! -e "$R/etc/kitchen-table/config.json" && ! -e "$TABLE" ]]; }
undo_script() { find "$R/var/lib/kitchen-table" -maxdepth 1 -name 'undo-*.sh' | sort | head -1; }

case "$MODE" in
pass | undo | undofail | replay | again | badconfig | nowakes) run_install --yes ;;
fail) SIM_FLIP="$ME:rm:.kitchen-acl-test" run_install --yes ;;
untrusted)
	# a copy of the checkout inside this one (so only the planted problem differs), with kitchen.py writable by others
	C="$(mktemp -d "$HERE/.sim-checkout.XXXXXX")"
	trap 'rm -rf -- "$C"' EXIT
	mkdir "$C/tests"
	cp -- "$HERE/install.sh" "$HERE/kitchen.py" "$C/"
	cp -- "$HERE/tests/__init__.py" "$HERE/tests/test_kitchen.py" "$C/tests/"
	chmod o+w "$C/kitchen.py"
	INSTALL="$C/install.sh"
	run_install --yes ;;
badparent) chmod o+w "$R/srv"; run_install --yes ;;
no) run_install < <(echo n) ;;
*) echo "unknown mode $MODE"; exit 2 ;;
esac
first=$rc
show
result=1
case "$MODE" in
pass | nowakes) [[ $first -eq 0 ]] && ! nothing_installed && grep -q 'woke it with exit 2' "$T/install.out" && result=0 ;;
fail)
	if [[ $first -ne 0 ]] && nothing_installed && [[ -s "$T/acl.log" ]] && grep -q 'FAIL .* deleted .* file' "$T/install.out" \
		&& grep -q 'undoing now' "$T/install.out" && grep -q 'Undone: kitchen-table' "$T/install.out"; then
		echo "== the planted TEST failure ran the undo, and it left nothing behind"; result=0
	else echo "== WRONG: the TEST failure must come from the planted ACL flip, run the undo and leave nothing behind"; fi ;;
undo)
	[[ $first -eq 0 ]] || { echo "== WRONG: the install failed"; exit 1; }
	printf 'From: bob-agent\nSubject: keep me\n\nx\n' >"$TABLE/to-alice-agent/2026-01-02-bob-agent-keep-me.md"
	run_undo "$(undo_script)"
	show
	if [[ $urc -eq 0 && ! -e "$R/usr/local/bin/kitchen" && ! -e "$R/etc/kitchen-table/config.json" && -f "$TABLE/to-alice-agent/2026-01-02-bob-agent-keep-me.md" \
		&& ! -e "$TABLE/to-bob-agent" && ! -e "$TABLE/handoffs" && ! -e "$R/var/lib/kitchen-table/installed" ]] && grep -q 'move it aside first' "$T/undo.out"; then
		echo "== undone: files and empty folders gone, the folder with a note kept"; result=0
	else echo "== WRONG: the undo left the wrong things"; fi ;;
undofail)
	[[ $first -eq 0 ]] || { echo "== WRONG: the install failed"; exit 1; }
	chmod u+w "$R/etc/kitchen-table/config.json"; echo ' ' >>"$R/etc/kitchen-table/config.json"
	chmod 0500 "$R/var/lib/kitchen-table"   # the backup copy cannot be written
	run_undo "$(undo_script)"
	chmod 0700 "$R/var/lib/kitchen-table"
	if [[ -f "$R/etc/kitchen-table/config.json" ]] && grep -q 'KEPT .*a copy could not be saved' "$T/undo.out"; then
		echo "== the changed config was kept because its copy could not be saved"; result=0
	else echo "== WRONG: the undo removed a changed config without a copy"; fi ;;
replay)
	[[ $first -eq 0 ]] || { echo "== WRONG: the first install failed"; exit 1; }
	U1="$(undo_script)"
	cp -- "$U1" "$T/first-undo.sh"
	run_undo "$T/first-undo.sh"
	if [[ $urc -ne 0 ]] || ! nothing_installed; then echo "== WRONG: the first undo did not undo"; exit 1; fi
	sleep 1   # a new time stamp for the second install
	run_install --yes
	[[ $rc -eq 0 ]] || { echo "== WRONG: the second install failed"; exit 1; }
	run_undo "$T/first-undo.sh"
	show
	if [[ $urc -ne 0 && -e "$R/usr/local/bin/kitchen" && -d "$TABLE/handoffs" ]] && grep -q 'belongs to the kitchen-table install of' "$T/undo.out"; then
		echo "== the old undo refused; the second install is untouched"; result=0
	else echo "== WRONG: an old undo acted on a later install"; fi ;;
again)
	[[ $first -eq 0 ]] || { echo "== WRONG: the first install failed"; exit 1; }
	sum="$(sha256sum "$R/usr/local/bin/kitchen")"
	run_install --yes >"$T/again.out" 2>&1 || true
	grep -E 'FAIL|STOP' "$T/again.out" | head -8
	if grep -q '^== exit code: 0' "$T/again.out"; then echo "== WRONG: the second run went ahead"
	elif [[ "$(sha256sum "$R/usr/local/bin/kitchen")" == "$sum" && -d "$TABLE/handoffs" ]]; then
		echo "== second run refused, the first install untouched"; result=0
	fi ;;
badconfig)
	if [[ $first -ne 0 ]] && nothing_installed; then echo "== refused at the checks, nothing changed"; result=0; fi ;;
untrusted)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q 'FAIL source kitchen.py: .*writable by' "$T/install.out"; then
		echo "== refused: the checkout can be changed by others"; result=0
	else echo "== WRONG: a checkout others can change must be refused"; fi ;;
badparent)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q "FAIL the table's parent: .*writable by" "$T/install.out"; then
		echo "== refused: the table's parent can be changed by others"; result=0
	else echo "== WRONG: a table parent others can change must be refused"; fi ;;
no)
	if [[ $first -eq 0 ]] && nothing_installed && [[ ! -s "$T/acl.log" ]]; then echo "== stopped at the question, nothing changed"; result=0; fi ;;
esac
echo "== simulation root: $T"
echo "== result: $([[ $result -eq 0 ]] && echo PASS || echo FAIL) ($MODE)"
exit "$result"
