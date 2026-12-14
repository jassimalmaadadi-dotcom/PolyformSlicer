#!/usr/bin/env python3
"""Check Studio-owned Swift and core C++ text literals; catalog titles and wire keys stay intact."""
import argparse
from pathlib import Path
import re

WORDS = re.compile(r'\b(?:colours?|coloured|colouring|centres?|centred|cancelled|cancelling|(?:milli|centi|micro|kilo)?metres?|grey|favourites?|(?:un)?authoris(?:e|ed|es|ing|ation)|(?:recognis|initialis|optimis|organis|customis|synchronis|normalis)(?:e|ed|es|ing|ation)|analys(?:e|ed|es|ing))\b', re.I)
PROTOCOL_LINES = {
    'StudioSettingsScrollDiagnostics.swift': ('finish(reason: "cancelled")',),
    'StudioControllerStore.swift': ('case "failed", "cancelled": return .taskFailed',),
    'StudioH264CameraProtocol.swift': ('"frame_stale", "output_unavailable", "cancelled", "unsupported_video", "source_changed", "camera_busy"].contains(code)',),
    'StudioControllerClient.swift': ('["creating", "uploading", "completed", "cancelled"].contains(state)',),
    'StudioControllerContract.swift': (
        'case "cancelled": return "Print canceled — reported by Connect"',
        '["preparing","printing","paused","finished","failed","cancelled"].contains(phase)',
        '["failed","finished","cancelled"].contains(phase)',
        '["failed","finished","cancelled"].contains(phase ?? "")',
        'case .string("cancelled"): return "Canceled"',
    ),
    'StudioDirectLink.swift': ('case .cancelled: return "cancelled"',),
    'StudioRemotePrint.swift': ('case "cancelled": base = "The upload to the printer was stopped."',),
}

def literals(source):
    """Yield text segments, including strings nested inside Swift interpolation."""
    length = len(source)
    def code(i, depth=0):
        while i < length:
            if source.startswith('//', i):
                end = source.find('\n', i); i = length if end < 0 else end + 1
            elif source.startswith('/*', i):
                i += 2; nesting = 1
                while i < length and nesting:
                    if source.startswith('/*', i): nesting += 1; i += 2
                    elif source.startswith('*/', i): nesting -= 1; i += 2
                    else: i += 1
                if nesting: raise ValueError('unterminated block comment')
            elif source[i] == '"' or (source[i] == '#' and re.match(r'#+"', source[i:])):
                origin = i
                hashes = 0
                while source[i + hashes] == '#': hashes += 1
                quote = '"""' if source.startswith('"""', i + hashes) else '"'
                i += hashes + len(quote); start = i
                end = quote + '#' * hashes; escape = '\\' + '#' * hashes
                while i < length:
                    if source.startswith(end, i):
                        yield start, source[start:i], origin; i += len(end); break
                    if source.startswith(escape, i):
                        if source.startswith(escape + '(', i):
                            yield start, source[start:i], origin
                            i = yield from code(i + len(escape) + 1, 1); start = i
                        else: i += len(escape) + 1
                    else: i += 1
                else: raise ValueError('unterminated Swift string')
            elif depth and source[i] == '(':
                depth += 1; i += 1
            elif depth and source[i] == ')':
                depth -= 1; i += 1
                if not depth: return i
            else: i += 1
        if depth: raise ValueError('unterminated interpolation')
        return i
    yield from code(0)

