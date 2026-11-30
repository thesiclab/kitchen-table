#!/usr/bin/env bash
# sim-install.sh: run install.sh against a temp root, unprivileged. Never touches the live system.
#   bash sim-install.sh [MODE]      MODE is one of:
#   pass       tool, symlinks, config, table folders and ACLs; every TEST step passes, and no command run as a
#              member inherits the install lock (fd 9)
#   fail       SIM_FLIP lets the first member delete the second member's file: the TEST fails, and the output shows
#              that the undo ran and left nothing behind
#   undo       pass, then a fake note lands in one inbox and the written undo script runs: files gone, empty
#              folders gone, the folder with the note kept
#   undofail   pass, the installed config is changed and its backup cannot be saved: the undo keeps the config
#   replay     pass, undo, install again, then the FIRST undo runs again: it refuses, the second install stays
#   undolock   pass; an undo refuses while another holds the install lock, and holds the lock while it asks
#   again      pass, then a second run: refused, the first install untouched (and its TEST files left alone)
#   badconfig  a config with two members on one login: refused at the checks, nothing changed
#   untrusted  a copy of the checkout with a kitchen.py others can write: refused at the checks, nothing changed
#   badparent  the table's parent folder is writable by others: refused at the checks, nothing changed
#   nowakes    a config with max_wakes_per_window 0 (no wakes at all) installs and passes its TEST
#   tmpdir     TMPDIR names a folder that does not exist: the staging copy goes to /tmp anyway, the install passes
#   fifoconfig the config path is a FIFO with no writer: refused at once (not waited on), nothing changed
#   badlink    inotifywait is a link through a link in a folder others can write: refused, nothing changed
#   nodefault  one inbox gets no default ACL (notes written there unreadable): the TEST fails and the undo runs
#   brokenhook kitchen-hook prints nothing whatever happens: the TEST fails (it must report a note) and undoes
#   acllink   another member put a symlink at a TEST file's path: nothing is created through it, the TEST fails,
#              the undo runs
#   acldir    another member put a folder at a TEST file's path: the cleanup cannot remove it, the undo still runs
#   swaptable pass, then the table is moved aside and another folder put at its path: the undo leaves that one alone
#   stopmember a member's command is stopped (SIGSTOP) during the TEST: it is ended after a deadline, the TEST fails
#              and the undo runs (no hang with the install lock held)
#   rohome     a member's home is read-only and has no state folder yet: the inbox TEST fails and the undo runs
#   noisywait  kitchen-wait prints an extra line on stdout and stderr when it wakes: the TEST fails and undoes
#   defaultacl the folder /usr/local/bin will be made in has a default ACL that lets a non-member write: refused
#   nssgroup   kitchen.py is writable by a group no listed user is in (a directory service may not list them all):
#              refused at the checks (needs a supplementary group of your own; skipped without one)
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

CONF_IW="$IW"
if [[ "$MODE" == badlink ]]; then   # $R/opt/iw -> $R/opt/open/hop -> the real inotifywait; $R/opt/open is o+w
	mkdir -p "$R/opt/open"
	chmod 0777 "$R/opt/open"
	ln -s "$IW" "$R/opt/open/hop"
	ln -s "$R/opt/open/hop" "$R/opt/iw"
	CONF_IW="$R/opt/iw"
