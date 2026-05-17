# Lobster 3D Print Workflows

Reusable [Lobster](https://github.com/) workflows for local, safe 3D-print automation with CuraEngine + Klipper/Moonraker. OctoPrint workflows are kept as a deprecated fallback.

Dry-run is the default on every workflow that can move a printer. Nothing prints unless you explicitly pass `dryRun=false` and `startPrint=true`.

---

## Requirements

You'll need these installed and reachable from wherever you run the Lobster CLI (typically your workstation, but it can also run on the Pi).

| Component | Why | Notes |
|---|---|---|
| **Node.js** (16+) | Runs the Lobster CLI | `node ./bin/lobster.js` is the entrypoint these workflows expect. |
| **Lobster CLI** | Workflow runner | Clone/install separately. These files go into its `workflows/` dir, or point `LOBSTER_BIN` at it. |
| **Python 3** (3.9+) | Each `.lobster` step shells into a heredoc Python block | Standard library only — no `pip install` needed. |
| **CuraEngine** | Slicer | Install via your package manager (`brew install cura-engine`, `apt install cura-engine`) or grab the binary from Ultimaker. Must be on `PATH` or set `curaEngineBin`. |
| **Cura resources** (machine definitions) | CuraEngine needs `definitions/` and `extruders/` from the Cura repo to slice for a specific printer | Installed via `scripts/install_cura_resources.sh` (see Setup). |
| **Moonraker** (Klipper) | Target for upload/start when `dryRun=false` | Must be reachable at `moonrakerUrl` (default `http://127.0.0.1:7125`). |
| **A Cura profile `.cfg`** | Per-printer slicing settings | You provide this — see Setup step 3. |

**Optional:**

- **OctoPrint + API key** — only if you want to use the deprecated `*_octoprint` workflows.
- **Home Assistant** — only if you want `printerPowerMode=homeassistant` to gate prints on a smart switch.

---

## Setup

### 1. Drop these workflows into your Lobster repo

```bash
cp -R workflows/* /path/to/lobster/workflows/
```

Or skip the copy and point Lobster at this repo directly by setting `LOBSTER_BIN=/path/to/lobster/bin/lobster.js`.

### 2. Install Cura machine definitions

```bash
./scripts/install_cura_resources.sh
```

This sparse-clones `Ultimaker/Cura` (tag `4.13.1` by default; override with `CURA_TAG=<tag>`) into `workflows/cura-resources/`. That directory is gitignored.

Then either pass `curaEngineSearchPath=...` per run, or export it:

```bash
export CURA_ENGINE_SEARCH_PATH="$PWD/workflows/cura-resources"
```

### 3. Add at least one Cura profile

Put your printer's Cura profile `.cfg` file somewhere on disk, e.g.:

```bash
mkdir -p workflows/profiles/my_printer
cp ~/path/to/my_profile.cfg workflows/profiles/my_printer/
```

You'll reference it by name + search dir at runtime:

```
--args-json '{"profile":"my_profile","profileSearchDir":"workflows/profiles/my_printer"}'
```

Or export `CURA_PROFILE_SEARCH_DIR` to skip passing it each time.

### 4. (If using Moonraker) confirm it's reachable

```bash
curl -s http://<pi-host>:7125/printer/info | head
```

If Moonraker lives somewhere other than `127.0.0.1:7125`, pass `moonrakerUrl=http://<host>:7125` per run.

### 5. (Optional) wire up Home Assistant power gating

If your printer is on a smart switch and you want workflows to refuse to start when it's off:

```bash
export HOME_ASSISTANT_TOKEN="<long-lived-access-token>"
```

Then pass `printerPowerMode=homeassistant` and `homeAssistantEntityId=switch.printer_power` at run time. **Never commit the token.**

### 6. (Optional, deprecated) OctoPrint

If you must use the OctoPrint fallback workflows:

```bash
export OCTOPRINT_API_KEY="<your-key>"
```

---

## Verify the install

Smoke-test every workflow in dry-run mode — no slicing, no uploading, no printing:

```bash
./scripts/validate_dryrun.py
```

Run the helper-level unit tests:

```bash
python3 -m unittest discover -s tests -v
```

---

## Workflows

| File | Purpose |
|---|---|
| `workflows/find_model.lobster` | Search a JSON model catalog (local file or URL). |
| `workflows/generate_model.lobster` | Build a parametric OpenSCAD/CadQuery/Blender model from a prompt + dimensions. Deterministic `modelSignature` + `sourceSha256`. |
| `workflows/slice_and_print.lobster` | Resolve Cura profile + run CuraEngine. |
| `workflows/print_from_url.lobster` | **Preferred.** Download G-code and upload to Moonraker `gcodes`; optional immediate start. |
| `workflows/print_request.lobster` | **Preferred end-to-end.** model -> slice -> upload to Moonraker -> optional start gate. |
| `workflows/print_from_url_octoprint.lobster` | Deprecated OctoPrint fallback. |
| `workflows/print_request_octoprint.lobster` | Deprecated OctoPrint fallback. |

---

## Usage examples

### Plan a parametric model (dry-run)

```bash
node ./bin/lobster.js run --file workflows/generate_model.lobster --args-json '{
  "modelType":"box",
  "widthMm":30,
  "depthMm":20,
  "heightMm":10,
  "outputPath":"/tmp/demo-box.stl",
  "dryRun": true
}'
```

### Plan a full request (find + slice + upload), no side effects

```bash
node ./bin/lobster.js run --file workflows/print_request.lobster --args-json '{
  "query":"3dbenchy",
  "profile":"my_profile_name",
  "profileSearchDir":"/path/to/profiles",
  "dryRun": true
}'
```

### Slice and upload to Moonraker (no start)

```bash
node ./bin/lobster.js run --file workflows/print_request.lobster --args-json '{
  "modelUrl":"https://example.com/model.stl",
  "profile":"my_profile_name",
  "profileSearchDir":"/path/to/profiles",
  "dryRun": false,
  "startPrint": false
}'
```

### Slice, upload, and start the print

```bash
node ./bin/lobster.js run --file workflows/print_request.lobster --args-json '{
  "modelUrl":"https://example.com/model.stl",
  "profile":"my_profile_name",
  "profileSearchDir":"/path/to/profiles",
  "dryRun": false,
  "startPrint": true
}'
```

---

## Safety defaults

- `dryRun=true` on every key flow until explicitly disabled.
- `print_from_url` and `print_request` only upload — they will not start a print unless `startPrint=true` (legacy alias `confirmStart=true`).
- `print_request` fails fast with structured JSON errors on: missing `profile`, non-http(s) `modelUrl`, model download failure, nested workflow failure.

## Environment variables

| Var | Used when | Purpose |
|---|---|---|
| `LOBSTER_BIN` | always (optional) | Absolute path to `bin/lobster.js`. Auto-discovered if unset. |
| `CURA_ENGINE_SEARCH_PATH` | slicing | Where CuraEngine looks for machine definitions/extruders. |
| `CURA_PROFILE_SEARCH_DIR` | slicing | Default profile search directory. |
| `OCTOPRINT_API_KEY` | OctoPrint fallback only | Required when those workflows run with `dryRun=false`. |
| `HOME_ASSISTANT_TOKEN` | `printerPowerMode=homeassistant` | Long-lived access token. |
| `HOME_ASSISTANT_URL` | `printerPowerMode=homeassistant` | Override the HA base URL (default `http://127.0.0.1:8123`). |

## Notes

- Keep secrets out of the repo. All tokens/keys are read from env vars only.
- The included `.gitignore` already excludes `workflows/profiles/`, `workflows/cura-resources/`, and Python caches.
- Default URLs are loopback (`127.0.0.1`) — override per run if Moonraker/OctoPrint/HA aren't on the same host.
