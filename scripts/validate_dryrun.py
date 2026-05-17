#!/usr/bin/env python3
"""Dry-run validation for lobster 3D print workflows.

Runs only safe, non-printing checks:
- find_model catalog lookup
- generate_model dry-run command/scad reproducibility
- cura_profile_to_cli profile/definition resolution
- slice_and_print dry-run command composition
- print_from_url dry-run safety (print=false selection)
- print_request dry-run orchestration
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / "workflows"
HELPER = WORKFLOWS / "scripts" / "cura_profile_to_cli.py"


def fail(msg: str, exit_code: int = 1) -> "NoReturn":
    print(f"FAIL: {msg}")
    raise SystemExit(exit_code)


def resolve_lobster_runner() -> list[str]:
    explicit = os.environ.get("LOBSTER_BIN", "").strip()
    if explicit:
        candidate = Path(explicit).expanduser()
        if candidate.is_file():
            return ["node", str(candidate)]
        fail(f"LOBSTER_BIN does not exist: {candidate}")

    bundled = ROOT.parent / "lobster" / "bin" / "lobster.js"
    if bundled.is_file():
        return ["node", str(bundled)]

    cli = shutil.which("lobster")
    if cli:
        return [cli]

    fail("Unable to locate lobster runner (set LOBSTER_BIN or install lobster on PATH)")


def run_json(cmd: list[str], env: dict[str, str] | None = None, allow_failure: bool = False) -> tuple[int, object]:
    proc = subprocess.run(cmd, text=True, capture_output=True, env=env)
    raw = proc.stdout.strip()

    if proc.returncode != 0 and not allow_failure:
        detail = raw or proc.stderr.strip()
        fail(f"command failed ({proc.returncode}): {' '.join(cmd)}\n{detail}")

    if not raw:
        detail = proc.stderr.strip()
        if allow_failure and proc.returncode != 0:
            return proc.returncode, {"error": detail or "command failed with empty stdout"}
        fail(f"empty output from: {' '.join(cmd)}")

    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON output from {' '.join(cmd)}: {exc}\nraw={raw[:1000]}")

    return proc.returncode, parsed


def unwrap_nested_error(payload: object) -> object:
    """Best-effort parse of nested JSON error payloads returned as strings."""
    current = payload
    for _ in range(3):
        if not isinstance(current, dict):
            return current
        err = current.get("error")
        if not isinstance(err, str):
            return current
        brace_idx = err.find("{")
        if brace_idx < 0:
            return current
        try:
            parsed = json.loads(err[brace_idx:])
        except json.JSONDecodeError:
            return current
        if not isinstance(parsed, dict):
            return current
        current = parsed
    return current


def run_workflow(
    lobster_cmd: list[str],
    workflow_file: str,
    args_obj: dict,
    env: dict[str, str] | None = None,
    allow_failure: bool = False,
) -> tuple[int, dict]:
    cmd = lobster_cmd + [
        "run",
        "--file",
        str(WORKFLOWS / workflow_file),
        "--args-json",
        json.dumps(args_obj),
    ]
    exit_code, parsed = run_json(cmd, env=env, allow_failure=allow_failure)
    if isinstance(parsed, list):
        return exit_code, (parsed[0] if parsed else {})
    if isinstance(parsed, dict):
        return exit_code, parsed
    fail(f"unexpected workflow payload type for {workflow_file}: {type(parsed)}")


def main() -> int:
    lobster_cmd = resolve_lobster_runner()

    with tempfile.TemporaryDirectory(prefix="lobster-dryrun-") as td:
        tmp = Path(td)
        profiles = tmp / "profiles" / "basic"
        legacy_profiles = tmp / "profiles-legacy"
        defs = tmp / "cura-resources" / "definitions"
        defs_alt = tmp / "cura-resources-alt" / "definitions"
        profiles.mkdir(parents=True, exist_ok=True)
        legacy_profiles.mkdir(parents=True, exist_ok=True)
        defs.mkdir(parents=True, exist_ok=True)
        defs_alt.mkdir(parents=True, exist_ok=True)

        profile_file = profiles / "ender3.inst.cfg"
        profile_file.write_text(
            """[general]\ndefinition = fdmprinter\nname = Standard\n[metadata]\nquality_type = draft\n[values]\nlayer_height = 0.2\nspeed_print = 55\ninfill_sparse_density = 15\n""",
            encoding="utf-8",
        )
        companion_extruder = profiles / "ender3_extruder_0.inst.cfg"
        companion_extruder.write_text(
            """[general]\ndefinition = fdmprinter\nname = Standard\n[metadata]\nquality_type = draft\nposition = 0\n[values]\nmaterial_print_temperature = 205\nretraction_enable = true\n""",
            encoding="utf-8",
        )
        (defs / "fdmprinter.def.json").write_text('{"id":"fdmprinter"}\n', encoding="utf-8")

        legacy_home = tmp
        explicit_def = legacy_home / "cura-defs" / "custom.def.json"
        explicit_def.parent.mkdir(parents=True, exist_ok=True)
        explicit_def.write_text('{"id":"custom"}\n', encoding="utf-8")
        (legacy_profiles / "legacy_profile.cfg").write_text(
            """definition = ~/cura-defs/custom.def.json
