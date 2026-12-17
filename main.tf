locals {
  # dirname uses the path conventions of the machine running Terraform.
  # Select the runner for that machine, not the platform being provisioned.
  is_windows           = dirname("/") == "\\"
  null_command_unix    = ":"
  null_command_windows = "$null"

  # Resolve both commands because both are exposed as outputs. Prefer the
  # platform-specific input, fall back to the other one, then use a no-op.
  # Test for null explicitly: an empty command is not a request for fallback.
  command_unix    = replace(chomp(var.command_unix != null ? var.command_unix : (var.command_windows != null ? var.command_windows : local.null_command_unix)), "\r", "")
  command_windows = replace(chomp(var.command_windows != null ? var.command_windows : (var.command_unix != null ? var.command_unix : local.null_command_windows)), "\r", "")

  # Normalize carriage returns but preserve trailing newlines in environment
  # values. Keep the maps separate for outputs; merge only for the child.
  environment = { for k, v in var.environment : k => replace(v, "\r", "") }
  environment_sensitive = {
    for k, v in var.environment_sensitive : k => replace(v, "\r", "")
  }
  # PowerShell 5.1 cannot deserialize JSON properties differing only in case.
  # Compare Windows names before serialization, preserving the original spelling
  # in the public mirrors. Unix names remain case-sensitive.
  windows_names           = [for name in keys(local.environment) : upper(name)]
  windows_sensitive_names = [for name in keys(local.environment_sensitive) : upper(name)]
  overridden_environment = merge({
    for name, value in local.environment : name => value
    if !local.is_windows || !contains(local.windows_sensitive_names, upper(name))
  }, local.environment_sensitive)
  # Expose one public representation of "unlimited". The wire format below
  # uses "0" since the external provider requires string values.
  timeout = var.timeout == 0 ? null : var.timeout
  # Resolve relative debug paths here, before the provider changes working_dir.
  debug_dir = var.debug_dir == null ? null : abspath(var.debug_dir)

  # Terraform combines sensitivity marks from both branches of a conditional.
  # Index a tuple instead so only the selected value carries its marks.
  # Only the presence of overrides is public, not their names or values.
  has_secrets = nonsensitive(length(var.environment_sensitive) > 0)
  child_env   = [local.environment, local.overridden_environment][local.has_secrets ? 1 : 0]

  # Both runners receive the selected command and execution settings on stdin.
  # Base64 protects the transport from quoting and encoding differences; it
  # provides no secrecy. Failure policy stays here, outside the child process.
  request = {
    command          = base64encode(local.is_windows ? local.command_windows : local.command_unix)
    timeout          = tostring(coalesce(local.timeout, 0))
    debug_dir        = local.debug_dir == null ? "" : base64encode(local.debug_dir)
    debug_raw_output = tostring(var.debug_raw_output)
  }

  # PowerShell can decode JSON natively, including a nested environment map.
  query_windows = merge(local.request, { environment = base64encode(jsonencode(local.child_env)) })

  # Keep this field order in sync with run.sh. The empty first and last
  # fields isolate the surrounding JSON from the data when the shell splits
  # on '|'. Neither base64 nor validated environment names contain '|', ';'
  # or ':', so no escaping or additional JSON utility is needed on Unix.
  query_unix = {
    payload = join("|", [
      "", local.request.command,
      join(";", [for k, v in local.child_env : "${k}:${base64encode(v)}"]),
      local.request.timeout, local.request.debug_dir, local.request.debug_raw_output,
      base64encode(var.unix_interpreter), ""
    ])
  }
  # The two objects have different keys but the provider accepts either as
  # a map(string). Convert before selecting so Terraform sees a common type.
  query = local.is_windows ? tomap(local.query_windows) : tomap(local.query_unix)

  # Every known JSON value (including null) encodes to a nonempty string.
  # An unknown nested value makes the whole encoding unknown, deferring the
  # data source without passing dependency contents to the command. uuid()
  # is also unknown during planning and forces the same deferral on request.
  ready = length(jsonencode(var.dynamic_depends_on)) > 0 && (var.force_wait_for_apply ? uuid() != "" : true)
}

