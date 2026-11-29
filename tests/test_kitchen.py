"""Unit tests for kitchen.py (the kitchen table CLI and its hooks). Temp folders only; never touches a real table.
  python3 -m unittest            (from the repo root)
"""
import importlib.util
import io
import json
import os
import pwd
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(os.path.dirname(HERE), "kitchen.py")
spec = importlib.util.spec_from_file_location("kitchen", SRC)
kitchen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kitchen)

INOTIFYWAIT = os.environ.get("KITCHEN_TEST_INOTIFYWAIT") or shutil.which("inotifywait")
ME_LOGIN = pwd.getpwuid(os.getuid()).pw_name
# fake uids for the in-process tests: alice-agent, bob-agent, human (exempt) and a stranger
ALICE, BOB, HUMAN, MALLORY = 1001, 1002, 1000, 1003
UIDS = {ALICE: "alice-test", BOB: "bob-test", HUMAN: "carol-test", MALLORY: "mallory-test"}


def put(path, text):
    with open(path, "w") as f:
        f.write(text)


def get(path):
    with open(path) as f:
        return f.read()


def user_of(uid):
    return UIDS.get(uid)


def members(alice_login="alice-test"):
    return [
        {"name": "alice-agent", "login": alice_login},
        {"name": "bob-agent", "login": "bob-test"},
        {"name": "human", "login": "carol-test", "exempt": True},
    ]


def read_until(stream, word, limit=10.0):
    end, buf = time.monotonic() + limit, ""
    while time.monotonic() < end and word not in buf:
        line = stream.readline()
        if not line:
            break
        buf += line
    return buf


def make_table(root, cfg_members):
    for m in cfg_members:
        os.makedirs(os.path.join(root, m.get("inbox", "to-" + m["name"])))
    os.makedirs(os.path.join(root, kitchen.SHARED))


def write_config(path, **kw):
    with open(path, "w") as f:
        json.dump(kw, f)
    os.chmod(path, 0o644)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.join(self.tmp.name, "table")
        make_table(self.root, members())
        self.homes = {u: os.path.join(self.tmp.name, "home", n) for u, n in UIDS.items()}
        for h in self.homes.values():
            os.makedirs(h)
        self.owners = {}   # note path -> uid (the tests' stand-in for the file owner)
        self.config = os.path.join(self.tmp.name, "config.json")   # never the host's /etc/kitchen-table
        self.set_config(max_notes_per_window=100)
        self.real = os.getuid()

    def tearDown(self):
        self.tmp.cleanup()

    def set_config(self, **limits):
        write_config(self.config, root=self.root, members=members(), limits=limits)

    def cfg(self):
        return kitchen.load_config(self.config)

    def owner_of(self, path):
        return self.owners.get(os.path.realpath(path), self.real)

    def run_cmd(self, uid, *argv, stdin=""):
        out, err = io.StringIO(), io.StringIO()
        old = sys.stderr
        sys.stderr = err
        try:
            rc = kitchen.main(["--home", self.homes[uid], "--config", self.config, *argv], uid=uid, out=out,
                              stdin=io.StringIO(stdin), user_of=user_of, owner_of=self.owner_of, prog="kitchen")
        finally:
            sys.stderr = old
        return rc, out.getvalue(), err.getvalue()

    def write(self, uid, to, subject, body="hello\n"):
        folder = os.path.join(self.root, "to-" + to)
        before = set(os.listdir(folder))
        rc, out, err = self.run_cmd(uid, "write", "--to", to, "--subject", subject, stdin=body)
        self.assertEqual(rc, 0, err)
        new = set(os.listdir(folder)) - before
        self.assertEqual(len(new), 1)
        path = os.path.realpath(os.path.join(folder, new.pop()))
        self.owners[path] = uid
        return path

    def kitchen_for(self, uid, **kw):
        return kitchen.Kitchen(uid, self.cfg(), home=self.homes[uid], user_of=user_of, owner_of=self.owner_of, **kw)