def cpp_literals(source):
    """Yield C++ string text/positions; skip comments, chars and numeric separators.

    This extracts bounded lexical strings only, not preprocessor/C++ semantics.
    Encoded/raw prefixes and arbitrary legal raw delimiters preserve source offsets.
    """
    i, length = 0, len(source)
    raw_prefix = re.compile(r'(?:u8|u|U|L)?R"')
    while i < length:
        if source.startswith('//', i):
            i += 2
            while i < length:
                end = source.find('\n', i)
                if end < 0: i = length; break
                # Translation-phase line splicing continues a // comment.
                prior = end - 1
                if prior >= 0 and source[prior] == '\r': prior -= 1
                if prior >= 0 and source[prior] == '\\': i = end + 1
                else: i = end + 1; break
        elif source.startswith('/*', i):
            end = source.find('*/', i + 2)
            if end < 0: raise ValueError('unterminated C++ block comment')
            i = end + 2
        elif raw_prefix.match(source, i):
            origin = i; start = raw_prefix.match(source, i).end()
            opening = source.find('(', start, start + 17)
            delimiter = source[start:opening] if opening >= 0 else None
            if delimiter is None or any(ord(c) < 33 or ord(c) > 126 or c in '()\\' for c in delimiter):
                raise ValueError('invalid C++ raw string delimiter')
            closing = ')' + delimiter + '"'; text_start = opening + 1
            end = source.find(closing, text_start)
            if end < 0: raise ValueError('unterminated C++ raw string')
            yield text_start, source[text_start:end], origin
            i = end + len(closing)
        elif source[i] in '"\'':
            quote, origin = source[i], i; i += 1; start = i
            while i < length:
                if source[i] == '\\': i += 3 if source.startswith('\r\n', i + 1) else 2
                elif source[i] == quote:
                    if quote == '"': yield start, source[start:i], origin
                    i += 1; break
                elif source[i] in '\r\n': raise ValueError('unterminated C++ quoted literal')
                else: i += 1
            else: raise ValueError('unterminated C++ quoted literal')
        elif source[i].isdigit():
            # Digit separators are not character-literal openers. Numeric
            # suffixes/exponents need no interpretation for extracting strings.
            i += 1
            while i < length:
                if source[i].isalnum() or source[i] in '_.': i += 1
                elif source[i] == "'" and i + 1 < length and source[i+1].isalnum(): i += 1
                elif source[i] in '+-' and source[i-1] in 'eEpP': i += 1
                else: break
        else: i += 1

def violations(path, source):
    extractor = cpp_literals if path.suffix == '.cpp' else literals
    for offset, text, origin in extractor(source):
        prefix = source[max(0, offset - 100):offset]
        declaration = source[max(0, origin - 100):origin]
        if path.suffix == '.swift' and path.name == 'StudioViewport.swift' and re.search(r'static let (?:shaderSource|metalSource)\s*=\s*$', declaration):
            continue  # Embedded Metal source, including comments, is not UI copy.
        for match in WORDS.finditer(text):
            position = offset + match.start()
            line = source[source.rfind('\n', 0, position) + 1:source.find('\n', position) if '\n' in source[position:] else len(source)].strip()
            # Only the exact protocol phase in this expression is exempt, never an adjacent label.
            if (path.name == 'StudioControllerStore.swift' and text == 'cancelled'
                    and prefix.endswith('["')
                    and source.startswith('cancelled", "finished"].contains(job.print_observation?.phase ?? "")', offset)):
                continue
            if path.suffix == '.swift' and text == 'cancelled' and any(allowed in line for allowed in PROTOCOL_LINES.get(path.name, ())): continue
            # Gallery identifiers are stable internal keys, not displayed titles.
            if path.suffix == '.swift' and re.search(r'\b(?:identifier|id):\s*"$', prefix): continue
            if path.suffix == '.swift' and path.name == 'StudioSidebar.swift' and text == 'project-colour' and re.search(r'\bid: prefix \+ "$', prefix): continue
            yield {'path': str(path), 'line': source.count('\n', 0, position) + 1, 'word': match.group()}

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--sources', type=Path, default=Path(__file__).resolve().parents[1] / 'Studio/Sources')
    parser.add_argument('--core', type=Path, default=Path(__file__).resolve().parents[1] / 'core')
    args = parser.parse_args()
    failures = []
    swift_files = sorted(args.sources.glob('*.swift'))
    core_files = sorted(args.core.glob('*.cpp'))
    if not swift_files: parser.error('no Swift sources found')
    if not core_files: parser.error('no core C++ sources found')
    files = swift_files + core_files
    for path in files: failures.extend(violations(path, path.read_text()))
    for failure in failures: print('{path}:{line}: use US spelling instead of {word}'.format(**failure))
    print(f'{len(swift_files)} Swift + {len(core_files)} core C++ source files; {len(failures)} unapproved spelling occurrences')
    return bool(failures)

if __name__ == '__main__':
    raise SystemExit(main())
