name: print-from-url-octoprint
description: DEPRECATED (OctoPrint-only). Download gcode from URL and upload to OctoPrint without auto-starting a print.
args:
  url:
    default: ""
    description: Direct URL to gcode file.
  filename:
    default: ""
    description: Optional override for uploaded filename.
  octoprintUrl:
    default: "http://127.0.0.1:5000"
    description: OctoPrint base URL.
  autoStart:
    default: false
    description: When true, select file only (still no print start).
  dryRun:
    default: true
    description: If true, only output planned actions.
steps:
  - id: prep
    command: |-
      python3 - <<'PY'
      import json
      import os
      import pathlib
      import urllib.parse

      url = (os.environ.get("LOBSTER_ARG_url") or "").strip()
      filename = (os.environ.get("LOBSTER_ARG_filename") or "").strip()
      base = (os.environ.get("LOBSTER_ARG_octoprintUrl") or "http://127.0.0.1:5000").strip().rstrip("/")
      auto_raw = str(os.environ.get("LOBSTER_ARG_autoStart") or "false").strip().lower()
      dry_raw = str(os.environ.get("LOBSTER_ARG_dryRun") or "true").strip().lower()

      auto_start = auto_raw in {"1", "true", "yes", "y", "on"}
      dry_run = dry_raw in {"1", "true", "yes", "y", "on"}

      if not url:
        print(json.dumps({"error": "url arg is required"}))
        raise SystemExit(2)

      parsed = urllib.parse.urlparse(url)
      if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        print(json.dumps({"error": "url must be an absolute http(s) URL"}))
        raise SystemExit(2)

      if not filename:
        filename = pathlib.Path(parsed.path).name or "job.gcode"
      filename = pathlib.Path(filename).name or "job.gcode"

      print(json.dumps({
        "url": url,
        "filename": filename,
        "octoprintUrl": base,
        "autoStart": auto_start,
        "dryRun": dry_run,
        "downloadPath": f"/tmp/{filename}",
      }))
      PY

  - id: transfer
    command: |-
      python3 - <<'PY'
      import json
      import os
      import subprocess
      import urllib.parse
      import urllib.request

      prep = json.loads('''$prep.stdout''')
      api_key = (os.environ.get("OCTOPRINT_API_KEY") or "").strip()

      if prep["dryRun"]:
        print(json.dumps({
          "status": "planned_only",
          "actions": [
            f"download {prep['url']} -> {prep['downloadPath']}",
            f"upload {prep['downloadPath']} to {prep['octoprintUrl']}/api/files/local",
            "select uploaded file (print=false)" if prep["autoStart"] else "leave uploaded file unselected",
          ],
        }))
        raise SystemExit(0)

      if not api_key:
        print(json.dumps({"error": "OCTOPRINT_API_KEY is required when dryRun=false"}))
        raise SystemExit(2)

      urllib.request.urlretrieve(prep["url"], prep["downloadPath"])

      upload_cmd = [
        "curl", "-sS",
        "-H", f"X-Api-Key: {api_key}",
        "-F", f"file=@{prep['downloadPath']}",
        f"{prep['octoprintUrl']}/api/files/local",
      ]
      upload = subprocess.check_output(upload_cmd, text=True)
      upload_json = json.loads(upload)

      result = {
        "status": "uploaded",
        "upload": upload_json,
      }

      if prep["autoStart"]:
        local_name = upload_json.get("files", {}).get("local", {}).get("name") or prep["filename"]
        enc = urllib.parse.quote(local_name)
        select_cmd = [
          "curl", "-sS",
          "-H", f"X-Api-Key: {api_key}",
          "-H", "Content-Type: application/json",
          "-d", '{"command":"select","print":false}',
          f"{prep['octoprintUrl']}/api/files/local/{enc}",
        ]
        subprocess.check_call(select_cmd)
        result["selection"] = {
          "selected": True,
          "print": False,
          "file": local_name,
        }

      print(json.dumps(result))
      PY