data "external" "run" {
  # Use absolute script paths because the provider starts the wrapper in the
  # caller's working directory, which need not contain the installed module.
  program     = local.is_windows ? ["powershell.exe", "-NoProfile", "-NonInteractive", "-File", abspath("${path.module}/run.ps1")] : [var.unix_interpreter, abspath("${path.module}/run.sh")]
  working_dir = var.working_dir
  # Console suppression is optional for ordinary queries. Sensitive overrides
  # always require redaction, even if diagnostics are enabled.
  query = local.ready ? [local.query, sensitive(local.query)][var.suppress_console || local.has_secrets ? 1 : 0] : null

  lifecycle {
    precondition {
      condition     = !local.is_windows || length(distinct(local.windows_names)) == length(local.windows_names)
      error_message = "On Windows, names in environment must be unique ignoring case."
    }
    precondition {
      condition     = !local.is_windows || length(distinct(local.windows_sensitive_names)) == length(local.windows_sensitive_names)
      error_message = "On Windows, names in environment_sensitive must be unique ignoring case."
    }
    # Reject the invalid combination before a command with side effects can run.
    precondition {
      condition     = !var.debug_raw_output || local.debug_dir != null
      error_message = "debug_raw_output requires debug_dir."
    }
    # A successful wrapper must return two UTF-8 streams and a consistent
    # status pair. Only a confirmed timeout permits the literal "null" code.
    postcondition {
      condition = try(
        (self.result.timed_out == "true" ? self.result.exit_code == "null" : self.result.timed_out == "false" && can(regex("^-?[0-9]+$", self.result.exit_code))) &&
        can(base64decode(self.result.stdout)) && can(base64decode(self.result.stderr)), false
      )
      error_message = "The shell runner returned an invalid status or non-UTF-8 stream."
    }
    # These policies apply identically to both runners. A timeout has no
    # command exit code, so it must not trigger the nonzero-exit condition.
    postcondition {
      condition     = !var.fail_on_timeout || self.result.timed_out != "true"
      error_message = "Shell command timed out after ${coalesce(local.timeout, 0)} seconds."
    }
    postcondition {
      condition     = !var.fail_on_nonzero_exit_code || self.result.timed_out == "true" || self.result.exit_code == "0"
      error_message = "Shell command returned exit code ${self.result.exit_code}."
    }
    postcondition {
      # A fatal timeout takes precedence. For a nonfatal timeout, check any
      # partial stderr using the same newline rules as the public output.
      # Refer to the map, not the raw field, in Terraform's failure diagnostics.
      condition     = !var.fail_on_stderr || (var.fail_on_timeout && self.result.timed_out == "true") || chomp(replace(base64decode(lookup(self.result, "stderr")), "\r", "")) == ""
      error_message = "Shell command wrote to stderr."
    }
  }
}

locals {
  # Both runners return raw bytes. Convert once here for the public outputs,
  # retaining indentation, trailing spaces and newlines inside the text.
  streams = {
    for name in ["stdout", "stderr"] :
    name => chomp(replace(base64decode(data.external.run.result[name]), "\r", ""))
  }
  # A heredoc normally ends with a newline, but the returned stream does not.
  # Match the original and trimmed forms without altering the child's input.
  # Never search for an empty string: it would match every stream.
  sensitive_literals = distinct(compact(flatten([
    for value in local.environment_sensitive : [value, chomp(value)]
  ])))
  contains_sensitive = {
    for name, text in local.streams : name => nonsensitive(anytrue([
      for value in local.sensitive_literals : strcontains(text, value)
    ]))
  }
  # As with the request, tuple indexing keeps a sensitive alternative from
  # marking the selected plain value sensitive when there was no match.
  output_streams = {
    for name, text in local.streams : name => [text, sensitive(text)][local.contains_sensitive[name] ? 1 : 0]
  }
}
