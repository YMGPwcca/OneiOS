#!/usr/bin/env python3
from pathlib import Path
import re
import subprocess
import unittest

HERE = Path(__file__).resolve().parent
class PanelReuseTests(unittest.TestCase):
    def test_exact_reuse_has_no_rearm_or_native_update(self):
        s = (HERE / "sm8850-stock-panel-reuse-install.sh").read_text()
        subprocess.run(["bash", "-n"], input=s, text=True, check=True)
        self.assertNotIn('stage.sh "$incoming" rearm-data', s)
        self.assertNotIn("refresh-stock-display", s)
        self.assertNotIn("prune-retired", s)
        self.assertNotIn("rm -", s)
        self.assertIn("previous=3c0d81b376e349d8b9766d65c76bdc4e", s)
        self.assertIn("rearm_archive=consumed.zueHCDk9", s)
        self.assertIn("inplace 1795958926 One UI was never stopped", s)
        self.assertIn('test "$(cat "$stage/launches/$previous/exit")" = 4',s)
        self.assertIn("control/stopped data.consumed session/ready",s)
        # A failed left side of && under set -e can silently continue.
        self.assertIn('test ! -e "$stage/$f"\n        test ! -L "$stage/$f"',s)
        self.assertIn('flock -n 0 0<&8', s)
        self.assertIn('sha256sum -c "$archive/rearm-source.sha256"', s)
        self.assertIn('private_file "$current"', s)
        self.assertIn('test "$(stat -c %s "$current")" = "$size"', s)
        self.assertIn('test "$(stat -c \'%d:%i\' "$seed")" != "$(stat -c \'%d:%i\' "$current")"', s)
        self.assertEqual(1, len(re.findall(r'(?m)^verify_unclaimed_data$', s)))
        self.assertLess(s.index('stage.sh "$incoming" upgrade'), s.index("\nverify_unclaimed_data\n"))
        self.assertLess(s.index("\nverify_unclaimed_data\n"), s.index('FIRST_STOCK_BOOT_PREPARATION=PASS'))
    def test_package_uses_new_installer_and_exact_old_receipt(self):
        p = (HERE / "sm8850-stock-panel-reuse-package.sh").read_text()
        subprocess.run(["bash", "-n"], input=p, text=True, check=True)
        self.assertIn("prior=a893e19a83c99eb7c03ed371bccbf81d5f766c34",p)
        self.assertIn("prior_os=b7ca882277c2c654eff8cb899b8e6fc048b5503f",p)
        self.assertIn('cmp previous-switch.sh "$old/oneios_switch.sh"',p)
        self.assertIn('cp scripts/phone/sm8850-stock-panel-reuse-install.sh "$out/install.sh"',p)
        self.assertIn('cp scripts/phone/sm8850-stock-follow-windows.ps1 "$out/"',p)
        self.assertNotIn("make -C",p)

if __name__ == "__main__":
    unittest.main()
