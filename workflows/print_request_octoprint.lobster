name: print-request-octoprint
description: DEPRECATED (OctoPrint-only). End-to-end print orchestration (find model -> slice -> upload/select), with explicit start gate.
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
  overridesJson:
    default: "{}"
    description: JSON map of Cura setting overrides.
  outputPath:
    default: "/tmp/lobster-output.gcode"
    description: Output gcode file path.
  curaEngineBin:
    default: "CuraEngine"
    description: CuraEngine binary path.
  curaEngineSearchPath:
    default: ""
    description: Optional CURA_ENGINE_SEARCH_PATH override passed to slice_and_print.
  octoprintUrl:
    default: "http://127.0.0.1:5000"
    description: OctoPrint base URL.
  connectPrinter:
    default: true
    description: Attempt OctoPrint connect before upload/select when dryRun=false.
  connectTimeoutSec:
    default: 30
    description: Max wait for Operational state after connect command.
  dryRun:
    default: true
    description: If true, plan only (no download/upload/select/start side effects).
  confirmStart:
    default: false
    description: If true (and dryRun=false), select with print=true to start print.
steps:
  - id: orchestrate
    command: |-
      python3 - <<'PY'
      import json
      import os
      import pathlib
      import re
      import shutil
      import subprocess
      import time
      import urllib.error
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

      def resolve_lobster_runner(workflow_dir):
        explicit = (os.environ.get("LOBSTER_BIN") or "").strip()
        if explicit:
          candidate = pathlib.Path(explicit).expanduser()
          if candidate.is_file():
            return ["node", str(candidate)], str(candidate.parent.parent)

        candidates = []

        cwd = pathlib.Path(os.getcwd()).resolve()
        for base in [cwd, workflow_dir.resolve(), workflow_dir.resolve().parent]:
          probe = base / "bin" / "lobster.js"
          if probe.is_file():
            candidates.append(probe)

        for base in [cwd, workflow_dir.resolve()]:
          for parent in [base] + list(base.parents):
            probe = parent / "bin" / "lobster.js"
            if probe.is_file():
              candidates.append(probe)

        seen = set()
        for candidate in candidates:
          key = str(candidate)
          if key in seen:
            continue
          seen.add(key)
          return ["node", str(candidate)], str(candidate.parent.parent)

        cli = shutil.which("lobster")
        if cli:
          return [cli], str(cwd)

        return None, None

      def parse_json_output(raw):
        text = (raw or "").strip()
        if not text:
          return {}
        try:
          parsed = json.loads(text)
        except json.JSONDecodeError:
          return {"raw": text}
        if isinstance(parsed, list):
          return parsed[0] if parsed else {}
        if isinstance(parsed, dict):
          return parsed
        return {"raw": text}

      def run_workflow(lobster_runner, lobster_cwd, workflow_dir, workflow_file, args_obj):
        if not lobster_runner:
          raise RuntimeError("Unable to locate lobster CLI (set LOBSTER_BIN, install lobster on PATH, or run from a lobster repo)")

        cmd = lobster_runner + [
          "run",
          "--file",
          str(pathlib.Path(workflow_dir) / workflow_file),
          "--args-json",
          json.dumps(args_obj),
        ]

        try:
          raw = subprocess.check_output(cmd, text=True, cwd=lobster_cwd or None, stderr=subprocess.STDOUT)
          return parse_json_output(raw)
        except subprocess.CalledProcessError as exc:
          detail = parse_json_output(exc.output)
          error = {
            "error": "workflow_failed",
            "workflow": workflow_file,
            "exitCode": exc.returncode,
            "detail": detail,
          }
          raise RuntimeError(json.dumps(error))

      def extract_model_url(item):
        candidates = [
          item.get("modelUrl"),
          item.get("stlUrl"),
          item.get("downloadUrl"),
          item.get("url"),
          item.get("fileUrl"),
          item.get("stl"),
        ]

        files = item.get("files")
        if isinstance(files, list):
          for entry in files:
            if isinstance(entry, dict):
              candidates.extend([
                entry.get("url"),
                entry.get("downloadUrl"),
                entry.get("fileUrl"),
              ])
            elif isinstance(entry, str):
              candidates.append(entry)

        assets = item.get("assets")
        if isinstance(assets, list):
          for entry in assets:
            if isinstance(entry, dict):
              candidates.extend([
                entry.get("url"),
                entry.get("downloadUrl"),
                entry.get("fileUrl"),
              ])
            elif isinstance(entry, str):
              candidates.append(entry)

        for candidate in candidates:
          if isinstance(candidate, str) and candidate.strip():
            u = candidate.strip()
            parsed = urllib.parse.urlparse(u)
            if parsed.scheme in {"http", "https"} and parsed.netloc:
              return u
        return ""

      def octo_json(url, api_key, method="GET", payload=None):
        req = urllib.request.Request(url, method=method)
        req.add_header("X-Api-Key", api_key)
        if payload is not None:
          body = json.dumps(payload).encode("utf-8")
          req.data = body
          req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=10) as resp:
          return json.loads(resp.read().decode("utf-8") or "{}")

      env = os.environ
      workflow_dir = pathlib.Path((env.get("LOBSTER_WORKFLOW_DIR") or "").strip() or os.getcwd())
      lobster_runner, lobster_cwd = resolve_lobster_runner(workflow_dir)

      query = (env.get("LOBSTER_ARG_query") or "").strip()
      catalog_url = (env.get("LOBSTER_ARG_catalogUrl") or "").strip()
      catalog_path = (env.get("LOBSTER_ARG_catalogPath") or "~/3dprint/model-catalog.json").strip()
      limit = max(1, as_int(env.get("LOBSTER_ARG_limit"), 10))
      pick_index = max(0, as_int(env.get("LOBSTER_ARG_pickIndex"), 0))
      model_url = (env.get("LOBSTER_ARG_modelUrl") or "").strip()
      model_path = (env.get("LOBSTER_ARG_modelPath") or "").strip()
      profile = (env.get("LOBSTER_ARG_profile") or "").strip()
      profile_search_dir = (env.get("LOBSTER_ARG_profileSearchDir") or "").strip()
      overrides_json = (env.get("LOBSTER_ARG_overridesJson") or "{}").strip()
      output_path = (env.get("LOBSTER_ARG_outputPath") or "/tmp/lobster-output.gcode").strip()
      cura_engine_bin = (env.get("LOBSTER_ARG_curaEngineBin") or "CuraEngine").strip()
      cura_engine_search_path = (env.get("LOBSTER_ARG_curaEngineSearchPath") or "").strip()
      octoprint_url = (env.get("LOBSTER_ARG_octoprintUrl") or "http://127.0.0.1:5000").strip().rstrip("/")
      connect_printer = as_bool(env.get("LOBSTER_ARG_connectPrinter"), True)
      connect_timeout = max(1, as_int(env.get("LOBSTER_ARG_connectTimeoutSec"), 30))
      dry_run = as_bool(env.get("LOBSTER_ARG_dryRun"), True)
      confirm_start = as_bool(env.get("LOBSTER_ARG_confirmStart"), False)

      if not profile:
        print(json.dumps({"error": "profile arg is required"}))
        raise SystemExit(2)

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
          try:
            found = run_workflow(lobster_runner, lobster_cwd, workflow_dir, "find_model.lobster", {
              "query": query,
              "catalogUrl": catalog_url,
              "catalogPath": catalog_path,
              "limit": limit,
            })
          except RuntimeError as exc:
            print(json.dumps({
              "error": "find_model_failed",
              "detail": str(exc),
            }))
            raise SystemExit(7)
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
        if parsed_url.scheme not in {"http", "https"} or not parsed_url.netloc:
          print(json.dumps({"error": "modelUrl must be an absolute http(s) URL", "modelUrl": model_url}))
          raise SystemExit(2)

        ext = pathlib.Path(parsed_url.path).suffix or ".stl"
        model_basename = sanitize_name(selected["name"], "model")
        planned_model_path = f"/tmp/{model_basename}{ext}"

        if dry_run:
          selected["modelPath"] = planned_model_path
        else:
          try:
            urllib.request.urlretrieve(model_url, planned_model_path)
          except (urllib.error.URLError, OSError) as exc:
            print(json.dumps({
              "error": "model_download_failed",
              "detail": str(exc),
              "modelUrl": model_url,
              "targetPath": planned_model_path,
            }))
            raise SystemExit(8)
          selected["modelPath"] = planned_model_path

      if selected["source"] == "modelPath" and not dry_run:
        model_file = pathlib.Path(selected["modelPath"]).expanduser()
        if not model_file.exists() or not model_file.is_file():
          print(json.dumps({
            "error": "modelPath_not_found",
            "modelPath": str(model_file),
          }))
          raise SystemExit(2)
        selected["modelPath"] = str(model_file)

      try:
        slice_payload = run_workflow(lobster_runner, lobster_cwd, workflow_dir, "slice_and_print.lobster", {
          "modelPath": selected["modelPath"],
          "profile": profile,
          "profileSearchDir": profile_search_dir,
          "overridesJson": overrides_json,
          "outputPath": output_path,
          "curaEngineBin": cura_engine_bin,
          "curaEngineSearchPath": cura_engine_search_path,
          "dryRun": dry_run,
        })
      except RuntimeError as exc:
        print(json.dumps({
          "error": "slice_and_print_failed",
          "detail": str(exc),
        }))
        raise SystemExit(9)

      if dry_run:
        print(json.dumps({
          "status": "planned_only",
          "selectedModel": selected,
          "slice": slice_payload,
          "nextAction": "Re-run with dryRun=false to slice/upload, then confirmStart=true to start printing.",
        }))
        raise SystemExit(0)

      gcode_path = str(slice_payload.get("outputPath") or output_path)
      if not pathlib.Path(gcode_path).exists():
        print(json.dumps({"error": "gcode_not_found", "path": gcode_path, "slice": slice_payload}))
        raise SystemExit(5)

      api_key = (env.get("OCTOPRINT_API_KEY") or "").strip()
      if not api_key:
        print(json.dumps({"error": "OCTOPRINT_API_KEY is required when dryRun=false"}))
        raise SystemExit(2)

      connection_state = None
      if connect_printer:
        try:
          connection = octo_json(f"{octoprint_url}/api/connection", api_key, "GET")
          connection_state = str(connection.get("current", {}).get("state") or "")
          if connection_state.lower() != "operational":
            octo_json(f"{octoprint_url}/api/connection", api_key, "POST", {"command": "connect"})
            deadline = time.time() + connect_timeout
            while time.time() < deadline:
              time.sleep(1)
              check = octo_json(f"{octoprint_url}/api/connection", api_key, "GET")
              connection_state = str(check.get("current", {}).get("state") or "")
              if connection_state.lower() == "operational":
                break
        except Exception as exc:
          print(json.dumps({"error": "octoprint_connection_failed", "detail": str(exc)}))
          raise SystemExit(6)

      upload_cmd = [
        "curl", "-sS",
        "-H", f"X-Api-Key: {api_key}",
        "-F", f"file=@{gcode_path}",
        f"{octoprint_url}/api/files/local",
      ]
      upload_raw = subprocess.check_output(upload_cmd, text=True)
      upload_json = json.loads(upload_raw)

      local_name = upload_json.get("files", {}).get("local", {}).get("name") or pathlib.Path(gcode_path).name
      encoded = urllib.parse.quote(local_name)
      select_payload = {"command": "select", "print": bool(confirm_start)}
      select_cmd = [
        "curl", "-sS",
        "-H", f"X-Api-Key: {api_key}",
        "-H", "Content-Type: application/json",
        "-d", json.dumps(select_payload),
        f"{octoprint_url}/api/files/local/{encoded}",
      ]
      subprocess.check_output(select_cmd, text=True)

      print(json.dumps({
        "status": "print_started" if confirm_start else "uploaded_selected_no_start",
        "selectedModel": selected,
        "slice": slice_payload,
        "octoprint": {
          "baseUrl": octoprint_url,
          "connectionState": connection_state,
          "uploadedFile": local_name,
          "selected": True,
          "print": bool(confirm_start),
        },
      }))
      PY
