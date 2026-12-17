# Mirror the effective inputs, including command fallbacks and normalized paths,
# so callers do not have to reproduce the module's defaulting logic.
output "dynamic_depends_on" {
  description = "Value on which execution depends."
  value       = var.dynamic_depends_on
}
output "command_unix" {
  description = "Effective normalized Unix command, including fallback."
  value       = local.command_unix
}
output "command_windows" {
  description = "Effective normalized Windows command, including fallback."
  value       = local.command_windows
}
# Never return the merged child environment here: a sensitive override must
# not replace a value in the public map. The separate mirror remains sensitive.
output "environment" {
  description = "Normalized public environment before sensitive overrides."
  value       = local.environment
}
output "environment_sensitive" {
  description = "Normalized sensitive environment overrides."
  value       = local.environment_sensitive
  sensitive   = true
}
output "working_dir" {
  description = "Requested working directory, or null to inherit Terraform's."
  value       = var.working_dir
}
output "fail_on_nonzero_exit_code" {
  description = "Whether a nonzero command exit fails Terraform."
  value       = var.fail_on_nonzero_exit_code
}
output "fail_on_stderr" {
  description = "Whether nonempty normalized stderr fails Terraform."
  value       = var.fail_on_stderr
}
output "force_wait_for_apply" {
  description = "Whether execution is explicitly deferred to apply."
  value       = var.force_wait_for_apply
}
output "timeout" {
  description = "Effective deadline in seconds, or null for unlimited execution."
  value       = local.timeout
}
output "fail_on_timeout" {
  description = "Whether a timeout fails Terraform."
  value       = var.fail_on_timeout
}
output "unix_interpreter" {
  description = "Selected POSIX shell."
  value       = var.unix_interpreter
}
output "debug_dir" {
  description = "Absolute diagnostics parent directory, or null when disabled."
  value       = local.debug_dir
}
output "debug_raw_output" {
  description = "Whether raw streams are retained alongside diagnostics."
  value       = var.debug_raw_output
}
output "suppress_console" {
  description = "Whether to suppress even nonsensitive external queries."
  value       = var.suppress_console
}
# Leave stream sensitivity to the per-stream match in main.tf. Marking these
# outputs sensitive unconditionally would also redact unrelated command output.
output "stdout" {
  description = "UTF-8 stdout without carriage returns or trailing newlines."
  value       = local.output_streams.stdout
}
output "stderr" {
  description = "UTF-8 stderr without carriage returns or trailing newlines."
  value       = local.output_streams.stderr
}
# A timeout is independent of the command's exit status. In particular, an
# ordinary exit code of 124 must be returned as a number, not treated as null.
output "timed_out" {
  description = "Whether the runner reached the deadline."
  value       = tobool(data.external.run.result.timed_out)
}
output "exit_code" {
  description = "Command exit status, or null on timeout."
  value       = data.external.run.result.timed_out == "true" ? null : tonumber(data.external.run.result.exit_code)
}
# Supply one of these explicitly to disable execution on just that platform.
# Omitting its command instead would select the other platform's command.
output "null_command_windows" {
  description = "No-op command for Windows."
  value       = local.null_command_windows
}
output "null_command_unix" {
  description = "No-op command for Unix."
  value       = local.null_command_unix
}
