import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / "workflows"


def load_workflow(name: str) -> str:
    return (WORKFLOWS / name).read_text(encoding="utf-8")


class WorkflowSafetyContractTests(unittest.TestCase):
    def test_print_from_url_defaults_to_dry_run_and_manual_start(self):
        text = load_workflow("print_from_url.lobster")
        self.assertIn("dryRun:\n    default: true", text)
        self.assertIn("startPrint:\n    default: false", text)
        self.assertIn("SDCARD_PRINT_FILE", text)

    def test_print_request_requires_explicit_start_gate(self):
        text = load_workflow("print_request.lobster")
        self.assertIn("dryRun:\n    default: true", text)
        self.assertIn("startPrint:\n    default: false", text)
        self.assertIn("confirmStart:\n    default: false", text)
        self.assertIn("SDCARD_PRINT_FILE", text)
        self.assertIn('"error": "provide query, modelUrl, or modelPath"', text)

    def test_print_request_dry_run_short_circuits_before_moonraker_actions(self):
        text = load_workflow("print_request.lobster")
        self.assertIn('if dry_run:', text)
        self.assertIn('"status": "planned_only"', text)
        self.assertIn('"nextAction": "Re-run with dryRun=false to slice/upload to Moonraker. startPrint=true to start immediately."', text)

        dry_run_idx = text.find('if dry_run:')
        upload_idx = text.find('upload = moon_upload_gcode(')
        self.assertGreaterEqual(dry_run_idx, 0)
        self.assertGreaterEqual(upload_idx, 0)
        self.assertLess(dry_run_idx, upload_idx)

    def test_slice_and_generate_are_dry_run_first(self):
        slice_text = load_workflow("slice_and_print.lobster")
        generate_text = load_workflow("generate_model.lobster")

        self.assertIn("dryRun:\n    default: true", slice_text)
        self.assertIn('payload["status"] = "planned_only"', slice_text)

        self.assertIn("dryRun:\n    default: true", generate_text)
        self.assertIn('"status": "planned_only" if dry_run else "generated"', generate_text)


if __name__ == "__main__":
    unittest.main()
