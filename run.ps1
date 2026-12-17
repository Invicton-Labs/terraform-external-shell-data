<#
.SYNOPSIS
Runs one external-provider request from stdin in a separate Windows PowerShell process.
.DESCRIPTION
Terraform sends the command, environment, deadline and debug settings as JSON.
The wrapper owns the provider's stdin/stdout. The command runs in a child with
three separate pipes so its output and exit status cannot replace the response.

A command failure or timeout is a result, not a wrapper failure. Terraform
applies the fail_on_* settings after reading that result. Only an explicit
debug directory enables file output; raw streams require a second opt-in.
.INPUTS
One JSON object read from the process's standard input, not the PowerShell pipeline.
.OUTPUTS
A JSON string map with base64 streams and command status. Runner failures exit nonzero.
#>
# Make cmdlet failures reach the outer catch and catch missing request fields.
# These preferences belong to the wrapper, not the caller's PowerShell session.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

function Write-Diagnostic {
    <#
    .SYNOPSIS
    Appends an execution milestone only when diagnostics are enabled.
    .PARAMETER Message
    Metadata without command, environment or stream contents.
    .OUTPUTS
    None. A write failure terminates the runner.
    #>
    param([string]$Message)
    if ($debugPath) {
        # Close the file after each milestone so the latest phase is visible
        # even if the command never returns. Do not emit pipeline output here.
        [IO.File]::AppendAllText("$debugPath\metadata.log", "$Message`n")
    }
}

function ConvertTo-StreamResult {
    <#
    .SYNOPSIS
    Encodes captured bytes for Terraform without changing raw diagnostic files.
    .PARAMETER Bytes
    A snapshot of one output stream.
    .PARAMETER TimedOut
    Only an interrupted stream may end in an unfinished UTF-8 character.
    .OUTPUTS
    Base64 text. Malformed UTF-8 other than an incomplete suffix is left
    intact for Terraform's strict decoder to reject.
    #>
    param([byte[]]$Bytes, [bool]$TimedOut)
    $length = $Bytes.Length
    if ($TimedOut -and $length) {
        # A partial UTF-8 character has a lead byte and at most two continuation
        # bytes. Skip complete characters, lone continuations and invalid leads.
        $start = $length - 1
        while ($start -gt 0 -and $length - $start -lt 3 -and ($Bytes[$start] -band 0xC0) -eq 0x80) {
            $start--
        }
        $lead = $Bytes[$start]
        if ($lead -ge 0xC2 -and $lead -le 0xF4) {
            $width = if ($lead -lt 0xE0) { 2 } elseif ($lead -lt 0xF0) { 3 } else { 4 }
            if ($length - $start -lt $width) {
                # A strict, non-flushing decoder buffers a valid prefix. It
                # rejects impossible prefixes (overlong forms or surrogates).
                $decoder = [Text.UTF8Encoding]::new($false, $true).GetDecoder()
                [void]$decoder.GetCharCount($Bytes, $start, $length - $start, $false)
                $length = $start
            }
        }
    }
    return [Convert]::ToBase64String($Bytes, 0, $length)
}

function Stop-CommandTree {
    <#
    .SYNOPSIS
    Stops a command and descendants from one process snapshot, tolerating normal exit races.
    .DESCRIPTION
    Called only on timeout. A process may have exited while leaving a descendant
    holding a redirected stream open. Use parent IDs from one snapshot rather
    than querying the entire machine again for every generation. This is best
    effort: processes created after the snapshot are not in the index.
    .PARAMETER Root
    Started command process, possibly already exited with inherited pipes still open.
    .PARAMETER Clock
    Elapsed-time clock shared with the command and its pipe readers.
    .PARAMETER Limit
    Absolute cleanup deadline in elapsed milliseconds, including process enumeration.
    .OUTPUTS
    True if traversal completed before the deadline. Unexpected process access
    or termination failures are propagated.
    #>
    param([Diagnostics.Process]$Root, [Diagnostics.Stopwatch]$Clock, [long]$Limit)
    $children = @{}
    try {
        # Index before stopping the root. ParentProcessId stays useful even if
        # an intermediate process disappears while we walk the snapshot.
        $remaining = $Limit - $Clock.ElapsedMilliseconds
        if ($remaining -le 0) { return $false }
        $querySeconds = [Math]::Ceiling($remaining / 1000)
        foreach ($item in Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate -OperationTimeoutSec $querySeconds) {
            if ($Clock.ElapsedMilliseconds -ge $Limit) { return $false }
            $parent = [int]$item.ParentProcessId
            if (!$children.ContainsKey($parent)) {
                $children[$parent] = [Collections.Generic.List[object]]::new()
            }
            $children[$parent].Add($item)
        }
    } finally {
        # Do not leave the original child running if enumeration itself fails.
        if (!$Root.HasExited) { $Root.Kill() }
    }

    # Walk breadth-first without a recursive call or a separate wait for every
    # process. The caller waits for the root and both streams after this pass.
    $queue = [Collections.Generic.Queue[int]]::new()
    $queue.Enqueue($Root.Id)
    while ($queue.Count) {
        $parent = $queue.Dequeue()
        foreach ($item in $children[$parent]) {
            if ($Clock.ElapsedMilliseconds -ge $Limit) { return $false }
            $id = [int]$item.ProcessId
            # A process older than the command cannot be one of its children,
            # even if Windows previously assigned its parent the same PID.
            if ($item.CreationDate -lt $Root.StartTime) { continue }
            # Queue the ID first: even an already-exited child may have children.
            $queue.Enqueue($id)
            try {
                $child = [Diagnostics.Process]::GetProcessById($id)
            } catch [ArgumentException] {
                # The snapshot and the live process table are not atomic.
                continue
            }
            try {
                # WMI timestamps have microsecond precision. Avoid targeting a reused PID.
                if ([Math]::Abs(($child.StartTime - $item.CreationDate).Ticks) -lt 10) {
                    $child.Kill()
                }
            } catch [InvalidOperationException] {
                # A concurrent exit is expected; a failure on a live process is not.
                if (!$child.HasExited) { throw }
            } finally {
                $child.Dispose()
            }
        }
        # Do not expand the same parent twice if the snapshot contains reused IDs.
        $children.Remove($parent)
    }
    return $true
}

