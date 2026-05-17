#!/usr/bin/env python3
import argparse
import json
import os
import sys
from pathlib import Path


def split_dirs(raw: str) -> list[str]:
    if not raw:
        return []
    normalized = raw.replace(",", os.pathsep).replace(";", os.pathsep)
    return [p.strip() for p in normalized.split(os.pathsep) if p.strip()]


def expand_path(raw: str) -> Path:
    return Path(os.path.expandvars(raw)).expanduser()


def parse_ini(path: Path) -> tuple[dict[str, dict[str, str]], dict[str, str]]:
    sections: dict[str, dict[str, str]] = {}
    fallback: dict[str, str] = {}

    if not path.exists() or not path.is_file():
        raise FileNotFoundError(f"Profile not found: {path}")

    current_section: str | None = None
    saw_section = False

    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue

        if line.startswith("[") and line.endswith("]"):
            saw_section = True
            current_section = line[1:-1].strip().lower()
            sections.setdefault(current_section, {})
            continue

        if "=" not in line:
            continue

        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not key:
            continue

        if current_section:
            sections.setdefault(current_section, {})[key] = value
        elif not saw_section:
            # Backwards compatibility with section-less cfg files.
            fallback[key] = value

    return sections, fallback


def normalize_cfg_value(value: str) -> str:
    low = value.strip().lower()
    if low == "true":
        return "true"
    if low == "false":
        return "false"
    return value


def extract_settings(sections: dict[str, dict[str, str]], fallback: dict[str, str]) -> dict[str, str]:
    out: dict[str, str] = {}
    for sec in ("values", "settings"):
        for key, value in sections.get(sec, {}).items():
            out[str(key)] = normalize_cfg_value(str(value))

    if out:
        return out

    for key, value in fallback.items():
        if str(key).strip().lower() == "definition":
            continue
        out[str(key)] = normalize_cfg_value(str(value))
    return out


def extract_meta(sections: dict[str, dict[str, str]], fallback: dict[str, str]) -> dict[str, str]:
    general = sections.get("general", {})
    metadata = sections.get("metadata", {})
    fallback_definition = ""
    for key, value in fallback.items():
        if str(key).strip().lower() == "definition":
            fallback_definition = str(value).strip()
            break

    return {
        "definition": str(general.get("definition", "")).strip() or fallback_definition,
        "name": str(general.get("name", "")).strip(),
        "type": str(metadata.get("type", "")).strip(),
        "quality_type": str(metadata.get("quality_type", "")).strip(),
        "intent_category": str(metadata.get("intent_category", "")).strip(),
        "position": str(metadata.get("position", "")).strip(),
    }


def profile_name_candidates(profile: str) -> list[str]:
    raw = profile.strip()
    if not raw:
        return []

    candidates = [raw]
    suffixes = [".cfg", ".inst.cfg"]
    for suffix in suffixes:
        if not raw.endswith(suffix):
            candidates.append(f"{raw}{suffix}")

    seen: set[str] = set()
    ordered: list[str] = []
    for item in candidates:
        if item not in seen:
            seen.add(item)
            ordered.append(item)
    return ordered


def dedupe_paths(paths: list[Path]) -> list[Path]:
    out: list[Path] = []
    seen: set[str] = set()
    for p in paths:
        norm = str(expand_path(str(p)))
        if norm in seen:
            continue
        seen.add(norm)
        out.append(Path(norm))
    return out


def sorted_recursive_matches(root: Path, filename: str) -> list[Path]:
    """Return deterministic recursive filename matches under root."""
    matches = [match for match in root.rglob(filename) if match.is_file()]
    return sorted(matches, key=lambda p: str(p))


def discover_default_engine_roots() -> list[Path]:
    roots: list[Path] = [Path("/usr/share/cura/resources")]

    user_cura = Path.home() / ".local" / "share" / "cura"
    roots.append(user_cura / "resources")

    if user_cura.exists() and user_cura.is_dir():
        for entry in sorted(user_cura.iterdir()):
            if not entry.is_dir():
                continue
            roots.append(entry)
            roots.append(entry / "resources")

    return dedupe_paths(roots)


def resolve_profile_path(profile: str, search_dirs: list[Path]) -> Path:
    candidate = expand_path(profile)
    if candidate.exists():
        if candidate.is_file():
            return candidate
        raise FileNotFoundError(f"Profile path is not a file: {candidate}")

    names = profile_name_candidates(profile)
    for root in search_dirs:
        if not root.exists() or not root.is_dir():
            continue
        for name in names:
            direct = root / name
            if direct.exists() and direct.is_file():
                return direct
        for name in names:
            matches = sorted_recursive_matches(root, name)
            if matches:
                return matches[0]

    raise FileNotFoundError(
        f"Unable to locate Cura profile '{profile}'. Checked: "
        + ", ".join(str(p) for p in search_dirs)
    )


