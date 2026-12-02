"""Exercise the full verification entry point with isolated native command shims."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
CALLS = [
    "dart format --output=none --set-exit-if-changed .",
    "flutter analyze --no-fatal-warnings --no-fatal-infos",
    "flutter test -j 1 --reporter expanded",
]


def write_shim(directory, tool):
    if os.name == "nt":
        (directory / f"{tool}.cmd").write_text(
            f'@echo off\n>>"%VERIFY_LOG%" echo {tool} %*\n'
            'if "%1"=="%VERIFY_STAGE%" (\n'
            '    echo %VERIFY_MESSAGE% 1>&2\n'
            '    exit /b %VERIFY_EXIT%\n)\nexit /b 0\n',
            encoding="ascii",
        )
    else:
        shim = directory / tool
        shim.write_text(
            f'#!/bin/sh\nprintf "%s\\n" "{tool} $*" >> "$VERIFY_LOG"\n'
            'if [ "$1" = "$VERIFY_STAGE" ]; then\n'
            '    echo "$VERIFY_MESSAGE" >&2\n'
            '    exit "$VERIFY_EXIT"\nfi\nexit 0\n',
            encoding="ascii",
        )
        shim.chmod(0o755)


class VerifyScriptTest(unittest.TestCase):
    def test_native_command_results(self):
        hosts = ["pwsh", "powershell"] if os.name == "nt" else ["pwsh"]
        for host in hosts:
            executable = shutil.which(host)
            self.assertIsNotNone(executable, f"{host} required for script regression")
            for stage, code, message, calls in [
                ("analyze", 0, "warning - sample warning and info", 3),
                ("analyze", 73, "Analyzer process interrupted", 2),
                ("analyze", 1, "error - invalid source", 2),
                ("missing-flutter", 1, "", 1),
                ("format", 19, "Formatting failed", 1),
                ("test", 23, "Tests failed", 3),
            ]:
                with self.subTest(host=host, stage=stage, code=code):
                    self.check_case(executable, stage, code, message, calls)

    def check_case(self, executable, stage, code, message, calls):
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory)
            scripts = fixture / "scripts"
            scripts.mkdir()
            script = scripts / "verify.ps1"
            shutil.copyfile(ROOT / "scripts" / "verify.ps1", script)
            write_shim(fixture, "dart")
            if stage != "missing-flutter":
                write_shim(fixture, "flutter")
            log = fixture / "commands.log"
            path = directory
            if os.name == "nt":
                path += os.pathsep + str(Path(os.environ["SystemRoot"]) / "System32")
            env = dict(
                os.environ, PATH=path, VERIFY_LOG=str(log), VERIFY_STAGE=stage,
                VERIFY_EXIT=str(code), VERIFY_MESSAGE=message,
            )
            result = subprocess.run(
                [executable, "-NoProfile", "-NonInteractive", "-ExecutionPolicy",
                 "Bypass", "-File", str(script)],
                cwd=fixture, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                timeout=30,
            )
            self.assertEqual(result.returncode, code)
            self.assertEqual(log.read_text(encoding="ascii").splitlines(), CALLS[:calls])
            if message:
                self.assertIn(message.encode("ascii"), result.stdout)
            self.assertEqual(b"Verification completed successfully." in result.stdout, code == 0)


if __name__ == "__main__":
    unittest.main()