# Allocate the disposable objects before entering the try block so the same
# finally block can release them even when setup fails partway through.
$process = [Diagnostics.Process]::new()
$stdout = [IO.MemoryStream]::new()
$stderr = [IO.MemoryStream]::new()
# Close these synchronized writers before taking snapshots. A pending copy
# cannot mutate the underlying MemoryStream once its writer has been closed.
$outSink = [IO.Stream]::Synchronized($stdout)
$errSink = [IO.Stream]::Synchronized($stderr)
$debugPath = $null
$started = $false
# Keep the phase separate from exception text, which may include the payload.
$phase = 'reading request'
try {
    # The external provider sends a string map. Environment is a second JSON
    # object encoded as UTF-8/base64 so the outer request stays ASCII. Leave
    # the command encoded until it reaches the child process.
    $request = ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd())
    $seconds = [double]$request.timeout
    $encoding = [Text.UTF8Encoding]::new($false)
    $environment = ConvertFrom-Json -InputObject ($encoding.GetString([Convert]::FromBase64String($request.environment)))

    $phase = 'preparing debug directory'
    if ($request.debug_dir) {
        # Terraform resolved this path before applying the command's working
        # directory. Each parallel read needs its own directory and progress log.
        $parent = $encoding.GetString([Convert]::FromBase64String($request.debug_dir))
        [void][IO.Directory]::CreateDirectory($parent)
        $debugPath = [IO.Path]::Combine($parent, [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $debugPath | Out-Null
        Write-Diagnostic "platform=windows`ninterpreter=powershell.exe`nbackend=stopwatch`ntimeout=$seconds"
    }

    $phase = 'starting command'
    $info = $process.StartInfo
    # Use the Windows PowerShell installation running this wrapper. Starting
    # directly (without ShellExecute) lets us redirect all three standard handles.
    $info.FileName = "$PSHOME\powershell.exe"
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    # ProcessStartInfo starts with the inherited environment. Apply overrides
    # only to the child, not to the wrapper or other Terraform executions.
    foreach ($property in $environment.PSObject.Properties) {
        $info.EnvironmentVariables[$property.Name] = $property.Value
    }

    # Only this fixed bootstrap goes on the command line. A single-quoted
    # here-string keeps its $variables for the child to expand. Passing the
    # user's source as an argument would impose Windows' command-line limit.
    #
    # In the child:
    #   1. Emit UTF-8 without a BOM. Seed LASTEXITCODE with zero for scripts
    #      that run only PowerShell cmdlets and never launch a native program.
    #   2. Read stdin to EOF and parse the entire source as one script block.
    #      Unlike -Command -, this preserves multiline blocks and here-strings.
    #   3. Send parse errors to the child's stderr and exit 1. Otherwise dot-source
    #      the block so an explicit exit wins; on fall-through use the last
    #      native program's exit code, not the wrapper's own success status.
    $info.Arguments = @'
-NoProfile -NonInteractive -Command "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); $global:LASTEXITCODE = 0; $source = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([Console]::In.ReadToEnd())); try { $scriptBlock = [scriptblock]::Create($source) } catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }; . $scriptBlock; exit $LASTEXITCODE"
'@
    Write-Diagnostic 'phase=starting'
    # Stopwatch measures elapsed time independently of wall-clock adjustments.
    # Count process startup and input transfer as part of command execution.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $started = $process.Start()
    if (!$started) { throw 'Process did not start.' }
    # Cache the root identity while it is live. A descendant might keep a pipe
    # open long enough to trigger cleanup after the root has already exited.
    $null = $process.StartTime
    $phase = 'capturing command streams'
    # Start both readers before sending input. Waiting on one stream first can
    # deadlock a child blocked on the other pipe. BaseStream preserves exact
    # bytes for raw diagnostics and lets us retain output already read at timeout.
    $outTask = $process.StandardOutput.BaseStream.CopyToAsync($outSink)
    $errTask = $process.StandardError.BaseStream.CopyToAsync($errSink)
    # Base64 is ASCII. Write bytes directly so no BOM or newline is injected.
    # A large request may fill the input pipe while PowerShell is starting.
    $inputBytes = [Text.Encoding]::ASCII.GetBytes($request.command)
    $writer = $process.StandardInput.BaseStream
    $writeTask = $writer.WriteAsync($inputBytes, 0, $inputBytes.Length)
    $timedOut = $false
    $cleanup = 'complete'
    Write-Diagnostic 'phase=running'

    # Completion includes EOF on both pipes: children can outlive the command.
    while ($true) {
        if ($writer -and $writeTask.IsCompleted) {
            # Wait on a completed task to surface write failures, then deliver
            # EOF to the child's ReadToEnd. Leaving stdin open stalls execution.
            $writeTask.Wait()
            $writer.Close()
            $writer = $null
        }
        # Prefer an observed completion if it coincides with a deadline check.
        if (!$writer -and $process.HasExited -and $outTask.IsCompleted -and $errTask.IsCompleted) { break }
        if ($seconds -gt 0 -and $clock.Elapsed.TotalSeconds -ge $seconds) {
            # Record why we stopped before killing anything. A forced process
            # exit code is not the exit code of a normally completed command.
            $timedOut = $true
            $limit = $clock.ElapsedMilliseconds + 2000
            $phase = 'stopping timed-out command'
            Write-Diagnostic 'phase=timeout'
            if (!(Stop-CommandTree $process $clock $limit)) { $cleanup = 'tree-deadline' }
            # Process lookup, termination and draining share one grace period.
            # A descendant missed by the snapshot can keep EOF pending.
            while ((!$process.HasExited -or !$outTask.IsCompleted -or !$errTask.IsCompleted) -and $clock.ElapsedMilliseconds -lt $limit) {
                [Threading.Thread]::Sleep(10)
            }
            if (!$process.HasExited) { throw 'Command did not terminate.' }
            break
        }
        # Do not block on a single handle while stdin or the deadline needs attention.
        [Threading.Thread]::Sleep(10)
    }
    # Observe completed copy errors before intentionally breaking any pending
    # reads. Closing the sink serializes with the last write; ToArray remains
    # valid on a closed MemoryStream, even if a foreign writer never sends EOF.
    foreach ($task in @($outTask, $errTask)) {
        if ($task.IsCompleted) { $task.Wait() }
        elseif ($cleanup -eq 'complete') { $cleanup = 'drain-deadline' }
    }
    $outSink.Close()
    $errSink.Close()
    $process.StandardOutput.Close()
    $process.StandardError.Close()
    $exitCode = if ($timedOut) { 'null' } else { [string]$process.ExitCode }
    $phase = 'saving diagnostics'
    # Save bytes before removing a possible incomplete UTF-8 suffix for Terraform.
    $outBytes = $stdout.ToArray()
    $errBytes = $stderr.ToArray()
    if ($debugPath -and $request.debug_raw_output -eq 'true') {
        [IO.File]::WriteAllBytes("$debugPath\stdout", $outBytes)
        [IO.File]::WriteAllBytes("$debugPath\stderr", $errBytes)
    }
    Write-Diagnostic "elapsed_ms=$($clock.ElapsedMilliseconds)`nexit_code=$exitCode`ntimed_out=$($timedOut.ToString().ToLowerInvariant())`ncleanup=$cleanup`nphase=complete"
    # The external data source accepts only string values. Base64 separates
    # arbitrary stream contents from JSON syntax; Terraform converts the status
    # strings back to a nullable number and a boolean.
    $phase = 'encoding captured streams'
    @{
        stdout    = ConvertTo-StreamResult $outBytes $timedOut
        stderr    = ConvertTo-StreamResult $errBytes $timedOut
        exit_code = $exitCode
        timed_out = $timedOut.ToString().ToLowerInvariant()
    } | ConvertTo-Json -Compress
} catch {
    # A wrapper failure has no trustworthy result. Report it on the provider's
    # stderr, not in the child's stderr field, without dumping request content.
    [Console]::Error.WriteLine("Shell runner failed while ${phase}: $($_.Exception.GetType().Name)")
    exit 1
} finally {
    # Also cover exceptions after Start but before normal process completion.
    # Disposing a Process releases its handles; it does not terminate the child.
    if ($started -and !$process.HasExited) { $process.Kill() }
    $process.Dispose()
    $outSink.Dispose()
    $errSink.Dispose()
}
