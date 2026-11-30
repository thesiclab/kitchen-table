"""runuser-model.py: the simulation's stand-in for `runuser -u USER -- CMD...` (never used on a real install).

The simulation runs unprivileged, so it cannot become another user. For `touch P`, `test -r P`, `test -x P`,
`rm -f P` and install.sh's exclusive create (python3 -I -c "# kitchen-test-create ..." P) it answers from a small
model of Unix permissions plus the ACL entries install.sh asked for (every setfacl call is in <T>/acl.log). Any
other command (the tool, its hooks, mktemp) runs as is, as the simulation's own user.

Model: files this stub created belong to their creator (<T>/owners.tsv); everything else belongs to root. A named
ACL entry for the user decides; a file created in a folder takes the folder's default entries, capped at read
(the note mode's group bits are the mask). Folders with ACL entries on the way down need x. In a sticky folder
only the file's owner (or root) deletes.
SIM_FLIP=<user>:<op>:<path substring> turns one answer around (the fail mode). Planted problems for other modes:
SIM_PLANT=link:<target> or dir puts a symlink or a folder (as another member would) at the first TEST file path
before the command runs; SIM_STOP_INBOX=<user> stops that member's `kitchen inbox` (SIGSTOP, as the member could);
SIM_RO_HOME=<path> gives every member's `kitchen inbox` a home where no state can be kept; SIM_NOISY_WAIT=1 makes
kitchen-wait print an extra line on stdout and on stderr when it wakes.
"""
import os
import sys

T = sys.argv[1]
args = sys.argv[2:]
if len(args) < 4 or args[0] != "-u" or args[2] != "--":
    sys.exit(2)
user, cmd = args[1], args[3:]
try:   # a member's command must not inherit the install lock (fd 9): logged, and sim-install.sh fails on it
    os.fstat(9)
    with open(os.path.join(T, "fd9.log"), "a") as f:
        f.write(f"{user}: {' '.join(cmd)[:120]}\n")
except OSError:
    pass
if os.environ.get("SIM_BREAK_HOOK") and os.path.basename(cmd[0]) == "kitchen-hook":
    sys.stdin.read()   # the brokenhook mode: a kitchen-hook that is silent whatever happens
    sys.exit(0)
CREATE = len(cmd) == 5 and cmd[1:3] == ["-I", "-c"] and cmd[3].startswith("# kitchen-test-create")
probe = cmd[-1] if (CREATE or cmd[0] in ("touch", "test", "rm")) else ""
plant = os.environ.get("SIM_PLANT", "")
marker = os.path.join(T, "planted")
if plant and ".kitchen-acl-test-" in probe and not os.path.exists(marker):
    open(marker, "w").close()
    if plant.startswith("link:"):
        os.symlink(plant[len("link:"):], probe)
    else:
        os.mkdir(probe)
    with open(os.path.join(T, "owners.tsv"), "a") as f:
        f.write(f"{os.path.normpath(probe)}\tkt-sim-human\n")
base = os.path.basename(cmd[0])
if base == "kitchen" and "inbox" in cmd:
    if os.environ.get("SIM_STOP_INBOX") == user:
        import signal
        os.kill(os.getpid(), signal.SIGSTOP)
    if os.environ.get("SIM_RO_HOME"):
        cmd = [cmd[0], "--home", os.environ["SIM_RO_HOME"]] + cmd[1:]
if base == "kitchen-wait" and os.environ.get("SIM_NOISY_WAIT"):
    import subprocess
    rc = subprocess.run(cmd).returncode
    if rc == 2:
        print("kitchen-wait: an extra line on stdout")
        print("kitchen-wait: an extra diagnostic line", file=sys.stderr)
    sys.exit(rc)
if cmd[0] not in ("touch", "test", "rm") and not CREATE:
    os.execvp(cmd[0], cmd)


def acl():
    """{path: {"access": {user: perms}, "default": {user: perms}}} from the logged setfacl calls."""
    out = {}
    try:
        lines = open(os.path.join(T, "acl.log")).read().splitlines()
    except OSError:
        return out
    for ln in lines:
        a = [x for x in ln.split("\t") if x]
        dflt, spec, paths, i = False, None, [], 0
        while i < len(a):
            if a[i] == "-d":
                dflt = True
            elif a[i] == "-m":
                spec = a[i + 1]
                i += 1
            else:
                paths.append(os.path.normpath(a[i]))
            i += 1
        for item in (spec or "").split(","):
            parts = item.split(":")
            if len(parts) == 3 and parts[0] == "u" and parts[1]:
                for p in paths:
                    out.setdefault(p, {"access": {}, "default": {}})["default" if dflt else "access"][parts[1]] = parts[2]
    return out


