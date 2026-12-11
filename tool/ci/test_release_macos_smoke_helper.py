import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_release_macos_smoke import PackagedSmokeHelperTest  # noqa: E402


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(PackagedSmokeHelperTest)
    result = unittest.TextTestRunner(verbosity=1).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
