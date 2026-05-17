name: generate-model
description: Build parametric CAD model source and optionally run OpenSCAD/CadQuery/Blender CLI to emit STL.
args:
  backend:
    default: "openscad"
    description: CAD backend (openscad, cadquery, or blender).
  modelType:
    default: "box"
    description: Parametric primitive type (box or cylinder).
  prompt:
    default: ""
    description: Optional natural-language prompt for deterministic prompt-to-model mapping.
  promptToModel:
    default: false
    description: If true, derive model type + dimensions deterministically from prompt.
  deterministicSalt:
    default: "cad-v1"
    description: Salt used for deterministic prompt-to-model hashing.
  widthMm:
    default: 20
    description: Width in mm (used by box).
  depthMm:
    default: 20
    description: Depth in mm (used by box).
  heightMm:
    default: 20
    description: Height in mm.
  diameterMm:
    default: 20
    description: Diameter in mm (used by cylinder).
  radialSegments:
    default: 96
    description: Facet count for cylindrical primitives on mesh backends (OpenSCAD/Blender).
  outputPath:
    default: "/tmp/generated-model.stl"
    description: STL output path.
  sourcePath:
    default: ""
    description: Optional explicit CAD source path (.scad/.py) for deterministic fixtures.
  openscadBin:
    default: "openscad"
    description: OpenSCAD executable path.
  cadqueryBin:
    default: "python3"
    description: CadQuery runner executable path.
  blenderBin:
    default: "blender"
    description: Blender executable path.
  dryRun:
    default: true
    description: If true, return planned CAD command and generated source only.
