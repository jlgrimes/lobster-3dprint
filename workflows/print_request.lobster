name: print-request
description: Preferred Moonraker/Klipper workflow (find model -> slice -> upload), with manual print start by default.
args:
  query:
    default: ""
    description: Search text for model discovery when modelUrl/modelPath are not provided.
  catalogUrl:
    default: ""
    description: Optional HTTP(S) catalog URL for find_model.
  catalogPath:
    default: "~/3dprint/model-catalog.json"
    description: Local fallback catalog path for find_model.
  limit:
    default: 10
    description: Max catalog results to evaluate.
  pickIndex:
    default: 0
    description: Which ranked model result to pick (0-based).
  modelUrl:
    default: ""
    description: Direct model URL (.stl/.3mf) to bypass catalog search.
  modelPath:
    default: ""
    description: Local model path to bypass catalog search/download.
  profile:
    default: ""
    description: Cura profile path or name (required by slice_and_print).
  profileSearchDir:
    default: ""
    description: Extra profile search directories for slice_and_print.
  qualityPreset:
    default: "default_fast"
    description: "Print quality/speed preset. Recommended set: default_fast|quality_safe|draft_max (legacy presets still supported)."
  overridesJson:
    default: "{}"
    description: JSON map of Cura setting overrides (applied after preset overrides).
  outputPath:
    default: "/tmp/lobster-output.gcode"
    description: Output gcode file path.
  curaEngineBin:
    default: "CuraEngine"
    description: CuraEngine binary path.
  curaEngineSearchPath:
    default: ""
    description: Optional CURA_ENGINE_SEARCH_PATH override passed to slice_and_print.
  moonrakerUrl:
    default: "http://127.0.0.1:7125"
    description: Moonraker base URL.
  uploadFilename:
    default: ""
    description: Optional uploaded gcode filename in Moonraker gcodes.
  startPrint:
    default: false
    description: If true (and dryRun=false), start print immediately after upload.
  confirmStart:
    default: false
    description: Backward-compatible alias for startPrint.
  printerPowerMode:
    default: "none"
    description: Printer power gate mode (none|homeassistant).
  homeAssistantUrl:
    default: "http://127.0.0.1:8123"
    description: Home Assistant base URL for power checks (printerPowerMode=homeassistant).
  homeAssistantEntityId:
    default: ""
    description: Home Assistant switch entity id for printer power (e.g., switch.printer_power).
  homeAssistantTokenEnv:
    default: "HOME_ASSISTANT_TOKEN"
    description: Env var name that holds Home Assistant long-lived access token.
  powerOnWaitSec:
    default: 10
    description: Seconds to wait after turning printer power on.
  dryRun:
    default: true
    description: If true, plan only (no download/upload/start side effects).
