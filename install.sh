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
#   TEST: the unit tests; the installed tool and kitchen-hook as members on the real folders; kitchen-hook and
#   kitchen-wait as the first member on a scratch table of that member's own in /tmp (removed after); the ACLs in
#   every folder (write, read, no delete of another member's file, nothing for a non-member).
#
# Trust: the checkout (this folder, kitchen.py, tests/), the table's parent folder and inotifywait, and every entry
# on the way to them (links and their targets too), must belong to root (or to the user who ran sudo) and must not
# be writable by others. This cannot protect install.sh itself (it runs before it checks): keep the checkout where
# only root or you can change it. The sources and the config are copied once into a root-only folder in /tmp.
#
# Needs: Linux, python3 (3.8 or later), inotifywait (inotify-tools), setfacl and getfacl (acl), flock and runuser
# (util-linux), timeout (coreutils), a file system with POSIX ACLs. The script checks for them, installs no packages.
# The undo script lands in /var/lib/kitchen-table/. It keeps every note: a folder with notes in it stays.
#
# Simulation (unprivileged, never touches the system): bash sim-install.sh [mode] (see its header for the modes)
# shellcheck disable=SC2015,SC2016 # ok/fail only echo, so "A && ok || fail" is safe; sh -c scripts take "$1"
set -euo pipefail
umask 022
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="${ROOT:-}"
SIMULATE="${SIMULATE:-0}"
ASSUME_YES=0
CONF_SRC=""
for arg in "$@"; do
	case "$arg" in
	--yes) ASSUME_YES=1 ;;
	-h | --help) sed -n '2,29p' "$0"; exit 0 ;;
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
stop_if_failed() { if [[ "$FAILS" -gt 0 ]]; then echo; echo "STOP: $FAILS check(s) failed. Nothing was installed."; exit 1; fi; }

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
MARK="$STATE/installed"          # names the install in place; an undo only acts on its own install
LOCK="$STATE/install.lock"
STAGE=""                         # root-only copy of the sources and the config
SCR=""                           # the first member's scratch table for the kitchen-wait TEST
WPID=""
APPLIED=0

# Whose files may the installer trust: root, the user who ran sudo, and in the simulation its own user.
TRUST_UIDS=(0)
[[ -n "${SUDO_UID:-}" ]] && TRUST_UIDS+=("$SUDO_UID")
[[ "$SIMULATE" == 1 ]] && TRUST_UIDS+=("$(id -u)")
trusted_uid() { local u; for u in "${TRUST_UIDS[@]}"; do [[ "$1" == "$u" ]] && return 0; done; return 1; }
# trusted_chain PATH [sticky]: every directory entry the kernel passes on the way to PATH belongs to a trusted uid
# and nobody else can change it: each folder from / down, and for a symlink both the link and the whole way to
# its target (an intermediate link in a folder a member controls is caught, not only the spelled path and the
# fully resolved one). Nobody else means: not others (a sticky world-writable folder such as /tmp is not trusted
# either), not a group with an untrusted member, not a named ACL entry for an untrusted user or group. With
# "sticky", a sticky folder owned by a trusted uid may be writable by others: nobody but its owner can rename or
# remove the trusted entry below it (for the root-only staging folder in /tmp). With "parent", the path is a folder
# the installer will create things in: its default ACL (what new entries inherit) must not let anyone else write
# either. A group may write only when it is root's group or the primary group of a trusted user, and every member
# the system lists is trusted: the user list (getpwall) of a directory service can be incomplete, so a group
# nobody is listed in proves nothing. Prints the first problem.
TRUST_PY="$(cat <<'PY'
import grp, os, pwd, stat, struct, sys
stop, trusted, path, mode = sys.argv[1], {int(u) for u in sys.argv[2].split(",")}, sys.argv[3], sys.argv[4]
sticky_ok, parent = mode == "sticky", mode == "parent"
# the simulation can stand in for a directory service that lists nobody (it never runs this way for real)
USERS = [] if len(sys.argv) > 5 and sys.argv[5] == "noenum" else pwd.getpwall()
def primary_gid(uid):
    try:
        return pwd.getpwuid(uid).pw_gid
    except KeyError:
        return None
TRUSTED_GIDS = {0} | {primary_gid(u) for u in trusted} - {None}
def name(uid):
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)
def group_ok(gid):
    try:
        g = grp.getgrgid(gid)
    except KeyError:
        return False, str(gid)
    if gid not in TRUSTED_GIDS:
        return False, f"group {g.gr_name} (only root's group or a trusted user's own group may write: not every member of a group can be listed)"
    users = {p.pw_uid for p in USERS if p.pw_name in g.gr_mem or p.pw_gid == gid}
    bad = sorted(name(u) for u in users - trusted)
    return not bad, f"group {g.gr_name} (members: {', '.join(bad)})"
