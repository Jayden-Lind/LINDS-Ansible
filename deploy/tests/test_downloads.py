"""Unit tests for the downloads of linds-ansible-deploy.

    python3 -m unittest discover -s deploy/tests
"""
import importlib.machinery
import importlib.util
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parent.parent / "linds-ansible-deploy"  # no .py suffix: load explicitly
_loader = importlib.machinery.SourceFileLoader("linds_ansible_deploy", str(SCRIPT))
d = importlib.util.module_from_spec(importlib.util.spec_from_loader("linds_ansible_deploy", _loader))
sys.modules["linds_ansible_deploy"] = d  # dataclasses resolve annotations via sys.modules
_loader.exec_module(d)

SHA = "a" * 40


class DownloadTests(unittest.TestCase):
    def run_download(self, results):
        with mock.patch.object(d, "sh", side_effect=results) as sh, mock.patch.object(d, "log"), \
                mock.patch.object(d.time, "sleep") as sleep:
            try:
                out = d.download("ansible-galaxy", "collection", "install")
            except d.Stop as e:
                out = e
        return out, sh.call_count, [c.args[0] for c in sleep.call_args_list]

    def test_a_download_that_works_runs_one_time(self):
        self.assertEqual(self.run_download(["ok"]), ("ok", 1, []))

    def test_a_closed_connection_gets_a_new_try(self):
        self.assertEqual(self.run_download([d.Stop("reset"), d.Stop("503"), "ok"]), ("ok", 3, [10, 30]))

    def test_after_four_tries_the_environment_is_not_there(self):
        e, tries, waits = self.run_download([d.Stop("reset")] * 4)
        self.assertIsInstance(e, d.NoEnvironment)
        self.assertEqual((tries, waits), (4, [10, 30, 60]))


class NextRunTests(unittest.TestCase):
    """main() on one commit, two times, with a deploy() that fails the first time."""

    def setUp(self):
        self.state = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.state)
        repo = self.state / "repo"
        (repo / ".git").mkdir(parents=True)
        (repo / "deploy").mkdir()
        shutil.copy(SCRIPT, repo / "deploy/linds-ansible-deploy")
        for name, value in {"STATE": self.state, "REPO": repo, "LOGS": self.state / "logs"}.items():
            self.patch(name, value)
        for name in ("alert", "github_status", "log", "prune_logs"):
            self.patch(name, mock.Mock())
        self.patch("other_playbooks", lambda: [])
        # Each run is a process of its own. Here both are one process, and the
        # second run would find the lock of the first one.
        lock = mock.patch.object(d.fcntl, "flock")
        lock.start()
        self.addCleanup(lock.stop)
        self.patch("git", lambda *a, **kw: SHA if a[0] == "rev-parse" else "")
        run = mock.patch.object(d.subprocess, "run", return_value=mock.Mock(stdout="inactive", returncode=0))
        run.start()
        self.addCleanup(run.stop)

    def patch(self, name, value):
        p = mock.patch.object(d, name, value)
        p.start()
        self.addCleanup(p.stop)

    def two_runs(self, problem):
        deploy = mock.Mock(side_effect=[problem, None])
        self.patch("deploy", deploy)
        with mock.patch.object(sys, "argv", ["linds-ansible-deploy"]):
            codes = [d.main(), d.main()]
        return codes, deploy.call_count, json.loads((self.state / "failed.json").read_text())

    def test_the_next_run_tries_a_failed_download_again(self):
        self.assertEqual(self.two_runs(d.NoEnvironment("reset")), ([1, 0], 2, {}))

    def test_another_problem_waits_for_the_next_commit(self):
        codes, deploys, failed = self.two_runs(d.Stop("no such playbook"))
        self.assertEqual((codes, deploys, list(failed)), ([1, 0], 1, ["ansible"]))


if __name__ == "__main__":
    unittest.main()
