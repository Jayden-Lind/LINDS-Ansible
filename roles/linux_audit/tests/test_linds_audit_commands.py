"""Tests for the auditd plugin linds-audit-commands.

    python3 -m unittest discover -s roles/linux_audit/tests
"""
import importlib.machinery
import importlib.util
import pathlib
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "files/usr/local/sbin/linds-audit-commands"
loader = importlib.machinery.SourceFileLoader("linds_audit_commands", str(SCRIPT))
spec = importlib.util.spec_from_loader(loader.name, loader)
plugin = importlib.util.module_from_spec(spec)
loader.exec_module(plugin)


def syscall(serial, pid, ppid, when=1000.0, tty="pts0", key="exec", user="admin", runs_as="admin"):
    """A SYSCALL record in the form of auditd with log_format = ENRICHED."""
    return ('type=SYSCALL msg=audit(%.3f:%d): arch=c000003e syscall=59 success=yes exit=0 a0=5 a1=6 a2=7 a3=8 '
            'items=2 ppid=%d pid=%d auid=1000 uid=1000 gid=1000 euid=0 suid=0 fsuid=0 egid=0 sgid=0 fsgid=0 '
            'tty=%s ses=7 comm="x" exe="/usr/bin/x" subj=unconfined key="%s"\x1dARCH=x86_64 SYSCALL=execve '
            'AUID="%s" UID="%s" GID="%s" EUID="%s" SUID="%s"'
            % (when, serial, ppid, pid, tty, key, user, user, user, runs_as, runs_as))


def execve(serial, *args, when=1000.0):
    return "type=EXECVE msg=audit(%.3f:%d): argc=%d %s" % (
        when, serial, len(args), " ".join("a%d=%s" % (i, a) for i, a in enumerate(args)))


def path(serial, when=1000.0):
    return 'type=PATH msg=audit(%.3f:%d): item=0 name="/usr/bin/x" inode=1 nametype=NORMAL' % (when, serial)