steps:
  - id: generate
    command: |-
      python3 - <<'PY'
      import hashlib
      import json
      import os
      import pathlib
      import re
      import shlex
      import subprocess
      import tempfile

      def as_float(raw, default):
        try:
          return float(str(raw).strip())
        except Exception:
          return float(default)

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
          return int(default)

      def model_signature(backend, model_type, dimensions, radial_segments):
        canonical = {
          "backend": str(backend),
          "modelType": str(model_type),
          "dimensions": {
            "widthMm": round(float(dimensions["widthMm"]), 6),
            "depthMm": round(float(dimensions["depthMm"]), 6),
            "heightMm": round(float(dimensions["heightMm"]), 6),
            "diameterMm": round(float(dimensions["diameterMm"]), 6),
          },
          "radialSegments": int(radial_segments),
        }
        encoded = json.dumps(canonical, sort_keys=True, separators=(",", ":")).encode("utf-8")
        return hashlib.sha256(encoded).hexdigest()

      def deterministic_prompt_map(prompt, salt):
        prompt_norm = (prompt or "").strip().lower()
        if not prompt_norm:
          return None

        digest = hashlib.sha256(f"{salt}:{prompt_norm}".encode("utf-8")).hexdigest()

        def pick(min_v, max_v, offset):
          span = max_v - min_v
          chunk = int(digest[offset:offset + 8], 16)
          return round(min_v + (chunk / 0xFFFFFFFF) * span, 3)

        def parse_dimension_mm(number_text, unit_text=None):
          unit = (unit_text or "mm").strip().lower()
          factor = {
            "mm": 1.0,
            "millimeter": 1.0,
            "millimeters": 1.0,
            "cm": 10.0,
            "centimeter": 10.0,
            "centimeters": 10.0,
            "in": 25.4,
            "inch": 25.4,
            "inches": 25.4,
            '"': 25.4,
          }.get(unit)
          if factor is None:
            factor = 1.0
          return float(number_text) * factor

        prompt_for_parsing = re.sub(r"\b(d|h|r|w)(\d+(?:\.\d+)?)\b", r"\1=\2", prompt_norm)
        prompt_for_parsing = re.sub(r"\b(dia|diam|diameter)(\d+(?:\.\d+)?)\b", r"\1=\2", prompt_for_parsing)
        prompt_for_parsing = re.sub(r"[⌀ø]\s*(\d+(?:\.\d+)?)", r"diameter=\1", prompt_for_parsing)

        tokens = set(re.findall(r"[a-z0-9]+", prompt_norm))

        def has_any(*candidates):
          return any(candidate in tokens for candidate in candidates)

        is_cylinder = has_any("cylinder", "round", "tube", "column", "rod", "disc", "disk")
        is_box_keyword = has_any("box", "case", "enclosure", "block", "rect", "rectangle", "cuboid")

        width = pick(12.0, 80.0, 0)
        depth = pick(12.0, 80.0, 8)
        height = pick(8.0, 120.0, 16)
        diameter = pick(8.0, 90.0, 24)

        explicit_hints = {}
        explicit_keys = set()
        triplet = re.search(
          r"(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?\s*(?:[x×]|by)\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?\s*(?:[x×]|by)\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?",
          prompt_for_parsing,
        )
        diameter_height_pair = re.search(
          r"(?:ø\s*|(?:dia(?:meter)?|d)\s*[:=]?\s*)?(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?\s*(?:[x×]|by)\s*(\d+(?:\.\d+)?)(?!\s*(?:[x×]|by)\s*\d)\s*(mm|cm|in|inch|inches|\")?",
          prompt_for_parsing,
        )

        inferred_cylinder_pair = bool(diameter_height_pair and not triplet and not is_box_keyword)
        model_type = "cylinder" if (is_cylinder or inferred_cylinder_pair) else "box"

        if triplet:
          triplet_units = [triplet.group(2), triplet.group(4), triplet.group(6)]
          triplet_unit_values = {u for u in triplet_units if u}
          if len(triplet_unit_values) == 1:
            shared_unit = next(iter(triplet_unit_values))
            triplet_units = [u or shared_unit for u in triplet_units]
          width = parse_dimension_mm(triplet.group(1), triplet_units[0])
          depth = parse_dimension_mm(triplet.group(3), triplet_units[1])
          height = parse_dimension_mm(triplet.group(5), triplet_units[2])
          explicit_hints.update({
            "widthMm": round(width, 3),
            "depthMm": round(depth, 3),
            "heightMm": round(height, 3),
          })
          explicit_keys.update({"widthMm", "depthMm", "heightMm"})

        if model_type == "cylinder" and diameter_height_pair:
          pair_units = [diameter_height_pair.group(2), diameter_height_pair.group(4)]
          pair_unit_values = {u for u in pair_units if u}
          if len(pair_unit_values) == 1:
            shared_unit = next(iter(pair_unit_values))
            pair_units = [u or shared_unit for u in pair_units]
          if "diameterMm" not in explicit_keys:
            diameter = parse_dimension_mm(diameter_height_pair.group(1), pair_units[0])
            explicit_hints["diameterMm"] = round(diameter, 3)
            explicit_keys.add("diameterMm")
          if "heightMm" not in explicit_keys:
            height = parse_dimension_mm(diameter_height_pair.group(3), pair_units[1])
            explicit_hints["heightMm"] = round(height, 3)
            explicit_keys.add("heightMm")

        width_hint = re.search(r"(?:\bw\b|width)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?", prompt_for_parsing)
        if width_hint:
          width = parse_dimension_mm(width_hint.group(1), width_hint.group(2))
          explicit_hints["widthMm"] = round(width, 3)
          explicit_keys.add("widthMm")

        depth_hint = re.search(r"(?:depth|length|len)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?", prompt_for_parsing)
        if depth_hint:
          depth = parse_dimension_mm(depth_hint.group(1), depth_hint.group(2))
          explicit_hints["depthMm"] = round(depth, 3)
          explicit_keys.add("depthMm")

        d_hint = re.search(r"\bd\b\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?", prompt_for_parsing)
        if d_hint:
          d_value = parse_dimension_mm(d_hint.group(1), d_hint.group(2))
          if model_type == "cylinder":
            diameter = d_value
            explicit_hints["diameterMm"] = round(diameter, 3)
            explicit_keys.add("diameterMm")
          else:
            depth = d_value
            explicit_hints["depthMm"] = round(depth, 3)
            explicit_keys.add("depthMm")

        diameter_hint = re.search(
          r"(?:(?:diam(?:eter)?|dia|ø|⌀)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?|(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?\s*(?:diam(?:eter)?|dia|ø|⌀)\b(?!\s*[:=]))",
          prompt_for_parsing,
        )
        if diameter_hint:
          diameter_value = diameter_hint.group(1) or diameter_hint.group(3)
          diameter_unit = diameter_hint.group(2) or diameter_hint.group(4)
          diameter = parse_dimension_mm(diameter_value, diameter_unit)
          explicit_hints["diameterMm"] = round(diameter, 3)
          explicit_keys.add("diameterMm")

        radius_hint = re.search(
          r"(?:(?:\br\b|radius)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?|(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?\s*radius\b(?!\s*[:=]))",
          prompt_for_parsing,
        )
        if radius_hint and "diameterMm" not in explicit_keys:
          radius_value = radius_hint.group(1) or radius_hint.group(3)
          radius_unit = radius_hint.group(2) or radius_hint.group(4)
          radius = parse_dimension_mm(radius_value, radius_unit)
          diameter = radius * 2.0
          explicit_hints["diameterMm"] = round(diameter, 3)
          explicit_hints["radiusMm"] = round(radius, 3)
          explicit_keys.add("diameterMm")

        height_hint = re.search(
          r"(?:(?:\bh\b|height)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?|(\d+(?:\.\d+)?)\s*(mm|cm|in|inch|inches|\")?\s*height\b(?!\s*[:=]))",
          prompt_for_parsing,
        )
        if height_hint:
          height_value = height_hint.group(1) or height_hint.group(3)
          height_unit = height_hint.group(2) or height_hint.group(4)
          height = parse_dimension_mm(height_value, height_unit)
          explicit_hints["heightMm"] = round(height, 3)
          explicit_keys.add("heightMm")

        if has_any("tiny", "small", "mini"):
          if "widthMm" not in explicit_keys:
            width *= 0.6
          if "depthMm" not in explicit_keys:
            depth *= 0.6
          if "heightMm" not in explicit_keys:
            height *= 0.6
          if "diameterMm" not in explicit_keys:
            diameter *= 0.6
        if has_any("large", "big", "chunky"):
          if "widthMm" not in explicit_keys:
            width *= 1.4
          if "depthMm" not in explicit_keys:
            depth *= 1.4
          if "heightMm" not in explicit_keys:
            height *= 1.4
          if "diameterMm" not in explicit_keys:
            diameter *= 1.4
        if "tall" in tokens and "heightMm" not in explicit_keys:
          height *= 1.35
        if "wide" in tokens:
          if "widthMm" not in explicit_keys:
            width *= 1.3
          if "depthMm" not in explicit_keys:
            depth *= 1.3

        return {
          "modelType": model_type,
          "widthMm": round(width, 3),
          "depthMm": round(depth, 3),
          "heightMm": round(height, 3),
          "diameterMm": round(diameter, 3),
          "hash": digest,
          "tokens": sorted(tokens),
          "mappingVersion": "v10",
          "explicitDimensions": explicit_hints,
        }

      backend = (os.environ.get("LOBSTER_ARG_backend") or "openscad").strip().lower()
      model_type = (os.environ.get("LOBSTER_ARG_modelType") or "box").strip().lower()
      prompt = (os.environ.get("LOBSTER_ARG_prompt") or "").strip()
      prompt_to_model = as_bool(os.environ.get("LOBSTER_ARG_promptToModel"), False)
      deterministic_salt = (os.environ.get("LOBSTER_ARG_deterministicSalt") or "cad-v1").strip()
      width = as_float(os.environ.get("LOBSTER_ARG_widthMm"), 20)
      depth = as_float(os.environ.get("LOBSTER_ARG_depthMm"), 20)
      height = as_float(os.environ.get("LOBSTER_ARG_heightMm"), 20)
      diameter = as_float(os.environ.get("LOBSTER_ARG_diameterMm"), 20)
      radial_segments = as_int(os.environ.get("LOBSTER_ARG_radialSegments"), 96)
      output_path = (os.environ.get("LOBSTER_ARG_outputPath") or "/tmp/generated-model.stl").strip()
      source_path_arg = (os.environ.get("LOBSTER_ARG_sourcePath") or "").strip()
      openscad_bin = (os.environ.get("LOBSTER_ARG_openscadBin") or "openscad").strip()
      cadquery_bin = (os.environ.get("LOBSTER_ARG_cadqueryBin") or "python3").strip()
      blender_bin = (os.environ.get("LOBSTER_ARG_blenderBin") or "blender").strip()
      dry_run = as_bool(os.environ.get("LOBSTER_ARG_dryRun"), True)

      if backend not in {"openscad", "cadquery", "blender"}:
        print(json.dumps({
          "error": "unsupported_backend",
          "detail": f"backend must be one of ['openscad','cadquery','blender'], got {backend!r}",
        }))
        raise SystemExit(2)

      prompt_mapping = None
      if prompt_to_model:
        prompt_mapping = deterministic_prompt_map(prompt, deterministic_salt)
        if not prompt_mapping:
          print(json.dumps({
            "error": "prompt_required",
            "detail": "promptToModel=true requires a non-empty prompt",
          }))
          raise SystemExit(2)
        model_type = prompt_mapping["modelType"]
        width = prompt_mapping["widthMm"]
        depth = prompt_mapping["depthMm"]
        height = prompt_mapping["heightMm"]
        diameter = prompt_mapping["diameterMm"]

      if model_type not in {"box", "cylinder"}:
        print(json.dumps({
          "error": "unsupported_model_type",
          "detail": f"modelType must be one of ['box','cylinder'], got {model_type!r}",
        }))
        raise SystemExit(2)

      dimensions = {
        "widthMm": width,
        "depthMm": depth,
        "heightMm": height,
        "diameterMm": diameter,
      }
      non_positive = [k for k, v in dimensions.items() if v <= 0]
      if non_positive:
        print(json.dumps({
          "error": "invalid_dimensions",
          "detail": f"dimensions must be > 0, invalid keys: {', '.join(non_positive)}",
          "dimensions": dimensions,
        }))
        raise SystemExit(2)

      if radial_segments < 3:
        print(json.dumps({
          "error": "invalid_radial_segments",
          "detail": f"radialSegments must be >= 3, got {radial_segments}",
          "radialSegments": radial_segments,
        }))
        raise SystemExit(2)

      source_ext = ".txt"
      source = ""
      output_path_resolved = str(pathlib.Path(output_path).expanduser())
      cmd = []
      source_hash = ""

      if backend == "openscad":
        source_ext = ".scad"
        if model_type == "box":
          source = (
            f"$fn = 64;\n"
            f"cube([{width:.4f}, {depth:.4f}, {height:.4f}], center=false);\n"
          )
        else:
          source = (
            f"$fn = {radial_segments};\n"
            f"cylinder(h={height:.4f}, d={diameter:.4f}, center=false);\n"
          )
      elif backend == "cadquery":
        source_ext = ".py"
        if model_type == "box":
          shape_expr = f"cq.Workplane('XY').box({width:.4f}, {depth:.4f}, {height:.4f}, centered=(False, False, False))"
        else:
          shape_expr = f"cq.Workplane('XY').circle({diameter/2:.4f}).extrude({height:.4f})"
        source = (
          "import cadquery as cq\n"
          "from cadquery import exporters\n\n"
          "def build():\n"
          f"    return {shape_expr}\n\n"
          "if __name__ == '__main__':\n"
          "    import sys\n"
          "    out = sys.argv[1]\n"
          "    result = build()\n"
          "    exporters.export(result, out)\n"
        )
      else:
        source_ext = ".py"
        if model_type == "box":
          mesh_stmt = (
            f"bpy.ops.mesh.primitive_cube_add(size=1, location=({width/2:.4f}, {depth/2:.4f}, {height/2:.4f}))\n"
            "obj = bpy.context.active_object\n"
            f"obj.scale = ({width/2:.4f}, {depth/2:.4f}, {height/2:.4f})\n"
          )
        else:
          mesh_stmt = (
            f"bpy.ops.mesh.primitive_cylinder_add(vertices={radial_segments}, radius={diameter/2:.4f}, depth={height:.4f}, location=(0, 0, {height/2:.4f}))\n"
            "obj = bpy.context.active_object\n"
          )
        source = (
          "import bpy\n"
          "import sys\n\n"
          "argv = sys.argv\n"
          "argv = argv[argv.index('--') + 1:]\n"
          "out = argv[0]\n"
          "bpy.ops.object.select_all(action='SELECT')\n"
          "bpy.ops.object.delete(use_global=False)\n"
          f"{mesh_stmt}"
          "bpy.ops.object.select_all(action='DESELECT')\n"
          "obj.select_set(True)\n"
          "bpy.context.view_layer.objects.active = obj\n"
          "bpy.ops.export_mesh.stl(filepath=out, use_selection=True)\n"
        )

      signature = model_signature(backend, model_type, dimensions, radial_segments)
      source_hash = hashlib.sha256(source.encode("utf-8")).hexdigest()
      payload = {
        "status": "planned_only" if dry_run else "generated",
        "dryRun": dry_run,
        "backend": backend,
        "modelType": model_type,
        "dimensions": dimensions,
        "radialSegments": radial_segments,
        "modelSignature": signature,
        "sourceSha256": source_hash,
        "outputPath": output_path_resolved,
        "source": source,
      }
      if prompt_mapping is not None:
        payload["prompt"] = prompt
        payload["deterministicSalt"] = deterministic_salt
        payload["promptMapping"] = prompt_mapping

      if source_path_arg:
        source_path = str(pathlib.Path(source_path_arg).expanduser())
        source_suffix = pathlib.Path(source_path).suffix.lower()
        expected_suffixes = {source_ext}
        if source_suffix not in expected_suffixes:
          print(json.dumps({
            "error": "invalid_source_path_extension",
            "detail": f"sourcePath for backend '{backend}' must end with {sorted(expected_suffixes)}, got {source_suffix or '<none>'}",
            "backend": backend,
            "sourcePath": source_path,
          }))
          raise SystemExit(2)
        source_file = pathlib.Path(source_path)
        if source_file.parent:
          source_file.parent.mkdir(parents=True, exist_ok=True)
        source_file.write_text(source, encoding="utf-8")
      else:
        with tempfile.NamedTemporaryFile("w", suffix=source_ext, delete=False, encoding="utf-8") as tmp:
          tmp.write(source)
          source_path = tmp.name

      payload["sourcePath"] = source_path
      if backend == "openscad":
        cmd = [openscad_bin, "-o", output_path_resolved, source_path]
      elif backend == "cadquery":
        cmd = [cadquery_bin, source_path, output_path_resolved]
      else:
        cmd = [blender_bin, "--background", "--factory-startup", "--python", source_path, "--", output_path_resolved]
      payload["generateCommand"] = " ".join(shlex.quote(part) for part in cmd)

      if dry_run:
        print(json.dumps(payload))
        raise SystemExit(0)

      completed = subprocess.run(cmd, text=True, capture_output=True)
      payload["exitCode"] = completed.returncode
      payload["stdout"] = completed.stdout[-4000:]
      payload["stderr"] = completed.stderr[-4000:]
      if completed.returncode != 0:
        payload["status"] = "generation_failed"
        print(json.dumps(payload))
        raise SystemExit(completed.returncode)

      print(json.dumps(payload))
      PY
