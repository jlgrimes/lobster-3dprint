import importlib.util
import tempfile
import unittest
from pathlib import Path


MODULE_PATH = Path(__file__).resolve().parents[1] / "workflows" / "scripts" / "cura_profile_to_cli.py"
spec = importlib.util.spec_from_file_location("cura_profile_to_cli", MODULE_PATH)
module = importlib.util.module_from_spec(spec)
assert spec and spec.loader
spec.loader.exec_module(module)


class CuraProfileToCliTests(unittest.TestCase):
    def test_split_dirs_supports_comma_and_semicolon(self):
        raw = "/one,/two;/three"
        got = module.split_dirs(raw)
        self.assertEqual(got, ["/one", "/two", "/three"])

    def test_extract_settings_uses_values_section_then_fallback(self):
        sections = {"values": {"speed_print": "55", "retraction_enable": "True"}}
        fallback = {"wall_thickness": "0.8"}
        settings = module.extract_settings(sections, fallback)
        self.assertEqual(settings["speed_print"], "55")
        self.assertEqual(settings["retraction_enable"], "true")
        self.assertNotIn("wall_thickness", settings)

        no_values = module.extract_settings({}, {"definition": "fdmprinter", "wall_thickness": "0.8"})
        self.assertEqual(no_values, {"wall_thickness": "0.8"})

    def test_merge_companion_extruder_profiles_adds_matching_sibling(self):
        with tempfile.TemporaryDirectory(prefix="cura-profile-test-") as td:
            root = Path(td)
            base = root / "ender3.inst.cfg"
            base.write_text(
                """[general]\ndefinition = fdmprinter\nname = Standard\n[metadata]\nquality_type = draft\n[values]\nspeed_print = 50\n""",
                encoding="utf-8",
            )
            sibling = root / "ender3_extruder_0.inst.cfg"
            sibling.write_text(
                """[general]\ndefinition = fdmprinter\nname = Standard\n[metadata]\nquality_type = draft\nposition = 0\n[values]\nmaterial_print_temperature = 210\n""",
                encoding="utf-8",
            )

            sections, fallback = module.parse_ini(base)
            settings = module.extract_settings(sections, fallback)
            meta = module.extract_meta(sections, fallback)

            merged = module.merge_companion_extruder_profiles(base, meta, settings)
            self.assertIn(str(sibling), merged)
            self.assertEqual(settings["material_print_temperature"], "210")

    def test_resolve_definition_path_prefers_explicit_file(self):
        with tempfile.TemporaryDirectory(prefix="cura-def-test-") as td:
            root = Path(td)
            explicit = root / "custom.def.json"
            explicit.write_text('{"id":"custom"}\n', encoding="utf-8")

            resolved = module.resolve_definition_path(str(explicit), [root])
            self.assertEqual(resolved, explicit)

    def test_resolve_definition_path_finds_definition_under_definitions_dir(self):
        with tempfile.TemporaryDirectory(prefix="cura-def-dir-test-") as td:
            root = Path(td)
            defs = root / "definitions"
            defs.mkdir(parents=True, exist_ok=True)
            expected = defs / "fdmprinter.def.json"
            expected.write_text('{"id":"fdmprinter"}\n', encoding="utf-8")

            resolved = module.resolve_definition_path("fdmprinter", [root])
            self.assertEqual(resolved, expected)

    def test_resolve_profile_path_supports_profile_name_without_suffix(self):
        with tempfile.TemporaryDirectory(prefix="cura-profile-name-test-") as td:
            root = Path(td)
            expected = root / "myprofile.inst.cfg"
            expected.write_text("[values]\nspeed_print = 40\n", encoding="utf-8")

            resolved = module.resolve_profile_path("myprofile", [root])
            self.assertEqual(resolved, expected)

    def test_resolve_profile_path_recursive_match_is_deterministic(self):
        with tempfile.TemporaryDirectory(prefix="cura-profile-deterministic-test-") as td:
            root = Path(td)
            a = root / "profiles" / "a" / "target.inst.cfg"
            z = root / "profiles" / "z" / "target.inst.cfg"
            a.parent.mkdir(parents=True, exist_ok=True)
            z.parent.mkdir(parents=True, exist_ok=True)
            a.write_text("[values]\nlayer_height = 0.2\n", encoding="utf-8")
            z.write_text("[values]\nlayer_height = 0.3\n", encoding="utf-8")

            resolved = module.resolve_profile_path("target", [root])
            self.assertEqual(resolved, a)

    def test_resolve_definition_path_recursive_match_is_deterministic(self):
        with tempfile.TemporaryDirectory(prefix="cura-def-deterministic-test-") as td:
            root = Path(td)
            a = root / "bundle" / "a" / "fdmprinter.def.json"
            z = root / "bundle" / "z" / "fdmprinter.def.json"
            a.parent.mkdir(parents=True, exist_ok=True)
            z.parent.mkdir(parents=True, exist_ok=True)
            a.write_text('{"id":"fdmprinter-a"}\n', encoding="utf-8")
            z.write_text('{"id":"fdmprinter-z"}\n', encoding="utf-8")

            resolved = module.resolve_definition_path("fdmprinter", [root])
            self.assertEqual(resolved, a)

    def test_normalize_override_value(self):
        self.assertEqual(module.normalize_override_value(True), "true")
        self.assertEqual(module.normalize_override_value(False), "false")
        self.assertEqual(module.normalize_override_value(None), "null")
        self.assertEqual(module.normalize_override_value(42), "42")


if __name__ == "__main__":
    unittest.main()
