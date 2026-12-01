#!/usr/bin/env python3
"""Offline rejection tests using disposable contracts; real archives are never edited.

Synthetic archive bytes test contract/hash/inventory boundaries. Actual Mach-O
member and executable qualification is performed separately by prepare.
"""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/studio-runtime-link.py'
spec = importlib.util.spec_from_file_location('runtime_overlay', SCRIPT)
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class RuntimeOverlayTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='Studio overlay tests ')
        self.addCleanup(self.temporary.cleanup)
        self.native = Path(self.temporary.name).resolve()
        self.descriptor_path = self.native / 'Studio/RuntimeDependencies.json'
        self.patches = [patch.object(runtime, 'NATIVE', self.native), patch.object(runtime, 'DESCRIPTOR', self.descriptor_path)]
        for item in self.patches:
            item.start(); self.addCleanup(item.stop)
        self.package = self.native / 'Packages/PrinterFileTransfer'
        self.write(self.package / 'Package.swift', 'test manifest')
        self.resource = self.package / 'Sources/CameraTrustPolicy/Resources/printer.cer'
        self.write(self.resource, b'synthetic anchor')
        self.license = self.package / 'Licenses/OpenSSL-LICENSE.txt'
        self.write(self.license, b'synthetic license')
        framework = self.package / 'Binary/PrinterOpenSSL.xcframework'
        self.modern = framework / 'ios-arm64-simulator/libPrinterOpenSSL.a'
        self.write(self.modern, b'synthetic archive for hash tests only')
        self.headers = self.modern.parent / 'Headers'
        self.write(self.headers / 'openssl/ssl.h', b'synthetic modern header')
        self.write(framework / 'Info.plist', plistlib.dumps({'AvailableLibraries': [{
            'LibraryIdentifier': 'ios-arm64-simulator', 'SupportedArchitectures': ['arm64'],
            'SupportedPlatform': 'ios', 'SupportedPlatformVariant': 'simulator',
            'LibraryPath': 'libPrinterOpenSSL.a', 'HeadersPath': 'Headers'}]}))
        self.record = {'platform': 'simulator', 'minimum_os': '26.0', 'architecture': 'arm64',
                       'combined_library_sha256': runtime.digest(self.modern), 'preserved_object_members': 2,
                       'input_libraries': [{'path': 'qualified-ssl', 'sha256': 'ssl'}, {'path': 'qualified-crypto', 'sha256': 'crypto'}]}
        self.manifest = self.package / 'verification/xcframework-manifest.json'
        self.write_json(self.manifest, {'version': 'OpenSSL 3.5.9', 'module': 'PrinterOpenSSL',
            'input_prefixes_modified': False, 'slices': [self.record],
            'xcframework_files': {str(item.relative_to(framework)): runtime.digest(item)
                                 for item in framework.rglob('*') if item.is_file()}})
        self.descriptor = {'schema_version': 1, 'enabled': True, 'product': 'PrinterFileTransfer',
            'binary_module': 'PrinterOpenSSL', 'minimum_ios': '26.0', 'sdk': '27.0',
            'local_packages': ['Packages/PrinterFileTransfer'],
            'xcframework': str(framework.relative_to(self.native)),
            'binary_manifest': str(self.manifest.relative_to(self.native)),
            'binary_manifest_sha256': runtime.digest(self.manifest),
            'overlays': {'simulator': 'build/runtime/simulator/StudioRuntimeLink.json'}}
        self.write_json(self.descriptor_path, self.descriptor)
        archives = []
        for name in ['libStudioCore.a', 'liblibslic3r.a', 'liblibslic3r_cgal.a', 'libcrypto.a']:
            path = self.native / 'base libraries' / name
            self.write(path, name)
            archives.append({'path': str(path), 'sha256': runtime.digest(path), 'members': 1})
        source = self.native / 'core.cpp'; self.write(source, '// fixture')
        probe = self.native / 'base-probe'; self.write(probe, 'synthetic base probe')
        self.base = {'qualified_link': True, 'source_commit': runtime.PIN, 'platform': 'simulator',
            'architecture': 'arm64', 'probe_macho': {'minimum_os': [26, 0, 0], 'sdk': [27, 0, 0]},
            'native_sources': {str(source): runtime.digest(source)}, 'archives': archives,
            'link_probe': str(probe), 'link_probe_sha256': runtime.digest(probe), 'headers': ['/old/include'],
            'link_flags': ['-Wl,-force_load,' + item['path'] for item in archives[:3]] + [archives[3]['path']]}
        self.base_path = self.native / 'build/simulator/StudioLink.json'
        self.write_json(self.base_path, self.base)
        q = runtime.audit_module().xcquote
        self.write(self.base_path.with_suffix('.xcconfig'), '\n'.join([
            '// Qualified native adapter plus retained complete computational core.',
            'STUDIO_CORE_LINKED = 1', 'E0_CORE_LINKED = 1', 'E0_CORE_PLATFORM = simulator',
            'CLANG_CXX_LANGUAGE_STANDARD = c++17',
            'HEADER_SEARCH_PATHS = $(inherited) ' + ' '.join(q(x) for x in self.base['headers']),
            'STUDIO_CORE_LDFLAGS = ' + ' '.join(q(x) for x in self.base['link_flags'])]) + '\n')
        self.overlay = self.native / self.descriptor['overlays']['simulator']
        current_probe = self.overlay.parent / 'probe'; self.write(current_probe, 'qualified synthetic probe')
        self.map = self.overlay.parent / 'probe.map'
        self.write(self.map, self.link_map())
        app_flags, probe_flags, removed = runtime.overlay_flags(self.base, self.modern)
        inputs = runtime.package_inputs(); inputs.pop(str(self.descriptor_path))
        self.data = {'schema_version': 1, 'kind': 'qualified_runtime_overlay', 'qualified_link': True,
            'platform': 'simulator', 'architecture': 'arm64', 'source_commit': runtime.PIN,
            'descriptor': str(self.descriptor_path), 'descriptor_configuration_sha256': runtime.descriptor_configuration_digest(self.descriptor),
            'base_contract': str(self.base_path), 'base_contract_sha256': runtime.digest(self.base_path),
            'base_xcconfig': str(self.base_path.with_suffix('.xcconfig')), 'base_xcconfig_sha256': runtime.digest(self.base_path.with_suffix('.xcconfig')),
            'modern_archive': {'path': str(self.modern), 'sha256': runtime.digest(self.modern), 'members': 2, 'minimum_os_values': [[26, 0, 0]]},
            'modern_source_pair': self.record['input_libraries'], 'modern_binary_manifest': str(self.manifest), 'modern_binary_manifest_sha256': runtime.digest(self.manifest),
            'headers': ['$(BUILT_PRODUCTS_DIR)/include', *self.base['headers']], 'modern_headers': str(self.headers), 'native_sources': self.base['native_sources'],
            'retained_base_archives': self.base['archives'][:3], 'removed_base_crypto': removed,
            'app_link_flags': app_flags, 'probe_link_flags': probe_flags, 'package_inputs': inputs,
            'link_probe': str(current_probe), 'link_probe_sha256': runtime.digest(current_probe),
            'probe_source': str(source), 'probe_source_sha256': runtime.digest(source),
            'preparer': str(SCRIPT), 'preparer_sha256': runtime.digest(SCRIPT),
            'archive_auditor': str(SCRIPT), 'archive_auditor_sha256': runtime.digest(SCRIPT),
            'probe_macho': self.base['probe_macho']}
        self.data['probe_link_audit'] = runtime.audit_link_map(self.data, self.map)
        self.save_overlay()
        self.app = self.native / 'Studio.app'
        self.bundled_resource = self.app / 'PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer'
        self.write(self.bundled_resource, self.resource.read_bytes())
        self.bundled_license = self.app / 'Licenses/OpenSSL-LICENSE.txt'
        self.write(self.bundled_license, self.license.read_bytes())

    def write(self, path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data if isinstance(data, bytes) else data.encode())

    def write_json(self, path, data):
        self.write(path, json.dumps(data, indent=2) + '\n')

    def save_overlay(self):
        self.write_json(self.overlay, self.data)
        self.write(self.overlay.with_suffix('.xcconfig'), runtime.overlay_xcconfig(self.data, self.overlay))

    def link_map(self, modern=None):
        return '\n'.join('[ %d] %s(member.o)' % (index, value) for index, value in enumerate(
            [str(modern or self.modern), *(x['path'] for x in self.base['archives'][:3])])) + '\n'

    def validate(self):
        return runtime.validate_overlay(self.overlay, 'simulator')

    def test_valid_overlay_keeps_force_loaded_core_and_one_modern_archive(self):
        path, _, data = runtime.select_contract('simulator')
        self.assertEqual(path, self.overlay)
        self.assertNotIn(str(self.modern), data['app_link_flags'])
        self.assertEqual(data['probe_link_flags'].count(str(self.modern)), 1)
        runtime.audit_app_link(data, self.map, self.app)

    def test_disabled_descriptor_rejects_and_enable_does_not_change_graph(self):
        self.descriptor['enabled'] = False; self.write_json(self.descriptor_path, self.descriptor)
        with self.assertRaisesRegex(ValueError, 'staged'): runtime.select_contract('simulator')
        runtime.validate_overlay(self.overlay, 'simulator', require_enabled=False)
        with self.assertRaisesRegex(ValueError, 'not enabled'): self.validate()

    def test_missing_overlay_rejects_without_base_fallback(self):
        self.overlay.unlink()
        with self.assertRaisesRegex(ValueError, 'overlay is missing'): runtime.select_contract('simulator')

    def test_old_base_config_environment_rejects(self):
        with patch.dict(os.environ, {'PLATFORM_NAME': 'iphonesimulator'}, clear=True):
            with self.assertRaisesRegex(ValueError, 'base crypto cannot be mixed'): runtime.validate_build_environment()
        with patch.dict(os.environ, {'PLATFORM_NAME': 'iphonesimulator', 'STUDIO_RUNTIME_OVERLAY_LINKED': '1',
                                    'STUDIO_RUNTIME_OVERLAY_CONTRACT': str(self.base_path)}, clear=True):
            with self.assertRaisesRegex(ValueError, 'Invalid runtime overlay'): runtime.validate_build_environment()

    def test_changed_base_contract_requires_requalification(self):
        self.base['new_export_provenance'] = True; self.write_json(self.base_path, self.base)
        with self.assertRaisesRegex(ValueError, 'Base contract changed'): self.validate()

    def test_changed_base_archive_rejects(self):
        self.write(Path(self.base['archives'][0]['path']), b'changed')
        with self.assertRaisesRegex(ValueError, 'Archive changed'): self.validate()

    def test_changed_modern_binary_rejects(self):
        self.write(self.modern, b'changed')
        with self.assertRaisesRegex(ValueError, 'XCFramework input changed'): self.validate()

    def test_changed_modern_header_rejects(self):
        self.write(self.headers / 'openssl/ssl.h', b'changed')
        with self.assertRaisesRegex(ValueError, 'XCFramework input changed'): self.validate()

    def test_changed_manifest_rejects(self):
        self.write(self.manifest, self.manifest.read_bytes() + b' ')
        with self.assertRaisesRegex(ValueError, 'qualification manifest changed'): self.validate()

    def test_new_local_source_invalidates_inventory(self):
        self.write(self.package / 'Sources/New.swift', 'new source')
        with self.assertRaisesRegex(ValueError, 'sources/resources/artifacts changed'): self.validate()

    def test_missing_pinned_source_resource_rejects(self):
        self.resource.unlink()
        with self.assertRaisesRegex(ValueError, 'sources/resources/artifacts changed'): self.validate()

    def test_changed_qualified_xcconfig_rejects(self):
        self.write(self.overlay.with_suffix('.xcconfig'), self.base_path.with_suffix('.xcconfig').read_bytes())
        with self.assertRaisesRegex(ValueError, 'xcconfig differs'): self.validate()

    def test_old_header_precedence_rejects_even_with_matching_config(self):
        self.data['headers'].reverse(); self.save_overlay()
        with self.assertRaisesRegex(ValueError, 'Staged modern headers must precede'): self.validate()

    def test_known_host_copy_is_allowed_but_both_copies_must_match(self):
        copied = self.app / 'PlugIns/StudioModelTests.xctest/PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer'
        self.write(copied, self.resource.read_bytes())
        report = runtime.audit_app_link(self.data, self.map, self.app)
        self.assertEqual(len(report['test_host_resource_copies']), 1)
        self.write(copied, b'other anchor')
        with self.assertRaisesRegex(ValueError, 'trust anchor differs'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_arbitrary_identical_resource_copy_rejects(self):
        self.write(self.app / 'Other/PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer', self.resource.read_bytes())
        with self.assertRaisesRegex(ValueError, 'outside the known app/test host'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_test_bundle_cannot_replace_missing_root_resource(self):
        self.write(self.app / 'PlugIns/StudioModelTests.xctest/PrinterFileTransfer_CameraTrustPolicy.bundle/printer.cer', self.resource.read_bytes())
        self.bundled_resource.unlink()
        with self.assertRaisesRegex(ValueError, 'missing from app root'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_single_image_with_matching_sdk_loads_is_accepted(self):
        sdk = self.native / 'SDK'
        name = '/System/Library/Frameworks/Foundation.framework/Foundation'
        self.write((sdk / name.lstrip('/')).with_suffix('.tbd'), b'synthetic SDK stub')
        report = runtime.validate_app_image({'minimum_os': [26, 0, 0], 'sdk': [27, 0, 0], 'dylibs': [name]}, self.app, sdk)
        self.assertEqual(report['non_apple_loaded_images'], [])
        self.assertIn(name, report['sdk_stubs'])

    def test_non_sdk_loaded_image_rejects(self):
        with self.assertRaisesRegex(ValueError, 'Non-Apple app image'):
            runtime.validate_app_image({'minimum_os': [26, 0, 0], 'sdk': [27, 0, 0], 'dylibs': ['@rpath/Printer.framework/Printer']}, self.app, self.native / 'SDK')

    def test_debug_dylib_cannot_hide_code_behind_launch_stub(self):
        self.write(self.app / 'Studio.debug.dylib', b'other app image')
        with self.assertRaisesRegex(ValueError, 'debug/secondary dylib'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_embedded_framework_requires_separate_qualification(self):
        self.write(self.app / 'Frameworks/Unreviewed.framework/Unreviewed', b'other app image')
        with self.assertRaisesRegex(ValueError, 'Embedded framework/dylib'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_staged_headers_match_and_changed_staging_rejects(self):
        staged = self.native / 'products/include'
        self.write(staged / 'openssl/ssl.h', (self.headers / 'openssl/ssl.h').read_bytes())
        runtime.validate_staged_headers(self.data, staged)
        self.write(staged / 'openssl/ssl.h', b'old header')
        with self.assertRaisesRegex(ValueError, 'Staged modern header/module differs'):
            runtime.validate_staged_headers(self.data, staged)

    def test_binary_literal_spelling_in_link_map_does_not_hide_archive_paths(self):
        self.write(self.map, self.link_map().encode() + b'0x0000\t[ 5] literal string: \x89PNG\n')
        runtime.audit_app_link(self.data, self.map, self.app)

    def test_separate_crypto_in_real_link_map_rejects(self):
        self.write(self.map, self.link_map() + '[ 99] /old/libcrypto.a(old.o)\n')
        with self.assertRaisesRegex(ValueError, 'separate crypto/SSL'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_second_modern_archive_rejects_even_if_same_content(self):
        another = self.native / 'other/libPrinterOpenSSL.a'; self.write(another, self.modern.read_bytes())
        self.write(self.map, self.link_map() + f'[ 99] {another}(same.o)\n')
        with self.assertRaisesRegex(ValueError, 'exactly one'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_missing_trust_resource_rejects(self):
        self.bundled_resource.unlink()
        with self.assertRaisesRegex(ValueError, 'trust resource bundle is missing'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_changed_bundled_trust_anchor_rejects(self):
        self.write(self.bundled_resource, b'other anchor')
        with self.assertRaisesRegex(ValueError, 'trust anchor differs'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_missing_license_rejects(self):
        self.bundled_license.unlink()
        with self.assertRaisesRegex(ValueError, 'license bundle is missing'): runtime.audit_app_link(self.data, self.map, self.app)

    def test_changed_qualification_probe_rejects(self):
        self.write(Path(self.data['link_probe']), b'changed')
        with self.assertRaisesRegex(ValueError, 'executable/source changed'): self.validate()


if __name__ == '__main__':
    unittest.main(verbosity=2)
