"""Regression tests for the fail-closed IPK credential guard."""

from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("build_ipk", ROOT / "scripts" / "build-ipk.py")
assert spec is not None and spec.loader is not None
build_ipk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_ipk)


class CredentialGuardTests(unittest.TestCase):
    def check(self, field: str, value: str) -> list[str]:
        return build_ipk.credential_errors(f"config drcom 'main'\n\toption {field} {value}\n")

    def test_checked_in_template_is_clean(self) -> None:
        cfg = (ROOT / "files" / "etc" / "config" / "drcom").read_text(encoding="utf-8")
        self.assertEqual(build_ipk.credential_errors(cfg), [])

    def test_non_empty_values_in_every_quoting_style_are_rejected(self) -> None:
        forms = ("'secret'", '"secret"', "secret", "sec\\ ret", '"sec ret"', "secret # comment", "'secret'")
        for field in build_ipk.CREDENTIAL_FIELDS:
            for form in forms:
                with self.subTest(field=field, form=form):
                    self.assertTrue(self.check(field, form), f"{field} {form} bypassed credential guard")

    def test_whitespace_and_list_forms_are_rejected(self) -> None:
        cfg = "config drcom 'main'\n\t\toption\tpassword\tsecret\n\tlist username 'other'\n"
        errors = build_ipk.credential_errors(cfg)
        self.assertEqual(len(errors), 2)

    def test_empty_forms_are_accepted(self) -> None:
        for form in ("''", '""', "", "'' # left blank"):
            with self.subTest(form=form):
                self.assertEqual(self.check("password", form), [])

    def test_comments_and_similar_names_are_ignored(self) -> None:
        cfg = "# option password 'not real'\n\toption password_hint value\n\toption usernames value\n"
        self.assertEqual(build_ipk.credential_errors(cfg), [])

    def test_unparsable_lines_fail_closed(self) -> None:
        cfg = "config drcom 'main'\n\toption password 'unterminated\n"
        self.assertTrue(build_ipk.credential_errors(cfg))

    def test_quoted_option_name_is_still_checked(self) -> None:
        self.assertTrue(self.check('"password"', '"secret"'))


if __name__ == "__main__":
    unittest.main()
