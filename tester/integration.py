"""Exercise the native runner protocol separately from Terraform's failure policies.

The direct tests inspect bytes and elapsed time that Terraform does not expose.
The Terraform tests use a disposable caller so expected failures cannot abort
the successful JSON fixture suite. Both groups use synthetic data only.
"""

import base64
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
WINDOWS = os.name == "nt"
SHELL = os.environ.get("TEST_SHELL") or "/bin/sh"
MARKER = "private-sentinel"
# Write explicit LF bytes on both platforms so raw debug captures can be
# compared byte-for-byte with what Terraform later trims to "hello" and "warning".
WRITE = (
    '[Console]::Write("hello`n`n"); [Console]::Error.Write("warning`n")'
    if WINDOWS else "printf 'hello\\n\\n'; printf 'warning\\n' >&2"
)
SLEEP = "Start-Sleep 20" if WINDOWS else "sleep 20"


def setUpModule():
    """Hide native timeout capabilities for the explicit Perl fallback test run."""
    if WINDOWS or os.environ.get("TEST_BACKEND") != "perl":
        return
    if not shutil.which("perl"):
        raise RuntimeError("TEST_BACKEND=perl requires Perl")
    # Simulate a host with no supported timeout utility without modifying the
    # system installation. The wrapper still selects its own production backend.
    scratch = ROOT / "tmp"
    scratch.mkdir(exist_ok=True)
    temp = tempfile.TemporaryDirectory(dir=scratch)
    unittest.addModuleCleanup(temp.cleanup)
    stub = Path(temp.name) / "timeout"
    stub.write_text("#!/bin/sh\nexit 1\n")
    stub.chmod(0o755)
    unittest.addModuleCleanup(os.environ.__setitem__, "PATH", os.environ["PATH"])
    os.environ["PATH"] = str(stub.parent) + os.pathsep + os.environ["PATH"]


def encode(text):
    """Encode a UTF-8 request field as unwrapped ASCII base64."""
    return base64.b64encode(text.encode()).decode()


def run_command(directory, command, seconds=0, debug=None, raw=False, *, bootstrap=None):
    """Run a command in a wrapper copy and return stdout/stderr bytes, status and elapsed seconds.

    Zero seconds disables the command deadline, not the independent test watchdog.
    A debug path enables diagnostics; raw also requests the captured stream files.
    The optional PowerShell bootstrap models a slow process snapshot in one test.
    Raise on wrapper failure or malformed results, not on ordinary command exits.
    """
    fields = {
        "command": encode(command),
        "timeout": str(seconds),
        "debug_dir": encode(str(debug)) if debug else "",
        "debug_raw_output": str(raw).lower(),
    }
    # Match the two provider request shapes in main.tf. In particular, the
    # Unix wrapper expects the JSON envelope as well as the pipe delimiters.
    if WINDOWS:
        program = ["powershell.exe", "-NoProfile", "-NonInteractive", "-File", "run.ps1"]
        if bootstrap:
            program[-2:] = ["-Command", bootstrap + r"; & .\run.ps1"]
        query = dict(fields, environment=encode(json.dumps({"TOKEN": MARKER})))
    else:
        program = [SHELL, "run.sh"]
        query = {"payload": "|".join([
            "", fields["command"], "TOKEN:" + encode(MARKER), fields["timeout"],
            fields["debug_dir"], fields["debug_raw_output"], encode(SHELL), "",
        ])}
    # Measure from outside the wrapper so startup, cleanup and a stuck reader
    # all count. The watchdog expires before the test command's natural exit.
    start = time.monotonic()
    proc = subprocess.run(program, input=json.dumps(query).encode(), cwd=directory,
                          capture_output=True, timeout=15)
    elapsed = time.monotonic() - start
    if proc.returncode:
        raise AssertionError(proc.stderr.decode(errors="replace"))
    result = json.loads(proc.stdout)
    if set(result) != {"stdout", "stderr", "exit_code", "timed_out"} or not all(
            isinstance(v, str) for v in result.values()):
        raise AssertionError("Invalid external result map")
    if result["timed_out"] != str(result["exit_code"] == "null").lower():
        raise AssertionError("Inconsistent timeout status")
    # JSON decoding converts the string "null" to None and decimal text to
    # an integer. Do not decode the streams as text: these tests check raw bytes.
    return (base64.b64decode(result["stdout"], validate=True),
            base64.b64decode(result["stderr"], validate=True),
            json.loads(result["exit_code"]), elapsed)


