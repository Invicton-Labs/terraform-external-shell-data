locals {
  # Key module instances by fixture name so a failed assertion identifies the
  # input file directly. fileset returns paths relative to the tests directory.
  test_file_path = "${path.module}/../tests/"
  test_files     = fileset(local.test_file_path, "*.json")
  platform       = dirname("/") == "\\" ? "windows" : "unix"
  tests = {
    for test_file in local.test_files :
    trimsuffix(test_file, ".json") => jsondecode(file("${local.test_file_path}${test_file}"))
  }

  # Preserve the distinction between a missing expectation (do not check it)
  # and an explicit null (the expected exit code for a timeout).
  tests_fields = {
    for name, config in local.tests :
    name => keys(config)
  }

  expected_output_fields = ["expected_stdout", "expected_stderr", "expected_exit_code", "expected_stdout_sensitive", "expected_stderr_sensitive"]

  # Check the fixture schema before filtering by OS. A misspelled input would
  # otherwise silently fall back to its default in the module call below.
  tests_invalid_fields = {
    for name, keys in local.tests_fields :
    name => [
      for field in keys :
      field
      if !contains(concat([
        "command_unix",
        "command_windows",
        "environment",
        "environment_sensitive",
        "working_dir",
        "timeout",
        "fail_on_nonzero_exit_code",
        "fail_on_stderr",
        "fail_on_timeout",
        "suppress_console",
        "platforms",
      ], local.expected_output_fields), field)
    ]
  }

  invalid_fields_errs = [
    for name, fields in local.tests_invalid_fields :
    "${name} (${join(", ", fields)})"
    if length(fields) > 0
  ]

  invalid_fields_err_msg = length(local.invalid_fields_errs) > 0 ? "The following tests have invalid fields: ${join("; ", local.invalid_fields_errs)}" : null

  tests_without_expected_output = [
    for name, keys in local.tests_fields :
    name
    if length(setintersection(keys, local.expected_output_fields)) == 0
  ]

  missing_expected_output_err_msg = length(local.tests_without_expected_output) > 0 ? "The following tests are missing an expected output field (each test must have one of: ${join(", ", local.expected_output_fields)}): ${join(", ", local.tests_without_expected_output)}" : null

  # A missing platforms list makes a fixture portable. Platform-specific
  # scripts opt out of the other runner by naming only their supported OS.
  tests_to_run = {
    for name, config in local.tests :
    name => config
    if contains(lookup(config, "platforms", ["windows", "unix"]), local.platform)
  }
}

# Each fixture gets an independent external data source. Pass null for omitted
# options rather than copying defaults here; the module should supply them.
module "tests" {
  source                    = "../"
  for_each                  = local.tests_to_run
  command_unix              = lookup(each.value, "command_unix", null)
  command_windows           = lookup(each.value, "command_windows", null)
  environment               = lookup(each.value, "environment", null)
  environment_sensitive     = lookup(each.value, "environment_sensitive", null)
  working_dir               = lookup(each.value, "working_dir", null)
  timeout                   = lookup(each.value, "timeout", null)
  fail_on_nonzero_exit_code = lookup(each.value, "fail_on_nonzero_exit_code", null)
  fail_on_stderr            = lookup(each.value, "fail_on_stderr", null)
  fail_on_timeout           = lookup(each.value, "fail_on_timeout", null)
  suppress_console          = lookup(each.value, "suppress_console", null)
  unix_interpreter          = var.unix_interpreter
}

locals {
  # Each check contributes either an empty list or a diagnostic. Flattening
  # lets one run report all mismatches, including both text and sensitivity.
  incorrect_outputs = {
    for name, config in local.tests_to_run :
    name => flatten([
      contains(local.tests_fields[name], "expected_stdout") ? config.expected_stdout != module.tests[name].stdout ? ["Incorrect value for stdout: expected \"${config.expected_stdout}\", got \"${module.tests[name].stdout}\""] : [] : [],
      contains(local.tests_fields[name], "expected_stderr") ? config.expected_stderr != module.tests[name].stderr ? ["Incorrect value for stderr: expected \"${config.expected_stderr}\", got \"${module.tests[name].stderr}\""] : [] : [],
      contains(local.tests_fields[name], "expected_exit_code") ? config.expected_exit_code != module.tests[name].exit_code ? ["Incorrect value for exit code: expected \"${config.expected_exit_code == null ? "null" : config.expected_exit_code}\", got \"${module.tests[name].exit_code == null ? "null" : module.tests[name].exit_code}\""] : [] : [],
      [
        contains(local.tests_fields[name], "expected_stdout_sensitive") ? (
          config.expected_stdout_sensitive ? (
            # Older Terraform releases predate issensitive. On those releases,
            # nonsensitive succeeds only when its argument carries a mark.
            !try(issensitive(module.tests[name].stdout), can(nonsensitive(module.tests[name].stdout))) ? ["Incorrect sensitivity for stdout: expected a sensitive value, but received a non-sensitive value."] : []
            ) : (
            try(issensitive(module.tests[name].stdout), can(nonsensitive(module.tests[name].stdout))) ? ["Incorrect sensitivity for stdout: expected a non-sensitive value, but received a sensitive value."] : []
          )
        ) : [],
        contains(local.tests_fields[name], "expected_stderr_sensitive") ? (
          config.expected_stderr_sensitive ? (
            !try(issensitive(module.tests[name].stderr), can(nonsensitive(module.tests[name].stderr))) ? ["Incorrect sensitivity for stderr: expected a sensitive value, but received a non-sensitive value."] : []
            ) : (
            try(issensitive(module.tests[name].stderr), can(nonsensitive(module.tests[name].stderr))) ? ["Incorrect sensitivity for stderr: expected a non-sensitive value, but received a sensitive value."] : []
          )
        ) : [],
      ],
      # Only an explicitly null expectation denotes a timeout. A fixture
      # testing text alone must still complete before its deadline.
      module.tests[name].timed_out != (try(config.expected_exit_code, 0) == null) ? ["Incorrect timeout status."] : []
    ])
  }

  incorrect_output_err_msgs = {
    for name, incorrect_outputs in local.incorrect_outputs :
    name => join("\n", incorrect_outputs)
    if length(incorrect_outputs) > 0
  }

  incorrect_output_err_msg = length(local.incorrect_output_err_msgs) > 0 ? "At least one test has outputs that do not match the expected values.\n${join("\n\n", [for k, v in local.incorrect_output_err_msgs : "${k}:\n${v}"])}" : null
}

# An empty fileset or OS filter would otherwise make every assertion pass
# vacuously. Publish the exact names so CI also shows what actually ran.
output "tested_fixtures" {
  description = "Names of all fixtures checked on this platform."
  value       = keys(local.tests_to_run)
  precondition {
    condition     = length(local.tests_to_run) > 0
    error_message = "No test fixtures were discovered for this platform."
  }
  precondition {
    condition     = local.invalid_fields_err_msg == null && local.missing_expected_output_err_msg == null
    error_message = join("\n", compact([local.invalid_fields_err_msg, local.missing_expected_output_err_msg]))
  }
  precondition {
    condition = local.incorrect_output_err_msg == null
    # Only synthetic fixture data belongs in this harness: a mismatch may
    # remove sensitivity from the diagnostic to display the actual value.
    error_message = coalesce(try(nonsensitive(local.incorrect_output_err_msg), local.incorrect_output_err_msg), "Fixture failed.")
  }
}