wall_thickness = 0.8
""",
            encoding="utf-8",
        )

        model_catalog = tmp / "catalog.json"
        model_catalog.write_text(
            json.dumps(
                {
                    "models": [
                        {
                            "name": "3DBenchy",
                            "tags": ["boat", "benchmark"],
                            "modelUrl": "https://example.com/benchy.stl",
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )

        # 1) find_model
        _, found = run_workflow(
            lobster_cmd,
            "find_model.lobster",
            {"query": "benchy", "catalogPath": str(model_catalog), "limit": 5},
        )
        if found.get("count") != 1:
            fail(f"find_model expected count=1, got {found.get('count')}")

        # 2) generate_model dry-run should be deterministic for same params
        _, generated = run_workflow(
            lobster_cmd,
            "generate_model.lobster",
            {
                "modelType": "box",
                "widthMm": 30,
                "depthMm": 20,
                "heightMm": 10,
                "outputPath": str(tmp / "generated-box.stl"),
                "dryRun": True,
            },
        )
        if generated.get("status") != "planned_only":
            fail(f"generate_model expected planned_only, got {generated.get('status')}")
        if "cube([30.0000, 20.0000, 10.0000]" not in str(generated.get("source") or ""):
            fail("generate_model dry-run source missing expected cube dimensions")
        gen_cmd = str(generated.get("generateCommand") or "")
        if " -o " not in f" {gen_cmd} " or "openscad" not in gen_cmd:
            fail("generate_model dry-run command malformed")

        _, generated_repeat = run_workflow(
            lobster_cmd,
            "generate_model.lobster",
            {
                "modelType": "box",
                "widthMm": 30,
                "depthMm": 20,
                "heightMm": 10,
                "outputPath": str(tmp / "generated-box.stl"),
                "dryRun": True,
            },
        )
        for key in ["status", "modelType", "dimensions", "modelSignature", "sourceSha256", "outputPath", "source"]:
            if generated.get(key) != generated_repeat.get(key):
                fail(
                    "generate_model dry-run output was not reproducible for key "
                    f"'{key}': first={generated.get(key)!r} second={generated_repeat.get(key)!r}"
                )

        # 2b) generate_model should reject sourcePath extension mismatch for backend
        bad_source_exit, bad_source = run_workflow(
            lobster_cmd,
            "generate_model.lobster",
            {
                "backend": "openscad",
                "modelType": "box",
                "sourcePath": str(tmp / "bad-source.py"),
                "dryRun": True,
            },
            allow_failure=True,
        )
        if bad_source_exit == 0:
            fail("generate_model unexpectedly accepted openscad sourcePath with .py extension")
        bad_source_payload = unwrap_nested_error(bad_source)
        if not isinstance(bad_source_payload, dict):
            fail(f"generate_model sourcePath mismatch returned non-object payload: {bad_source_payload!r}")
        if bad_source_payload.get("error") != "invalid_source_path_extension":
            fail(
                "generate_model sourcePath mismatch should return invalid_source_path_extension, "
                f"got {bad_source}"
            )

        # 2c) generate_model should reject invalid dimensions
        bad_gen_exit, bad_gen = run_workflow(
            lobster_cmd,
            "generate_model.lobster",
            {
                "modelType": "cylinder",
                "heightMm": 0,
                "diameterMm": 25,
                "dryRun": True,
            },
            allow_failure=True,
        )
        if bad_gen_exit == 0:
            fail("generate_model unexpectedly succeeded with heightMm=0")
        bad_gen_payload = unwrap_nested_error(bad_gen)
        if not isinstance(bad_gen_payload, dict):
            fail(f"generate_model invalid dimensions returned non-object payload: {bad_gen_payload!r}")

        if bad_gen_payload.get("error") != "invalid_dimensions":
            fail(
                "generate_model invalid dimensions should return invalid_dimensions, "
                f"got {bad_gen}"
            )

        # 3) cura_profile_to_cli helper (search-dir + CURA_PROFILE_SEARCH_DIR)
        helper_env = os.environ.copy()
        helper_env["CURA_ENGINE_SEARCH_PATH"] = str(tmp / "cura-resources")
        helper_env["CURA_PROFILE_SEARCH_DIR"] = f"{profiles.parent};{legacy_profiles}"
        helper_env["HOME"] = str(legacy_home)
        _, helper_payload = run_json(
            [
                "python3",
                str(HELPER),
                "--profile",
                "ender3",
                "--search-dir",
                "~/profiles",
                "--override-json",
                '{"speed_print": 60}',
            ],
            env=helper_env,
        )
        if helper_payload.get("definitionPath") is None:
            fail("cura_profile_to_cli did not resolve definitionPath")
        helper_dirs = helper_payload.get("profileSearchDirs") or []
        if str(tmp / "profiles") not in helper_dirs:
            fail("cura_profile_to_cli did not expand env-var --search-dir")
        if str(legacy_profiles) not in helper_dirs:
            fail("cura_profile_to_cli did not split semicolon-delimited CURA_PROFILE_SEARCH_DIR")
        merged = helper_payload.get("mergedProfiles") or []
        if str(companion_extruder) not in merged:
            fail("cura_profile_to_cli did not merge companion extruder profile")
        settings_merged = helper_payload.get("settings") or {}
        if settings_merged.get("material_print_temperature") != "205":
            fail("cura_profile_to_cli merged profile settings missing material_print_temperature")

        # 3b) legacy section-less profile + explicit definition path
        _, legacy_payload = run_json(
            [
                "python3",
                str(HELPER),
                "--profile",
                "legacy_profile",
                "--search-dir",
                str(legacy_profiles),
                "--override-json",
                '{"material_bed_temperature": 65, "retraction_enable": true}',
            ],
            env=helper_env,
        )
        if legacy_payload.get("definitionPath") != str(explicit_def):
            fail("cura_profile_to_cli did not expand env-var explicit definition path")
        settings = legacy_payload.get("settings") or {}
        if settings.get("retraction_enable") != "true":
            fail("cura_profile_to_cli did not normalize bool overrides")

        # 3c) helper should discover versioned Cura definition roots under ~/.local/share/cura/<ver>/definitions
        home_dir = tmp / "home"
        versioned_defs = home_dir / ".local" / "share" / "cura" / "5.9" / "definitions"
        versioned_defs.mkdir(parents=True, exist_ok=True)
        (versioned_defs / "fdmprinter.def.json").write_text('{"id":"fdmprinter"}\n', encoding="utf-8")

        helper_env_versioned = os.environ.copy()
        helper_env_versioned["HOME"] = str(home_dir)
        helper_env_versioned["CURA_PROFILE_SEARCH_DIR"] = str(profiles.parent)
        helper_env_versioned.pop("CURA_ENGINE_SEARCH_PATH", None)

        _, versioned_payload = run_json(
            [
                "python3",
                str(HELPER),
                "--profile",
                "ender3",
                "--search-dir",
                str(tmp / "profiles"),
            ],
            env=helper_env_versioned,
        )
        if versioned_payload.get("definitionPath") != str(versioned_defs / "fdmprinter.def.json"):
            fail("cura_profile_to_cli did not discover versioned ~/.local/share/cura/<ver>/definitions root")

        # 4) slice_and_print dry-run
        model_file = tmp / "cube.stl"
        model_file.write_text("solid cube\nendsolid cube\n", encoding="utf-8")
        slice_env = os.environ.copy()
        slice_env["CURA_ENGINE_SEARCH_PATH"] = str(tmp / "cura-resources")
        _, sliced = run_workflow(
            lobster_cmd,
            "slice_and_print.lobster",
            {
                "modelPath": str(model_file),
                "profile": "ender3",
                "profileSearchDir": f"{profiles.parent};{legacy_profiles}",
                "overridesJson": '{"speed_print": 45}',
                "curaEngineSearchPath": f"{tmp / 'cura-resources'};{tmp / 'cura-resources-alt'}",
                "dryRun": True,
            },
            env=slice_env,
        )
        if sliced.get("status") != "planned_only":
            fail(f"slice_and_print expected planned_only, got {sliced.get('status')}")
        cmd = str(sliced.get("sliceCommand") or "")
        if " -j " not in f" {cmd} ":
            fail("slice_and_print dry-run command missing -j definition flag")
        profile_dirs = sliced.get("profileSearchDirs") or []
        if str(legacy_profiles) not in profile_dirs:
            fail("slice_and_print did not split/merge profileSearchDir directories")
        resolved_profile_dirs = sliced.get("resolvedProfileSearchDirs") or []
        if str(legacy_profiles) not in resolved_profile_dirs:
            fail("slice_and_print payload missing helper-resolved profile search dirs")
        engine_dirs = sliced.get("curaEngineSearchDirs") or []
        if str(tmp / "cura-resources-alt") not in engine_dirs:
            fail("slice_and_print did not split curaEngineSearchPath directories")
        resolved_engine_roots = sliced.get("resolvedCuraEngineSearchRoots") or []
        if str(tmp / "cura-resources") not in resolved_engine_roots:
            fail("slice_and_print payload missing helper-resolved Cura search roots")
        merged_profiles_slice = sliced.get("mergedProfiles") or []
        if str(companion_extruder) not in merged_profiles_slice:
            fail("slice_and_print payload missing merged companion extruder profile")

        # 4b) slice_and_print dry-run reproducibility (same inputs => same planned command)
        _, sliced_repeat = run_workflow(
            lobster_cmd,
            "slice_and_print.lobster",
            {
                "modelPath": str(model_file),
                "profile": "ender3",
                "profileSearchDir": f"{profiles.parent};{legacy_profiles}",
                "overridesJson": '{"speed_print": 45}',
                "curaEngineSearchPath": f"{tmp / 'cura-resources'};{tmp / 'cura-resources-alt'}",
                "dryRun": True,
            },
            env=slice_env,
        )
        reproducible_keys = [
            "status",
            "sliceCommand",
            "profilePath",
            "definitionPath",
            "outputPath",
            "resolvedProfileSearchDirs",
            "resolvedCuraEngineSearchRoots",
            "mergedProfiles",
        ]
        for key in reproducible_keys:
            if sliced.get(key) != sliced_repeat.get(key):
                fail(
                    "slice_and_print dry-run output was not reproducible for key "
                    f"'{key}': first={sliced.get(key)!r} second={sliced_repeat.get(key)!r}"
                )

        # 4c) slice_and_print invalid override JSON should fail with structured error details
        bad_exit, bad_slice = run_workflow(
            lobster_cmd,
            "slice_and_print.lobster",
            {
                "modelPath": str(model_file),
                "profile": "ender3",
                "profileSearchDir": str(profiles.parent),
                "overridesJson": '{"speed_print": 45',
                "dryRun": True,
            },
            env=slice_env,
            allow_failure=True,
        )
        if bad_exit == 0:
            fail("slice_and_print unexpectedly succeeded with invalid overridesJson")

        bad_payload = unwrap_nested_error(bad_slice)
        if not isinstance(bad_payload, dict):
            fail(f"slice_and_print invalid overrides returned non-object payload: {bad_payload!r}")

        if bad_payload.get("error") != "profile_resolution_failed":
            fail(
                "slice_and_print invalid overrides should surface profile_resolution_failed, "
                f"got {bad_slice}"
            )
        bad_detail = str(bad_payload.get("detail") or "")
        if "Invalid --override-json" not in bad_detail:
            fail(f"slice_and_print invalid overrides missing detail context: {bad_detail}")

        # 4d) slice_and_print should reject missing modelPath explicitly
        missing_model_exit, missing_model = run_workflow(
            lobster_cmd,
            "slice_and_print.lobster",
            {
                "modelPath": "",
                "profile": "ender3",
                "profileSearchDir": str(profiles.parent),
                "dryRun": True,
            },
            env=slice_env,
            allow_failure=True,
        )
        if missing_model_exit == 0:
            fail("slice_and_print unexpectedly succeeded with empty modelPath")

        missing_payload = unwrap_nested_error(missing_model)
        if not isinstance(missing_payload, dict):
            fail(f"slice_and_print missing modelPath returned non-object payload: {missing_payload!r}")

        if missing_payload.get("error") != "modelPath arg is required":
            fail(
                "slice_and_print missing modelPath should fail with explicit error, "
                f"got {missing_model}"
            )

        # 5) print_from_url dry-run safety
        _, pfu = run_workflow(
            lobster_cmd,
            "print_from_url.lobster",
            {
                "url": "https://example.com/demo.gcode",
                "filename": "demo.gcode",
                "startPrint": True,
                "dryRun": True,
            },
        )
        if pfu.get("status") != "planned_only":
            fail(f"print_from_url expected planned_only, got {pfu.get('status')}")
        actions = "\n".join(pfu.get("actions") or [])
        if "SDCARD_PRINT_FILE" not in actions:
            fail("print_from_url dry-run actions missing Moonraker start command planning")

        # 6) print_request dry-run orchestration
        pr_env = os.environ.copy()
        pr_env["CURA_ENGINE_SEARCH_PATH"] = str(tmp / "cura-resources")
        _, orchestrated = run_workflow(
            lobster_cmd,
            "print_request.lobster",
            {
                "modelUrl": "https://example.com/benchy.stl",
                "profile": "ender3",
                "profileSearchDir": str(tmp / "profiles"),
                "dryRun": True,
            },
            env=pr_env,
        )
        if orchestrated.get("status") != "planned_only":
            fail(f"print_request expected planned_only, got {orchestrated.get('status')}")

        # 6b) print_request should fail fast when profile is missing
        missing_profile_exit, missing_profile = run_workflow(
            lobster_cmd,
            "print_request.lobster",
            {
                "modelUrl": "https://example.com/benchy.stl",
                "profile": "",
                "dryRun": True,
            },
            env=pr_env,
            allow_failure=True,
        )
        if missing_profile_exit == 0:
            fail("print_request unexpectedly succeeded with empty profile")

        missing_profile_payload = unwrap_nested_error(missing_profile)
        if not isinstance(missing_profile_payload, dict):
            fail(f"print_request missing profile returned non-object payload: {missing_profile_payload!r}")

        if missing_profile_payload.get("error") != "profile arg is required":
            fail(
                "print_request missing profile should fail with explicit error, "
                f"got {missing_profile}"
            )

        # 6c) print_request dry-run must never start a print, even if startPrint=true is supplied
        _, gated_dryrun = run_workflow(
            lobster_cmd,
            "print_request.lobster",
            {
                "modelUrl": "https://example.com/benchy.stl",
                "profile": "ender3",
                "profileSearchDir": str(tmp / "profiles"),
                "dryRun": True,
                "startPrint": True,
            },
            env=pr_env,
        )
        if gated_dryrun.get("status") != "planned_only":
            fail(
                "print_request dryRun=true must remain planned_only even when startPrint=true, "
                f"got {gated_dryrun.get('status')}"
            )
        if gated_dryrun.get("moonraker", {}).get("startPrint") is not True:
            fail("print_request dry-run payload should preserve requested startPrint plan without executing")

    print("OK: dry-run workflow validation passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