class TestConfig(Base):
    def good(self, **over):
        d = {"root": "/srv/kitchen-table", "members": members()}
        d.update(over)
        return d

    def test_parse_and_defaults(self):
        c = kitchen.parse_config({"members": members()})
        self.assertEqual(c["root"], kitchen.DEFAULT_ROOT)
        self.assertEqual(c["root"], "/srv/kitchen-table")
        self.assertEqual(c["inotifywait"], "/usr/bin/inotifywait")
        self.assertEqual([m["inbox"] for m in c["members"]], ["to-alice-agent", "to-bob-agent", "to-human"])
        self.assertEqual([m["exempt"] for m in c["members"]], [False, False, True])
        self.assertEqual(c["limits"], kitchen.DEFAULTS)
        self.assertEqual(c["warnings"], [])

    def test_default_limits(self):
        self.assertEqual(kitchen.DEFAULTS, {"window_hours": 6, "max_notes_per_window": 6, "max_wakes_per_window": 6,
                                            "wake_cooldown_minutes": 10, "max_body_kib": 16})

    def test_custom_inbox_and_comments(self):
        m = members()
        m[0]["inbox"] = "alice"
        c = kitchen.parse_config(self.good(members=m, _comment="free text"))
        self.assertEqual(c["members"][0]["inbox"], "alice")

    def test_bad_members_refused(self):
        dup_name = members() + [{"name": "alice-agent", "login": "other"}]
        dup_login = members() + [{"name": "dave", "login": "bob-test"}]
        dup_inbox = members() + [{"name": "dave", "login": "dave", "inbox": "to-bob-agent"}]
        cases = {
            "no members": self.good(members=None),
            "one member": self.good(members=members()[:1]),
            "member not an object": self.good(members=members()[:2] + ["x"]),
            "upper-case name": self.good(members=[{"name": "Alice", "login": "a"}, {"name": "b", "login": "b"}]),
            "name with a slash": self.good(members=[{"name": "a/b", "login": "a"}, {"name": "b", "login": "b"}]),
            "no login": self.good(members=[{"name": "a"}, {"name": "b", "login": "b"}]),
            "inbox with dots": self.good(members=[{"name": "a", "login": "a", "inbox": ".."},
                                                  {"name": "b", "login": "b"}]),
            "inbox is the shared folder": self.good(members=[{"name": "a", "login": "a", "inbox": "handoffs"},
                                                             {"name": "b", "login": "b"}]),
            "exempt not a bool": self.good(members=[{"name": "a", "login": "a", "exempt": "yes"},
                                                    {"name": "b", "login": "b"}]),
            "unknown member key": self.good(members=[{"name": "a", "login": "a", "exmept": True},
                                                     {"name": "b", "login": "b"}]),
            "duplicate name": self.good(members=dup_name),
            "duplicate login": self.good(members=dup_login),
            "duplicate inbox": self.good(members=dup_inbox),
            "relative root": self.good(root="srv/table"),
            "root is /": self.good(root="/"),
            "unknown top key": self.good(rooot="/x"),
            "not an object": [],
        }
        for what, d in cases.items():
            with self.subTest(what=what):
                with self.assertRaises(kitchen.ConfigError):
                    kitchen.parse_config(d)

    def test_bad_limits_mean_defaults_with_warnings(self):
        for lim in ({"max_notes_per_window": -1, "max_body_kib": "big", "window_hours": True},
                    {"max_body_kib": 100000}, "not an object"):
            with self.subTest(lim=lim):
                c = kitchen.parse_config(self.good(limits=lim))
                self.assertEqual(c["limits"], kitchen.DEFAULTS)
                self.assertTrue(c["warnings"])
        c = kitchen.parse_config(self.good(limits={"max_notes_per_window": 3, "typo_limit": 1}))
        self.assertEqual(c["limits"]["max_notes_per_window"], 3)
        self.assertIn("typo_limit", c["warnings"][0])

    def test_file_checks(self):
        with self.assertRaises(kitchen.ConfigError):
            kitchen.load_config(os.path.join(self.tmp.name, "missing.json"))
        put(self.config, "{not json")
        with self.assertRaises(kitchen.ConfigError):
            kitchen.load_config(self.config)
        self.set_config()
        os.chmod(self.config, 0o664)                   # group-writable: anyone in the group could rename members
        with self.assertRaises(kitchen.ConfigError):
            kitchen.load_config(self.config)
        self.assertTrue(kitchen.load_config(self.config, check_owner=False)["members"])   # check-config only
        os.chmod(self.config, 0o644)
        link = os.path.join(self.tmp.name, "link.json")
        os.symlink(self.config, link)
        with self.assertRaises(kitchen.ConfigError):  # a symlink is refused
            kitchen.load_config(link)

    def test_cli_with_a_bad_config_refuses(self):
        put(self.config, "[]")
        rc, _, err = self.run_cmd(ALICE, "inbox")
        self.assertEqual(rc, 2)
        self.assertIn("JSON object", err)

    def test_check_config_and_members(self):
        rc, out, _ = self.run_cmd(MALLORY, "check-config", self.config)   # anyone may check a file
        self.assertEqual(rc, 0)
        self.assertIn("alice-agent", out)
        self.assertIn("OK", out)
        rc, out, _ = self.run_cmd(MALLORY, "check-config", "--tsv", self.config)
        lines = [ln.split("\t") for ln in out.splitlines()]
        self.assertEqual(lines[0], ["root", self.root])
        self.assertIn(["member", "human", "carol-test", "to-human", "exempt"], lines)
        rc, out, _ = self.run_cmd(MALLORY, "members")
        self.assertEqual(rc, 0)
        self.assertIn("exempt from the note limits", out)


class TestIdentity(Base):
    def test_members(self):
        for uid, me in ((ALICE, "alice-agent"), (BOB, "bob-agent"), (HUMAN, "human")):
            k = self.kitchen_for(uid)
            self.assertEqual(k.me, me)
            self.assertEqual(k.inbox_folder(), "to-" + me)

    def test_stranger_refused(self):
        rc, _, err = self.run_cmd(MALLORY, "inbox")
        self.assertEqual(rc, 2)
        self.assertIn("not a member", err)
        self.assertEqual(self.run_cmd(MALLORY, "write", "--to", "alice-agent", "--subject", "s", stdin="b")[0], 2)
        self.assertEqual(os.listdir(os.path.join(self.root, "to-alice-agent")), [])

    def test_inbox_names_the_reader(self):
        self.assertIn("for bob-agent", self.run_cmd(BOB, "inbox")[1])
        self.assertIn("for human", self.run_cmd(HUMAN, "inbox")[1])

    def test_environment_does_not_change_identity(self):
        old = dict(os.environ)
        try:
            os.environ.update(USER="carol-test", LOGNAME="carol-test", HOME=self.homes[HUMAN])
            self.assertEqual(self.kitchen_for(ALICE).me, "alice-agent")
        finally:
            os.environ.clear()
            os.environ.update(old)


