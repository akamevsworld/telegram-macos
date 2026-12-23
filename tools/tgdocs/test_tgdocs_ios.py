import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import tgdocs_core
import tgdocs_ios as ios


class IOSIndexTests(unittest.TestCase):
    def test_unicode_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            swift = "submodules/Чат/Chat View.swift"
            guide = "docs/Меню.md"
            for name in (ios.IOS_STRINGS, swift, guide, "third-party/Чат.swift", "docs/superpowers/Чат.md"):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(["git", "add", "."], cwd=root, check=True)
            for quote in ("true", "false"):
                with self.subTest(quote=quote), patch.object(ios, "locate", return_value=(directory, "test")):
                    subprocess.run(["git", "config", "core.quotePath", quote], cwd=root, check=True)
                    index = ios.load(directory, cache=False)
                    self.assertEqual(index["files"], [swift])
                    self.assertEqual(index["guides"], [guide])

    def test_cached_paths_follow_staged_renames(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            checkout = root / "submodules/telegram-ios"
            checkout.mkdir(parents=True)
            git_dir = root / "ios-git-dir"
            old_swift = "submodules/Chat/ChatView.swift"
            new_swift = "submodules/Chat/MessageView.swift"
            old_guide = "docs/chat.md"
            new_guide = "docs/messages.md"
            for name in (ios.IOS_STRINGS, old_swift, old_guide):
                path = checkout / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            subprocess.run(["git", "init", "-q", "--separate-git-dir", str(git_dir)], cwd=checkout, check=True)
            subprocess.run(["git", "add", "."], cwd=checkout, check=True)
            os.utime(git_dir / "index", (1_700_000_000, 1_700_000_000))
            with (
                patch.dict(os.environ),
                patch.object(tgdocs_core, "ROOT", directory),
                patch.object(tgdocs_core, "CACHE_DIR", str(root / "cache")),
            ):
                os.environ.pop("TGDOCS_IOS", None)
                before = ios.load(directory, cache=True)
                self.assertIsNotNone(before)
                self.assertEqual(before["head"], "HEAD")
                self.assertEqual(before["files"], [old_swift])
                self.assertEqual(before["guides"], [old_guide])

                subprocess.run(["git", "mv", old_swift, new_swift], cwd=checkout, check=True)
                subprocess.run(["git", "mv", old_guide, new_guide], cwd=checkout, check=True)
                after = ios.load(directory, cache=True)
                self.assertIsNotNone(after)
                self.assertEqual(after["head"], before["head"])
                self.assertEqual(after["files"], [new_swift])
                self.assertEqual(after["guides"], [new_guide])

                with patch.object(ios, "path_tokens", side_effect=AssertionError("cache was rebuilt")):
                    self.assertEqual(ios.load(directory, cache=True), after)


if __name__ == "__main__":
    unittest.main()
