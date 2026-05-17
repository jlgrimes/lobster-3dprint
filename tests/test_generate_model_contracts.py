import json
import os
import subprocess
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / "workflows" / "generate_model.lobster"


def load_workflow() -> str:
    return WORKFLOW.read_text(encoding="utf-8")


def extract_python_script() -> str:
    text = load_workflow()
    start_token = "python3 - <<'PY'\n"
    end_token = "\n      PY"
    start = text.index(start_token) + len(start_token)
    end = text.rindex(end_token)
    return textwrap.dedent(text[start:end])


def run_generate(**lobster_args):
    env = os.environ.copy()
    for key, value in lobster_args.items():
        env[f"LOBSTER_ARG_{key}"] = str(value)
    script = extract_python_script()
    return subprocess.run(
        ["python3", "-c", script],
        text=True,
        capture_output=True,
        env=env,
        check=False,
    )


class GenerateModelContractsTests(unittest.TestCase):
    def test_generate_model_declares_cad_backends(self):
        text = load_workflow()
        self.assertIn('default: "openscad"', text)
        self.assertIn('description: CAD backend (openscad, cadquery, or blender).', text)
        self.assertIn('backend must be one of [\'openscad\',\'cadquery\',\'blender\']', text)

    def test_prompt_mapping_is_deterministic(self):
        first = run_generate(promptToModel="true", prompt="small tall round spacer", dryRun="true")
        second = run_generate(promptToModel="true", prompt="small tall round spacer", dryRun="true")

        self.assertEqual(first.returncode, 0, msg=first.stderr)
        self.assertEqual(second.returncode, 0, msg=second.stderr)

        one = json.loads(first.stdout)
        two = json.loads(second.stdout)
        self.assertEqual(one["promptMapping"], two["promptMapping"])
        self.assertEqual(one["dimensions"], two["dimensions"])
        self.assertEqual(one["modelType"], "cylinder")

    def test_prompt_mapping_changes_with_prompt(self):
        first = run_generate(promptToModel="true", prompt="tiny electronics box", dryRun="true")
        second = run_generate(promptToModel="true", prompt="large electronics box", dryRun="true")

        self.assertEqual(first.returncode, 0, msg=first.stderr)
        self.assertEqual(second.returncode, 0, msg=second.stderr)

        one = json.loads(first.stdout)
        two = json.loads(second.stdout)
        self.assertNotEqual(one["promptMapping"]["hash"], two["promptMapping"]["hash"])
        self.assertNotEqual(one["dimensions"], two["dimensions"])

    def test_prompt_mapping_uses_token_matching_not_substrings(self):
        result = run_generate(promptToModel="true", prompt="square ground plate", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertIn("ground", payload["promptMapping"]["tokens"])
        self.assertNotIn("round", payload["promptMapping"]["tokens"])

    def test_prompt_mapping_extracts_explicit_box_triplet(self):
        result = run_generate(promptToModel="true", prompt="box 42x17x9 mm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 42.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 17.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 9.0)
        self.assertEqual(payload["promptMapping"]["mappingVersion"], "v10")
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"widthMm": 42.0, "depthMm": 17.0, "heightMm": 9.0},
        )

    def test_prompt_mapping_extracts_cylinder_hints(self):
        result = run_generate(promptToModel="true", prompt="round spacer d=30 h=12", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_extracts_cylinder_diameter_x_height_pair(self):
        result = run_generate(promptToModel="true", prompt="round spacer 30x12mm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_supports_postfixed_diameter_and_height_hints(self):
        result = run_generate(promptToModel="true", prompt="round spacer 30mm diameter 12mm height", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_supports_unicode_diameter_symbol_hints(self):
        result = run_generate(promptToModel="true", prompt="round spacer ⌀30 h12", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_infers_cylinder_from_bare_diameter_x_height_pair(self):
        result = run_generate(promptToModel="true", prompt="30x12mm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_supports_compact_cylinder_hints(self):
        result = run_generate(promptToModel="true", prompt="round spacer d30 h12", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_supports_compact_radius_hint(self):
        result = run_generate(promptToModel="true", prompt="round standoff r4 h10", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 8.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 10.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 8.0, "radiusMm": 4.0, "heightMm": 10.0},
        )

    def test_prompt_mapping_extracts_width_depth_height_hints(self):
        result = run_generate(promptToModel="true", prompt="electronics box width=40 depth=15 h=8", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 40.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 15.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 8.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"widthMm": 40.0, "depthMm": 15.0, "heightMm": 8.0},
        )

    def test_prompt_mapping_treats_d_hint_as_depth_for_boxes(self):
        result = run_generate(promptToModel="true", prompt="electronics box w=40 d=15 h=8", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 40.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 15.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 8.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"widthMm": 40.0, "depthMm": 15.0, "heightMm": 8.0},
        )

    def test_named_hints_override_triplet(self):
        result = run_generate(promptToModel="true", prompt="box 42x17x9 mm width=30 depth=11 h=7", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["dimensions"]["widthMm"], 30.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 11.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 7.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"widthMm": 30.0, "depthMm": 11.0, "heightMm": 7.0},
        )

    def test_prompt_mapping_adjectives_do_not_scale_explicit_dimensions(self):
        result = run_generate(promptToModel="true", prompt="small tall box 42x17x9 mm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 42.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 17.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 9.0)

    def test_prompt_mapping_triplet_supports_inches(self):
        result = run_generate(promptToModel="true", prompt="box 4x2x1in", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 101.6)
        self.assertEqual(payload["dimensions"]["depthMm"], 50.8)
        self.assertEqual(payload["dimensions"]["heightMm"], 25.4)

    def test_prompt_mapping_triplet_supports_per_dimension_units(self):
        result = run_generate(promptToModel="true", prompt="box 42mm x 17mm x 9mm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 42.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 17.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 9.0)

    def test_prompt_mapping_triplet_supports_by_separator(self):
        result = run_generate(promptToModel="true", prompt="box 42mm by 17mm by 9mm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "box")
        self.assertEqual(payload["dimensions"]["widthMm"], 42.0)
        self.assertEqual(payload["dimensions"]["depthMm"], 17.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 9.0)

    def test_prompt_mapping_cylinder_pair_supports_per_dimension_units(self):
        result = run_generate(promptToModel="true", prompt="round spacer 3cm x 1.2cm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)

    def test_prompt_mapping_cylinder_pair_supports_by_separator(self):
        result = run_generate(promptToModel="true", prompt="round spacer 3cm by 1.2cm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)

    def test_prompt_mapping_named_hints_support_centimeters(self):
        result = run_generate(promptToModel="true", prompt="round spacer d=3cm h=1.2cm", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 30.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 12.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 30.0, "heightMm": 12.0},
        )

    def test_prompt_mapping_supports_radius_hints(self):
        result = run_generate(promptToModel="true", prompt="round standoff radius=4mm height=10", dryRun="true")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["modelType"], "cylinder")
        self.assertEqual(payload["dimensions"]["diameterMm"], 8.0)
        self.assertEqual(payload["dimensions"]["heightMm"], 10.0)
        self.assertEqual(
            payload["promptMapping"]["explicitDimensions"],
            {"diameterMm": 8.0, "radiusMm": 4.0, "heightMm": 10.0},
        )

    def test_cadquery_backend_plans_python_script(self):
        result = run_generate(backend="cadquery", dryRun="true", outputPath="/tmp/cq.stl")
        self.assertEqual(result.returncode, 0, msg=result.stderr)

        payload = json.loads(result.stdout)
        self.assertEqual(payload["backend"], "cadquery")
        self.assertTrue(payload["sourcePath"].endswith(".py"))
        self.assertIn("/tmp/cq.stl", payload["generateCommand"])

    def test_prompt_mapping_requires_prompt(self):
        result = run_generate(promptToModel="true", prompt="", dryRun="true")
        self.assertEqual(result.returncode, 2)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["error"], "prompt_required")

    def test_model_signature_is_deterministic_for_same_spec(self):
        one = run_generate(backend="openscad", modelType="box", widthMm=30, depthMm=20, heightMm=10, dryRun="true")
        two = run_generate(backend="openscad", modelType="box", widthMm=30, depthMm=20, heightMm=10, dryRun="true")
        three = run_generate(backend="cadquery", modelType="box", widthMm=30, depthMm=20, heightMm=10, dryRun="true")

        self.assertEqual(one.returncode, 0, msg=one.stderr)
        self.assertEqual(two.returncode, 0, msg=two.stderr)
        self.assertEqual(three.returncode, 0, msg=three.stderr)

        payload_one = json.loads(one.stdout)
        payload_two = json.loads(two.stdout)
        payload_three = json.loads(three.stdout)

        self.assertEqual(payload_one["modelSignature"], payload_two["modelSignature"])
        self.assertNotEqual(payload_one["modelSignature"], payload_three["modelSignature"])
        self.assertEqual(payload_one["sourceSha256"], payload_two["sourceSha256"])
        self.assertNotEqual(payload_one["sourceSha256"], payload_three["sourceSha256"])

    def test_source_path_override_is_used(self):
        source_path = Path("/tmp/lobster-cad-fixtures/box.scad")
        source_path.parent.mkdir(parents=True, exist_ok=True)
        if source_path.exists():
            source_path.unlink()

        result = run_generate(
            backend="openscad",
            modelType="box",
            widthMm=12,
            depthMm=13,
            heightMm=14,
            sourcePath=str(source_path),
            dryRun="true",
        )

        self.assertEqual(result.returncode, 0, msg=result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["sourcePath"], str(source_path))
        self.assertIn("cube([12.0000, 13.0000, 14.0000]", payload["source"])
        self.assertTrue(source_path.exists())
        self.assertIn("cube([12.0000, 13.0000, 14.0000]", source_path.read_text(encoding="utf-8"))

    def test_source_path_extension_must_match_backend(self):
        bad = run_generate(
            backend="openscad",
            modelType="box",
            sourcePath="/tmp/lobster-cad-fixtures/box.py",
            dryRun="true",
        )
        self.assertEqual(bad.returncode, 2)
        payload = json.loads(bad.stdout)
        self.assertEqual(payload["error"], "invalid_source_path_extension")

    def test_cylinder_radial_segments_controls_mesh_resolution(self):
        openscad_result = run_generate(
            backend="openscad",
            modelType="cylinder",
            diameterMm=30,
            heightMm=12,
            radialSegments=48,
            dryRun="true",
        )
        blender_result = run_generate(
            backend="blender",
            modelType="cylinder",
            diameterMm=30,
            heightMm=12,
            radialSegments=48,
            dryRun="true",
        )

        self.assertEqual(openscad_result.returncode, 0, msg=openscad_result.stderr)
        self.assertEqual(blender_result.returncode, 0, msg=blender_result.stderr)

        openscad_payload = json.loads(openscad_result.stdout)
        blender_payload = json.loads(blender_result.stdout)
        self.assertEqual(openscad_payload["radialSegments"], 48)
        self.assertEqual(blender_payload["radialSegments"], 48)
        self.assertIn("$fn = 48;", openscad_payload["source"])
        self.assertIn("vertices=48", blender_payload["source"])

    def test_radial_segments_affects_model_signature_for_cylinders(self):
        coarse = run_generate(
            backend="openscad",
            modelType="cylinder",
            diameterMm=30,
            heightMm=12,
            radialSegments=24,
            dryRun="true",
        )
        fine = run_generate(
            backend="openscad",
            modelType="cylinder",
            diameterMm=30,
            heightMm=12,
            radialSegments=96,
            dryRun="true",
        )

        self.assertEqual(coarse.returncode, 0, msg=coarse.stderr)
        self.assertEqual(fine.returncode, 0, msg=fine.stderr)

        coarse_payload = json.loads(coarse.stdout)
        fine_payload = json.loads(fine.stdout)
        self.assertNotEqual(coarse_payload["modelSignature"], fine_payload["modelSignature"])
        self.assertNotEqual(coarse_payload["sourceSha256"], fine_payload["sourceSha256"])

    def test_radial_segments_must_be_at_least_three(self):
        bad = run_generate(
            backend="openscad",
            modelType="cylinder",
            radialSegments=2,
            dryRun="true",
        )

        self.assertEqual(bad.returncode, 2)
        payload = json.loads(bad.stdout)
        self.assertEqual(payload["error"], "invalid_radial_segments")


if __name__ == "__main__":
    unittest.main()
