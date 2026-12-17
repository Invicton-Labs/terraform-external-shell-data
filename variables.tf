# An arbitrary dependency value can contain references nested inside maps,
# lists or objects. The command never receives the dependency itself.
variable "dynamic_depends_on" {
  description = "Like Terraform's `depends_on`, this lets you specify dependencies for the command, but it accepts a value of any type. If the value is unknown during planning, Terraform waits until it is known before running the command."
  type        = any
  default     = null
}

variable "command_unix" {
  description = "The command to run on Unix-based systems, including Linux and macOS, using `unix_interpreter`. If omitted, the module runs `command_windows` instead. If neither command is specified, the module runs a command that does nothing."
  type        = string
  default     = null
}

variable "command_windows" {
  description = "The command to run in Windows PowerShell on Windows systems. If omitted, the module runs `command_unix` instead. If neither command is specified, the module runs a command that does nothing."
  type        = string
  default     = null
}

# Both maps use the same portable identifier rules. In addition to being valid
# shell names, keys must be safe to send unescaped in the Unix request. Values
# are encoded separately and may contain whitespace or delimiter characters.
variable "environment" {
  description = "Map of environment variables to pass to the command. These values override variables of the same name inherited from Terraform's environment. Names must be unique ignoring case on Windows and are case-sensitive on Unix. Use `environment_sensitive` for sensitive values."
  type        = map(string)
  default     = {}
  nullable    = false
  validation {
    condition     = alltrue([for k, v in var.environment : can(regex("^[a-zA-Z_][a-zA-Z0-9_]*$", k)) && v != null])
    error_message = "Environment names must start with a letter or underscore and contain only letters, digits and underscores. Values cannot be null."
  }
}

variable "environment_sensitive" {
  description = "Map of sensitive environment variables to pass to the command. These values override entries with the same key in `environment`. Windows compares names without regard to case and rejects duplicates within this map. Terraform checks `stdout` and `stderr` separately and marks an output sensitive if it contains a nonempty literal value from this map, with or without its trailing newlines. Sensitive values may still be stored in Terraform state."
  type        = map(string)
  default     = {}
  nullable    = false
  sensitive   = true
  validation {
    condition     = alltrue([for k, v in var.environment_sensitive : can(regex("^[a-zA-Z_][a-zA-Z0-9_]*$", k)) && v != null])
    error_message = "Sensitive environment names must start with a letter or underscore and contain only letters, digits and underscores. Values cannot be null."
  }
}

variable "working_dir" {
  description = "The working directory in which to execute the command. If omitted, the command inherits Terraform's working directory. Set this to `path.module` to run the command in the directory of the calling module."
  type        = string
  default     = null
}

# Callers can forward optional settings as null. For inputs with a concrete
# default, nullable = false gives those callers the same behavior as omission.
variable "fail_on_nonzero_exit_code" {
  description = "Whether a non-zero exit code should cause Terraform to fail the plan or apply. If `true` (the default), the module fails instead of returning the command's outputs. If `false`, the module returns the status in `exit_code` and any error output in `stderr`, unless `fail_on_stderr` also causes a failure."
  type        = bool
  default     = true
  nullable    = false
}

variable "fail_on_stderr" {
  description = "Whether Terraform should fail the plan or apply if `stderr` is nonempty after removing carriage returns and trailing newlines. If `true`, this applies even when the command exits successfully or `fail_on_timeout` is `false`. If `false` (the default), the module returns `stderr` and `exit_code` unless another failure setting applies."
  type        = bool
  default     = false
  nullable    = false
}

variable "force_wait_for_apply" {
  description = "Whether to force the module to wait until apply to run the shell command. If `false` (the default), Terraform runs the command during planning when all required inputs and dependencies are known. Otherwise, it waits until apply."
  type        = bool
  default     = false
  nullable    = false
}

# Accept only durations that all timeout backends can express in whole seconds.
# Unlike the boolean flags, null here is meaningful: no deadline was requested.
variable "timeout" {
  description = "The maximum number of whole seconds to allow the shell command to run. If the command times out, the module stops it and `fail_on_timeout` determines whether Terraform fails. Leave this as `null` (the default) or set it to `0` to run without a timeout."
  type        = number
  default     = null
  validation {
    condition     = var.timeout == null ? true : var.timeout >= 0 && floor(var.timeout) == var.timeout
    error_message = "Timeout must be a nonnegative whole number of seconds."
  }
}

variable "fail_on_timeout" {
  description = "Whether Terraform should fail the plan or apply if the command times out. If `true` (the default), the module fails instead of returning the command's outputs. If `false`, the module returns the text captured before the timeout in `stdout` and `stderr`, omitting any incomplete final UTF-8 character, sets `timed_out` to `true`, and returns `null` for `exit_code`. The `fail_on_stderr` setting still applies."
  type        = bool
  default     = true
  nullable    = false
}

variable "unix_interpreter" {
  description = "The POSIX-compatible shell to use for both the module's wrapper and the command on Unix-based systems. This is primarily useful for testing different shells and should normally be left at its default of `/bin/sh`."
  type        = string
  default     = "/bin/sh"
  nullable    = false
}

# A blank path could resolve to the current directory. Require an explicit
# destination for diagnostics, and a separate opt-in for retaining raw streams.
variable "debug_dir" {
  description = "Directory in which to save debugging information. Each execution creates a unique subdirectory containing a log of its progress, timing, and exit or timeout status. Relative paths are resolved from Terraform's root module, not `working_dir`. Leave this as `null` (the default) to prevent the module from writing files."
  type        = string
  default     = null
  validation {
    condition     = var.debug_dir == null ? true : trimspace(var.debug_dir) != ""
    error_message = "The debug directory cannot be blank."
  }
}

variable "debug_raw_output" {
  description = "Whether to save `stdout` and `stderr` as separate files in the execution's debug directory, before removing carriage returns or trailing newlines. This requires `debug_dir` and defaults to `false`. The files may contain sensitive values even when Terraform hides them in console output."
  type        = bool
  default     = false
  nullable    = false
}

variable "suppress_console" {
  description = "Whether to hide the command and environment sent to the external data source from Terraform's plan and console output by marking the query as sensitive. Defaults to `true`. If `false`, the query is still marked sensitive when `environment_sensitive` is nonempty. This setting does not suppress execution status messages or prevent Terraform from storing the query in state."
  type        = bool
  default     = true
  nullable    = false
}