def resolve_definition_path(definition_id: str | None, search_roots: list[Path]) -> Path | None:
    if not definition_id:
        return None

    raw = definition_id.strip()
    if not raw:
        return None

    explicit = expand_path(raw)
    if explicit.exists() and explicit.is_file():
        return explicit

    name = raw if raw.endswith(".def.json") else f"{raw}.def.json"

    for root in search_roots:
        if not root.exists():
            continue

        if root.is_file() and root.name == name:
            return root

        if root.is_dir():
            direct = root / name
            if direct.exists() and direct.is_file():
                return direct

            defs = root / "definitions" / name
            if defs.exists() and defs.is_file():
                return defs

            matches = sorted_recursive_matches(root, name)
            if matches:
                return matches[0]

    return None


def merge_companion_extruder_profiles(base_path: Path, base_meta: dict[str, str], settings: dict[str, str]) -> list[str]:
    merged_files: list[str] = []
    root = base_path.parent
    if not root.exists() or not root.is_dir():
        return merged_files

    base_name = base_meta.get("name", "")
    base_def = base_meta.get("definition", "")
    base_quality = base_meta.get("quality_type", "")

    for cand in sorted(root.iterdir()):
        if not cand.is_file() or cand == base_path:
            continue

        try:
            cand_sections, cand_fallback = parse_ini(cand)
            cand_meta = extract_meta(cand_sections, cand_fallback)
            cand_settings = extract_settings(cand_sections, cand_fallback)
        except Exception:
            continue

        if not cand_settings:
            continue

        # Heuristic: merge sibling extruder quality profile that matches the same quality name + machine definition.
        if base_name and cand_meta.get("name") != base_name:
            continue
        if base_def and cand_meta.get("definition") not in {"", base_def}:
            continue
        if base_quality and cand_meta.get("quality_type") not in {"", base_quality}:
            continue

        is_extruder_profile = bool(cand_meta.get("position")) or "extruder" in cand.name.lower()
        if not is_extruder_profile:
            continue

        for key, value in cand_settings.items():
            settings[key] = value
        merged_files.append(str(cand))

    return merged_files


def build_cli_args(settings: dict[str, str]) -> list[str]:
    args: list[str] = []
    for key in sorted(settings.keys()):
        args.extend(["-s", f"{key}={settings[key]}"])
    return args


def normalize_override_value(value: object) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "null"
    return str(value)


def main() -> int:
    parser = argparse.ArgumentParser(description="Convert Cura profile cfg settings into CuraEngine CLI -s args")
    parser.add_argument("--profile", required=True, help="Path or name of Cura profile (.cfg)")
    parser.add_argument(
        "--search-dir",
        action="append",
        default=[],
        help="Additional directory to search when --profile is a name",
    )
    parser.add_argument(
        "--override-json",
        default="{}",
        help="JSON object with key/value settings to merge on top",
    )
    args = parser.parse_args()

    search_dirs = [expand_path(p) for p in args.search_dir if p and str(p).strip()]

    env_search_dirs = [expand_path(p) for p in split_dirs(os.environ.get("CURA_PROFILE_SEARCH_DIR", ""))]
    search_dirs.extend(env_search_dirs)

    default_profile_search = [
        Path.home() / ".config" / "cura",
        Path.home() / ".local" / "share" / "cura",
    ]
    search_dirs.extend(default_profile_search)
    search_dirs = dedupe_paths(search_dirs)

    try:
        profile_path = resolve_profile_path(args.profile, search_dirs)
        sections, fallback = parse_ini(profile_path)
        settings = extract_settings(sections, fallback)
        meta = extract_meta(sections, fallback)
    except (FileNotFoundError, OSError) as exc:
        print(json.dumps({"error": str(exc)}))
        return 2

    merged_profiles = merge_companion_extruder_profiles(profile_path, meta, settings)

    try:
        overrides = json.loads(args.override_json)
    except json.JSONDecodeError as exc:
        print(json.dumps({"error": f"Invalid --override-json: {exc}"}))
        return 2

    if overrides:
        if not isinstance(overrides, dict):
            print(json.dumps({"error": "--override-json must decode to an object"}))
            return 2
        for key, value in overrides.items():
            settings[str(key)] = normalize_override_value(value)

    cura_engine_search_roots = [expand_path(p) for p in split_dirs(os.environ.get("CURA_ENGINE_SEARCH_PATH", ""))]
    cura_engine_search_roots.extend(discover_default_engine_roots())
    cura_engine_search_roots = dedupe_paths(cura_engine_search_roots)

    definition_id = meta.get("definition") or None
    definition_path = resolve_definition_path(definition_id, cura_engine_search_roots)

    payload = {
        "profilePath": str(profile_path),
        "definitionId": definition_id,
        "definitionPath": str(definition_path) if definition_path else None,
        "mergedProfiles": merged_profiles,
        "settings": settings,
        "curaArgs": build_cli_args(settings),
        "profileSearchDirs": [str(p) for p in search_dirs],
        "curaEngineSearchRoots": [str(p) for p in cura_engine_search_roots],
    }
    print(json.dumps(payload))
    return 0


if __name__ == "__main__":
    sys.exit(main())
