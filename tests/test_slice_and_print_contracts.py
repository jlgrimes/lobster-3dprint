import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / "workflows" / "slice_and_print.lobster"


class SliceAndPrintContractTests(unittest.TestCase):
    def test_requires_model_path(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('if not model_path:', text)
        self.assertIn('"error": "modelPath arg is required"', text)
        self.assertIn('slice_cmd.extend(["-l", model_path])', text)


if __name__ == "__main__":
    unittest.main()