class RunnerTests(unittest.TestCase):
    """Check native wrappers in isolated copies, without Terraform state or caches."""

    def setUp(self):
        """Create a private module copy and register restoration and cleanup."""
        scratch = ROOT / "tmp"
        scratch.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=scratch)
        self.addCleanup(temp.cleanup)
        self.debug = Path(temp.name) / "debug path"
        self.module = Path(temp.name) / "module"
        self.module.mkdir()
        for name in ("run.ps1", "run.sh"):
            shutil.copy(ROOT / name, self.module)
        if not WINDOWS:
            # unittest cleanups run last-in, first-out. Restore write permission
            # before TemporaryDirectory tries to remove the copied scripts.
            self.module.chmod(0o555)
            self.addCleanup(self.module.chmod, 0o755)
        self.before = self.module.stat().st_mtime_ns

    def tearDown(self):
        """Detect even transient directory changes during regular and debug runs."""
        self.assertEqual(self.module.stat().st_mtime_ns, self.before)
        self.assertEqual(sorted(p.name for p in self.module.iterdir()), ["run.ps1", "run.sh"])

    def test_parallel_exit_codes(self):
        """Distinguish ordinary timeout-like exit codes even in concurrent runs."""
        # The generous deadline activates supervision without expiring. Each
        # unique output also identifies which invocation produced the result.
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            runs = {code: pool.submit(run_command, self.module, f"echo {code}; exit {code}", 10)
                    for code in (124, 137, 142, 143)}
            for code, run in runs.items():
                out, err, status, _ = run.result()
                self.assertEqual((out.strip(), err, status), (str(code).encode(), b"", code))
        self.assertFalse(self.debug.exists())

    def test_large_streams(self):
        """Exceed pipe buffers on both streams and Windows command-line limits."""
        command = (
            '[Console]::Write("x"*262144); [Console]::Error.Write("y"*262144)'
            if WINDOWS else
            "awk 'BEGIN {for(i=0;i<262144;i++) printf \"x\"}'; "
            "awk 'BEGIN {for(i=0;i<262144;i++) printf \"y\"}' >&2"
        )
        # Pad the source with a harmless comment, not the expected output.
        out, err, status, _ = run_command(self.module, "#" + "z" * 40000 + "\n" + command)
        self.assertEqual((len(out), len(err), status), (262144, 262144, 0))
        self.assertEqual(out, b"x" * 262144)
        self.assertEqual(err, b"y" * 262144)

    def test_interleaved_deadlines(self):
        """Drain large alternating bursts and isolate two simultaneous, distinct deadlines."""
        command = (
            '1..128 | ForEach-Object { [Console]::Write("a"*2048); [Console]::Error.Write("b"*2048) }'
            if WINDOWS else
            f"a={'a' * 2048}; b={'b' * 2048}; "
            'i=0; while [ "$i" -lt 128 ]; do printf %s "$a"; printf %s "$b" >&2; i=$((i+1)); done'
        )
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            runs = [pool.submit(run_command, self.module, f"echo {limit}; {command}; {SLEEP}", limit)
                    for limit in (3, 6)]
            for limit, run in zip((3, 6), runs):
                out, err, code, elapsed = run.result()
                self.assertIsNone(code)
                self.assertGreaterEqual(elapsed, limit - 0.1)
                self.assertLess(elapsed, limit + 5)
                marker, payload = out.split(b"\n", 1)
                self.assertEqual(marker.strip(), str(limit).encode())
                self.assertEqual(payload, b"a" * 262144)
                self.assertEqual(err, b"b" * 262144)

    def test_utf8_boundaries(self):
        """Keep complete multibyte endings and trim a partial character across base64 blocks."""
        # Eight ASCII bytes put the next two bytes on opposite sides of a
        # three-byte base64 block boundary. Both prefix blocks must survive.
        command = (
            "[Console]::Write('prefix--'); [Console]::OpenStandardOutput().Write([byte[]](226,152),0,2); "
            "[Console]::OpenStandardError().Write([byte[]](240,159,152,128),0,4)"
            if WINDOWS else r"printf 'prefix--\342\230'; printf '\360\237\230\200' >&2"
        )
        out, err, code, _ = run_command(self.module, command + "; " + SLEEP, 3)
        self.assertEqual((out, err, code), (b"prefix--", b"\xf0\x9f\x98\x80", None))

    @unittest.skipUnless(WINDOWS, "PowerShell process snapshot")
    def test_shared_cleanup_deadline(self):
        """Simulate slow enumeration missing a pipe owner; verify bounded capture and raw bytes."""
        # The short-lived descendant keeps both pipes open beyond cleanup. A
        # fresh two-second wait after the simulated lookup would overshoot 5s.
        command = (WRITE + "; Start-Process powershell.exe -NoNewWindow "
                   "-ArgumentList '-NoProfile -Command Start-Sleep 6'")
        result = run_command(self.module, command, 2, self.debug, True,
                             bootstrap="function Get-CimInstance { Start-Sleep -Milliseconds 1500 }")
        self.assertEqual(result[:3], (b"hello\n\n", b"warning\n", None))
        folder, = self.debug.iterdir()
        log = (folder / "metadata.log").read_text()
        fields = dict(line.split("=", 1) for line in log.splitlines())
        self.assertEqual(fields["cleanup"], "drain-deadline")
        self.assertLess(int(fields["elapsed_ms"]), 5000)
        self.assertEqual((folder / "stdout").read_bytes(), result[0])
        self.assertEqual((folder / "stderr").read_bytes(), result[1])

    @unittest.skipIf(WINDOWS, "POSIX transport")
    def test_preparation_failure(self):
        """Malformed command and environment fields must fail the wrapper, not return exit 1."""
        for seconds, source, env in [(0, "!", ""), (5, encode("exit 0"), "TEST:!")]:
            request = {"payload": f"|{source}|{env}|{seconds}||false|{encode(SHELL)}|"}
            proc = subprocess.run([SHELL, "run.sh"], cwd=self.module, input=json.dumps(request),
                                  text=True, capture_output=True, timeout=10)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("preparing command or environment", proc.stderr)
            self.assertEqual(proc.stdout, "")

    @unittest.skipIf(WINDOWS, "GNU and uutils timeout status")
    def test_interrupted_supervisor(self):
        """Reject a GNU or uutils supervisor exiting 137 without the TERM marker."""
        # Standalone BusyBox ash prefers its built-in timeout over a PATH stub.
        # A shell function takes precedence in all supported shells.
        for backend, version in (("gnu", "timeout (GNU coreutils) 9.4"),
                                 ("uutils", "timeout (uutils coreutils) 0.10.0")):
            with self.subTest(backend=backend):
                debug = self.debug / backend
                stub = ('timeout() { if [ "$1" = --version ]; then '
                        f"echo '{version}'; else return 137; fi; }}; . ./run.sh")
                request = {"payload": f"|{encode('exit 0')}||5|{encode(str(debug))}|false|{encode(SHELL)}|"}
                proc = subprocess.run([SHELL, "-c", stub], cwd=self.module, input=json.dumps(request),
                                      text=True, capture_output=True, timeout=10)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("interrupted supervisor", proc.stderr)
                self.assertEqual(proc.stdout, "")
                log = next(debug.glob("*/metadata.log")).read_text()
                self.assertIn(f"backend={backend}\n", log)

    def test_text_and_status(self):
        """Check Unicode, native exit propagation and parser failure without a script file."""
        command = "echo '\u2603'; cmd.exe /c exit 23" if WINDOWS else "echo '\u2603'; sh -c 'exit 23'"
        out, err, status, _ = run_command(self.module, command)
        self.assertEqual((out.strip(), err, status), ("\u2603".encode(), b"", 23))
        _, err, status, _ = run_command(self.module, "if (")
        self.assertNotEqual(status, 0)
        self.assertTrue(err)

    def test_debug_modes(self):
        """Check concurrent metadata and raw captures on success, failure and expiration."""
        for raw in (False, True):
            debug = self.debug / str(raw)
            # Share one parent across three concurrent invocations. Directory
            # names and completion order are intentionally unpredictable.
            with concurrent.futures.ThreadPoolExecutor(3) as pool:
                runs = [
                    (code, pool.submit(run_command, self.module, WRITE + "; " + end,
                                       seconds, debug, raw))
                    for code, end, seconds in ((0, "exit 0", 0), (5, "exit 5", 10), (None, SLEEP, 3))
                ]
                for code, run in runs:
                    out, err, status, elapsed = run.result()
                    self.assertEqual((out, err, status), (b"hello\n\n", b"warning\n", code))
                    if code is None:
                        self.assertGreaterEqual(elapsed, 2.9)
                        self.assertLess(elapsed, 10)
            self.assertEqual(len(list(debug.iterdir())), 3)
            # Identify each invocation by its recorded outcome, not by order.
            codes = set()
            for folder in debug.iterdir():
                log = (folder / "metadata.log").read_text()
                for field in ("phase=starting", "phase=complete", "elapsed_ms=", "cleanup=", "backend="):
                    self.assertIn(field, log)
                for text in (MARKER, "hello", "warning", WRITE):
                    self.assertNotIn(text, log)
                values = dict(line.split("=", 1) for line in log.splitlines())
                if values["timeout"] != "0":
                    self.assertIn(values["backend"], {"stopwatch"} if WINDOWS else {"gnu", "uutils", "busybox", "perl"})
                    if os.environ.get("TEST_BACKEND"):
                        self.assertEqual(values["backend"], os.environ["TEST_BACKEND"])
                codes.add(values["exit_code"])
                self.assertEqual(values["timed_out"], str(values["exit_code"] == "null").lower())
                files = {p.name for p in folder.iterdir()}
                self.assertEqual(files, {"metadata.log", "stdout", "stderr"} if raw else {"metadata.log"})
                if raw:
                    self.assertEqual((folder / "stdout").read_bytes(), b"hello\n\n")
                    self.assertEqual((folder / "stderr").read_bytes(), b"warning\n")
            self.assertEqual(codes, {"0", "5", "null"})

    def test_timeout_tree(self):
        """Verify a pipe-holding grandchild cannot extend a deadline or survive cleanup."""
        # The command itself exits after printing the descendant's PID. A
        # runner that times only the immediate process will then block on EOF.
        command = (
            "$p = Start-Process powershell.exe -NoNewWindow -PassThru "
            "-ArgumentList '-NoProfile -Command Start-Sleep 20'; [Console]::WriteLine($p.Id)"
            if WINDOWS else "sleep 20 & echo $!"
        )
        out, err, code, elapsed = run_command(self.module, command, 3)
        self.assertEqual((err, code), (b"", None))
        self.assertLess(elapsed, 10)
        pid = int(out.strip())
        if WINDOWS:
            check = subprocess.run(["powershell.exe", "-NoProfile", "-Command",
                                    f"if (Get-Process -Id {pid} -ErrorAction Ignore) {{ exit 1 }}"])
            self.assertEqual(check.returncode, 0)
        else:
            check = subprocess.run(["ps", "-p", str(pid), "-o", "stat="], capture_output=True)
            # A zombie has exited but has not yet been reaped by its new parent.
            self.assertTrue(not check.stdout.strip() or check.stdout.strip().startswith(b"Z"))
            # Separately exercise escalation when graceful termination is ignored.
            _, _, code, elapsed = run_command(self.module, "trap '' TERM; sleep 20", 2)
            self.assertIsNone(code)
            self.assertLess(elapsed, 9)


