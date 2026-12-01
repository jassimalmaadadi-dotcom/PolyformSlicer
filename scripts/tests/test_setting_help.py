import importlib.util
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).parents[1] / 'generate-setting-help.py'
spec = importlib.util.spec_from_file_location('setting_help', SCRIPT)
helper = importlib.util.module_from_spec(spec)
with patch.object(sys, "path", [str(SCRIPT.parent), *sys.path]):
    spec.loader.exec_module(helper)


class ParsingTests(unittest.TestCase):
    def test_adjacent_literals_join_and_unescape(self):
        self.assertEqual(helper.literals('_L("One line.\\n"\n   "Second \\"quoted\\" line.")'), 'One line.\nSecond "quoted" line.')

    def test_arguments_split_only_at_the_top_level(self):
        self.assertEqual(helper.arguments('"picture", _L("a, b"), {}, _L("c" "d")'), ['"picture"', '_L("a, b")', '{}', '_L("c" "d")'])

    def test_balanced_skips_brackets_inside_strings(self):
        text = 'make_entry("p", _L("uses ) and ( freely"))tail'
        body, end = helper.balanced(text, text.index('('), '(', ')')
        self.assertEqual(body, '"p", _L("uses ) and ( freely")')
        self.assertEqual(text[end + 1:], 'tail')

    def test_comments_are_removed_but_strings_kept(self):
        self.assertEqual(helper.without_comments('a /* x */ "// not a comment" // gone').rstrip(), 'a         "// not a comment"')

    def test_wiki_address_matches_the_desktop(self):
        # OptionsGroup::get_url lower-cases the anchor and turns its spaces into hyphens.
        self.assertEqual(helper.wiki_url('fill-patterns#infill types and their properties of sparse'),
                         'https://wiki.bambulab.com/en/software/bambu-studio/fill-patterns#infill-types-and-their-properties-of-sparse')
        self.assertEqual(helper.wiki_url('layer-height'), 'https://wiki.bambulab.com/en/software/bambu-studio/layer-height')


@unittest.skipUnless(helper.TOOLTIP.is_file(), 'the pinned Bambu Studio source is not present')
class PinnedSourceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.settings, cls.wiki, cls.pictures = helper.extract()

    def test_explanations_pictures_and_choice_tips_are_read(self):
        seam = self.settings['seam_position']
        self.assertTrue(seam['description'] and seam['details'])
        self.assertEqual(list(seam['choices']), ['nearest', 'aligned', 'back', 'random'])
        self.assertEqual(self.settings['sparse_infill_pattern']['picture'], 'sparse_infill_pattern')
        self.assertTrue(self.settings['layer_height']['note'])
        self.assertGreaterEqual(len(self.settings), 45)

    def test_wiki_links_and_choice_pictures(self):
        self.assertTrue(self.wiki['layer_height'].endswith('/layer-height'))
        for name in ('grid', 'gyroid', 'honeycomb', 'concentric', 'lightning'):
            self.assertIn(name, self.pictures)

    def test_bundled_file_is_current(self):
        bundled = json.loads(helper.DEFAULT_OUTPUT.read_text(encoding='utf-8'))
        self.assertEqual(bundled['settings'], dict(sorted(self.settings.items())))
        self.assertEqual(bundled['wiki'], dict(sorted(self.wiki.items())))
        self.assertEqual(bundled['choice_pictures'], self.pictures)


if __name__ == '__main__':
    unittest.main()