steps:
  - id: orchestrate
    command: |-
      python3 - <<'PY'
      import json
      import os
      import pathlib
      import re
      import subprocess
      import time
      import shutil
      import urllib.parse
      import urllib.request

      def as_bool(raw, default=False):
        if raw is None:
          return default
        val = str(raw).strip().lower()
        if val in {"1", "true", "yes", "y", "on"}:
          return True
        if val in {"0", "false", "no", "n", "off"}:
          return False
        return default

      def as_int(raw, default):
        try:
          return int(str(raw).strip())
        except Exception:
          return default

      def sanitize_name(name, fallback="model"):
        cleaned = re.sub(r"[^A-Za-z0-9._-]+", "-", (name or "").strip()).strip("-.")
        return cleaned or fallback

      def sanitize_filename(name, fallback="lobster-job.gcode"):
        base = pathlib.Path(name or "").name
        if not base:
          base = fallback
        if not base.lower().endswith(".gcode"):
          base = f"{base}.gcode"
        cleaned = sanitize_name(base, fallback)
        if not cleaned.lower().endswith(".gcode"):
          cleaned = f"{cleaned}.gcode"
        return cleaned

      def resolve_lobster_runner(repo_root):
        override = (os.environ.get("LOBSTER_BIN") or "").strip()
        candidates = []
        if override:
          candidates.append(pathlib.Path(override).expanduser())
        candidates.append(pathlib.Path(repo_root) / "bin" / "lobster.js")

        for candidate in candidates:
          if candidate.exists():
            return ["node", str(candidate)]

        on_path = shutil.which("lobster")
        if on_path:
          return [on_path]

        raise RuntimeError("lobster runner not found (set LOBSTER_BIN or install lobster on PATH)")

      def run_workflow(repo_root, workflow_dir, workflow_file, args_obj):
        runner = resolve_lobster_runner(repo_root)
        cmd = runner + [
          "run",
          "--file",
          str(pathlib.Path(workflow_dir) / workflow_file),
          "--args-json",
          json.dumps(args_obj),
        ]
        raw = subprocess.check_output(cmd, text=True, cwd=str(repo_root))
        parsed = json.loads(raw)
        if isinstance(parsed, list):
          return parsed[0] if parsed else {}
        return parsed

      def extract_model_url(item):
        candidates = [
          item.get("modelUrl"),
          item.get("stlUrl"),
          item.get("downloadUrl"),
          item.get("url"),
          item.get("fileUrl"),
          item.get("stl"),
        ]
        for group_key in ("files", "assets"):
          group = item.get(group_key)
          if isinstance(group, list):
            for entry in group:
              if isinstance(entry, dict):
                candidates.extend([entry.get("url"), entry.get("downloadUrl"), entry.get("fileUrl")])
              elif isinstance(entry, str):
                candidates.append(entry)

        for candidate in candidates:
          if isinstance(candidate, str) and candidate.strip():
            u = candidate.strip()
            parsed = urllib.parse.urlparse(u)
            if parsed.scheme in {"http", "https"} and parsed.netloc:
              return u
        return ""

      def ha_json(base_url, token, path, method="GET", payload=None):
        req = urllib.request.Request(f"{base_url.rstrip('/')}{path}", method=method)
        req.add_header("Authorization", f"Bearer {token}")
        if payload is not None:
          req.data = json.dumps(payload).encode("utf-8")
          req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=10) as resp:
          return json.loads(resp.read().decode("utf-8") or "{}")

      def moon_json(base_url, path, method="GET", payload=None, timeout=10):
        req = urllib.request.Request(f"{base_url.rstrip('/')}{path}", method=method)
        if payload is not None:
          req.data = json.dumps(payload).encode("utf-8")
          req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
          text = resp.read().decode("utf-8") or "{}"
          return json.loads(text)

      def moon_script(base_url, script_text):
        encoded = urllib.parse.quote(script_text, safe="")
        return moon_json(base_url, f"/printer/gcode/script?script={encoded}", method="POST")

      def moon_upload_gcode(base_url, gcode_path, remote_name):
        cmd = [
          "curl", "-sS",
          "-w", "HTTP_STATUS:%{http_code}",
          "-F", f"file=@{gcode_path};filename={remote_name}",
          "-F", "root=gcodes",
          f"{base_url.rstrip('/')}/server/files/upload",
        ]
        raw = subprocess.check_output(cmd, text=True)
        if "HTTP_STATUS:" not in raw:
          return {"ok": False, "error": "moonraker_upload_unexpected_response", "raw": raw[-1200:]}
        body, status_part = raw.rsplit("HTTP_STATUS:", 1)
        code = int((status_part or "0").strip() or "0")
        if code not in {200, 201}:
          return {"ok": False, "error": "moonraker_upload_failed", "httpCode": code, "body": body[-2000:]}
        try:
          payload = json.loads(body)
        except Exception:
          payload = {"raw": body}
        return {"ok": True, "httpCode": code, "payload": payload}

      def is_running_print_state(state_raw):
        state = str(state_raw or "").strip().lower()
        return state in {"printing", "paused", "pausing", "resuming", "starting", "cancelling"}

      def preset_overrides(name_raw):
        key = (name_raw or "default_fast").strip().lower()
        # Friendly aliases for Jared presets
        if key in {"", "default_fast", "daily", "default"}:
          key = "v3se_speed_v1"
        elif key in {"quality_safe", "safe", "rescue"}:
          key = "clean"
        elif key in {"draft_max", "draft", "max_draft"}:
          key = "turbo_test"
        if key in {"", "baseline", "normal", "default"}:
          return "baseline", {
            "material_diameter": 1.75,
            "adhesion_type": "brim",
            "support_enable": False,
            "support_structure": "normal",
            "support_type": "buildplate",
            "speed_print": 50,
            "speed_wall": 40,
            "speed_wall_0": 35,
            "speed_topbottom": 50,
            "speed_infill": 70,
            "speed_layer_0": 20,
            "speed_print_layer_0": 20,
            "speed_travel_layer_0": 100,
            "cool_fan_speed": 50,
            "retraction_enable": True,
            "retraction_amount": 0.8,
            "retraction_retract_speed": 40,
            "retraction_prime_speed": 40,
            "retraction_hop_enabled": True,
            "retraction_hop": 0.3,
            "wall_line_count": 3,
          }
        if key == "fast":
          return "fast", {
            "layer_height": 0.2,
            "material_print_temperature": 205,
            "material_print_temperature_layer_0": 212,
            "material_bed_temperature": 60,
            "material_bed_temperature_layer_0": 65,
            "material_diameter": 1.75,
            "initial_layer_line_width_factor": 110,
            "adhesion_type": "brim",
            "brim_line_count": 8,
            "speed_print": 70,
            "speed_wall": 55,
            "speed_wall_0": 45,
            "speed_topbottom": 55,
            "speed_infill": 90,
            "speed_layer_0": 18,
            "speed_print_layer_0": 18,
            "speed_travel": 150,
            "speed_travel_layer_0": 35,
            "cool_fan_speed": 80,
            "retraction_enable": True,
            "retraction_amount": 0.8,
            "retraction_retract_speed": 35,
            "retraction_prime_speed": 35,
          }
        if key == "clean":
          return "clean", {
            "layer_height": 0.16,
            "material_print_temperature": 200,
            "material_print_temperature_layer_0": 208,
            "material_bed_temperature": 60,
            "material_bed_temperature_layer_0": 65,
            "material_diameter": 1.75,
            "initial_layer_line_width_factor": 115,
            "adhesion_type": "brim",
            "brim_line_count": 10,
            "speed_print": 45,
            "speed_wall": 35,
            "speed_wall_0": 30,
            "speed_topbottom": 40,
            "speed_infill": 55,
            "speed_layer_0": 15,
            "speed_print_layer_0": 15,
            "speed_travel": 130,
            "speed_travel_layer_0": 30,
            "cool_fan_speed": 100,
            "retraction_enable": True,
            "retraction_amount": 0.8,
            "retraction_retract_speed": 35,
            "retraction_prime_speed": 35,
          }
        if key in {"turbo", "turbo_test", "speed", "draft"}:
          return "turbo_test", {
            "layer_height": 0.24,
            "material_print_temperature": 210,
            "material_print_temperature_layer_0": 215,
            "material_bed_temperature": 60,
            "material_bed_temperature_layer_0": 65,
            "material_diameter": 1.75,
            "adhesion_type": "brim",
            "brim_line_count": 5,
            "support_enable": False,
            "wall_line_count": 2,
            "infill_sparse_density": 10,
            "speed_print": 110,
            "speed_wall": 70,
            "speed_wall_0": 45,
            "speed_topbottom": 65,
            "speed_infill": 140,
            "speed_layer_0": 22,
            "speed_print_layer_0": 22,
            "speed_travel": 180,
            "speed_travel_layer_0": 40,
            "cool_fan_speed": 100,
            "retraction_enable": True,
            "retraction_amount": 0.8,
            "retraction_retract_speed": 40,
            "retraction_prime_speed": 40,
          }
        if key in {"detail_fast_adaptive", "adaptive", "adaptive_fast", "quality_fast"}:
          return "detail_fast_adaptive", {
            "layer_height": 0.17,
            "adaptive_layer_height_enabled": True,
            "adaptive_layer_height_variation": 0.07,
            "adaptive_layer_height_variation_step": 0.02,
            "material_print_temperature": 210,
            "material_print_temperature_layer_0": 215,
            "material_bed_temperature": 60,
            "material_bed_temperature_layer_0": 65,
            "material_diameter": 1.75,
            "adhesion_type": "brim",
            "brim_line_count": 5,
            "support_enable": False,
            "wall_line_count": 2,
            "infill_sparse_density": 10,
            "speed_print": 95,
            "speed_wall": 62,
            "speed_wall_0": 42,
            "speed_topbottom": 60,
            "speed_infill": 125,
            "speed_layer_0": 22,
            "speed_print_layer_0": 22,
            "speed_travel": 175,
            "speed_travel_layer_0": 40,
            "cool_fan_speed": 100,
            "retraction_enable": True,
            "retraction_amount": 0.8,
            "retraction_retract_speed": 40,
            "retraction_prime_speed": 40,
          }
        if key in {"v3se_speed_v1", "v3se_speed", "speed_v1"}:
          return "v3se_speed_v1", {
            "layer_height": 0.2,
            "material_print_temperature": 210,
            "material_print_temperature_layer_0": 215,
            "material_bed_temperature": 60,
            "material_bed_temperature_layer_0": 65,
            "material_diameter": 1.75,
            "adhesion_type": "brim",
            "brim_line_count": 4,
            "support_enable": False,
            "wall_line_count": 2,
            "infill_sparse_density": 12,
            "speed_print": 100,
            "speed_wall": 70,
            "speed_wall_0": 45,
            "speed_topbottom": 65,
            "speed_infill": 140,
            "speed_layer_0": 22,
            "speed_print_layer_0": 22,
            "speed_travel": 180,
            "speed_travel_layer_0": 40,
            "speed_slowdown_layers": 1,
            "cool_fan_speed": 100,
            "retraction_enable": True,
            "retraction_amount": 0.8,
            "retraction_retract_speed": 40,
            "retraction_prime_speed": 40,
          }
        raise ValueError(f"unknown qualityPreset '{name_raw}'. Use default_fast|quality_safe|draft_max (or baseline|fast|clean|turbo_test|detail_fast_adaptive|v3se_speed_v1)")

      env = os.environ
      workflow_dir = pathlib.Path((env.get("LOBSTER_WORKFLOW_DIR") or "").strip() or os.getcwd())
      repo_root = workflow_dir.parent

      query = (env.get("LOBSTER_ARG_query") or "").strip()
      catalog_url = (env.get("LOBSTER_ARG_catalogUrl") or "").strip()
      catalog_path = (env.get("LOBSTER_ARG_catalogPath") or "~/3dprint/model-catalog.json").strip()
      limit = max(1, as_int(env.get("LOBSTER_ARG_limit"), 10))
      pick_index = max(0, as_int(env.get("LOBSTER_ARG_pickIndex"), 0))
      model_url = (env.get("LOBSTER_ARG_modelUrl") or "").strip()
      model_path = (env.get("LOBSTER_ARG_modelPath") or "").strip()

      profile = (env.get("LOBSTER_ARG_profile") or "").strip()
      profile_search_dir = (env.get("LOBSTER_ARG_profileSearchDir") or "").strip()
      quality_preset_arg = (env.get("LOBSTER_ARG_qualityPreset") or "baseline").strip()
      overrides_json = (env.get("LOBSTER_ARG_overridesJson") or "{}").strip()
      output_path = (env.get("LOBSTER_ARG_outputPath") or "/tmp/lobster-output.gcode").strip()
      cura_engine_bin = (env.get("LOBSTER_ARG_curaEngineBin") or "CuraEngine").strip()
      cura_engine_search_path = (env.get("LOBSTER_ARG_curaEngineSearchPath") or "").strip()

      moonraker_url = (env.get("LOBSTER_ARG_moonrakerUrl") or "http://127.0.0.1:7125").strip().rstrip("/")
      upload_filename = (env.get("LOBSTER_ARG_uploadFilename") or "").strip()

      start_print = as_bool(env.get("LOBSTER_ARG_startPrint"), False) or as_bool(env.get("LOBSTER_ARG_confirmStart"), False)
      dry_run = as_bool(env.get("LOBSTER_ARG_dryRun"), True)

      printer_power_mode = (env.get("LOBSTER_ARG_printerPowerMode") or "").strip().lower()
      if not printer_power_mode or printer_power_mode == "none":
        printer_power_mode = (env.get("PRINTER_POWER_MODE") or printer_power_mode or "none").strip().lower()

      home_assistant_url = (env.get("LOBSTER_ARG_homeAssistantUrl") or "").strip()
      if (not home_assistant_url) or home_assistant_url == "http://127.0.0.1:8123":
        home_assistant_url = (env.get("HOME_ASSISTANT_URL") or home_assistant_url or "http://127.0.0.1:8123").strip()

      home_assistant_entity_id = (
        env.get("LOBSTER_ARG_homeAssistantEntityId")
        or env.get("HOME_ASSISTANT_SWITCH_ENTITY_ID")
        or env.get("HOME_ASSISTANT_ENTITY_ID")
        or ""
      ).strip()

      home_assistant_token_env = (env.get("LOBSTER_ARG_homeAssistantTokenEnv") or "").strip()
      if (not home_assistant_token_env) or home_assistant_token_env == "HOME_ASSISTANT_TOKEN":
        home_assistant_token_env = (env.get("HOME_ASSISTANT_TOKEN_ENV") or home_assistant_token_env or "HOME_ASSISTANT_TOKEN").strip()
      home_assistant_token_env = home_assistant_token_env or "HOME_ASSISTANT_TOKEN"

      power_on_wait_raw = env.get("LOBSTER_ARG_powerOnWaitSec")
      if str(power_on_wait_raw or "").strip() in {"", "10"} and env.get("POWER_ON_WAIT_SEC"):
        power_on_wait_raw = env.get("POWER_ON_WAIT_SEC")
      power_on_wait_sec = max(0, as_int(power_on_wait_raw, 10))

      try:
        preset_name, preset_map = preset_overrides(quality_preset_arg)
      except ValueError as exc:
        print(json.dumps({"error": str(exc)}))
        raise SystemExit(2)

      try:
        user_overrides = json.loads(overrides_json) if overrides_json else {}
      except Exception as exc:
        print(json.dumps({"error": f"invalid overridesJson: {exc}"}))
        raise SystemExit(2)

      if user_overrides is None:
        user_overrides = {}
      if not isinstance(user_overrides, dict):
        print(json.dumps({"error": "overridesJson must decode to an object"}))
        raise SystemExit(2)

      _, baseline_map = preset_overrides("baseline")
      merged_overrides = dict(baseline_map)
      merged_overrides.update(preset_map)
      merged_overrides.update(user_overrides)

      if "material_diameter" not in merged_overrides and ("ender" in profile.lower() or "creality" in profile.lower()):
        merged_overrides["material_diameter"] = 1.75

      selected = {
        "name": "",
        "source": "",
        "modelUrl": "",
        "modelPath": "",
      }

      if model_path:
        selected["name"] = pathlib.Path(model_path).stem or "local-model"
        selected["source"] = "modelPath"
        selected["modelPath"] = model_path
      else:
        if not model_url:
          if not query:
            print(json.dumps({"error": "provide query, modelUrl, or modelPath"}))
            raise SystemExit(2)
          found = run_workflow(repo_root, workflow_dir, "find_model.lobster", {
            "query": query,
            "catalogUrl": catalog_url,
            "catalogPath": catalog_path,
            "limit": limit,
          })
          results = found.get("results") if isinstance(found, dict) else []
          if not isinstance(results, list) or not results:
            print(json.dumps({
              "error": "no_models_found",
              "query": query,
              "source": found.get("source") if isinstance(found, dict) else None,
            }))
            raise SystemExit(3)
          pick_index = min(pick_index, len(results) - 1)
          item = results[pick_index] if isinstance(results[pick_index], dict) else {}
          model_url = extract_model_url(item)
          if not model_url:
            print(json.dumps({
              "error": "selected_model_missing_download_url",
              "pickIndex": pick_index,
              "model": item,
            }))
            raise SystemExit(4)
          selected["name"] = str(item.get("name") or pathlib.Path(urllib.parse.urlparse(model_url).path).stem or f"model-{pick_index}")
          selected["source"] = "catalog"
          selected["modelUrl"] = model_url
          selected["catalogItem"] = item
        else:
          selected["name"] = pathlib.Path(urllib.parse.urlparse(model_url).path).stem or "model-from-url"
          selected["source"] = "modelUrl"
          selected["modelUrl"] = model_url

        parsed_url = urllib.parse.urlparse(model_url)
        ext = pathlib.Path(parsed_url.path).suffix or ".stl"
        model_basename = sanitize_name(selected["name"], "model")
        planned_model_path = f"/tmp/{model_basename}{ext}"

        if dry_run:
          selected["modelPath"] = planned_model_path
        else:
          urllib.request.urlretrieve(model_url, planned_model_path)
          selected["modelPath"] = planned_model_path

      slice_payload = run_workflow(repo_root, workflow_dir, "slice_and_print.lobster", {
        "modelPath": selected["modelPath"],
        "profile": profile,
        "profileSearchDir": profile_search_dir,
        "overridesJson": json.dumps(merged_overrides),
        "outputPath": output_path,
        "curaEngineBin": cura_engine_bin,
        "curaEngineSearchPath": cura_engine_search_path,
        "dryRun": dry_run,
      })

      power = {
        "mode": printer_power_mode,
        "initialState": None,
        "turnedOn": False,
        "waitSec": 0,
      }

      if dry_run:
        planned_name = sanitize_filename(upload_filename or pathlib.Path(output_path).name or f"{sanitize_name(selected['name'], 'lobster')}-{preset_name}.gcode")
        print(json.dumps({
          "status": "planned_only",
          "selectedModel": selected,
          "qualityPreset": preset_name,
          "overridesApplied": merged_overrides,
          "power": power,
          "slice": slice_payload,
          "moonraker": {
            "baseUrl": moonraker_url,
            "plannedUploadFilename": planned_name,
            "startPrint": bool(start_print),
          },
          "nextAction": "Re-run with dryRun=false to slice/upload to Moonraker. startPrint=true to start immediately.",
        }))
        raise SystemExit(0)

      if printer_power_mode not in {"none", "homeassistant"}:
        print(json.dumps({"error": f"unsupported printerPowerMode '{printer_power_mode}' (use none|homeassistant)"}))
        raise SystemExit(2)

      if printer_power_mode == "homeassistant":
        if not home_assistant_entity_id:
          print(json.dumps({"error": "homeAssistantEntityId is required when printerPowerMode=homeassistant"}))
          raise SystemExit(2)
        if "." not in home_assistant_entity_id:
          print(json.dumps({
            "error": "homeAssistantEntityId must be an entity id like switch.printer_power (numeric ids are not valid here)",
            "entityId": home_assistant_entity_id,
          }))
          raise SystemExit(2)

        home_assistant_token = (env.get(home_assistant_token_env) or "").strip()
        if not home_assistant_token:
          print(json.dumps({
            "error": f"{home_assistant_token_env} env var is required when printerPowerMode=homeassistant",
            "tokenEnv": home_assistant_token_env,
          }))
          raise SystemExit(2)

        try:
          encoded_entity = urllib.parse.quote(home_assistant_entity_id, safe="._-")
          ha_state_payload = ha_json(home_assistant_url, home_assistant_token, f"/api/states/{encoded_entity}")
        except Exception as exc:
          print(json.dumps({"error": "home_assistant_state_failed", "detail": str(exc), "entityId": home_assistant_entity_id}))
          raise SystemExit(8)

        ha_state = str(ha_state_payload.get("state") or "").strip().lower()
        power["initialState"] = ha_state

        if ha_state == "off":
          try:
            ha_json(
              home_assistant_url,
              home_assistant_token,
              "/api/services/switch/turn_on",
              method="POST",
              payload={"entity_id": home_assistant_entity_id},
            )
          except Exception as exc:
            print(json.dumps({"error": "home_assistant_turn_on_failed", "detail": str(exc), "entityId": home_assistant_entity_id}))
            raise SystemExit(8)

          if power_on_wait_sec > 0:
            time.sleep(power_on_wait_sec)
          power["turnedOn"] = True
          power["waitSec"] = power_on_wait_sec
        elif ha_state != "on":
          print(json.dumps({
            "error": "home_assistant_invalid_state",
            "entityId": home_assistant_entity_id,
            "state": ha_state,
          }))
          raise SystemExit(8)

      gcode_path = str(slice_payload.get("outputPath") or output_path)
      gcode_file = pathlib.Path(gcode_path)
      if not gcode_file.exists():
        print(json.dumps({"error": "gcode_not_found", "path": gcode_path, "slice": slice_payload}))
        raise SystemExit(5)

      info = moon_json(moonraker_url, "/printer/info")
      info_state = str((info.get("result") or {}).get("state") or "").strip().lower()
      recovered = False
      if info_state == "shutdown":
        moon_script(moonraker_url, "FIRMWARE_RESTART")
        recovered = True
        time.sleep(2)
        info = moon_json(moonraker_url, "/printer/info")
        info_state = str((info.get("result") or {}).get("state") or "").strip().lower()

      if info_state not in {"ready", "standby", "printing", "paused"}:
        print(json.dumps({
          "error": "moonraker_not_ready",
          "state": info_state,
          "printerInfo": info,
        }))
        raise SystemExit(6)

      stats_q = moon_json(moonraker_url, "/printer/objects/query?print_stats=state,filename,message")
      ps = ((stats_q.get("result") or {}).get("status") or {}).get("print_stats") or {}
      current_state = str(ps.get("state") or "")
      if is_running_print_state(current_state):
        print(json.dumps({
          "error": "currently_running_print",
          "printStats": ps,
        }))
        raise SystemExit(9)

      remote_name = sanitize_filename(upload_filename or gcode_file.name or f"{sanitize_name(selected['name'], 'lobster')}-{preset_name}.gcode")
      upload = moon_upload_gcode(moonraker_url, gcode_path, remote_name)
      if not upload.get("ok"):
        print(json.dumps(upload))
        raise SystemExit(6)

      started = False
      start_resp = None
      if start_print:
        start_resp = moon_script(moonraker_url, f"SDCARD_PRINT_FILE FILENAME={remote_name}")
        started = True

      print(json.dumps({
        "status": "print_started" if started else "uploaded_manual_start",
        "selectedModel": selected,
        "qualityPreset": preset_name,
        "overridesApplied": merged_overrides,
        "power": power,
        "slice": slice_payload,
        "moonraker": {
          "baseUrl": moonraker_url,
          "printerState": info_state,
          "recoveredFromShutdown": recovered,
          "uploadedFile": remote_name,
          "startPrint": started,
          "upload": upload.get("payload"),
          "startResponse": start_resp,
        },
      }))
      PY
