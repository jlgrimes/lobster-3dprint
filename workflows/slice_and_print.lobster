name: slice-and-print
description: Prepare CuraEngine slicing command and (optionally) execute slicing without starting any printer job.
args:
  modelPath:
    default: ""
    description: Input model file path (.stl/.3mf/etc).
  profile:
    default: ""
    description: Cura profile path or name.
  profileSearchDir:
    default: ""
    description: Optional extra Cura profile search directory (path-delimited or comma-separated). Also merged with CURA_PROFILE_SEARCH_DIR.
  overridesJson:
    default: "{}"
    description: JSON map of Cura setting overrides.
  outputPath:
    default: "/tmp/lobster-output.gcode"
    description: Output gcode path.
  curaEngineBin:
    default: "CuraEngine"
    description: CuraEngine binary path.
  curaEngineSearchPath:
    default: ""
    description: Optional CURA_ENGINE_SEARCH_PATH override (path-delimited or comma-separated).
  dryRun:
    default: true
    description: If true, return the planned slice command only.
steps:
  - id: slice
    command: |-
      python3 - <<'PY'
      import json
      import os
      import shlex
      import subprocess

      def split_dirs(raw):
        if not raw:
          return []
        normalized = raw.replace(",", os.pathsep).replace(";", os.pathsep)
        return [part.strip() for part in normalized.split(os.pathsep) if part.strip()]

      def uniq(items):
        out = []
        for item in items:
          if item and item not in out:
            out.append(item)
        return out

      model_path = (os.environ.get("LOBSTER_ARG_modelPath") or "").strip()
      profile = (os.environ.get("LOBSTER_ARG_profile") or "").strip()
      profile_search = (os.environ.get("LOBSTER_ARG_profileSearchDir") or "").strip()
      env_profile_search = (os.environ.get("CURA_PROFILE_SEARCH_DIR") or "").strip()
      overrides_json = (os.environ.get("LOBSTER_ARG_overridesJson") or "{}").strip()
      output_path = (os.environ.get("LOBSTER_ARG_outputPath") or "/tmp/lobster-output.gcode").strip()
      cura_bin = (os.environ.get("LOBSTER_ARG_curaEngineBin") or "CuraEngine").strip()
      cura_search_arg = (os.environ.get("LOBSTER_ARG_curaEngineSearchPath") or "").strip()
      env_cura_search = (os.environ.get("CURA_ENGINE_SEARCH_PATH") or "").strip()
      dry_raw = str(os.environ.get("LOBSTER_ARG_dryRun") or "true").strip().lower()
      dry_run = dry_raw in {"1", "true", "yes", "y", "on"}

      if not model_path:
        print(json.dumps({"error": "modelPath arg is required"}))
        raise SystemExit(2)

      if not profile:
        print(json.dumps({"error": "profile arg is required"}))
        raise SystemExit(2)

      workflow_dir = (os.environ.get("LOBSTER_WORKFLOW_DIR") or "").strip()
      helper = os.path.join(workflow_dir, "scripts", "cura_profile_to_cli.py") if workflow_dir else os.path.join(os.getcwd(), "workflows", "scripts", "cura_profile_to_cli.py")
      helper_cmd = ["python3", helper, "--profile", profile, "--override-json", overrides_json]

      search_dirs = uniq(split_dirs(profile_search) + split_dirs(env_profile_search))
      for directory in search_dirs:
        helper_cmd.extend(["--search-dir", directory])

      default_cura_resources = os.path.join(workflow_dir, "cura-resources") if workflow_dir else ""
      cura_engine_search_dirs = uniq(
        split_dirs(cura_search_arg)
        + split_dirs(env_cura_search)
        + ([default_cura_resources] if default_cura_resources and os.path.isdir(default_cura_resources) else [])
      )
      cura_engine_search_path = os.pathsep.join(cura_engine_search_dirs)

      helper_env = os.environ.copy()
      if cura_engine_search_path:
        helper_env["CURA_ENGINE_SEARCH_PATH"] = cura_engine_search_path

      helper_proc = subprocess.run(helper_cmd, text=True, capture_output=True, env=helper_env)
      if helper_proc.returncode != 0:
        detail = helper_proc.stdout.strip() or helper_proc.stderr.strip() or "cura_profile_to_cli failed"
        try:
          parsed = json.loads(detail)
          if isinstance(parsed, dict) and parsed.get("error"):
            detail = str(parsed.get("error"))
        except Exception:
          pass
        print(json.dumps({
          "error": "profile_resolution_failed",
          "detail": detail,
          "exitCode": helper_proc.returncode,
        }))
        raise SystemExit(helper_proc.returncode)

      profile_payload = json.loads(helper_proc.stdout)

      slice_cmd = [cura_bin, "slice"]
      definition_path = (profile_payload.get("definitionPath") or "").strip() if isinstance(profile_payload, dict) else ""
      if definition_path:
        slice_cmd.extend(["-j", definition_path])

      settings = profile_payload.get("settings", {}) if isinstance(profile_payload, dict) else {}
      extruder_scope_keys = [
        "material_diameter",
        "retraction_enable",
        "retraction_amount",
        "retraction_retract_speed",
        "retraction_prime_speed",
        "material_print_temperature",
        "material_print_temperature_layer_0",
      ]
      extruder_scope_args = []
      if isinstance(settings, dict):
        for key in extruder_scope_keys:
          if key in settings:
            extruder_scope_args.extend(["-s", f"{key}={settings[key]}"])

      slice_cmd += profile_payload.get("curaArgs", [])
      slice_cmd.extend(["-l", model_path])
      if extruder_scope_args:
        slice_cmd.extend(["-e0"] + extruder_scope_args)
      slice_cmd.extend(["-o", output_path])

      payload = {
        "dryRun": dry_run,
        "profilePath": profile_payload.get("profilePath"),
        "definitionId": profile_payload.get("definitionId"),
        "definitionPath": profile_payload.get("definitionPath"),
        "profileSearchDirs": search_dirs,
        "resolvedProfileSearchDirs": profile_payload.get("profileSearchDirs", []),
        "curaEngineSearchDirs": cura_engine_search_dirs,
        "resolvedCuraEngineSearchRoots": profile_payload.get("curaEngineSearchRoots", []),
        "mergedProfiles": profile_payload.get("mergedProfiles", []),
        "settingsCount": len(profile_payload.get("settings", {})),
        "sliceCommand": " ".join(shlex.quote(part) for part in slice_cmd),
        "outputPath": output_path,
      }

      if dry_run:
        payload["status"] = "planned_only"
        if not definition_path:
          payload["warning"] = "No Cura definitionPath resolved; real slicing may fail without machine definitions"
        print(json.dumps(payload))
        raise SystemExit(0)

      run_env = os.environ.copy()
      if cura_engine_search_path:
        run_env["CURA_ENGINE_SEARCH_PATH"] = cura_engine_search_path

      completed = subprocess.run(slice_cmd, text=True, capture_output=True, env=run_env)
      payload.update({
        "status": "sliced" if completed.returncode == 0 else "slice_failed",
        "exitCode": completed.returncode,
        "stdout": completed.stdout[-4000:],
        "stderr": completed.stderr[-4000:],
      })
      print(json.dumps(payload))
      raise SystemExit(completed.returncode)
      PY
