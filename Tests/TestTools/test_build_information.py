import os
from datetime import datetime, timezone
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts/write-build-information.sh"


class BuildInformationTests(unittest.TestCase):
    def test_only_development_builds_create_a_build_timestamp(self):
        with tempfile.TemporaryDirectory() as scratch:
            output = Path(scratch) / "App.app" / "MergeTetherBuildInformation.plist"
            for configuration, opt_in, stamped in (
                ("Debug", "", True),
                ("Release", "", False),
                ("Release", "MERGETETHER_BUILD_TIME", True),
                ("Release", "", False),
            ):
                with self.subTest(configuration=configuration, opt_in=opt_in):
                    before = datetime.now(timezone.utc).replace(tzinfo=None, microsecond=0)
                    subprocess.run(
                        ["bash", str(SCRIPT)], check=True,
                        env=dict(os.environ, CONFIGURATION=configuration,
                                 MERGETETHER_BUILD_TIME_CONDITION=opt_in, SCRIPT_OUTPUT_FILE_0=str(output)),
                    )
                    if stamped:
                        metadata = plistlib.loads(output.read_bytes())
                        after = datetime.now(timezone.utc).replace(tzinfo=None, microsecond=0)
                        self.assertEqual(set(metadata), {"builtAt"})
                        self.assertLessEqual(before, metadata["builtAt"])
                        self.assertLessEqual(metadata["builtAt"], after)
                        self.assertEqual(metadata["builtAt"].microsecond, 0)
                    else:
                        self.assertFalse(output.exists())
