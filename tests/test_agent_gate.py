"""Tests for the SSH command filter. Needs Linux (the filter uses the pwd module)."""

import importlib.util
import pathlib
import unittest
from unittest import mock

GATE = pathlib.Path(__file__).resolve().parents[1] / "docker" / "agent-gate.py"
spec = importlib.util.spec_from_file_location("agent_gate", GATE)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

OWN = "/render/alice"


def check(*tokens, ro=(), rw=()):
    return gate.validate_command_tokens(list(tokens), OWN, OWN, list(ro), list(rw))


class GateTests(unittest.TestCase):
    def test_own_folder_is_allowed(self):
        self.assertTrue(check("ls", "/render/alice/renders")[0])
        self.assertTrue(check("render-cancel", "0123abcd")[0])

    def test_other_folders_are_blocked_and_count_as_strike(self):
        for path in ("/etc/passwd", "/render/bob/x", "../bob/x", "~/x", "--file=/etc/passwd"):
            ok, reason, _ = check("cat", path)
            self.assertFalse(ok, path)
            self.assertFalse(gate.is_harmless(reason), path)

    def test_read_only_grant_does_not_allow_writing(self):
        self.assertTrue(check("cat", "/render/bob/x", ro=["/render/bob"])[0])
        self.assertFalse(check("rm", "/render/bob/x", ro=["/render/bob"])[0])
        self.assertTrue(check("rm", "/render/bob/x", rw=["/render/bob"])[0])

    def test_unknown_command_is_refused_without_strike(self):
        ok, reason, _ = check("rig-help")
        self.assertFalse(ok)
        self.assertTrue(gate.is_harmless(reason))

    def test_wrapped_command_is_checked(self):
        self.assertFalse(check("render-submit", "--", "cat", "/etc/passwd")[0])

    def test_internal_flags_are_blocked(self):
        self.assertFalse(check("render-win", "--__exec__")[0])

    def test_approved_venv_python_by_full_path(self):
        with mock.patch.object(gate, "is_approved_venv_tool", return_value=True):
            self.assertTrue(check("/opt/render-venv/bin/python3", "/render/alice/a.py")[0])

    def test_shell_operators_are_rejected(self):
        for cmd in ("ls > x", "ls & ls", "ls || ls", "echo $(id)", "echo `id`"):
            self.assertIsNone(gate.split_segments(cmd)[0], cmd)
        self.assertEqual(gate.split_segments("ls && pwd")[0], ["ls", "pwd"])


if __name__ == "__main__":
    unittest.main()