class TestWrite(Base):
    def test_note_shape(self):
        p = self.write(ALICE, "bob-agent", "Two small fixes: in your setup!", "line one\nline two\n")
        name = os.path.basename(p)
        self.assertRegex(name, r"^\d{4}-\d{2}-\d{2}-alice-agent-two-small-fixes-in-your-setup\.md$")
        text = get(p)
        self.assertTrue(text.startswith("From: alice-agent\nTo: bob-agent\nDate: "))
        self.assertIn("\nSubject: Two small fixes: in your setup!\n\nline one\nline two\n", text)
        self.assertEqual(os.stat(p).st_mode & 0o777, 0o640)
        self.assertEqual([n for n in os.listdir(os.path.dirname(p)) if n.startswith(".")], [])

    def test_custom_inbox_folder(self):
        m = members()
        m[1]["inbox"] = "bob"
        os.makedirs(os.path.join(self.root, "bob"))
        write_config(self.config, root=self.root, members=m)
        rc, _, err = self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "hi", stdin="x")
        self.assertEqual(rc, 0, err)
        self.assertEqual(len(os.listdir(os.path.join(self.root, "bob"))), 1)

    def test_same_name_never_replaced(self):
        a = self.write(BOB, "alice-agent", "same")
        b = self.write(BOB, "alice-agent", "same")
        self.assertNotEqual(a, b)
        self.assertTrue(b.endswith("-same-2.md"))

    def test_file_body(self):
        f = os.path.join(self.tmp.name, "body.md")
        put(f, "from a file\n")
        rc, _, err = self.run_cmd(HUMAN, "write", "--to", "alice-agent", "--subject", "x", "--file", f)
        self.assertEqual(rc, 0, err)
        n = os.listdir(os.path.join(self.root, "to-alice-agent"))[0]
        self.assertIn("-human-x.md", n)
        self.assertIn("from a file", get(os.path.join(self.root, "to-alice-agent", n)))

    def test_refusals(self):
        rc, _, err = self.run_cmd(ALICE, "write", "--to", "alice-agent", "--subject", "s", stdin="b")
        self.assertEqual(rc, 2)
        self.assertIn("your own inbox", err)
        rc, _, err = self.run_cmd(ALICE, "write", "--to", "mallory", "--subject", "s", stdin="b")
        self.assertEqual(rc, 2)                        # unknown member
        self.assertIn("must be a member: bob-agent, human", err)
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "", stdin="b")[0], 2)
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "s", stdin="  \n")[0], 2)
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "a\x1bb", stdin="b")[0], 2)
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "x" * 121, stdin="b")[0], 2)
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--bogus", stdin="b")[0], 2)
        self.assertEqual(os.listdir(os.path.join(self.root, "to-bob-agent")), [])

    def test_atomic_rename_never_replaces(self):
        p = self.write(ALICE, "bob-agent", "atomic")
        self.assertEqual(os.stat(p).st_nlink, 1)   # renamed into place, not linked: one name, one moved_to event
        t = os.path.join(self.root, "to-bob-agent", ".t")
        put(t, "other")
        self.assertFalse(kitchen.rename_noreplace(t, p))
        self.assertIn("hello", get(p))     # the existing note is untouched

    def test_watch_sees_one_moved_to(self):
        if not INOTIFYWAIT:
            self.skipTest("inotifywait not installed")
        folder = os.path.join(self.root, "to-bob-agent")
        w = subprocess.Popen([INOTIFYWAIT, "-m", "-e", "close_write", "-e", "moved_to", "-e", "create",
                              "--format", "%e %f", folder], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            self.assertIn("Watches established", read_until(w.stderr, "Watches established"))
            self.write(ALICE, "bob-agent", "watched")
            time.sleep(0.3)
        finally:
            w.terminate()
            out = w.communicate(timeout=5)[0]
        named = [ln for ln in out.splitlines() if not ln.split(" ", 1)[1].startswith(".")]
        self.assertEqual(len(named), 1, out)       # the note's own name appears once, as a rename
        self.assertTrue(named[0].startswith("MOVED_TO "), out)

    def test_own_note_is_not_new_to_the_writer(self):
        self.write(ALICE, "bob-agent", "hi")
        self.assertEqual(len(self.kitchen_for(ALICE).load_seen()), 1)


# Secret-shaped fixtures are built at run time so no scanner sees a token-shaped literal in the repo.
SECRETS = {
    "private key block": "-----BEGIN OPENSSH " + "PRIVATE KEY-----",
    "AWS access key": "AKIA" + "ABCDEFGHIJKLMNOP",
    "GitHub token": "gh" + "p_" + "a1B2" * 9,
    "Slack token": "xo" + "xb-" + "1234567890-abcdef",
    "API key (sk-...)": "s" + "k-ant-" + "abcDEF123456ghiJKL7890xyz",
    "Stripe key": "s" + "k_live_" + "a1b2c3d4e5f6g7h8i9",
    "Google API key": "AI" + "za" + "A" * 35,
    "Telegram bot token": "1234567890:" + "AAH" + "x" * 32,
    "JSON web token": "ey" + "J" + "a" * 12 + "." + "b" * 12 + "." + "c" * 12,
    "age secret key": "AGE-SECRET-" + "KEY-1" + "Q" * 50,
    "password in a URL": "https://bob:" + "hunter22" + "@example.com/x",
    "secret assignment": "pass" + "word = " + "Tr0ub4dor&3xyz",
}
NOT_SECRETS = [
    "The token lives in the vault item example-service-token.",
    "commit 19f177c4b99c3b and sha256 " + "ab" * 32,
    "token: see the vault",
    "Read https://example.com/org/repo/pull/12 please.",
]


class TestSecretCheck(Base):
    def test_shapes_refused(self):
        for kind, s in SECRETS.items():
            with self.subTest(kind=kind):
                self.assertEqual(kitchen.secret_shape(s)[0], kind)
                rc, _, err = self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "s",
                                          stdin=f"line one\nhere: {s}\n")
                self.assertEqual(rc, 3)
                self.assertIn("line 2 of the body", err)
                self.assertIn("Nothing was written", err)
                self.assertNotIn(s, err)
        self.assertEqual(os.listdir(os.path.join(self.root, "to-bob-agent")), [])

    def test_exempt_member_is_checked_too(self):
        rc, _, _ = self.run_cmd(HUMAN, "write", "--to", "bob-agent", "--subject", "s", stdin=SECRETS["GitHub token"])
        self.assertEqual(rc, 3)

    def test_subject_checked(self):
        rc, _, err = self.run_cmd(BOB, "write", "--to", "alice-agent", "--subject", "key " + SECRETS["AWS access key"],
                                  stdin="b")
        self.assertEqual(rc, 3)
        self.assertIn("the subject", err)

    def test_ordinary_text_passes(self):
        for t in NOT_SECRETS:
            with self.subTest(t=t):
                self.assertIsNone(kitchen.secret_shape(t))