def acl(p, kind="access"):
    try:
        raw = os.getxattr(p, f"system.posix_acl_{kind}", follow_symlinks=False)
    except OSError:
        return []
    return [struct.unpack_from("<HHI", raw, 4 + 8 * i) for i in range((len(raw) - 4) // 8)]
def check_default(d, st):
    """What a new entry made in folder d inherits (its default ACL): no write for an untrusted user or group, nor
    for others."""
    entries = acl(d, "default")
    mask = next((perm for tag, perm, _ in entries if tag == 0x10), 7)
    for tag, perm, i in entries:
        if tag == 0x20 and perm & 2:
            fail(f"{d}: its default ACL makes what is created in it writable by others")
        if not (perm & mask) & 2:
            continue
        if tag == 0x02 and i not in trusted:
            fail(f"{d}: its default ACL lets {name(i)} write in what is created in it")
        if tag in (0x04, 0x08):
            gid = i if tag == 0x08 else (st.st_gid if st.st_mode & 0o2000 else os.getegid())
            good, who = group_ok(gid)
            if not good:
                fail(f"{d}: its default ACL lets {who} write in what is created in it")
def fail(msg):
    print(msg)
    sys.exit(1)
def check(d):
    """One directory entry: owned by a trusted uid, and (unless it is a symlink) writable by nobody else."""
    try:
        st = os.lstat(d)
    except OSError as e:
        fail(f"{d}: cannot stat it ({e.strerror})")
    if st.st_uid not in trusted:
        fail(f"{d} belongs to {name(st.st_uid)} (only root or the installing user may own it)")
    if stat.S_ISLNK(st.st_mode):
        return st
    if sticky_ok and stat.S_ISDIR(st.st_mode) and st.st_mode & 0o1000:
        return st
    if st.st_mode & 0o002:
        fail(f"{d} is writable by others (mode {stat.S_IMODE(st.st_mode):o})")
    entries = acl(d)
    mask = next((perm for tag, perm, _ in entries if tag == 0x10), 7)
    writers = []   # ("user", uid) or ("group", gid) entries that can write
    if entries:
        for tag, perm, i in entries:
            if (perm & mask) & 2:
                if tag == 0x02:
                    writers.append(("user", i))
                elif tag == 0x04:
                    writers.append(("group", st.st_gid))
                elif tag == 0x08:
                    writers.append(("group", i))
    elif st.st_mode & 0o020:
        writers.append(("group", st.st_gid))
    for kind, i in writers:
        if kind == "user" and i not in trusted:
            fail(f"{d} is writable by {name(i)} (an ACL entry)")
        if kind == "group":
            good, who = group_ok(i)
            if not good:
                fail(f"{d} is writable by {who}")
    return st
def start(p):
    """Where a walk to the absolute path p begins: / (checked), or in the simulation its root (checked; what lies
    above the simulation root is the host's temp folder)."""
    if stop != "/" and (p == stop or p.startswith(stop + "/")):
        check(stop)
        return stop, p[len(stop):].split("/")
    check("/")
    return "/", p.split("/")
cur, todo = start(path)
hops = 0
while todo:
    c = todo.pop(0)
    if c in ("", "."):
        continue
    if c == "..":   # cur never holds a symlink, so its parent is the parent the kernel takes
        cur = os.path.dirname(cur)
        continue
    nxt = os.path.join(cur, c)
    st = check(nxt)
    if stat.S_ISLNK(st.st_mode):
        hops += 1
        if hops > 40:
            fail(f"{path}: too many symlinks")
        target = os.readlink(nxt)
        if target.startswith("/"):
            cur, first = start(target)
            todo = first + todo
        else:
            todo = target.split("/") + todo
        continue
    cur = nxt
if parent:
    st = os.stat(cur)
    if stat.S_ISDIR(st.st_mode):
        check_default(cur, st)
sys.exit(0)
PY
)"
trusted_chain() {
	local stop="/" uids enum=()
	[[ "$SIMULATE" == 1 && ("$1" == "$ROOT" || "$1" == "$ROOT"/*) ]] && stop="$ROOT"
	[[ "$SIMULATE" == 1 && "${SIM_NSS_NO_ENUM:-}" == 1 ]] && enum=(noenum)
	uids="$(IFS=,; echo "${TRUST_UIDS[*]}")"
	python3 -I -c "$TRUST_PY" "$stop" "$uids" "$1" "${2:-plain}" "${enum[@]}"
}
# check_trusted WHAT PATH [sticky|parent]: the whole way to the path, symlinks and their targets included, is
# trusted (see trusted_chain for sticky and parent).
check_trusted() {
	local why
	why="$(trusted_chain "$2" "${3:-plain}")" || { fail "$1: $why"; return 0; }
	ok "$1: $2 (owned by root or you, nobody else can change it or a folder on the way to it)"
}
nearest_existing() { local d="$1"; while [[ ! -e "$d" ]]; do d="$(dirname -- "$d")"; done; printf '%s' "$d"; }

# Every command run as a member goes through here: without fd 9, the install lock, so no member process ever
# holds a handle to root's lock file (from /proc/PID/fd it could hold the lock and block every later install).
# And with a deadline: a member may stop or slow a process that runs as them, and root holds the install lock
# while it waits, so after MEMBER_TIMEOUT seconds the command is ended (SIGTERM, then SIGKILL 5 s later, which
# also ends a stopped process) and counts as failed.
MEMBER_TIMEOUT=60
[[ "$SIMULATE" == 1 && -n "${SIM_MEMBER_TIMEOUT:-}" ]] && MEMBER_TIMEOUT="$SIM_MEMBER_TIMEOUT"
as_member() { local u="$1"; shift; timeout -k 5 "$MEMBER_TIMEOUT" runuser -u "$u" -- "$@" 9>&-; }
MADE_TABLE=0                     # 1 once this run created the table: only then are TEST files of its own there
cleanup() {
	if [[ -n "$WPID" ]]; then kill "$WPID" 2>/dev/null || true; wait "$WPID" 2>/dev/null || true; WPID=""; fi
	if [[ -n "$SCR" ]]; then as_member "${LOGINS[0]}" sh -c 'rm -rf -- "$1"' sh "$SCR" >/dev/null 2>&1 || true; SCR=""; fi
	if [[ "$MADE_TABLE" == 1 && -d "${TABLE:-}" && ! -L "${TABLE:-}" ]]; then
		# unlink only, never follows; a member may have put a folder there: it stays (and so does the folder that
		# holds it, as the undo keeps any folder that is not empty), and the cleanup and the undo still run
		for f in "${FOLDERS[@]}"; do rm -f -- "$TABLE/$f/.kitchen-acl-test-$TS" 2>/dev/null || true; done
	fi
	if [[ -n "$STAGE" && -d "$STAGE" ]]; then rm -rf -- "$STAGE" || true; STAGE=""; fi
}
undo_now() {
	if [[ "$APPLIED" == 1 ]]; then
		APPLIED=0
		echo "    undoing now: bash $UNDO --yes"
		bash "$UNDO" --yes 2>&1 | sed 's/^/    /' || echo "    WARN the undo did not finish: sudo bash $UNDO"
	fi
}
# The way out never stops half way: no failed step in the cleanup may skip the undo (set -e is off from here).
die() { set +e; echo "STOP: $*" >&2; cleanup; undo_now; exit 1; }
on_exit() { local rc=$?; set +e; cleanup; [[ $rc -ne 0 ]] && undo_now; exit "$rc"; }
trap on_exit EXIT
trap 'exit 130' INT TERM
LOGINS=(); NAMES=(); INBOXES=(); FOLDERS=()

# ------------------------------------------------------------------ 1. checks
say "1/6 checks"
if [[ "$SIMULATE" != 1 ]]; then
	[[ "$(id -u)" -eq 0 ]] && ok "running as root" || fail "run as root (sudo bash install.sh ...)"
fi
[[ "$(uname -s)" == Linux ]] && ok "Linux" || fail "kitchen-table needs Linux (inotify, ACLs, /proc)"
if command -v python3 >/dev/null && python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
	ok "python3 $(python3 -I -c 'import platform; print(platform.python_version())')"
else fail "python3 3.8 or later is missing"; fi
SOURCES=(install.sh kitchen.py tests/__init__.py tests/test_kitchen.py)
for s in "${SOURCES[@]}"; do [[ -f "$HERE/$s" && ! -L "$HERE/$s" ]] || fail "$s missing next to install.sh (or a symlink)"; done
[[ -x /usr/bin/python3 ]] && ok "/usr/bin/python3 exists (the tool's first line)" || fail "/usr/bin/python3 missing (the tool's first line names it)"
for c in setfacl getfacl flock runuser realpath timeout; do
	command -v "$c" >/dev/null && ok "$c found" || fail "$c missing (setfacl and getfacl: package acl; flock, runuser: util-linux; realpath, timeout: coreutils)"
done
stop_if_failed
# The checkout runs as root (the unit tests) and becomes /usr/local/bin/kitchen: nobody else may be able to change it.
check_trusted "the checkout" "$HERE"
for s in "${SOURCES[@]}"; do check_trusted "source $s" "$HERE/$s"; done
check_trusted "source folder tests/" "$HERE/tests"
stop_if_failed
# One copy of the sources and the config, in a folder only root can reach: checked, shown, tested and installed.
# Always in /tmp, never in an inherited TMPDIR (sudo -E could carry a member's folder): in the sticky /tmp nobody
# but its owner can rename or replace the staging folder, and the walk below checks that.
STAGE="$(mktemp -d /tmp/kitchen-table-install.XXXXXX)"
chmod 0700 "$STAGE"
check_trusted "the staging copy" "$STAGE" sticky
stop_if_failed
mkdir "$STAGE/tests"
for s in kitchen.py tests/__init__.py tests/test_kitchen.py; do cp -- "$HERE/$s" "$STAGE/$s"; done
# The config as the tool will read it: a regular file (opened without blocking, so a FIFO is refused, not waited
# on) of at most 1 MiB, copied from one open file.
COPY_ERR="$(python3 -I - "$CONF_SRC" "$STAGE/config.json" <<'PY' 2>&1
import os, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY | os.O_CLOEXEC)
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            sys.exit("it is not a regular file")
        raw = f.read(1024 * 1024 + 1)
except OSError as e:
    sys.exit(e.strerror)
if len(raw) > 1024 * 1024:
    sys.exit("it is larger than 1 MiB")
out = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
with os.fdopen(out, "wb") as f:
    f.write(raw)
PY
)" || { fail "cannot use the config $CONF_SRC: $COPY_ERR"; stop_if_failed; }
SRC="$STAGE/kitchen.py"
TSV="$(python3 -I "$SRC" check-config --tsv "$STAGE/config.json" 2>&1)" && ok "the config is valid: $CONF_SRC (a copy is what gets installed)" \
	|| { fail "the config is not valid: $TSV"; stop_if_failed; }
TABLE="$(awk -F'\t' '$1 == "root" {print $2}' <<<"$TSV")"
IW="$(awk -F'\t' '$1 == "inotifywait" {print $2}' <<<"$TSV")"
while IFS=$'\t' read -r kind name login inbox exempt; do
	[[ "$kind" == member ]] || continue
	# kitchen.py checked these already; check again here, so nothing odd can ever reach a path or an ACL
	if [[ "$name" =~ ^[a-z][a-z0-9-]{0,31}$ && "$login" =~ ^[a-z_][a-z0-9_.-]{0,31}$ && "$inbox" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ && "$inbox" != handoffs ]]; then
		NAMES+=("$name"); LOGINS+=("$login"); INBOXES+=("$inbox")
		info "     member $name (login $login, inbox $inbox/)$([[ "$exempt" == exempt ]] && echo ", exempt from the note limits")"
	else fail "a member record is not well formed: $name / $login / $inbox"; fi
done <<<"$TSV"
while IFS=$'\t' read -r kind text; do
	[[ "$kind" == warning ]] && info "WARN $text"
done <<<"$TSV"
[[ "${#NAMES[@]}" -ge 2 ]] || fail "the config names fewer than 2 members"
[[ "$TABLE" =~ ^/[A-Za-z0-9._+@/-]+$ && "$IW" =~ ^/[A-Za-z0-9._+@/-]+$ ]] || fail "the table root or inotifywait path is not well formed"
stop_if_failed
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
if [[ -d "$(dirname "$TABLE")" ]]; then
	# root creates and sets up the table by its path: no member may be able to rename or replace a folder above it
	check_trusted "the table's parent" "$(dirname "$TABLE")"
	[[ "$(realpath -e -- "$(dirname "$TABLE")")" == "$(dirname "$TABLE")" ]] && ok "no symlink on the way to the table" \
		|| fail "the table's parent $(dirname "$TABLE") goes through a symlink; give the real path"
else fail "$(dirname "$TABLE") does not exist"; fi
for i in "${!LOGINS[@]}"; do
	getent passwd "${LOGINS[$i]}" >/dev/null 2>&1 && ok "user ${LOGINS[$i]} exists (${NAMES[$i]})" || fail "no user ${LOGINS[$i]} (${NAMES[$i]})"
done
if [[ -x "$IW" ]]; then check_trusted "inotifywait (the unit tests run it as root)" "$IW"
else fail "$IW missing (install inotify-tools, or set inotifywait in the config)"; fi
# what mkdir -p and cp make there inherits the folder's default ACL: checked too ("parent")
for p in "$BIN" "$ETC" "$STATE"; do check_trusted "the folder for $p" "$(nearest_existing "$p")" parent; done
stop_if_failed
mkdir -p "$STATE"
chmod 0700 "$STATE"
exec 9>>"$LOCK"
flock -n 9 && ok "took the install lock" || fail "another kitchen-table install is running"
stop_if_failed
# the lock is held from here on: these checks cannot go stale before the change
for p in "$BIN/kitchen" "$BIN/kitchen-hook" "$BIN/kitchen-wait" "$CONF" "$TABLE" "$MARK"; do
	[[ -e "$p" || -L "$p" ]] && fail "$p exists already (installed before? run its undo first; an undo that kept notes leaves the table: move it aside first)" || ok "$p not present"
done
stop_if_failed

# ------------------------------------------------------------------ 2. plan
say "2/6 plan"
echo "    a. $BIN/kitchen (root 0755) and symlinks $BIN/kitchen-hook, $BIN/kitchen-wait"
echo "    b. $CONF (root 0644), a copy of $CONF_SRC as read now:"
python3 -I "$SRC" check-config "$STAGE/config.json" 2>&1 | sed 's/^/         /'
echo "    c. $TABLE (0750) and, each 1770 with ACLs for ${#LOGINS[@]} members: ${FOLDERS[*]}"
echo "    TEST: unit tests, the tool and kitchen-hook as members, kitchen-wait as ${LOGINS[0]} on a scratch table of"
echo "    their own in /tmp, the ACLs. Nobody's home or Claude Code settings are changed."
echo "    Undo script (written before any change): $UNDO"
if [[ "$ASSUME_YES" != 1 ]]; then
	printf "Go ahead? [y/N] "
	read -r ans || ans=""
	[[ "$ans" == y || "$ans" == Y ]] || { echo "Stopped. Nothing was installed."; exit 0; }
fi

# ------------------------------------------------------------------ 3. undo script first
say "3/6 writing the undo script first"
SRC_SUM="$(sha256sum "$SRC" | cut -d' ' -f1)"
CONF_SUM="$(sha256sum "$STAGE/config.json" | cut -d' ' -f1)"
ETC_NEW=0; [[ -d "$ETC" ]] || ETC_NEW=1
OWNER_UID="$(id -u)"
q() { printf '%q' "$1"; }
{
	cat <<EOF
#!/usr/bin/env bash
# Undo of the kitchen-table install of $TS (written by install.sh). Self-contained.
set -uo pipefail
M=$(q "$MARK")
# The install lock, held from here to the end (over the question too): no install and no other undo can run in
# between, so the check below cannot go stale while this waits for an answer. When install.sh runs this undo
# itself, fd 9 is its own hold on the lock and is used as it is.
L=$(q "$LOCK")
FD9="\$(stat -L -c %d:%i /proc/self/fd/9 2>/dev/null)"
if [[ -z "\$FD9" || "\$FD9" != "\$(stat -c %d:%i "\$L" 2>/dev/null)" ]]; then
	exec 9>>"\$L" || { echo "STOP: cannot open the install lock \$L. Nothing was changed."; exit 1; }
fi
flock -n 9 || { echo "STOP: a kitchen-table install or undo is running. Try again when it is done. Nothing was changed."; exit 1; }
if [[ "\$(cat "\$M" 2>/dev/null)" != $TS ]]; then
	echo "STOP: this undo belongs to the kitchen-table install of $TS, but the install in place is: \$(cat "\$M" 2>/dev/null || echo none)."
	echo "Nothing was changed. Use the undo of the install in place (in $(q "$STATE"))."
	exit 1
fi
echo "Will: remove $(q "$BIN")/kitchen, kitchen-hook and kitchen-wait and $(q "$CONF") (when they are still the"
echo "      ones installed), and the table folders under $(q "$TABLE") that hold no files. Every note stays:"
echo "      a folder with files in it is kept, with its permissions. Nobody's home is touched."
if [[ "\${1:-}" != --yes ]]; then printf "Go ahead? [y/N] "; read -r ans; [[ "\$ans" == y || "\$ans" == Y ]] || { echo "Stopped. Nothing was changed."; exit 0; }; fi
B=$(q "$BIN")
rm -f "\$B/kitchen.new.$TS"
for l in kitchen-hook kitchen-wait; do
	if [[ -L "\$B/\$l" && "\$(readlink "\$B/\$l")" == kitchen ]]; then rm -f "\$B/\$l"; echo "removed \$B/\$l"
	elif [[ -e "\$B/\$l" || -L "\$B/\$l" ]]; then echo "KEPT \$B/\$l: not the symlink install.sh made"; fi
done
if [[ -f "\$B/kitchen" && ! -L "\$B/kitchen" ]]; then
	if [[ "\$(sha256sum "\$B/kitchen" | cut -d' ' -f1)" == $SRC_SUM ]]; then rm -f "\$B/kitchen"; echo "removed \$B/kitchen"
	else echo "KEPT \$B/kitchen: changed since it was installed"; fi
fi
C=$(q "$CONF")
rm -f "\$C.new.$TS"
CONF_GONE=1
if [[ -f "\$C" ]]; then
	KEEP=0
	if [[ "\$(sha256sum "\$C" | cut -d' ' -f1)" != $CONF_SUM ]]; then
		if cp -a "\$C" $(q "$STATE/config.json.changed-$TS"); then echo "the config had been changed: a copy is in $(q "$STATE/config.json.changed-$TS")"
		else echo "KEPT \$C: it had been changed and a copy could not be saved"; KEEP=1; CONF_GONE=0; fi
	fi
	[[ "\$KEEP" == 1 ]] || { rm -f "\$C"; echo "removed \$C"; }
fi
[[ $ETC_NEW == 1 && "\$CONF_GONE" == 1 ]] && rmdir $(q "$ETC") 2>/dev/null && echo "removed $(q "$ETC")"
T=$(q "$TABLE")
# The table is this install's only when it is the very folder it made (device and inode, recorded right after the
# mkdir), not another folder put at the same path since.
TID="\$(cat $(q "$STATE/table-$TS.id") 2>/dev/null)"
if [[ -d "\$T" && ! -L "\$T" && "\$(stat -c %u "\$T")" == $OWNER_UID && -n "\$TID" && "\$(stat -c %d:%i "\$T")" == "\$TID" ]]; then
	for f in$(printf ' %q' "${FOLDERS[@]}"); do
		d="\$T/\$f"
		[[ -d "\$d" && ! -L "\$d" ]] || continue
		rm -f "\$d/.kitchen-acl-test-$TS"
		n="\$(find "\$d" -mindepth 1 -maxdepth 1 | wc -l)"
		if [[ "\$n" == 0 ]]; then rmdir "\$d" && echo "removed \$d"; else echo "KEPT \$d: it holds \$n file(s) (notes are the record)"; fi
	done
	if rmdir "\$T" 2>/dev/null; then echo "removed \$T"
	else
		echo "KEPT \$T (it still holds folders with notes). Check them, then remove the folder by hand if wanted."
		echo "     To install again, move it aside first (for example: mv \$T \$T.old): install.sh refuses an existing table."
	fi
elif [[ -e "\$T" || -L "\$T" ]]; then echo "KEPT \$T: it is not the folder this install made (not a folder, another owner, or another folder put there since)"; fi
rm -f "\$M" $(q "$STATE/table-$TS.id")
echo "Members remove kitchen-hook and kitchen-wait from their own Claude Code settings; this undo does not touch them."
echo "Undone: kitchen-table ($TS)."
EOF
} >"$UNDO"
chmod 0700 "$UNDO"
bash -n "$UNDO" || { echo "STOP: the undo script does not parse (nothing was installed)" >&2; exit 1; }
info "wrote $UNDO"
APPLIED=1
echo "$TS" >"$MARK"
chmod 0600 "$MARK"

# ------------------------------------------------------------------ 4. apply
say "4/6 apply"
mkdir -p "$BIN"
cp "$SRC" "$BIN/kitchen.new.$TS"
chown root:root "$BIN/kitchen.new.$TS"
chmod 0755 "$BIN/kitchen.new.$TS"
mv -f "$BIN/kitchen.new.$TS" "$BIN/kitchen"
ln -s kitchen "$BIN/kitchen-hook"
ln -s kitchen "$BIN/kitchen-wait"
info "a. $BIN/kitchen, kitchen-hook, kitchen-wait"
[[ -d "$ETC" ]] || { mkdir -p "$ETC"; chown root:root "$ETC"; chmod 0755 "$ETC"; }
cp "$STAGE/config.json" "$CONF.new.$TS"
chown root:root "$CONF.new.$TS"
chmod 0644 "$CONF.new.$TS"
mv -f "$CONF.new.$TS" "$CONF"
info "b. $CONF"
mkdir "$TABLE"
stat -c %d:%i "$TABLE" >"$STATE/table-$TS.id"   # the undo acts only on this very folder
MADE_TABLE=1
chown root:root "$TABLE"
setfacl -b -k "$TABLE"   # drop any ACL inherited from the parent: only the entries below may exist
chmod 0750 "$TABLE"
RX=""; RWX=""
for l in "${LOGINS[@]}"; do RX+=",u:$l:rx"; RWX+=",u:$l:rwx"; done
setfacl -m "g::---${RX}" "$TABLE"
for f in "${FOLDERS[@]}"; do
	mkdir "$TABLE/$f"
	chown root:root "$TABLE/$f"
	setfacl -b -k "$TABLE/$f"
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
as() { local u="$1"; shift; as_member "$u" "$@" >/dev/null 2>&1; }
# A new file made as a member: O_CREAT|O_EXCL never follows a symlink and refuses anything already at the path.
# Any member can put an entry in a table folder and the TEST file's name is predictable, so touch (which follows
# a symlink as that member, to wherever it points) is never used there.
CREATE_PY='# kitchen-test-create
import os, sys
os.close(os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_NOCTTY | os.O_CLOEXEC, 0o640))'
as_create() { as "$1" /usr/bin/python3 -I -c "$CREATE_PY" "$2"; }
LOG="$STATE/test-$TS"
mkdir -p "$LOG"
info "unit tests (about a minute), from the root-only copy"
if (cd "$STAGE" && TMPDIR="$STAGE" KITCHEN_TEST_RELAXED=1 KITCHEN_TEST_INOTIFYWAIT="$IW" python3 -I -m unittest discover -s tests -t . ) >"$LOG/unittest.out" 2>&1 \
	&& ! grep -q 'skipped' "$LOG/unittest.out"; then
	t_ok "unit tests pass, none skipped ($(grep -E '^Ran ' "$LOG/unittest.out"))"
else t_fail "unit tests failed or skipped some: see $LOG/unittest.out"; fi
KA=(--config "$CONF")
out="$("$BIN/kitchen" "${KA[@]}" members 2>&1)" && t_ok "kitchen members reads the installed config" || t_fail "kitchen members: $out"
for i in "${!LOGINS[@]}"; do
	want="Kitchen table for "; [[ "$SIMULATE" == 1 ]] || want+="${NAMES[$i]}:"
	out="$(as_member "${LOGINS[$i]}" "$BIN/kitchen" "${KA[@]}" inbox 2>&1 || true)"
	# the member's read state must be keepable too: without it kitchen read and kitchen-wait fail (the waiter in
	# silence), while inbox and kitchen-hook work
	statenote="$(grep -m1 'cannot keep your read state' <<<"$out" || true)"
	if [[ "$out" == "$want"* && -z "$statenote" ]]; then t_ok "kitchen inbox as ${LOGINS[$i]}: ${out%%$'\n'*}"
	else t_fail "kitchen inbox as ${LOGINS[$i]}: ${statenote:-${out%%$'\n'*}}"; fi
	hook_out="$(printf '{"hook_event_name":"UserPromptSubmit","session_id":"kitchen-test"}' \
		| as_member "${LOGINS[$i]}" "$BIN/kitchen-hook" "${KA[@]}" 2>"$LOG/hook.err")" && hook_rc=0 || hook_rc=$?
	if [[ "$hook_rc" == 0 && ! -s "$LOG/hook.err" ]] && { [[ -z "$hook_out" ]] || printf '%s' "$hook_out" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)["hookSpecificOutput"]
assert d["hookEventName"] == "UserPromptSubmit" and d["additionalContext"].startswith("Kitchen table: ")'; }; then
		t_ok "kitchen-hook as ${LOGINS[$i]}: exit 0, $([[ -z "$hook_out" ]] && echo "silent" || echo "one additionalContext line")"
	else t_fail "kitchen-hook as ${LOGINS[$i]}: rc $hook_rc or output not the expected shape (see $LOG/hook.err)"; fi
done
out="$(as_member "${LOGINS[0]}" "$BIN/kitchen" "${KA[@]}" write --to "${NAMES[1]}" --subject x </dev/null 2>&1 || true)"
[[ "$out" == *"has no body"* ]] && t_ok "kitchen write refuses an empty note (nothing written)" || t_fail "kitchen write with no body: $out"
# kitchen-wait as the first member, on a scratch table of that member's own: the member makes every file there
# (root writes nothing into a folder a member controls), and no real read or wake state is touched
A="${LOGINS[0]}"
SCR="$(as_member "$A" mktemp -d /tmp/kitchen-test.XXXXXX)"
python3 -I - "$CONF" "$SCR/table" <<'PY' | as_member "$A" sh -c 'umask 077 && cat >"$1"' sh "$SCR/config.json"
import json, sys
d = json.load(open(sys.argv[1]))
d["root"], d["limits"] = sys.argv[2], {}
print(json.dumps(d))
PY
as_member "$A" mkdir -p "$SCR/table/${INBOXES[0]}" "$SCR/home"
SA=(--config "$SCR/config.json" --home "$SCR/home")
# kitchen-hook must report an unread note: its silence on the real table above proves only that it starts (it
# prints nothing on any error, by design)
as_member "$A" sh -c 'printf "Subject: kitchen-hook install TEST\n\nTEST-BODY-MUST-NOT-SHOW\n" >"$1/.t" && mv "$1/.t" "$1/$2"' \
	sh "$SCR/table/${INBOXES[0]}" "$(date +%Y-%m-%d)-kitchen-hook-test.md"
hook_out="$(printf '{"hook_event_name":"SessionStart","session_id":"kitchen-test"}' | as_member "$A" "$BIN/kitchen-hook" "${SA[@]}" 2>/dev/null || true)"
if printf '%s' "$hook_out" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)["hookSpecificOutput"]
c = d["additionalContext"]
assert d["hookEventName"] == "SessionStart" and "1 new note" in c and "kitchen-hook install TEST" in c and "TEST-BODY" not in c' 2>/dev/null; then
	t_ok "kitchen-hook as $A: reports an unread note on the scratch table (one line, no body)"
else t_fail "kitchen-hook as $A: did not report the scratch table's unread note: $(printf '%s' "$hook_out" | head -c 200)"; fi
rc=0; printf '{"hook_event_name":"SessionStart","session_id":"kitchen-test"}' | as_member "$A" "$BIN/kitchen-wait" \
	"${SA[@]}" --timeout 2 >/dev/null 2>"$LOG/wait-arm.err" || rc=$?
[[ "$rc" == 0 && ! -s "$LOG/wait-arm.err" ]] && t_ok "kitchen-wait as $A: a SessionStart arm times out quietly" \
	|| t_fail "kitchen-wait as $A: rc $rc on a quiet timeout (see $LOG/wait-arm.err)"
{ printf '{"hook_event_name":"Stop","session_id":"kitchen-test"}' | as_member "$A" "$BIN/kitchen-wait" \
	"${SA[@]}" --timeout 20 >"$LOG/wait-wake.out" 2>"$LOG/wait-wake.err" \
	&& echo 0 >"$LOG/wait-wake.rc" || echo $? >"$LOG/wait-wake.rc"; } &
WPID=$!
sleep 2
as_member "$A" sh -c 'printf "From: install TEST\nSubject: kitchen-wait install TEST\n\nTEST-BODY-MUST-NOT-SHOW\n" >"$1/.t" && mv "$1/.t" "$1/$2"' \
	sh "$SCR/table/${INBOXES[0]}" "$(date +%Y-%m-%d)-kitchen-install-test.md"
wait "$WPID" || true
WPID=""
rc="$(cat "$LOG/wait-wake.rc" 2>/dev/null || echo none)"
if [[ "$rc" == 2 ]] && [[ "$(wc -l <"$LOG/wait-wake.err")" == 1 && ! -s "$LOG/wait-wake.out" ]] \
	&& grep -q '^Kitchen table: new note from .*kitchen-wait install TEST' "$LOG/wait-wake.err" && ! grep -q 'TEST-BODY' "$LOG/wait-wake.err"; then
	t_ok "kitchen-wait as $A: a new note woke it with exit 2 and one line on stderr, no body, nothing on stdout"
else t_fail "kitchen-wait as $A: rc $rc, stderr ($(wc -l <"$LOG/wait-wake.err" 2>/dev/null) lines): $(head -c 200 "$LOG/wait-wake.err" 2>/dev/null), stdout: $(head -c 100 "$LOG/wait-wake.out" 2>/dev/null)"; fi
as_member "$A" sh -c 'rm -rf -- "$1"' sh "$SCR" && SCR="" || t_fail "could not remove the scratch table $SCR as $A"
# the ACLs: B writes in every folder and every other member reads it there (each folder's default ACL, not only
# the first inbox's); in A's inbox A cannot delete B's file and B can. The table is shared reading on purpose:
# every member reads every note.
B="${LOGINS[1]}"
for fo in "${FOLDERS[@]}"; do
	f="$TABLE/$fo/.kitchen-acl-test-$TS"
	as_create "$B" "$f" && t_ok "$B writes a new file in $fo/" || { t_fail "$B cannot write a new file in $fo/ (or something was there already)"; continue; }
	for r in "${LOGINS[@]}"; do
		[[ "$r" == "$B" ]] && continue
		as "$r" test -r "$f" && t_ok "$r reads $B's file in $fo/" || t_fail "$r cannot read $B's file in $fo/"
	done
done
f="$TABLE/${INBOXES[0]}/.kitchen-acl-test-$TS"
as "$A" rm -f "$f" || true
[[ -e "$f" ]] && t_ok "$A cannot delete $B's file" || t_fail "$A deleted $B's file (sticky bit missing?)"
as "$B" rm -f "$f" || true
[[ -e "$f" ]] && t_fail "$B cannot delete their own file" || t_ok "$B deletes their own file"
for fo in "${FOLDERS[@]}"; do rm -f -- "$TABLE/$fo/.kitchen-acl-test-$TS" || true; done
as_create "$A" "$TABLE/handoffs/.kitchen-acl-test-$TS" && t_ok "$A writes a new file in handoffs" || t_fail "$A cannot write a new file in handoffs (or something was there already)"
rm -f -- "$TABLE/handoffs/.kitchen-acl-test-$TS" || true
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
[[ "$(sha256sum "$CONF" | cut -d' ' -f1)" == "$CONF_SUM" ]] && vok "installed config is the one shown in the plan" || vfail "installed config differs from the one shown"
[[ "$(sha256sum "$BIN/kitchen" | cut -d' ' -f1)" == "$SRC_SUM" ]] && vok "installed kitchen is the checked copy of kitchen.py" || vfail "installed kitchen differs from the checked copy"
mode_owner_is "$TABLE" 750 && vok "$TABLE 0750 root" || vfail "$TABLE mode or owner wrong"
for f in "${FOLDERS[@]}"; do
	missing=""
	for l in "${LOGINS[@]}"; do getfacl -p "$TABLE/$f" 2>/dev/null | grep -q "^user:$l:rwx" || missing+=" $l"; done
	for l in "${LOGINS[@]}"; do getfacl -p -d "$TABLE/$f" 2>/dev/null | grep -q "^user:$l:r-x" || missing+=" $l(default)"; done
	mode_owner_is "$TABLE/$f" 1770 && [[ -z "$missing" ]] && vok "$f/: 1770, every member rwx, new notes readable by every member" \
		|| vfail "$f/: mode wrong or no rwx (or no default read entry) for:$missing"
done
left=0
for f in "$TABLE"/*/.kitchen-acl-test-*; do [[ -e "$f" ]] && left=1; done
[[ "$left" == 0 ]] && vok "no TEST files left on the table" || vfail "a TEST file is left on the table"
say "done"
if [[ "$VF" -gt 0 ]]; then echo "$VF verify step(s) failed. Undo: sudo bash $UNDO"; exit 1; fi
echo "kitchen-table is in. Each member adds the hooks to their own Claude Code settings (see README.md)."
echo "Undo: sudo bash $UNDO"