class TerraformTests(unittest.TestCase):
    """Exercise real plan/apply policy in a disposable root with only synthetic inputs."""

    @classmethod
    def setUpClass(cls):
        """Initialize one isolated Terraform root for the policy cases."""
        scratch = ROOT / "tmp"
        scratch.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=scratch)
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        # The root lives two levels below the module. Reuse one initialized
        # configuration and vary only the auto-loaded input file per test.
        # Supplying just command_unix also exercises Windows command fallback.
        config = {
            "variable": {"case": {"type": "any"}},
            "module": {"command": {
                "source": "../..",
                **{key: "${try(var.case." + key + ", null)}" for key in (
                    "command_unix", "timeout", "fail_on_timeout", "debug_dir", "debug_raw_output",
                    "fail_on_stderr", "fail_on_nonzero_exit_code", "force_wait_for_apply",
                    "working_dir", "environment", "environment_sensitive")},
                "unix_interpreter": SHELL,
            }},
            "output": {key: {"value": "${module.command." + key + "}"} for key in (
                "environment", "exit_code", "timed_out", "suppress_console", "stdout", "stderr")},
        }
        (cls.root / "main.tf.json").write_text(json.dumps(config))
        cls.terraform("init", "-backend=false")
        cls.terraform("validate")

    @classmethod
    def terraform(cls, *args, failure=None):
        """Run a bounded CLI command, requiring the requested outcome and diagnostic."""
        proc = subprocess.run(["terraform", *args, "-no-color"], cwd=cls.root, capture_output=True,
                              timeout=90, encoding="utf-8", errors="replace")
        text = proc.stdout + proc.stderr
        if failure:
            # A provider setup error is not evidence that the policy worked.
            # Check the expected diagnostic and both forms of the synthetic
            # marker because Terraform may show the encoded external query.
            if not proc.returncode or failure not in " ".join(text.split()) or MARKER in text or encode(MARKER) in text:
                raise AssertionError(f"Expected safe failure: {failure}\n{text}")
        elif proc.returncode:
            raise AssertionError(text)
        return text

    def scenario(self, command, failure, apply=False, **options):
        """Plan or apply a single scenario, passing command text only through a variable file."""
        case = dict(command_unix=command, **options)
        (self.root / "case.auto.tfvars.json").write_text(json.dumps({"case": case}))
        if apply:
            return self.terraform("apply", "-auto-approve", failure=failure)
        return self.terraform("plan", failure=failure)

    def test_failures(self):
        """Verify distinct policy errors, safe diagnostics and apply-time deferral."""
        self.scenario("exit 7", "returned exit code 7")
        # A failing apply alone would not show whether the plan ran the command
        # too early. Check the deferred read first, then exercise the apply.
        deferred = self.scenario("exit 8", None, force_wait_for_apply=True)
        self.assertIn("will be read during apply", deferred)
        self.scenario("exit 8", "returned exit code 8", apply=True, force_wait_for_apply=True)
        command = "[Console]::Error.Write($env:TOKEN)" if WINDOWS else 'printf %s "$TOKEN" >&2'
        self.scenario(command, "wrote to stderr", fail_on_stderr=True, environment_sensitive={"TOKEN": MARKER})
        self.scenario(WRITE + "; exit 4", "returned exit code 4", fail_on_stderr=True)
        self.scenario(WRITE + "; " + SLEEP, "wrote to stderr", timeout=3,
                      fail_on_timeout=False, fail_on_stderr=True)
        for raw in (False, True):
            # The runner completes its diagnostics before the Terraform
            # postcondition rejects the result, so the files remain inspectable.
            folder = self.root / f"fatal-{raw}"
            self.scenario(WRITE + "; " + SLEEP, "timed out after 3 seconds", timeout=3,
                          debug_dir=folder.name, debug_raw_output=raw, fail_on_stderr=True)
            invocation, = folder.iterdir()
            self.assertIn("timed_out=true", (invocation / "metadata.log").read_text())
            self.assertEqual((invocation / "stdout").exists(), raw)
            if raw:
                self.assertEqual((invocation / "stdout").read_bytes(), b"hello\n\n")
        self.scenario(SLEEP, "timed out after 2 seconds", timeout=2)

    def test_sensitive_caller(self):
        """Require an explicit sensitive root output only for a stream containing the override."""
        command = "[Console]::Write($env:TOKEN)" if WINDOWS else 'printf %s "$TOKEN"'
        self.scenario(command, "Output refers to sensitive values",
                      environment={"TOKEN": "public"}, environment_sensitive={"TOKEN": MARKER})

    def test_heredoc_sensitivity(self):
        """The final newline of a multiline environment value disappears from either output."""
        for stderr in (False, True):
            if WINDOWS:
                command = "[Console]::" + ("Error." if stderr else "") + "Write($env:TOKEN)"
            else:
                command = 'printf %s "$TOKEN"' + (" >&2" if stderr else "")
            self.scenario(command, "Output refers to sensitive values",
                          environment_sensitive={"TOKEN": "line one\n" + MARKER + "\n"})

    def test_environment_case(self):
        """Require case-insensitive precedence only on Windows and reject ambiguous inputs."""
        if WINDOWS:
            for field in ("environment", "environment_sensitive"):
                second = MARKER if field == "environment_sensitive" else "second"
                self.scenario("exit 0", f"names in {field} must be unique ignoring case",
                              **{field: {"TOKEN": "first", "token": second}})
            command = f"if ($env:TOKEN -ne '{MARKER}') {{ exit 4 }}"
        else:
            command = f'test "$TOKEN" = public && test "$token" = "{MARKER}" || exit 4'
        self.scenario(command, None, environment={"TOKEN": "public"}, environment_sensitive={"token": MARKER})

    def test_partial_utf8(self):
        """Preserve complete characters and raw artifacts when a deadline splits the next one."""
        # End a valid snowman with an incomplete four-byte character on stdout
        # and the first byte of a three-byte character on stderr.
        command = (
            "[Console]::OpenStandardOutput().Write([byte[]](226,152,131,240,159,152),0,6); "
            "[Console]::OpenStandardError().Write([byte[]](111,107,226),0,3)"
            if WINDOWS else r"printf '\342\230\203\360\237\230'; printf 'ok\342' >&2"
        )
        self.scenario(command + "; " + SLEEP, None, apply=True, timeout=3, fail_on_timeout=False,
                      debug_dir="utf8", debug_raw_output=True)
        outputs = json.loads(self.terraform("output", "-json"))
        self.assertEqual(outputs["stdout"]["value"], "\u2603")
        self.assertEqual(outputs["stderr"]["value"], "ok")
        self.assertTrue(outputs["timed_out"]["value"])
        folder, = (self.root / "utf8").iterdir()
        self.assertEqual((folder / "stdout").read_bytes(), b"\xe2\x98\x83\xf0\x9f\x98")
        self.assertEqual((folder / "stderr").read_bytes(), b"ok\xe2")
        # A normal command must not silently lose the same invalid bytes.
        self.scenario(command, "non-UTF-8 stream")

    def test_invalid_inputs(self):
        """Reject invalid deadlines and debug paths before any child side effects."""
        for timeout in (-1, 0.5):
            self.scenario("exit 0", "nonnegative whole number", timeout=timeout)
        self.scenario("exit 0", "debug_raw_output requires debug_dir", debug_raw_output=True)
        command = "New-Item ran" if WINDOWS else "touch ran"
        # An existing regular file cannot be a debug directory, even for an
        # elevated test user. The sentinel proves the child did not run first.
        self.scenario(command, "debug directory", debug_dir="main.tf.json")
        self.assertFalse((self.root / "ran").exists())
        self.scenario("exit 0", "External Program Execution Failed",
                      working_dir="does-not-exist", fail_on_nonzero_exit_code=False)

    def test_effective_outputs(self):
        """Inspect caller-visible defaults, working directory, partial streams and overrides."""
        work = self.root / "work"
        work.mkdir()
        command = "if (!(Test-Path ../main.tf.json)) { exit 2 }" if WINDOWS else "test -f ../main.tf.json || exit 2"
        self.scenario(command + "; " + WRITE + "; " + SLEEP, None, apply=True, timeout=3,
                      fail_on_timeout=False, working_dir=str(work), environment={"TOKEN": "public"},
                      environment_sensitive={"TOKEN": MARKER})
        outputs = json.loads(self.terraform("output", "-json"))
        # Terraform omits null root outputs, so exit_code must be absent here.
        # The public environment must retain its original, non-overridden value.
        self.assertEqual({k: v["value"] for k, v in outputs.items()}, {
            "environment": {"TOKEN": "public"}, "suppress_console": True, "stdout": "hello",
            "stderr": "warning", "timed_out": True,
        })


if __name__ == "__main__":
    unittest.main(verbosity=2)