class TestInboxReadMark(Base):
    def test_flow(self):
        p1 = self.write(BOB, "alice-agent", "First from bob")
        self.write(HUMAN, "alice-agent", "One from the human")
        self.write(BOB, "human", "For the human")
        rc, out, _ = self.run_cmd(ALICE, "inbox")
        self.assertIn("2 new notes", out)
        self.assertIn("from bob-agent  First from bob", out)
        self.assertIn("from human  One from the human", out)
        rc, out, _ = self.run_cmd(ALICE, "read", os.path.basename(p1))
        self.assertIn("hello", out)
        self.assertIn("(from bob-agent)", out)
        self.assertIn("1 new note.", self.run_cmd(ALICE, "inbox")[1])
        self.run_cmd(ALICE, "read")
        self.assertIn("no new notes", self.run_cmd(ALICE, "inbox")[1])
        # the human's read state is their own
        self.assertIn("1 new note.", self.run_cmd(HUMAN, "inbox")[1])
        state = os.path.join(self.homes[ALICE], ".local/state/kitchen-table/seen.json")
        self.assertEqual(os.stat(state).st_mode & 0o777, 0o600)
        self.assertEqual(os.stat(os.path.dirname(state)).st_mode & 0o777, 0o700)
        self.assertFalse(any("seen" in n for _, _, fs in os.walk(self.root) for n in fs))

    def test_mark_read_prints_no_body(self):
        self.write(ALICE, "bob-agent", "a", "SECRET-FREE BODY TEXT\n")
        rc, out, _ = self.run_cmd(BOB, "mark-read", "--all")
        self.assertEqual(rc, 0)
        self.assertNotIn("BODY TEXT", out)
        self.assertIn("no new notes", self.run_cmd(BOB, "inbox")[1])

    def test_read_all_prints_read_notes_too(self):
        self.write(ALICE, "bob-agent", "a", "AAA\n")
        self.run_cmd(BOB, "mark-read", "--all")
        self.assertIn("AAA", self.run_cmd(BOB, "read", "--all")[1])

    def test_list(self):
        self.write(ALICE, "bob-agent", "to bob")
        self.write(BOB, "alice-agent", "to alice")
        out = self.run_cmd(ALICE, "list")[1]
        self.assertIn("to-alice-agent/ (1)", out)
        self.assertIn("handoffs/ (0)", out)
        self.assertIn("UNREAD", out)
        self.assertIn("read    ", out)   # alice's own note to bob counts as read for alice

    def test_sender_from_owner_not_header(self):
        p = os.path.join(self.root, "to-alice-agent", "2026-01-02-bob-agent-forged.md")
        put(p, "From: bob-agent\nTo: alice-agent\nSubject: forged\n\nx\n")
        self.owners[os.path.realpath(p)] = HUMAN      # the kernel says the human wrote it
        self.assertIn("from human", self.run_cmd(ALICE, "inbox")[1])
        self.owners[os.path.realpath(p)] = MALLORY    # not a member: header, marked as such
        self.assertIn("from bob-agent (by header)", self.run_cmd(ALICE, "inbox")[1])

    def test_resolve_stays_on_the_table(self):
        outside = os.path.join(self.tmp.name, "outside.md")
        put(outside, "x")
        for bad in (outside, "../outside.md", "to-alice-agent/../../outside.md", "nope.md"):
            with self.subTest(bad=bad):
                self.assertEqual(self.run_cmd(ALICE, "read", bad)[0], 2)

    def test_corrupt_state_is_survivable(self):
        self.write(BOB, "alice-agent", "x")
        state = os.path.join(self.homes[ALICE], ".local/state/kitchen-table/seen.json")
        os.makedirs(os.path.dirname(state), exist_ok=True)
        put(state, "{not json")
        rc, out, err = self.run_cmd(ALICE, "inbox")
        self.assertEqual(rc, 0)
        self.assertIn("1 new note", out)
        self.assertIn("unreadable", err)


