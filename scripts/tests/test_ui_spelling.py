import importlib.util
from pathlib import Path
import unittest

SCRIPT = Path(__file__).with_name('check_ui_spelling.py')
if not SCRIPT.exists(): SCRIPT = Path(__file__).parents[1] / 'check-ui-spelling.py'
spec = importlib.util.spec_from_file_location('ui_spelling', SCRIPT)
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

class SpellingTests(unittest.TestCase):
    def words(self, source, filename='View.swift'):
        return [x['word'] for x in checker.violations(Path(filename), source)]

    def test_comments_and_wire_keys_are_not_display_copy(self):
        text = '// "Colour"\n/* outer /* "Centre" */ end */\nlet key = "filament_colour"\nText("Colour")'
        self.assertEqual(self.words(text), ['Colour'])

    def test_interpolation_raw_and_multiline_literals_are_checked(self):
        text = 'Text("Hello \\(title ?? "Colours")")\nText(#"Centre \\#(name ?? "Colour")"#)\nText("""\ngrey\n""")'
        self.assertEqual(self.words(text), ['Colours', 'Centre', 'Colour', 'grey'])

    def test_protocol_exception_does_not_hide_new_visible_text(self):
        text = 'case .string("cancelled"): return "Canceled"\nText("Cancelled")'
        self.assertEqual(self.words(text, 'StudioControllerContract.swift'), ['Cancelled'])

    def test_status_phase_exemption_is_specific_to_protocol_field(self):
        phase = '["cancelled", "finished"].contains(job.print_observation?.phase ?? "")'
        code = 'if ' + phase + ' { Text("cancelled") }'
        self.assertEqual(self.words(code, 'StudioControllerStore.swift'), ['cancelled'])
        self.assertEqual(self.words(phase.replace('job.print_observation?.phase', 'label'), 'StudioControllerStore.swift'), ['cancelled'])
        self.assertEqual(self.words(phase, 'View.swift'), ['cancelled'])

    def test_shader_exemption_does_not_hide_another_label(self):
        text = 'static let shaderSource = """\n// colour \\(Shader.header) centre\n"""\nText("Colour")'
        self.assertEqual(self.words(text, 'StudioViewport.swift'), ['Colour'])

    def test_cpp_comments_escaped_quotes_and_character_literals(self):
        text = r'''// "Colour" is a comment.
/* "Centre" and '"' */
char quote = '\"'; char apostrophe = '\''; auto multi = 'grey';
throw Error("Choose \"Colour\" and centre");
'''
        self.assertEqual(self.words(text, 'Example.cpp'), ['Colour', 'centre'])
        for newline in ['\n', '\r\n']:
            continued = 'Text("Colour' + '\\' + newline + ' centre");'
            self.assertEqual(self.words(continued, 'Example.cpp'), ['Colour', 'centre'])

    def test_cpp_raw_delimiters_prefixes_and_multiline(self):
        text = '''auto a = u8R"tag(Colour ")wrong" // literal content
centre)tag";
auto b = LR"(grey)"; auto c = u"metres";
// R"(Cancelled)"
'''
        self.assertEqual(self.words(text, 'Example.cpp'), ['Colour', 'centre', 'grey', 'metres'])
        self.assertEqual([t for _, t, _ in checker.cpp_literals('R"abcdefghijklmnop(Colour)abcdefghijklmnop"')], ['Colour'])

    def test_cpp_digit_separators_are_not_character_literals(self):
        text = "auto n = 1'000'000; auto hex = 0xAB'CD; return'c'; Text(\"Colour\");"
        self.assertEqual(self.words(text, 'Example.cpp'), ['Colour'])

    def test_cpp_line_splicing_keeps_comment_text_out(self):
        text = '// comment \\\n"Colour"\nText("Centre");'
        self.assertEqual(self.words(text, 'Example.cpp'), ['Centre'])
        text = '// comment \\\r\n"Colour"\r\nText("Centre");'
        self.assertEqual(self.words(text, 'Example.cpp'), ['Centre'])

    def test_cpp_offsets_and_adjacent_wire_literal_do_not_hide_copy(self):
        text = 'auto key = "filament_colour"; Text("Colour");\nText(R"(grey)");'
        rows = list(checker.violations(Path('Example.cpp'), text))
        self.assertEqual([(r['word'], r['line']) for r in rows], [('Colour', 1), ('grey', 2)])
        for offset, value, _ in checker.cpp_literals(text):
            self.assertEqual(text[offset:offset + len(value)], value)
        # Swift identifier exceptions must never exempt C++ display strings.
        self.assertEqual(self.words('Text("Colour", identifier: "Centre")', 'Example.cpp'), ['Colour', 'Centre'])

    def test_cpp_malformed_literals_fail_closed(self):
        for text in ['/* no end', '"Colour', "'c", 'R"tag(Colour)wrong"',
                     'R"bad delimiter(Colour)bad delimiter"', 'R"abcdefghijklmnopq(Colour)abcdefghijklmnopq"']:
            with self.subTest(text=text), self.assertRaises(ValueError):
                list(checker.cpp_literals(text))

    def test_studio_source_uses_approved_us_spelling(self):
        root = Path(__file__).resolve()
        project = root.parents[2]
        swift_files = sorted((project / 'Studio/Sources').glob('*.swift'))
        core_files = sorted((project / 'core').glob('*.cpp'))
        self.assertTrue(swift_files, 'Swift source inventory must not be empty')
        self.assertTrue(core_files, 'Core C++ source inventory must not be empty')
        failures = [x for p in swift_files + core_files for x in checker.violations(p, p.read_text())]
        self.assertEqual(failures, [])

if __name__ == '__main__': unittest.main()
