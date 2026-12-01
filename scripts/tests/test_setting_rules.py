import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).parents[1] / 'generate-setting-rules.py'
spec = importlib.util.spec_from_file_location('setting_rules', SCRIPT)
rules = importlib.util.module_from_spec(spec)
with patch.object(sys, "path", [str(SCRIPT.parent), *sys.path]):
    spec.loader.exec_module(rules)


class FunctionExtractionTests(unittest.TestCase):
    def test_braces_inside_strings_and_comments_do_not_end_the_function(self):
        source = ('int before() { return 1; }\n' + rules.SIGNATURE + '\n{\n    const char *a = "}";\n    // }\n    /* } */\n'
                  '    if (x) { toggle_line("a", true); }\n}\nvoid after() {}\n')
        text = rules.function_text(source)
        self.assertTrue(text.startswith(rules.SIGNATURE))
        self.assertTrue(text.rstrip().endswith('}'))
        self.assertIn('toggle_line("a", true)', text)
        self.assertNotIn('after', text)

    def test_a_missing_or_repeated_function_is_refused(self):
        with self.assertRaises(SystemExit):
            rules.function_text('void other() {}')
        with self.assertRaises(SystemExit):
            rules.function_text((rules.SIGNATURE + ' {}\n') * 2)


@unittest.skipUnless(rules.SOURCE.is_file(), 'the pinned Bambu Studio source is not present')
class PinnedSourceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text, cls.fields, cls.lines = rules.transcribe()

    def test_only_the_desktop_lookups_are_replaced(self):
        for word in rules.FORBIDDEN:
            self.assertNotIn(word, self.text)
        self.assertIn('studio_rules.line(', self.text)
        self.assertIn('studio_rules.field(', self.text)
        self.assertNotIn('toggle_line(', self.text.replace('studio_toggle_print_fff_options', ''))
        self.assertGreaterEqual(self.fields, 30)
        self.assertGreaterEqual(self.lines, 60)
        # Every setting the rules read is listed, so the adapter can refuse a
        # configuration that lacks one instead of reading through nothing.
        for key in ('wall_loops', 'ironing_type', 'enable_support', 'sparse_infill_pattern', 'fuzzy_skin', 'brim_type'):
            self.assertIn(f'    "{key}",\n', self.text)

    def test_generated_file_is_current(self):
        self.assertEqual(rules.DEFAULT_OUTPUT.read_text(encoding='utf-8'), self.text)


if __name__ == '__main__':
    unittest.main()
