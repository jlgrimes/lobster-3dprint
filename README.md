# Lobster 3D Print Workflows

Reusable Lobster workflows for local, safe 3D-print automation with CuraEngine + Klipper/Moonraker (OctoPrint legacy kept for fallback only).

## Included workflows

- `workflows/find_model.lobster`
  - Search a JSON model catalog (local file or URL).
- `workflows/generate_model.lobster`
  - Build a parametric OpenSCAD/CadQuery/Blender model command/source (dry-run by default), emit deterministic `modelSignature` + `sourceSha256`, support deterministic prompt-to-model mapping (including explicit dimension hints like `42x17x9`, `42mm x 17mm x 9mm`, `42mm by 17mm by 9mm`, `4x2x1in`, `width=40 depth=15 h=8`, box shorthand `w=40 d=15 h=8`, cylinder shorthand `30x12mm`, `3cm x 1.2cm`, `3cm by 1.2cm`, `d=30 h=12cm`, compact forms like `d30 h12` / `r4 h10`, or `radius=4`), expose `radialSegments` for deterministic cylinder tessellation control across OpenSCAD/Blender, keep explicit dimensions unscaled by adjective tokens (`small`, `tall`, etc.), and optionally write source to an explicit `sourcePath` (extension must match backend) before STL generation.
- `workflows/slice_and_print.lobster`
  - Resolve Cura profile settings and run (or dry-run) slicing.
- `workflows/print_from_url.lobster`
  - **Preferred**: download G-code from URL and upload to Moonraker (`gcodes`), with optional immediate start.
- `workflows/print_request.lobster`
  - **Preferred** end-to-end wrapper: model source -> slice -> upload to Moonraker -> optional start gate.
- `workflows/print_from_url_octoprint.lobster`
  - **Deprecated** OctoPrint-only fallback.
- `workflows/print_request_octoprint.lobster`
  - **Deprecated** OctoPrint-only fallback.

## Safety defaults

- Dry-run is the default on key flows.
- `print_from_url` uploads only unless `startPrint=true`.
- `print_request` uploads only unless `startPrint=true` (or legacy alias `confirmStart=true`).

## Requirements

- Node + Lobster CLI (`node ./bin/lobster.js` in your lobster repo)
- Python 3
- CuraEngine
- Moonraker (Klipper) for preferred `dryRun=false` upload/start
- Optional OctoPrint API key only if using deprecated `*_octoprint` workflows

## Setup

1. Copy these files into your `lobster/workflows/` directory.
2. Install Cura resources (machine definitions):

```bash
./scripts/install_cura_resources.sh
```

3. Put your Cura profile `.cfg` files somewhere local (for example `workflows/profiles/<name>/`).

## Example usage

### Plan parametric model generation only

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

### Plan only (model lookup + slicing + Moonraker upload plan)

```bash
node ./bin/lobster.js run --file workflows/print_request.lobster --args-json '{
  "query":"3dbenchy",
  "profile":"my_profile_name",
  "profileSearchDir":"/path/to/profiles",
  "dryRun": true
}'
```

### Slice + upload (no start)

```bash
node ./bin/lobster.js run --file workflows/print_request.lobster --args-json '{
  "modelUrl":"https://example.com/model.stl",
  "profile":"my_profile_name",
  "profileSearchDir":"/path/to/profiles",
  "dryRun": false,
  "startPrint": false
}'
```

### Start print

```bash
node ./bin/lobster.js run --file workflows/print_request.lobster --args-json '{
  "modelUrl":"https://example.com/model.stl",
  "profile":"my_profile_name",
  "profileSearchDir":"/path/to/profiles",
  "dryRun": false,
  "startPrint": true
}'
```

## Notes

- Keep secrets out of repo (no tokens/API keys, no local auth files).
- `CURA_ENGINE_SEARCH_PATH` and `CURA_PROFILE_SEARCH_DIR` env vars are supported.
- `slice_and_print` requires both `modelPath` and `profile`; it fails fast with structured errors when either is missing.
- `print_request` auto-discovers `bin/lobster.js` and falls back to `lobster` on PATH; if needed, set `LOBSTER_BIN=/absolute/path/to/bin/lobster.js`.
- `print_request` now fails fast with structured errors for missing `profile`, invalid non-http(s) `modelUrl`, model download failures, and nested workflow failures (`find_model` / `slice_and_print`).
- Run `./scripts/validate_dryrun.py` to smoke-test `find_model`, `generate_model`, `slice_and_print`, `print_from_url`, and `print_request` without triggering any real print job (includes parametric OpenSCAD command reproducibility checks, Cura profile/definition resolution, malformed override error-path validation, and multi-directory search-path parsing checks).
- Run `python3 -m unittest discover -s tests -v` for helper-level parser/merge/normalization coverage (`workflows/scripts/cura_profile_to_cli.py`).