ACL = acl()


def owners():
    d = {}
    try:
        for ln in open(os.path.join(T, "owners.tsv")).read().splitlines():
            p, _, u = ln.partition("\t")
            d[p] = u
    except OSError:
        pass
    return d


OWNERS = owners()


def owner(p):
    return OWNERS.get(os.path.normpath(p), "root")


def can(p, want):
    p = os.path.normpath(p)
    if user == "root" or owner(p) == user:
        return True
    if p in ACL and user in ACL[p]["access"]:
        perms = ACL[p]["access"][user]
    elif p in OWNERS:   # created here: the parent's default entry, capped at read
        parent = ACL.get(os.path.dirname(p), {}).get("default", {})
        perms = parent.get(user, "").replace("w", "").replace("x", "").replace("X", "")
    else:
        mode = os.stat(p).st_mode
        perms = "".join(c for c, bit in (("r", 4), ("w", 2), ("x", 1)) if mode & bit)
    return want in perms


def path_ok(p):
    """x on every folder on the way down that has ACL entries (the table and its folders)."""
    d = os.path.dirname(os.path.normpath(p))
    while d != "/":
        if d in ACL and not can(d, "x"):
            return False
        d = os.path.dirname(d)
    return True


def flip(op, p, result):
    f = os.environ.get("SIM_FLIP", "")
    fu, _, rest = f.partition(":")
    fop, _, sub = rest.partition(":")
    if f and fu == user and fop == op and sub in p:
        return not result
    return result


op = "create" if CREATE else cmd[0]
if op == "create":
    p = os.path.normpath(cmd[-1])
    parent = os.path.dirname(p)
    if os.path.lexists(p):   # O_CREAT|O_EXCL: anything at the path, a symlink too, is refused (never followed)
        print(f"create: {p}: File exists", file=sys.stderr)
        sys.exit(1)
    ok = path_ok(p) and can(parent, "w") and can(parent, "x")
    if not flip("touch", p, ok):
        print(f"create: {p}: Permission denied", file=sys.stderr)
        sys.exit(1)
    open(p, "x").close()
    with open(os.path.join(T, "owners.tsv"), "a") as f:
        f.write(f"{p}\t{user}\n")
    sys.exit(0)
if op == "test" and len(cmd) == 3 and cmd[1] in ("-r", "-x"):
    p = cmd[2]
    ok = os.path.exists(p) and path_ok(p) and can(p, cmd[1][1])
    sys.exit(0 if flip("test", p, ok) else 1)
if op == "touch" and len(cmd) == 2:
    p = os.path.normpath(cmd[1])
    parent = os.path.dirname(p)
    ok = path_ok(p) and can(parent, "w") and can(parent, "x")
    if not flip("touch", p, ok):
        print(f"touch: cannot touch '{p}': Permission denied", file=sys.stderr)
        sys.exit(1)
    if os.path.islink(p):   # touch follows a symlink, as the member, to wherever it points
        p = os.path.realpath(p)
    if not os.path.exists(p):
        open(p, "a").close()
        with open(os.path.join(T, "owners.tsv"), "a") as f:
            f.write(f"{p}\t{user}\n")
    sys.exit(0)
if op == "rm" and len(cmd) == 3 and cmd[1] == "-f":
    p = os.path.normpath(cmd[2])
    if not os.path.lexists(p):
        sys.exit(0)
    parent = os.path.dirname(p)
    ok = path_ok(p) and can(parent, "w") and can(parent, "x")
    if ok and os.stat(parent).st_mode & 0o1000 and user not in (owner(p), owner(parent), "root"):
        ok = False
    if not flip("rm", p, ok):
        print(f"rm: cannot remove '{p}': Operation not permitted", file=sys.stderr)
        sys.exit(1)
    os.unlink(p)
    sys.exit(0)
print(f"runuser-model: unsupported command {cmd!r}", file=sys.stderr)
sys.exit(2)