class CommandsTest(unittest.TestCase):
    def setUp(self):
        self.lines = []
        self.parents = {100: ["-bash"]}
        self.above = {}
        self.clock = 0.0
        self.forwarded = []
        self.commands = plugin.Commands(
            "exec", self.lines.append, self.forwarded.append,
            parent=lambda pid: self.parents.get(int(pid)) if pid else None,
            above=lambda pid: self.above.get(int(pid)) if pid else None,
            now=lambda: self.clock)

    def feed(self, *records):
        for record in records:
            self.commands.record(record)

    def test_a_typed_command_makes_one_line(self):
        self.feed(syscall(1, 200, 100), execve(1, '"df"', '"-h"'), path(1))
        self.assertEqual(self.lines, ["user=admin as=admin tty=pts0 ses=7 pid=200 cmd=df -h"])

    def test_the_line_has_the_user_that_the_command_runs_as(self):
        self.feed(syscall(1, 200, 100, runs_as="root"), execve(1, '"sudo"', '"-i"'), path(1))
        self.assertEqual(self.lines, ["user=admin as=root tty=pts0 ses=7 pid=200 cmd=sudo -i"])

    def test_a_program_without_a_terminal_makes_no_line(self):
        self.feed(syscall(1, 200, 100, tty="(none)"), execve(1, '"df"'), path(1))
        self.assertEqual(self.lines, [])
        self.assertEqual(self.commands.pending, {})

    def test_a_record_of_a_different_key_makes_no_line(self):
        self.feed(syscall(1, 200, 100, key="sudoers"), execve(1, '"df"'), path(1))
        self.assertEqual(self.lines, [])

    def test_a_program_that_a_command_starts_makes_no_line(self):
        self.parents[300] = ["/bin/sh", "-c", "run-parts /etc/update-motd.d"]
        self.parents[301] = ["/bin/bash", "/usr/sbin/update-initramfs", "-u"]
        self.parents[302] = ["apt", "upgrade"]
        self.feed(syscall(1, 400, 300), execve(1, '"cp"'), path(1),
                  syscall(2, 401, 301), execve(2, '"sed"'), path(2),
                  syscall(3, 402, 302), execve(3, '"dpkg"'), path(3))
        self.assertEqual(self.lines, [])

    def test_the_login_shell_and_the_command_of_ssh_make_a_line(self):
        self.parents[50] = ["sshd-session: admin@pts/0"]
        self.parents[51] = ["login", "--", "admin"]
        self.feed(syscall(1, 100, 50), execve(1, '"-bash"'), path(1),
                  syscall(2, 101, 51), execve(2, '"-bash"'), path(2))
        self.assertEqual([line.split(" cmd=")[1] for line in self.lines], ["-bash", "-bash"])

    def test_an_argument_in_hexadecimal_is_text_in_quotes(self):
        self.feed(syscall(1, 200, 100), execve(1, '"grep"', "68656C6C6F20776F726C64", '"/etc/hosts"'), path(1))
        self.assertEqual(self.lines[0].split(" cmd=")[1], "grep 'hello world' /etc/hosts")

    def test_a_long_argument_in_parts(self):
        self.feed(syscall(1, 200, 100),
                  'type=EXECVE msg=audit(1000.000:1): argc=2 a0="echo" a1_len=6 a1[0]=616263',
                  'type=EXECVE msg=audit(1000.000:1): a1[1]=646566',
                  path(1))
        self.assertEqual(self.lines[0].split(" cmd=")[1], "echo abcdef")

    def test_a_control_character_stays_on_one_line(self):
        self.feed(syscall(1, 200, 100), execve(1, '"printf"', "610A62"), path(1))
        self.assertEqual(self.lines[0].split(" cmd=")[1], "printf 'a\\nb'")

    def test_a_long_command_line_is_cut(self):
        self.feed(syscall(1, 200, 100), execve(1, '"echo"', '"%s"' % ("x" * 5000)), path(1))
        command = self.lines[0].split(" cmd=")[1]
        self.assertEqual(len(command), plugin.MAX_COMMAND + 4)
        self.assertTrue(command.endswith(" ..."))

    def test_the_startup_files_of_a_shell_make_no_line(self):
        self.parents[50] = ["sshd-session: admin@pts/0"]
        self.feed(syscall(1, 100, 50, when=1000.0), execve(1, '"-bash"', when=1000.0), path(1, when=1000.0),
                  syscall(2, 201, 100, when=1000.1), execve(2, '"dircolors"', '"-b"', when=1000.1),
                  path(2, when=1000.1),
                  syscall(3, 202, 100, when=1002.0), execve(3, '"uptime"', when=1002.0), path(3, when=1002.0))
        self.assertEqual([line.split(" cmd=")[1] for line in self.lines], ["-bash", "uptime"])

    def test_the_startup_files_start_programs_in_a_subshell(self):
        # "$(find ... | head -n 1)" in a startup file: the parent of the
        # programs is a copy of the shell, and the parent of that copy too.
        self.parents.update({50: ["sshd-session: admin@pts/0"], 110: ["-bash"], 111: ["-bash"]})
        self.above.update({110: "100", 111: "110"})
        self.feed(syscall(1, 100, 50, when=1000.0), execve(1, '"-bash"', when=1000.0), path(1, when=1000.0),
                  syscall(2, 201, 110, when=1000.1), execve(2, '"find"', '"/usr/bin"', when=1000.1),
                  path(2, when=1000.1),
                  syscall(3, 202, 111, when=1000.2), execve(3, '"head"', when=1000.2), path(3, when=1000.2),
                  syscall(4, 203, 110, when=1003.0), execve(4, '"date"', when=1003.0), path(4, when=1003.0))
        self.assertEqual([line.split(" cmd=")[1] for line in self.lines], ["-bash", "date"])

    def test_a_subshell_of_a_shell_that_started_before_the_program(self):
        self.parents[110] = ["-bash"]
        self.above[110] = "100"
        self.feed(syscall(1, 201, 110), execve(1, '"date"'), path(1))
        self.assertEqual([line.split(" cmd=")[1] for line in self.lines], ["date"])

    def test_a_command_of_a_shell_that_ended(self):
        self.parents[60] = ["su", "-"]
        # A root shell from su: no line for the shell, but the program knows it.
        self.feed(syscall(1, 500, 60), execve(1, '"-bash"'), path(1))
        self.assertEqual(self.lines, [])
        self.feed(syscall(2, 501, 500, when=1005.0), execve(2, '"reboot"', when=1005.0), path(2, when=1005.0))
        self.assertEqual([line.split(" cmd=")[1] for line in self.lines], ["reboot"])

    def test_exec_in_a_shell(self):
        self.parents[60] = ["su", "-"]
        self.feed(syscall(1, 500, 60), execve(1, '"bash"'), path(1),
                  syscall(2, 500, 60, when=1005.0), execve(2, '"top"', when=1005.0), path(2, when=1005.0))
        self.assertEqual([line.split(" cmd=")[1] for line in self.lines], ["top"])

    def test_an_event_without_more_records_ends_after_the_wait(self):
        self.feed(syscall(1, 200, 100), execve(1, '"df"'))
        self.assertEqual(self.lines, [])
        self.clock = plugin.WAIT + 0.1
        self.commands.idle()
        self.assertEqual(len(self.lines), 1)

    def test_a_line_that_is_not_an_audit_record_goes_to_syslog(self):
        records = ["not a record", "type=SYSCALL msg=audit(broken"]
        self.feed(*records)
        self.assertEqual(self.lines, [])
        self.assertEqual(self.forwarded, records)

    def test_the_records_of_a_program_start_do_not_go_to_syslog(self):
        fcaps = "type=BPRM_FCAPS msg=audit(1000.000:1): fver=0 fp=0 fi=0 fe=0"
        self.feed(syscall(1, 200, 100), execve(1, '"df"'), path(1), path(1), fcaps,
                  syscall(2, 201, 100, tty="(none)"), execve(2, '"ls"'), path(2), path(2))
        self.assertEqual(self.forwarded, [])

    def test_the_other_records_go_to_syslog_without_a_change(self):
        watch = [syscall(5, 300, 100, key="sudoers"),
                 'type=PATH msg=audit(1000.000:5): item=0 name="/etc/sudoers.d/" nametype=PARENT',
                 'type=PATH msg=audit(1000.000:5): item=1 name="/etc/sudoers.d/x" nametype=CREATE']
        change = 'type=CONFIG_CHANGE msg=audit(1000.000:6): op=add_rule key="exec" list=4 res=1'
        self.feed(syscall(1, 200, 100), watch[0], execve(1, '"df"'), watch[1], path(1), watch[2], change)
        self.assertEqual(self.forwarded, watch + [change])
        self.assertEqual(len(self.lines), 1)

    def test_a_denial_of_apparmor_in_a_program_start_goes_to_syslog(self):
        # The kernel writes the AVC record before the SYSCALL record.
        avc = 'type=AVC msg=audit(1000.000:1): apparmor="DENIED" operation="exec" profile="x" name="/usr/bin/x"'
        self.feed(avc, syscall(1, 200, 100), execve(1, '"x"'), path(1))
        self.assertEqual(self.forwarded, [avc])

    def test_the_program_starts_that_it_knows_have_a_limit(self):
        for serial in range(plugin.MAX_EVENTS + 50):
            self.feed(syscall(serial, 1000 + serial, 100, tty="(none)"))
        self.assertEqual(len(self.commands.starts), plugin.MAX_EVENTS)

    def test_the_events_that_wait_have_a_limit(self):
        for serial in range(plugin.MAX_PENDING + 50):
            self.feed(syscall(serial, 1000 + serial, 100))
        self.assertEqual(len(self.commands.pending), plugin.MAX_PENDING)


class ShellTest(unittest.TestCase):
    def test_interactive_shells(self):
        for argv in (["-bash"], ["bash"], ["/bin/bash", "-i"], ["bash", "--login"], ["-zsh"], ["sh"],
                     ["bash", "--rcfile", "/tmp/rc"], ["bash", "-o", "vi"]):
            self.assertTrue(plugin.interactive_shell(argv), argv)

    def test_other_programs(self):
        for argv in ([], ["sh", "-c", "ls"], ["bash", "-lc", "ls"], ["/bin/sh", "/usr/bin/lesspipe"],
                     ["bash", "-x", "script.sh"], ["python3"], ["sshd-session: admin@pts/0"], ["tmux"]):
            self.assertFalse(plugin.interactive_shell(argv), argv)

    def test_login_parents(self):
        self.assertTrue(plugin.login_parent(["sshd-session: admin@pts/0"]))
        self.assertTrue(plugin.login_parent(["sshd: admin@pts/0"]))
        self.assertTrue(plugin.login_parent(["/bin/login", "-p", "--"]))
        self.assertFalse(plugin.login_parent(["sudo", "-i"]))
        self.assertFalse(plugin.login_parent([]))


if __name__ == "__main__":
    unittest.main()
