import ast
import builtins
import os
from pathlib import Path
import re
import runpy
import shutil
import tempfile
import unittest
from unittest.mock import patch


class InlineSciterTest(unittest.TestCase):
    def test_remote_control_labels_are_utf8_under_windows_ansi_default(self):
        resources = Path(__file__).resolve().parent
        generator = resources / "inline-sciter.py"
        source_ui = resources.parent / "src" / "ui"
        original_open = builtins.open

        def open_under_windows_locale(*args, **kwargs):
            mode = kwargs.get("mode", args[1] if len(args) > 1 else "r")
            if "b" not in mode:
                kwargs.setdefault("encoding", "cp936")
            return original_open(*args, **kwargs)

        with tempfile.TemporaryDirectory() as tmp:
            ui = Path(tmp) / "src" / "ui"
            shutil.copytree(source_ui, ui)
            old_cwd = Path.cwd()
            try:
                os.chdir(tmp)
                with patch("builtins.open", open_under_windows_locale):
                    runpy.run_path(str(generator), run_name="__main__")
            finally:
                os.chdir(old_cwd)

            inline = (ui / "inline.rs").read_text(encoding="utf-8")
            literal = re.search(r'^const _REMOTE: .* = (b".*");$', inline, re.MULTILINE)
            self.assertIsNotNone(literal)
            html = ast.literal_eval(literal[1]).decode("utf-8")
            self.assertTrue(html.startswith("\ufeff<html"))
            self.assertIn('<meta charset="utf-8">', html)
            for text in ("控制中心", "退出远控", "自定义码率"):
                self.assertIn(text, html)


if __name__ == "__main__":
    unittest.main()