class TestDelete(Base):
    def test_own_only(self):
        p = self.write(BOB, "alice-agent", "bob's")
        rc, _, err = self.run_cmd(ALICE, "delete", os.path.basename(p), "--yes")
        self.assertEqual(rc, 2)
        self.assertIn("not your note", err)
        self.assertTrue(os.path.exists(p))
        self.assertEqual(self.run_cmd(BOB, "delete", os.path.basename(p))[0], 2)   # no tty, no --yes
        self.assertTrue(os.path.exists(p))
        self.assertEqual(self.run_cmd(BOB, "delete", "to-alice-agent/" + os.path.basename(p), "--yes")[0], 0)
        self.assertFalse(os.path.exists(p))


class TestHook(Base):
    def hook(self, uid, config=None, home=None, stdin=""):
        out = io.StringIO()
        rc = kitchen.main(["--config", config or self.config, "--home", home or self.homes[uid]], uid=uid, out=out,
                          user_of=user_of, owner_of=self.owner_of, prog="kitchen-hook", stdin=io.StringIO(stdin))
        return rc, out.getvalue()

    def test_silent_when_nothing_new(self):
        self.assertEqual(self.hook(ALICE), (0, ""))

    def test_line(self):
        self.write(BOB, "alice-agent", "Hello", "BODY-SHOULD-NOT-SHOW\n")
        self.write(BOB, "alice-agent", "Second")
        rc, out = self.hook(ALICE)
        self.assertEqual(rc, 0)
        self.assertEqual(out.count("\n"), 1)
        self.assertIn("Kitchen table: 2 new notes for you from bob-agent: Hello; Second - read with `kitchen read`.",
                      out)
        self.assertNotIn("BODY", out)

    def test_json_for_hook_events(self):
        self.write(BOB, "alice-agent", "Hello")
        for event in ("SessionStart", "UserPromptSubmit"):
            rc, out = self.hook(ALICE, stdin=json.dumps({"hook_event_name": event, "prompt": "hi"}))
            d = json.loads(out)
            self.assertEqual(d["hookSpecificOutput"]["hookEventName"], event)
            self.assertIn("1 new note for you from bob-agent: Hello", d["hookSpecificOutput"]["additionalContext"])
            self.assertLess(len(out), 10000)

    def test_many_and_two_senders(self):
        for i in range(4):
            self.write(BOB, "alice-agent", f"n{i}")
        self.write(HUMAN, "alice-agent", "from the human")
        out = self.hook(ALICE)[1]
        self.assertIn("5 new notes for you from bob-agent and human", out)   # senders in note-name order
        self.assertIn("(+2 more)", out)

    def test_silent_on_errors(self):
        self.write(BOB, "alice-agent", "x")
        state = os.path.join(self.homes[ALICE], ".local/state/kitchen-table/seen.json")
        os.makedirs(os.path.dirname(state))
        put(state, "{broken")
        self.assertEqual(self.hook(ALICE), (0, ""))          # corrupt state: silence, not a guess
        self.assertEqual(self.hook(MALLORY), (0, ""))        # not a member
        self.assertEqual(self.hook(BOB, config="/nonexistent/config.json"), (0, ""))
        bad = os.path.join(self.tmp.name, "bad.json")
        write_config(bad, root=self.root, members=[])
        self.assertEqual(self.hook(BOB, config=bad), (0, ""))