fi
BOB_LOGIN=kt-sim-bob
[[ "$MODE" == badconfig ]] && BOB_LOGIN="$ME"
WAKES=6
[[ "$MODE" == nowakes ]] && WAKES=0
cat >"$T/config.json" <<JSON
{
  "_comment": "simulation config",
  "root": "$TABLE",
  "inotifywait": "$CONF_IW",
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
if [[ -n "\${SIM_SKIP_DEFAULT:-}" && " \$* " == *" -d "* && " \$* " == *"/\$SIM_SKIP_DEFAULT "* ]]; then exit 0; fi
printf '%s\n' "\$(printf '%s\t' "\$@")" >>"$T/acl.log"
for a in "\$@"; do case "\$a" in /*) [[ -e "\$a" ]] || { echo "setfacl: \$a: No such file" >&2; exit 1; } ;; esac; done
STUB
cat >"$S/getfacl" <<STUB
#!/usr/bin/env bash
dflt=0; for a in "\$@"; do [[ "\$a" == -d ]] && dflt=1; done
for a in "\$@"; do case "\$a" in -*) continue ;; esac
	if [[ \$dflt == 1 ]]; then grep -F "	\$a	" "$T/acl.log" | grep -E '(^|	)-d	' || true
	else grep -F "	\$a	" "$T/acl.log" | grep -vE '(^|	)-d	' || true; fi \
		| tr '\t,' '\n\n' | grep -E '^u:[^:]+:' | sed -E 's/^u:([^:]+):rx\$/u:\1:r-x/; s/^u:/user:/' || true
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
	SIMULATE=1 ROOT="$R" PATH="$S:$PATH" timeout 900 bash "$INSTALL" "$T/config.json" "$@" 2>&1 | tee "$T/install.out"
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
fd9_clean() { [[ ! -s "$T/fd9.log" ]] || { echo "== WRONG: a member command inherited the install lock:"; sort -u "$T/fd9.log" | head -5; return 1; }; }
nothing_installed() { [[ ! -e "$R/usr/local/bin/kitchen" && ! -L "$R/usr/local/bin/kitchen-hook" && ! -L "$R/usr/local/bin/kitchen-wait" && ! -e "$R/etc/kitchen-table/config.json" && ! -e "$TABLE" ]]; }
undo_script() { find "$R/var/lib/kitchen-table" -maxdepth 1 -name 'undo-*.sh' | sort | head -1; }

case "$MODE" in
pass | undo | undofail | replay | undolock | again | badconfig | nowakes | badlink | swaptable) run_install --yes ;;
acllink) SIM_PLANT="link:$T/victim" run_install --yes ;;
acldir) SIM_PLANT=dir run_install --yes ;;
stopmember) SIM_STOP_INBOX="$ME" SIM_MEMBER_TIMEOUT=2 run_install --yes ;;
rohome) mkdir -m 0500 "$T/ro-home"; SIM_RO_HOME="$T/ro-home" run_install --yes; chmod 0700 "$T/ro-home" ;;
noisywait) SIM_NOISY_WAIT=1 run_install --yes ;;
defaultacl)
	mkdir -p "$R/usr/local"
	/usr/bin/setfacl -d -m u:nobody:rwx "$R/usr/local" || { echo "STOP: this file system takes no ACLs"; exit 1; }
	run_install --yes ;;
nssgroup)
	G="$(id -G | tr ' ' '\n' | grep -vx "$(id -g)" | head -1 || true)"
	if [[ -z "$G" ]]; then echo "== SKIP: no supplementary group to test with"; echo "== result: PASS (nssgroup, skipped)"; exit 0; fi
	C="$(mktemp -d "$HERE/.sim-checkout.XXXXXX")"
	trap 'rm -rf -- "$C"' EXIT
	mkdir "$C/tests"
	cp -- "$HERE/install.sh" "$HERE/kitchen.py" "$C/"
	cp -- "$HERE/tests/__init__.py" "$HERE/tests/test_kitchen.py" "$C/tests/"
	chgrp "$G" "$C/kitchen.py"
	chmod g+w "$C/kitchen.py"
	if command -v getfacl >/dev/null && [[ "$(getfacl -cp "$C/kitchen.py" 2>/dev/null | grep -c '^[a-z]*:[^:]')" != 0 ]]; then
		setfacl -m g::rwx "$C/kitchen.py"   # the checkout folder has a default ACL: the owning group needs w there too
	fi
	INSTALL="$C/install.sh"
	SIM_NSS_NO_ENUM=1 run_install --yes ;;
fail) SIM_FLIP="$ME:rm:.kitchen-acl-test" run_install --yes ;;
tmpdir) TMPDIR="$T/no-such-folder" run_install --yes ;;
fifoconfig)
	mkfifo "$T/fifo.json"
	set +e
	SIMULATE=1 ROOT="$R" PATH="$S:$PATH" timeout 60 bash "$INSTALL" "$T/fifo.json" --yes 2>&1 | tee "$T/install.out"
	rc=${PIPESTATUS[0]}
	set -e
	echo "== exit code: $rc" ;;
nodefault) SIM_SKIP_DEFAULT=to-bob-agent run_install --yes ;;
brokenhook) SIM_BREAK_HOOK=1 run_install --yes ;;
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
pass | nowakes | tmpdir) fd9_clean && [[ $first -eq 0 ]] && ! nothing_installed && grep -q 'woke it with exit 2' "$T/install.out" \
	&& grep -q 'reports an unread note on the scratch table' "$T/install.out" && result=0 ;;
undolock)
	[[ $first -eq 0 ]] || { echo "== WRONG: the install failed"; exit 1; }
	U="$(undo_script)"
	LK="$R/var/lib/kitchen-table/install.lock"
	flock "$LK" sleep 4 &
	HOLD=$!
	sleep 0.5
	run_undo "$U"                                  # someone else holds the lock: refused
	wait "$HOLD"
	busy=0; grep -q 'install or undo is running' "$T/undo.out" && [[ $urc -ne 0 && -e "$R/usr/local/bin/kitchen" ]] && busy=1
	mkfifo "$T/answer"
	set +e
	PATH="$S:$PATH" bash "$U" <"$T/answer" >"$T/undo-ask.out" 2>&1 &
	ASK=$!
	exec 7>"$T/answer"                             # the undo now waits at its question
	sleep 1
	held=0; flock -n "$LK" true || held=1          # and holds the lock while it waits
	trap '' PIPE; echo n >&7 2>/dev/null; exec 7>&-; trap - PIPE   # an undo that already ended reads nothing
	wait "$ASK"
	set -e
	show
	if [[ $busy == 1 && $held == 1 && -e "$R/usr/local/bin/kitchen" ]] && grep -q 'Stopped. Nothing was changed' "$T/undo-ask.out"; then
		echo "== the undo refused while the lock was held, and held it while it asked"; result=0
	else echo "== WRONG: busy=$busy held=$held (an undo must take the install lock before it checks and asks)"; fi ;;
fifoconfig)
	if [[ $first -ne 0 && $first -ne 124 ]] && nothing_installed && grep -q 'FAIL cannot use the config .*not a regular file' "$T/install.out"; then
		echo "== refused at once: the config is not a regular file"; result=0
	else echo "== WRONG: a FIFO config must be refused without waiting (exit $first)"; fi ;;
badlink)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q 'FAIL inotifywait .*open.* is writable by others' "$T/install.out"; then
		echo "== refused: a link on the way to inotifywait lies in a folder others can write"; result=0
	else echo "== WRONG: every hop to inotifywait must be trusted"; fi ;;
nodefault)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q "FAIL .* cannot read .* file in to-bob-agent/" "$T/install.out" \
		&& grep -q 'Undone: kitchen-table' "$T/install.out"; then
		echo "== the inbox without a default ACL failed the TEST, and the undo ran"; result=0
	else echo "== WRONG: every folder's notes must be tested for reading"; fi ;;
brokenhook)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q 'FAIL kitchen-hook as .*did not report' "$T/install.out" \
		&& grep -q 'Undone: kitchen-table' "$T/install.out"; then
		echo "== a silent kitchen-hook failed the TEST, and the undo ran"; result=0
	else echo "== WRONG: the TEST must prove kitchen-hook reports a note, not only that it is silent"; fi ;;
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
	# files named like this run's TEST files, for every second it may start in: a refused run never touches them
	now=$(date +%s)
	for i in $(seq 0 15); do touch "$TABLE/to-alice-agent/.kitchen-acl-test-$(date -d "@$((now + i))" +%Y%m%dT%H%M%S)"; done
	run_install --yes >"$T/again.out" 2>&1 || true
	planted=$(find "$TABLE/to-alice-agent" -name '.kitchen-acl-test-*' | wc -l)
	rm -f "$TABLE/to-alice-agent"/.kitchen-acl-test-*
	grep -E 'FAIL|STOP' "$T/again.out" | head -8
	if grep -q '^== exit code: 0' "$T/again.out"; then echo "== WRONG: the second run went ahead"
	elif [[ "$planted" != 16 ]]; then echo "== WRONG: the refused run removed a file it did not make ($planted of 16 left)"
	elif [[ "$(sha256sum "$R/usr/local/bin/kitchen")" == "$sum" && -d "$TABLE/handoffs" ]]; then
		echo "== second run refused, the first install untouched"; result=0
	fi ;;
badconfig)
	if [[ $first -ne 0 ]] && nothing_installed; then echo "== refused at the checks, nothing changed"; result=0; fi ;;
acllink)
	if [[ $first -ne 0 && $first -ne 124 && ! -e "$T/victim" ]] && grep -q 'FAIL .* cannot write a new file in to-alice-agent/' "$T/install.out" \
		&& grep -q 'Undone: kitchen-table' "$T/install.out" && [[ ! -e "$R/usr/local/bin/kitchen" ]]; then
		echo "== nothing was made through the planted symlink; the TEST failed and the undo ran"; result=0
	else echo "== WRONG: a TEST file must never be made through a symlink another member put there"; fi ;;
acldir)
	if [[ $first -ne 0 && $first -ne 124 ]] && grep -q 'Undone: kitchen-table' "$T/install.out" && [[ ! -e "$R/usr/local/bin/kitchen" \
		&& ! -e "$R/etc/kitchen-table/config.json" && ! -e "$R/var/lib/kitchen-table/installed" && -d "$TABLE/to-alice-agent" ]]; then
		echo "== the folder at the TEST path stayed, and the undo still ran"; result=0
	else echo "== WRONG: a failed cleanup step must not skip the undo"; fi ;;
swaptable)
	[[ $first -eq 0 ]] || { echo "== WRONG: the install failed"; exit 1; }
	mv "$TABLE" "$TABLE.moved"
	mkdir "$TABLE" "$TABLE/to-alice-agent" "$TABLE/to-bob-agent" "$TABLE/to-human" "$TABLE/handoffs"
	run_undo "$(undo_script)"
	show
	if [[ $urc -eq 0 && -d "$TABLE/to-bob-agent" && -d "$TABLE/handoffs" && ! -e "$R/usr/local/bin/kitchen" ]] \
		&& grep -q "KEPT .*another folder put there since" "$T/undo.out"; then
		echo "== the undo left the other folder at the table's path alone"; result=0
	else echo "== WRONG: the undo acted on a folder this install did not make"; fi ;;
stopmember)
	if [[ $first -ne 0 && $first -ne 124 ]] && nothing_installed && grep -q "FAIL kitchen inbox as $ME" "$T/install.out" \
		&& grep -q 'Undone: kitchen-table' "$T/install.out"; then
		echo "== the stopped command was ended at its deadline; the TEST failed and the undo ran"; result=0
	else echo "== WRONG: a stopped member command must not hang the install (exit $first)"; fi ;;
rohome)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q "FAIL kitchen inbox as $ME: Note: cannot keep your read state" "$T/install.out" \
		&& grep -q 'Undone: kitchen-table' "$T/install.out"; then
		echo "== a member whose read state cannot be kept failed the TEST, and the undo ran"; result=0
	else echo "== WRONG: a member whose waiter cannot work must fail the TEST"; fi ;;
noisywait)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q "FAIL kitchen-wait as $ME: rc 2" "$T/install.out" \
		&& grep -q 'Undone: kitchen-table' "$T/install.out"; then
		echo "== a wake with extra output failed the TEST, and the undo ran"; result=0
	else echo "== WRONG: the wake must be exactly one line on stderr and nothing on stdout"; fi ;;
defaultacl)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q "FAIL the folder for .*usr/local/bin: .*default ACL lets nobody write" "$T/install.out"; then
		echo "== refused: what the installer makes there would be writable by a non-member"; result=0
	else echo "== WRONG: a default ACL that lets others write must be refused"; fi ;;
nssgroup)
	if [[ $first -ne 0 ]] && nothing_installed && grep -q "FAIL source kitchen.py: .*writable by group .*only root's group" "$T/install.out"; then
		echo "== refused: a group whose members cannot all be listed is not trusted"; result=0
	else echo "== WRONG: an empty member list must not prove a group harmless"; fi ;;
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
