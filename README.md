![Build](https://github.com/Invicton-Labs/terraform-external-shell-data/actions/workflows/CICD.yml/badge.svg)

# Terraform Shell (Data)

On the Terraform Registry: [Invicton-Labs/shell-data/external](https://registry.terraform.io/modules/Invicton-Labs/shell-data/external/latest)

This module provides a wrapper for running shell scripts as data sources (re-run on every plan/apply) and capturing the output. Unlike Terraform's standard [External Data Source](https://registry.terraform.io/providers/hashicorp/external/latest/docs/data-sources/data_source), this module supports:
- Environment variables
- Capturing `stdout`, `stderr`, and `exit_code` of the command
- Built-in support for all major flavors of Linux, all POSIX-compatible shells, Windows, and MacOS
- Optional Terraform failure when an error in the given command occurs
- Optional timeouts for commands

Requires Terraform **1.8.0+**, `hashicorp/external`, and either Windows PowerShell 5.1 or a POSIX shell with `cat`, `uname` and `base64`.

For a similar module that **runs as a resource** (only re-runs the command on resource re-create or on a change in a trigger), see [this module](https://registry.terraform.io/modules/Invicton-Labs/shell-resource/external/latest) on the Terraform Registry.

## Notes:

1. If only one of `command_unix` or `command_windows` is provided, that one will be used on all operating systems.
2. Carriage returns (`\r`) are removed in all input commands. This is because Powershell doesn't require them to be present, but Unix shells don't support them, so removing them allows the same command to be used on both types of machine.
3. Carriage returns (`\r`) are removed from all outputs. This is to help ensure a consistent output across platforms.
4. All trailing newlines are trimmed from `stdout` and `stderr`, but trailing spaces are preserved.

## Deadlines and failures

Set `timeout` to a positive whole number of seconds. Zero and `null` disable it. On Unix a deadline needs GNU or uutils `timeout`, BusyBox `timeout` with `setsid`, or Perl (macOS fallback). Run `timeout --version` to distinguish GNU from uutils. Debug logs report `backend=gnu` or `backend=uutils` respectively. Windows uses an elapsed-time budget. Descendant termination is best effort, especially for detached processes and processes spawned during Windows cleanup.

Terraform postconditions implement `fail_on_timeout` and `fail_on_nonzero_exit_code` (default true) and `fail_on_stderr` (default false). With `fail_on_timeout = false`, a timeout returns `timed_out = true`, `exit_code = null` and the available partial streams.

## Migration from v0.4.2 and debugging

- Replace `execution_id` with `debug_dir = "{directory}"` to retain progress, backend, elapsed time and status in a unique directory for each invocation. Relative paths resolve from the root module, independent of `working_dir`. Unix diagnostics also need `mkdir`, `mktemp` and `date`. Omit `debug_dir` for no module file writes.
- Add `debug_raw_output = true` only when needed. Files named `stdout` and `stderr` include raw bytes before newline normalization, even for failed commands. They may contain secrets.

## Local tests

Run `terraform fmt -check -recursive`, `terraform -chdir=tester init -backend=false`, `terraform -chdir=tester validate` and `terraform -chdir=tester plan -input=false` from the module root. For the additional watchdog, concurrency, debug and failure tests, use `python tester\integration.py` on Windows or `TEST_SHELL=/bin/sh python3 tester/integration.py` on Unix. Repeat with `/bin/bash`, `/bin/dash` or `/bin/ash` where available. Python is a test dependency only.

## Usage

```
module "shell_data_hello" {
  source  = "Invicton-Labs/shell-data/external"

  // This is the command that will be run on Unix-based systems
  // If you wanted to, you could use the file() function to read 
  // this command from a local file instead of specifying it as
  // a string.
  command_unix = <<EOF
echo "$TEXT - $MORETEXT"
echo "Env vars can also be multi-line: $MULTILINE_ENV_VAR"
>&2 echo "This is an error"
EOF

  // This is the command that will be run on Windows-based systems
  command_windows = <<EOF
Write-Host "$env:TEXT - $env:MORETEXT"
Write-Host "Env vars can also be multi-line: $env:MULTILINE_ENV_VAR"
Write-Error "This is an error"
EOF

  // Environment variables that will be available for the command.
  // All Terraform environment variables and default shell environment
  // variables will also be available.
  environment = {
    TEXT              = "hello world"
    MORETEXT          = "goodbye world"
    MULTILINE_ENV_VAR = <<EOF

	Env var line 1 (tab-indented)
	Env var line 2 (tab-indented)
EOF
  }

  working_dir = path.module

  // If the command exits with a non-zero exit code, kill Terraform.
  // This is enabled by default because generally we want our commands to succeed.
  fail_on_nonzero_exit_code = true

  // We can optionally also kill Terraform if the command writes anything to stderr.
  // This is disabled by default because many commands write to stderr even if nothing went wrong.
  fail_on_stderr = false

  // We can optionally force it to wait for the apply step before running the command
  // If any of the inputs (command, environment vars) aren't known during the plan step,
  // then it will always wait for apply, regardless of this setting.
  force_wait_for_apply = false
}

output "stdout" {
  value = module.shell_data_hello.stdout
}
output "stderr" {
  value = module.shell_data_hello.stderr
}
output "exit_code" {
  value = module.shell_data_hello.exit_code
}
```

```
Apply complete! Resources: 0 added, 0 changed, 0 destroyed.

Outputs:

exit_code = 0
stderr = "This is an error"
stdout = <<EOT
hello world - goodbye world
Env vars can also be multi-line:
        Env var line 1 (tab-indented)
        Env var line 2 (tab-indented)
EOT
```