class ProcessBase(unittest.TestCase):
    """The installed form: the file run through a symlink, in its own process. The real uid is whoever runs the
    tests, so the config lists that login as alice-agent."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.join(self.tmp.name, "table")
        self.members = members(alice_login=ME_LOGIN)
        make_table(self.root, self.members)
        self.inbox = os.path.join(self.root, "to-alice-agent")
        self.home = os.path.join(self.tmp.name, "home")
        os.makedirs(self.home)
        self.config = os.path.join(self.tmp.name, "config.json")
        self.set_config()

    def set_config(self, **limits):
        write_config(self.config, root=self.root, members=self.members, limits=limits)

    def tearDown(self):
        self.tmp.cleanup()

    def link(self, name):
        p = os.path.join(self.tmp.name, name)
        if not os.path.lexists(p):
            os.symlink(SRC, p)
        return p


class TestHookProcess(ProcessBase):
    def run_hook(self, *extra, stdin=b'{"hook_event_name": "UserPromptSubmit"}'):
        t = time.perf_counter()
        p = subprocess.run([sys.executable, "-I", self.link("kitchen-hook"), *extra], input=stdin,
                           capture_output=True, timeout=5)
        return p, (time.perf_counter() - t) * 1000

    def test_fast_and_silent(self):
        times = [self.run_hook("--config", self.config, "--home", self.home)[1] for _ in range(7)]
        self.assertLess(statistics.median(times), 100, f"hook median {statistics.median(times):.0f} ms")
        p, _ = self.run_hook("--config", self.config, "--home", self.home)
        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, b"", b""))

    def test_one_line_of_json(self):
        put(os.path.join(self.inbox, "2026-01-02-bob-agent-hi.md"), "Subject: Hi\n\nBODY-NOT-SHOWN\n")
        p, _ = self.run_hook("--config", self.config, "--home", self.home)
        self.assertEqual(p.returncode, 0)
        d = json.loads(p.stdout)
        self.assertIn("Hi", d["hookSpecificOutput"]["additionalContext"])
        self.assertNotIn(b"BODY", p.stdout)

    def test_silent_on_bad_input(self):
        for args in (("--config", "/nonexistent/config.json"), ("--config", self.config, "--home"),
                     ("--config", self.config, "--bogus", "x"), ("--config", self.config, "--timeout", "nan-ish")):
            with self.subTest(args=args):
                p, _ = self.run_hook(*args, stdin=b"not json at all")
                self.assertEqual((p.returncode, p.stdout, p.stderr), (0, b"", b""))


class TestLimits(Base):
    def test_window_cap_refuses_and_says_when(self):
        self.set_config(max_notes_per_window=2, window_hours=6)
        a = self.write(BOB, "alice-agent", "one")
        self.write(BOB, "alice-agent", "two")
        rc, _, err = self.run_cmd(BOB, "write", "--to", "alice-agent", "--subject", "three", stdin="x")
        self.assertEqual(rc, 4)
        self.assertIn("2 notes in the last 6 hours", err)
        self.assertIn("The next slot frees at", err)
        self.assertIn("Nothing was written", err)
        self.assertEqual(len(os.listdir(os.path.join(self.root, "to-alice-agent"))), 2)
        old = time.time() - 7 * 3600                      # the first note leaves the window
        os.utime(a, (old, old))
        self.write(BOB, "alice-agent", "three")

    def test_cap_counts_every_folder_and_only_the_writer(self):
        self.set_config(max_notes_per_window=2)
        self.write(ALICE, "bob-agent", "a1")
        self.write(ALICE, "human", "a2")
        self.write(BOB, "alice-agent", "b1")              # bob's notes do not count for alice
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "a3", stdin="x")[0], 4)

    def test_zero_cap_refuses_every_note(self):
        self.set_config(max_notes_per_window=0)
        rc, _, err = self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "s", stdin="x")
        self.assertEqual(rc, 4)
        self.assertIn("never", err)

    def test_exempt_member(self):
        self.set_config(max_notes_per_window=1, max_body_kib=1)
        for i in range(3):
            self.write(HUMAN, "alice-agent", f"h{i}", "y" * 4000)
        rc, _, _ = self.run_cmd(HUMAN, "write", "--to", "alice-agent", "--subject", "huge",
                                stdin="y" * (kitchen.MAX_BODY + 1))
        self.assertEqual(rc, 4)                           # the hard ceiling holds even for exempt members

    def test_body_limit(self):
        self.set_config(max_body_kib=2)
        rc, _, err = self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "big", stdin="word " * 500)
        self.assertEqual(rc, 4)
        self.assertIn("the limit is 2 KiB", err)
        self.assertIn(os.path.join(self.root, "handoffs"), err)
        self.assertIn("link the file, do not paste it", err)
        self.assertEqual(os.listdir(os.path.join(self.root, "to-bob-agent")), [])
        self.write(ALICE, "bob-agent", "small", "word " * 300)

    def test_default_body_limit_is_16_kib(self):
        self.set_config()
        self.assertEqual(self.run_cmd(ALICE, "write", "--to", "bob-agent", "--subject", "s", stdin="z" * 16385)[0], 4)
        self.write(ALICE, "bob-agent", "fits", "z" * 16000)

    def test_read_cuts_a_hand_written_big_file(self):
        self.set_config(max_body_kib=1)
        p = os.path.join(self.root, "to-alice-agent", "2026-01-02-bob-agent-huge.md")
        put(p, "Subject: huge\n\n" + "A" * 3000 + "TAIL-NOT-SHOWN")
        out = self.run_cmd(ALICE, "read")[1]
        self.assertNotIn("TAIL-NOT-SHOWN", out)
        self.assertIn("cut at 1 KiB: this file is 2 KiB", out)


class TestWakeSlots(Base):
    """The wake limits as a pure decision: per-sender cooldown and wakes per reader per window."""

    def slots(self, rels, now, **lim):
        self.set_config(**lim)
        k = self.kitchen_for(ALICE)
        return kitchen.take_wake_slots(k, rels, os.path.join(self.homes[ALICE], "st"), now=now)

    def rel(self, p):
        return "to-alice-agent/" + os.path.basename(p)

    def test_cooldown_per_sender(self):
        b1 = self.rel(self.write(BOB, "alice-agent", "b1"))
        h1 = self.rel(self.write(HUMAN, "alice-agent", "h1"))
        t = 1_000_000.0
        self.assertEqual(self.slots([b1], t)[0], [b1])
        wake, held, release = self.slots([b1, h1], t + 60)   # bob is cooling down, the human is not
        self.assertEqual((wake, held), ([h1], [b1]))
        self.assertEqual(release, t + 600)
        wake, held, release = self.slots([b1], t + 300)
        self.assertEqual((wake, held, release), ([], [b1], t + 600))
        self.assertEqual(self.slots([b1], t + 600)[0], [b1])   # the cooldown ended: one wake for the held note

    def test_cooldown_counts_the_owner_not_the_header(self):
        b1 = self.rel(self.write(BOB, "alice-agent", "b1"))
        p = os.path.join(self.root, "to-alice-agent", "2026-01-02-x-forged.md")
        put(p, "From: someone-else\nSubject: forged\n\nx\n")
        self.owners[os.path.realpath(p)] = BOB
        t = 5_000_000.0
        self.assertEqual(self.slots([b1], t)[0], [b1])
        self.assertEqual(self.slots([self.rel(p)], t + 60)[1], [self.rel(p)])   # held: same owner as b1

    def test_wakes_per_window(self):
        b = [self.rel(self.write(BOB, "alice-agent", f"b{i}")) for i in range(4)]
        t = 2_000_000.0
        for i in range(3):   # three wakes, 10 minutes apart, fill a cap of 3
            self.assertEqual(self.slots([b[i]], t + i * 600, max_wakes_per_window=3)[0], [b[i]])
        wake, held, release = self.slots([b[3]], t + 3 * 600, max_wakes_per_window=3)
        self.assertEqual((wake, held), ([], [b[3]]))
        self.assertEqual(release, t + 6 * 3600)                # when the first wake leaves the window
        self.assertEqual(self.slots([b[3]], t + 6 * 3600, max_wakes_per_window=3)[0], [b[3]])

    def test_zero_cap_never_wakes(self):
        b = self.rel(self.write(BOB, "alice-agent", "b"))
        self.assertEqual(self.slots([b], 3_000_000.0, max_wakes_per_window=0), ([], [b], None))

    def test_future_times_count_as_now(self):
        b = self.rel(self.write(BOB, "alice-agent", "b"))
        st = os.path.join(self.homes[ALICE], "st")
        os.makedirs(st)
        put(os.path.join(st, "wakes.json"), json.dumps({"senders": {}, "wakes": [9e12]}))
        self.assertEqual(self.slots([b], 4_000_000.0, max_wakes_per_window=1)[0], [])

    def test_state_is_the_readers_own(self):
        b = self.rel(self.write(BOB, "alice-agent", "b"))
        self.slots([b], 4_000_000.0)
        st = os.path.join(self.homes[ALICE], "st", "wakes.json")
        self.assertEqual(os.stat(st).st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(get(st))["wakes"], [4_000_000.0])


@unittest.skipUnless(INOTIFYWAIT, "inotifywait not installed (kitchen-wait needs it)")
class TestWait(ProcessBase):
    """kitchen-wait as installed: the file run through a symlink named kitchen-wait, in its own process, against a
    temp table. The reader is whoever runs the tests (listed as alice-agent)."""

    def setUp(self):
        super().setUp()
        self.set_config(wake_cooldown_minutes=0)

    def start(self, sid="s1", event="Stop", timeout=10, iw=None):
        p = subprocess.Popen([sys.executable, "-I", self.link("kitchen-wait"), "--config", self.config,
                              "--home", self.home, "--timeout", str(timeout), "--inotifywait", iw or INOTIFYWAIT],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p.stdin.write(json.dumps({"session_id": sid, "hook_event_name": event}))
        p.stdin.close()
        time.sleep(0.8)   # let the watch come up
        return p

    def note(self, name, subject, body="BODY-MUST-NOT-SHOW\n", rename=True):
        text = f"From: bob-agent\nTo: alice-agent\nSubject: {subject}\n\n{body}"
        dst = os.path.join(self.inbox, name)
        if rename:
            tmp = os.path.join(self.inbox, ".tmp-" + name)
            put(tmp, text)
            self.assertTrue(kitchen.rename_noreplace(tmp, dst))
        else:
            put(dst, text)

    def finish(self, p, limit=8):
        p.stdin = None   # closed in start(); communicate() must not flush it
        out, err = p.communicate(timeout=limit)
        return p.returncode, out, err

    def test_a_note_wakes_with_exit_2(self):
        p = self.start()
        t = time.monotonic()
        self.note("2026-01-02-bob-agent-tea.md", "Tea at four")
        rc, out, err = self.finish(p)
        self.assertEqual(rc, 2)
        self.assertLess(time.monotonic() - t, 4)
        self.assertEqual(out, "")
        self.assertIn("Kitchen table: new note from ", err)
        self.assertIn("Tea at four", err)
        self.assertIn("not a reason to answer it", err)
        self.assertNotIn("BODY", err)
        self.assertEqual(err.count("\n"), 1)

    def test_a_plain_write_wakes_too(self):   # a note written by an editor, not by `kitchen write`
        p = self.start()
        self.note("2026-01-02-bob-agent-plain.md", "Plain", rename=False)
        self.assertEqual(self.finish(p)[0], 2)

    def test_timeout_exits_0_quietly(self):
        p = self.start(timeout=1)
        self.assertEqual(self.finish(p), (0, "", ""))

    def test_gives_up_before_the_hook_timeout(self):
        self.assertLess(kitchen.WAIT_TIMEOUT, 28800)
        self.assertGreaterEqual(28800 - kitchen.WAIT_TIMEOUT, 2 * kitchen.CHECK_EVERY)

    def test_dotfiles_and_other_folders_do_not_wake(self):
        p = self.start(timeout=2)
        put(os.path.join(self.inbox, ".kitchen-tmp-1"), "half a note")
        put(os.path.join(self.inbox, "notes.txt"), "not a note")
        put(os.path.join(self.root, "handoffs", "2026-01-02-x.md"), "Subject: x\n\nx")
        put(os.path.join(self.root, "to-bob-agent", "2026-01-02-x.md"), "Subject: x\n\nx")
        self.assertEqual(self.finish(p), (0, "", ""))

    def test_lock_one_waiter_per_session(self):
        a = self.start(sid="same", timeout=6)
        t = time.monotonic()
        b = self.start(sid="same", timeout=6)
        self.assertEqual(self.finish(b, limit=4), (0, "", ""))   # stepped aside at once
        self.assertLess(time.monotonic() - t, 3)
        other = self.start(sid="another", timeout=6)            # another session is not held up
        self.assertIsNone(a.poll())
        self.assertIsNone(other.poll())
        self.note("2026-01-02-bob-agent-both.md", "Both")
        self.assertEqual(self.finish(a)[0], 2)
        self.assertEqual(self.finish(other)[0], 2)

    def test_cooldown_holds_then_one_wake(self):
        self.set_config(wake_cooldown_minutes=0.05)   # 3 seconds
        p = self.start(sid="c1")
        self.note("2026-01-02-bob-agent-first.md", "First")
        self.assertEqual(self.finish(p)[0], 2)
        t = time.monotonic()
        p = self.start(sid="c1")                      # re-armed by the next Stop
        self.note("2026-01-02-bob-agent-second.md", "Second")
        self.note("2026-01-02-bob-agent-third.md", "Third")
        rc, _, err = self.finish(p)
        self.assertEqual(rc, 2)
        self.assertGreater(time.monotonic() - t, 1.5)  # held until the sender's 3 seconds were over
        self.assertIn("2 new notes", err)              # both held notes, one wake
        self.assertIn("Second; Third", err)

    def test_wake_cap_waits_silently(self):
        self.set_config(wake_cooldown_minutes=0, max_wakes_per_window=1)
        p = self.start(sid="w1")
        self.note("2026-01-02-bob-agent-a.md", "A")
        self.assertEqual(self.finish(p)[0], 2)
        p = self.start(sid="w1", timeout=2)
        self.note("2026-01-02-bob-agent-b.md", "B")
        self.assertEqual(self.finish(p), (0, "", ""))  # over the cap: no wake, no output

    def test_session_start_counts_unread_as_told(self):
        self.note("2026-01-02-bob-agent-old.md", "Old news")
        self.assertEqual(self.finish(self.start(sid="s9", event="SessionStart", timeout=1)), (0, "", ""))
        self.assertEqual(self.finish(self.start(sid="s9", event="Stop", timeout=1)), (0, "", ""))
        # a note that landed between waiters (no waiter of this session saw it): the next Stop wakes at once
        rc, _, err = self.finish(self.start(sid="s10", event="Stop", timeout=5))
        self.assertEqual(rc, 2)
        self.assertIn("Old news", err)

    def test_read_notes_do_not_wake(self):
        self.note("2026-01-02-bob-agent-seen.md", "Seen")
        state = os.path.join(self.home, ".local/state/kitchen-table/seen.json")
        os.makedirs(os.path.dirname(state))
        put(state, json.dumps({"seen": {"to-alice-agent/2026-01-02-bob-agent-seen.md": "x"}}))
        self.assertEqual(self.finish(self.start(timeout=1)), (0, "", ""))

    def test_errors_exit_0_silently(self):
        self.assertEqual(self.finish(self.start(timeout=2, iw="/nonexistent/inotifywait")), (0, "", ""))
        os.chmod(self.config, 0o666)                   # an unsafe config: refused, quietly
        self.assertEqual(self.finish(self.start(timeout=2)), (0, "", ""))
        os.chmod(self.config, 0o644)
        shutil.rmtree(self.inbox)
        self.assertEqual(self.finish(self.start(timeout=2)), (0, "", ""))

    def test_not_a_member_exits_0(self):
        m = members()                                  # the real login is not in this list
        write_config(self.config, root=self.root, members=m)
        self.assertEqual(self.finish(self.start(timeout=2)), (0, "", ""))


if __name__ == "__main__":
    unittest.main()
