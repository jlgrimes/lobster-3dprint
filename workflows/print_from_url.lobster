name: print-from-url
description: Preferred Moonraker/Klipper flow. Download gcode and upload to Moonraker gcodes (manual start by default).
args:
  url:
    default: ""
    description: Direct URL to gcode file.
  filename:
    default: ""
    description: Optional override for uploaded filename.
  moonrakerUrl:
    default: "http://127.0.0.1:7125"
    description: Moonraker base URL.
  startPrint:
    default: false
    description: If true (and dryRun=false), start printing immediately after upload.
  dryRun:
    default: true
    description: If true, only output planned actions.
steps:
  - id: transfer
    command: |-
      python3 - <<'PY'
      import json
      import os
      import pathlib
      import subprocess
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

      def sanitize_filename(name, fallback="job.gcode"):
        base = pathlib.Path(name or "").name
        if not base:
          base = fallback
        if not base.lower().endswith(".gcode"):
          base = f"{base}.gcode"
        cleaned = "".join(ch if ch.isalnum() or ch in "._-" else "-" for ch in base).strip(".-")
        if not cleaned:
          cleaned = fallback
        if not cleaned.lower().endswith(".gcode"):
          cleaned = f"{cleaned}.gcode"
        return cleaned

      url = (os.environ.get("LOBSTER_ARG_url") or "").strip()
      filename = (os.environ.get("LOBSTER_ARG_filename") or "").strip()
      moonraker_url = (os.environ.get("LOBSTER_ARG_moonrakerUrl") or "http://127.0.0.1:7125").strip().rstrip("/")
      start_print = as_bool(os.environ.get("LOBSTER_ARG_startPrint"), False)
      dry_run = as_bool(os.environ.get("LOBSTER_ARG_dryRun"), True)

      if not url:
        print(json.dumps({"error": "url arg is required"}))
        raise SystemExit(2)

      parsed = urllib.parse.urlparse(url)
      if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        print(json.dumps({"error": "url must be an absolute http(s) URL"}))
        raise SystemExit(2)

      if not filename:
        filename = pathlib.Path(parsed.path).name or "job.gcode"
      filename = sanitize_filename(filename)
      download_path = f"/tmp/{filename}"

      if dry_run:
        print(json.dumps({
          "status": "planned_only",
          "moonraker": moonraker_url,
          "url": url,
          "filename": filename,
          "startPrint": start_print,
          "actions": [
            f"download {url} -> {download_path}",
            f"upload {download_path} -> {moonraker_url}/server/files/upload (root=gcodes)",
            "start print via SDCARD_PRINT_FILE" if start_print else "leave uploaded file queued for manual start",
          ],
        }))
        raise SystemExit(0)

      urllib.request.urlretrieve(url, download_path)

      upload_cmd = [
        "curl", "-sS",
        "-w", "HTTP_STATUS:%{http_code}",
        "-F", f"file=@{download_path};filename={filename}",
        "-F", "root=gcodes",
        f"{moonraker_url}/server/files/upload",
      ]
      upload_raw = subprocess.check_output(upload_cmd, text=True)
      if "HTTP_STATUS:" not in upload_raw:
        print(json.dumps({"error": "moonraker_upload_unexpected_response", "raw": upload_raw[-1000:]}))
        raise SystemExit(6)

      upload_body, status_part = upload_raw.rsplit("HTTP_STATUS:", 1)
      http_code = int((status_part or "0").strip() or "0")
      if http_code not in {200, 201}:
        print(json.dumps({
          "error": "moonraker_upload_failed",
          "httpCode": http_code,
          "body": upload_body[-2000:],
        }))
        raise SystemExit(6)

      try:
        upload_json = json.loads(upload_body)
      except Exception:
        upload_json = {"raw": upload_body}

      started = False
      if start_print:
        script = urllib.parse.quote(f"SDCARD_PRINT_FILE FILENAME={filename}", safe="")
        start_resp = urllib.request.urlopen(f"{moonraker_url}/printer/gcode/script?script={script}", data=b"", timeout=10).read().decode("utf-8")
        started = True
      else:
        start_resp = None

      print(json.dumps({
        "status": "print_started" if started else "uploaded_manual_start",
        "moonraker": moonraker_url,
        "filename": filename,
        "startPrint": started,
        "upload": upload_json,
        "startResponse": start_resp,
      }))
      PY
