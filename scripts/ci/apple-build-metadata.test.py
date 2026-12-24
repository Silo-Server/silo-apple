#!/usr/bin/env python3
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('metadata', Path(__file__).with_name('apple-build-metadata.py'))
metadata = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metadata)


class MetadataTests(unittest.TestCase):
    def test_device_metadata_queries_the_selected_device_sdk(self):
        for scheme, sdk in metadata.DEVICE_SDKS.items():
            calls = []
            def command(*args):
                calls.append(args)
                return {('xcodebuild', '-version'): 'Xcode 27.0\nBuild version 27A266a',
                        ('uname', '-m'): 'arm64',
                        ('xcrun', '--sdk', sdk, '--show-sdk-version'): '27.0',
                        ('xcrun', '--sdk', sdk, '--show-sdk-build-version'): '24A100'}[args]
            with self.subTest(scheme=scheme), patch.object(metadata, 'command', command):
                result = metadata.device_toolchain(scheme)
            self.assertEqual(result['sdk'], sdk)
            self.assertEqual(result['sdk_version'], '27.0')
            self.assertEqual(result['sdk_build'], '24A100')
            self.assertEqual(len(calls), 4)

    def test_cache_key_inputs_change_with_the_toolchain_scheme_and_lock(self):
        toolchain = {'xcode_version': '27.0', 'xcode_build': '27A266a',
                     'architecture': 'arm64', 'sdk': 'iphoneos',
                     'sdk_version': '27.0', 'sdk_build': '24A100'}
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            lock = root / metadata.LOCK
            lock.parent.mkdir(parents=True)
            lock.write_text('locked packages')

            def inputs(scheme='Silo-device', **changes):
                with patch.object(metadata, 'device_toolchain', return_value={**toolchain, **changes}):
                    return metadata.metadata(root, scheme)

            original = inputs()
            for key, value in [('xcode_version', '27.1'), ('xcode_build', '27B100'),
                               ('architecture', 'x86_64'), ('sdk', 'appletvos'),
                               ('sdk_version', '27.1'), ('sdk_build', '24A101')]:
                with self.subTest(changed=key):
                    self.assertNotEqual(original['toolchain_key'], inputs(**{key: value})['toolchain_key'])
            self.assertNotEqual(original['toolchain_key'], inputs('SiloTV-device')['toolchain_key'])
            lock.write_text('other packages')
            self.assertEqual(original['toolchain_key'], inputs()['toolchain_key'])
            self.assertNotEqual(original['lock_sha256'], inputs()['lock_sha256'])

    def test_device_metadata_rejects_missing_or_malformed_sdk_and_architecture(self):
        valid = {('xcodebuild', '-version'): 'Xcode 27.0\nBuild version 27A266a',
                 ('uname', '-m'): 'arm64',
                 ('xcrun', '--sdk', 'iphoneos', '--show-sdk-version'): '27.0',
                 ('xcrun', '--sdk', 'iphoneos', '--show-sdk-build-version'): '24A100'}
        for args, value in [(('uname', '-m'), ''), (('uname', '-m'), 'unknown'),
                            (('xcrun', '--sdk', 'iphoneos', '--show-sdk-version'), ''),
                            (('xcrun', '--sdk', 'iphoneos', '--show-sdk-version'), '27.0\nother'),
                            (('xcrun', '--sdk', 'iphoneos', '--show-sdk-build-version'), ''),
                            (('xcrun', '--sdk', 'iphoneos', '--show-sdk-build-version'), 'bad/build')]:
            with self.subTest(args=args, value=value), patch.object(
                    metadata, 'command', side_effect=lambda *call: {**valid, args: value}[call]):
                with self.assertRaisesRegex(ValueError, 'Device SDK or architecture'):
                    metadata.device_toolchain('Silo-device')

    def test_command_is_bounded_and_repeated_timeouts_are_a_failure(self):
        with patch.object(metadata.subprocess, 'check_output',
                          side_effect=subprocess.TimeoutExpired(('xcrun', 'simctl'), 60)) as run:
            with self.assertRaisesRegex(RuntimeError, 'Build metadata command timed out: xcrun'):
                metadata.command('xcrun', 'simctl', 'list', 'runtimes', '--json')
        self.assertEqual(run.call_count, metadata.COMMAND_ATTEMPTS)
        self.assertEqual(run.call_args.kwargs['timeout'], 60)
        self.assertNotIn('shell', run.call_args.kwargs)

    def test_command_recovers_from_a_stalled_attempt(self):
        with patch.object(metadata.subprocess, 'check_output',
                          side_effect=[subprocess.TimeoutExpired(('xcrun',), 60), '27.1\n']) as run:
            self.assertEqual(metadata.command('xcrun', '--sdk', 'iphonesimulator', '--show-sdk-version'), '27.1')
        self.assertEqual(run.call_count, 2)

    def test_command_does_not_retry_a_failed_command(self):
        with patch.object(metadata.subprocess, 'check_output',
                          side_effect=subprocess.CalledProcessError(1, ('xcrun',))) as run:
            with self.assertRaisesRegex(RuntimeError, 'Build metadata command failed: xcrun'):
                metadata.command('xcrun', '--sdk', 'iphonesimulator', '--show-sdk-version')
        self.assertEqual(run.call_count, 1)

    def test_command_failure_names_only_the_tool(self):
        for error in (subprocess.CalledProcessError(1, ('xcrun', '--sdk', 'secret-arg')),
                      FileNotFoundError(2, 'No such file', 'xcrun')):
            with self.subTest(error=type(error).__name__), \
                    patch.object(metadata.subprocess, 'check_output', side_effect=error):
                with self.assertRaises(RuntimeError) as raised:
                    metadata.command('xcrun', '--sdk', 'secret-arg')
                self.assertEqual(str(raised.exception), 'Build metadata command failed: xcrun')
                self.assertIsNone(raised.exception.__cause__)
                self.assertTrue(raised.exception.__suppress_context__)

    def test_xcode_build_is_measured_and_version_output_is_validated(self):
        self.assertEqual(metadata.parse_xcode('Xcode 27.0\nBuild version 27A266a\n'),
                         {'xcode_version': '27.0', 'xcode_build': '27A266a'})
        with self.assertRaises(ValueError):
            metadata.parse_xcode('Xcode 27.0')

    def test_outputs_carry_the_names_the_workflows_read(self):
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / 'output'
            output.write_text('earlier=1\n')
            with patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                    patch.object(sys, 'argv', ['metadata', '--root', str(Path(__file__).resolve().parents[2]),
                                              '--device-scheme', 'Silo-device', '--outputs']), \
                    patch.object(metadata, 'device_toolchain', return_value={}):
                metadata.main()
            self.assertRegex(output.read_text(),
                             r'\Aearlier=1\nlock_sha256=[0-9a-f]{64}\ntoolchain_key=[0-9a-f]{24}\n\Z')


if __name__ == '__main__':
    unittest.main()
