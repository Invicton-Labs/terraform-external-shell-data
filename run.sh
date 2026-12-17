#!/bin/sh
# Terraform starts this script without arguments. The outer invocation owns the
# provider protocol: read one request, capture the command, then write one JSON
# object. For a timed run it starts this same script again in a relay mode so
# the command and its pipe readers can be stopped without killing the encoders.
#
# There are three different statuses to keep separate:
#   code   = exit status of the caller's command, returned as data to Terraform
#   status = exit status of the supervisor, used to detect deadline expiry
#   exit   = this script's own status, nonzero for a runner error
# Terraform, not this script, applies the caller's fail_on_* settings.

# Treat unset variables and unhandled failures as errors. Disable globbing
# because we deliberately use unquoted field splitting in two places below.
set -eu
set -f

# Report a wrapper failure without reproducing command or environment data.
fail() {
    printf 'Shell runner failed: %s\n' "$1" >&2
    exit 1
}

# macOS base64 accepts --decode and emits one line by default. GNU, uutils and BusyBox
# accept -d and need -w0: a wrapped line would break the record format below.
case "$(uname -s)" in
    Darwin) decode_flag=--decode; wrap_flag= ;;
    *) decode_flag=-d; wrap_flag=-w0 ;;
esac

# Decode one unwrapped base64 field. BusyBox silently skips non-alphabet
# characters, so reject them before a malformed command can become a no-op.
decode() {
    case "$1" in *[!A-Za-z0-9+/=]*) return 1 ;; esac
    [ $((${#1} % 4)) -eq 0 ] || return 1
    printf '%s' "$1" | base64 "$decode_flag"
}

# Return a timed-out stream as base64, dropping only a valid unfinished UTF-8
# character. Two base64 quartets cover the last 4-6 bytes, so we can inspect
# the suffix without decoding the whole stream or storing binary data in sh.
complete_utf8() (
    [ -n "$1" ] || return 0
    original=$1
    # Do not use the entire prefix as a shell pattern to extract the tail:
    # repeated bytes can make pattern matching quadratic on large captures.
    tail=$(printf '%s' "$1" | tail -c 8) || fail 'reading encoded suffix'
    bytes=$(decode "$tail" | od -An -tu1) || fail 'reading UTF-8 suffix'
    set -- $bytes
    count=$#
    # At most three bytes of a four-byte character can be incomplete. Find
    # the last lead byte, ignoring complete characters earlier in the suffix.
    while [ "$#" -gt 3 ]; do shift; done
    while [ "$#" -gt 0 ]; do
        lead=$1
        pending=$#
        shift
        if [ "$lead" -lt 194 ] || [ "$lead" -gt 244 ]; then continue; fi
        if [ "$lead" -lt 224 ]; then width=2
        elif [ "$lead" -lt 240 ]; then width=3
        else width=4
        fi
        [ "$pending" -lt "$width" ] || continue

        # Do not turn malformed sequences into apparently valid text. The
        # first continuation also excludes overlong encodings, surrogate code
        # points and values above U+10FFFF. Terraform rejects any invalid bytes.
        min=128
        max=191
        case "$lead" in
            224) min=160 ;;
            237) max=159 ;;
            240) min=144 ;;
            244) max=143 ;;
        esac
        if [ "$#" -gt 0 ] && { [ "$1" -lt "$min" ] || [ "$1" -gt "$max" ]; }; then continue; fi
        if [ "$#" -gt 1 ] && { [ "$2" -lt 128 ] || [ "$2" -gt 191 ]; }; then continue; fi

        keep=$((count - pending))
        if [ "$keep" -gt 0 ]; then
            tail=$(decode "$tail" | head -c "$keep" | base64 $wrap_flag)
        else
            tail=
        fi
        if [ "${#original}" -gt 8 ]; then printf '%s' "${original%????????}"; fi
        printf '%s' "$tail"
        return 0
    done
    printf '%s' "$original"
)

# main.tf sends {"payload":"|command|environment|seconds|debug_dir|raw|shell|"}.
# The leading and trailing separators put the JSON punctuation in $1 and $8.
# All free-form fields are base64; names and fixed tokens cannot contain '|'.
# This lets us parse this specific envelope without a general-purpose JSON parser.
#
# Save the invocation mode before replacing the script arguments with the eight
# fields. A non-whitespace IFS preserves empty fields such as an absent debug_dir.
mode=${1-main}
request=$(cat)
IFS='|'
set -- $request
unset IFS
[ "$#" -eq 8 ] || fail 'invalid request'
source_b64=$2
environment=$3
seconds=$4
debug_b64=$5
raw=$6
shell=$(decode "$7")

# Run the decoded command in the requested shell and return its exit status.
# The parentheses give the function its own process environment. In particular,
# an overridden PATH must not change how the parent locates timeout or base64.
execute() (
    # Until the parent receives "prepared", a nonzero status belongs to the
    # wrapper, not to user code. This includes fatal errors from shell builtins.
    command_text=$(decode "$source_b64") || exit 1

    # Use the function's argument list as a POSIX array. Each argument holds a
    # complete NAME=value pair, even if the value contains spaces or newlines.
    # Decode everything before exporting anything: the caller may set IFS, PATH,
    # or even a variable whose name matches one of our working variables.
    set --
    while [ -n "$environment" ]; do
        # %% removes the longest matching suffix, leaving the first entry.
        # # consumes that entry and its delimiter. The last entry has no ';'.
        entry=${environment%%;*}
        if [ "$entry" = "$environment" ]; then environment=; else environment=${environment#*;}; fi
        # Split NAME:base64(value) at ':'. Command substitution strips trailing
        # newlines, so append a dot after decoding and remove just that last dot.
        value=$(decode "${entry#*:}" && printf .) || exit 1
        set -- "$@" "${entry%%:*}=${value%.}"
    done
    # The last two arguments survive the export loop, even if the caller sets
    # variables named 'shell' and 'command_text'. No value is evaluated as code.
    set -- "$@" "$shell" "$command_text"
    while [ "$#" -gt 2 ]; do
        export "$1" || exit 1
        shift
    done
    command -v "$1" >/dev/null || exit 1
    printf 'prepared\n' >&3
    # Replace this subshell with the command shell. Leave stdin at EOF and
    # inherit only the normal streams, not our private status and routing FDs.
    exec "$1" -c "$2" 3>&- 4>&- 5>&- 6>&-
)

# Handle BusyBox's ALRM by stopping the relay's entire process group.
# BusyBox signals its immediate child. The outer invocation uses setsid so
# process group 0 here means the new group, not Terraform's process group.
expire_session() {
    # Record the cause before killing the relay. Ignore our own TERM so we can
    # still send KILL to any group members that outlive the grace period.
    printf 'expired\n' >&3
    trap '' TERM
    kill -TERM 0
    sleep 1
    kill -KILL 0
}

# Forward both streams to the outer encoders and report the command status
# and each successful end-of-stream separately on FD 3.
#
# Read the redirections from the outside in. A pipeline assigns stdout to the
# pipe BEFORE applying a command's explicit redirections:
#
#   command stdout  -> inner pipe -> cat >&6 -> outer stdout encoder
#   command stderr  -> FD 5       -> outer pipe -> cat >&4 -> stderr encoder
#
# The function's 6>&1 saves the original stdout. The group's 5>&1 saves the
# outer pipe before the inner pipeline redirects stdout again. The two cats
# stay in the timed group so that a grandchild holding a pipe open cannot
# force the encoders to wait for EOF indefinitely after the deadline.
relay() {
    {
        {
            # A nonzero command is a result, not a reason for set -e to abort.
            code=0
            execute 2>&5 || code=$?
            printf 'code:%s\n' "$code" >&3
        } | cat >&6 && printf 'out-eof\n' >&3
    } 5>&1 | cat >&4 && printf 'err-eof\n' >&3
} 6>&1

# A timed invocation receives the original request again on stdin. Dispatch
# it before choosing a backend or creating a second diagnostics directory.
case "${1-}" in
    *'payload'*) ;;
    *) fail 'invalid payload' ;;
esac
if [ "$mode" = busybox ]; then
    # A trapped signal interrupts wait. Running the pipeline in the foreground
    # could delay the trap until the very command we need to stop has exited.
    trap expire_session ALRM
    relay &
    wait "$!"
    exit 0
elif [ "$mode" = term ]; then
    # Keep the supervisor alive for timeout's KILL escalation if a descendant
    # ignores TERM. The forwarding pipes must still close on TERM.
    trap 'printf "expired\n" >&3; sleep 2' TERM
    relay &
    wait "$!"
    exit 0
elif [ "$mode" = relay ]; then
    # The Perl parent handles signals and escalation itself.
    relay
    exit 0
fi

# Skip capability checks entirely for unlimited runs. The programs named
# 'timeout' differ in both their supported flags and which processes they signal.
backend=none
if [ "$seconds" != 0 ]; then
    # BusyBox has no --version, and Perl-only hosts may have no timeout at all.
    timeout_version=$(timeout --version 2>/dev/null) || timeout_version=
    case "$timeout_version" in
        *'GNU coreutils'*) backend=gnu ;;
        *'uutils coreutils'*) backend=uutils ;;
        *)
            if command -v timeout >/dev/null && command -v setsid >/dev/null && timeout --help 2>&1 | grep -q BusyBox; then
                backend=busybox
            elif command -v perl >/dev/null; then
                backend=perl
            else
                fail 'deadline requires GNU or uutils timeout, BusyBox timeout with setsid, or Perl'
            fi ;;
    esac
fi

# Only the outer invocation writes diagnostics. Create the unique directory
# before running the command so setup failures do not follow command side effects.
debug_path=
if [ -n "$debug_b64" ]; then
    parent=$(decode "$debug_b64")
    mkdir -p "$parent" || fail 'preparing debug directory'
    debug_path=$(mktemp -d "$parent/run.XXXXXXXXXX") || fail 'preparing debug directory'
    started=$(date +%s)
    printf 'platform=unix\ninterpreter=%s\nbackend=%s\ntimeout=%s\nphase=starting\n' \
        "$shell" "$backend" "$seconds" > "$debug_path/metadata.log"
fi

# Run directly or launch a timed relay. Return the supervisor status to capture;
# the command's own status travels on FD 3, even when it happens to be 124.
# Replaying the request on stdin avoids putting the whole payload in argv.
supervise() {
    case "$backend" in
        none)
            # Without a deadline the encoders can read directly from the child.
            code=0
            execute 2>&4 || code=$?
            printf 'code:%s\n' "$code" >&3 ;;
        gnu|uutils)
            # TERM at the deadline, KILL one second later if still running.
            printf '%s' "$request" | timeout -k 1 "$seconds" "$shell" "$0" term ;;
        busybox)
            # ALRM invokes expire_session in the isolated relay.
            printf '%s' "$request" | timeout -s ALRM "$seconds" setsid "$shell" "$0" busybox ;;
        perl)
            # Keep Perl as the parent. An alarm followed by exec would only
            # signal the replacement process, leaving its children unsupervised.
            # The child creates a session; negative PIDs target its whole group.
            printf '%s' "$request" | perl -MPOSIX -e '
                my $seconds = shift;
                my $child = fork();
                die "fork failed" unless defined $child;
                if (!$child) {
                    POSIX::setsid() >= 0 or die "setsid failed";
                    exec @ARGV or die "relay failed";
                }
                $SIG{ALRM} = sub {
                    kill "TERM", -$child;
                    sleep 1;
                    kill "KILL", -$child;
                    waitpid $child, 0;
                    exit 124;
                };
                alarm $seconds;
                waitpid $child, 0;
                alarm 0;
                exit($? == 0 ? 0 : 1);
            ' "$seconds" "$shell" "$0" relay ;;
    esac
}

# Capture both streams concurrently without files, FIFOs or process substitution.
# Write newline-delimited records to FD 3, never raw child output. The caller
# saved FD 3 before either nested command substitution changed stdout.
#
#   outer $(...) -> stderr encoder -> err
#   inner $(...) -> stdout encoder -> out
#
# The outer pipeline's 4>&1 gives supervise a route to the stderr encoder that
# bypasses the inner pipeline. A child can fill either pipe first, so draining
# one stream to completion before starting the other would risk deadlock.
# Only the *finished* base64 strings are printed as records, stdout first and
# stderr last. This avoids interleaving large writes to the shared record pipe.
capture() {
    err=$(
        {
            out=$(
                {
                    status=0
                    # Supervisor diagnostics (including signal notices) are not child stderr.
                    supervise || status=$?
                    # POSIX pipelines normally return only the last command's
                    # status. Record the producer's status before base64 hides it.
                    printf 'status:%s\n' "$status" >&3
                } | base64 $wrap_flag
            ) || exit 1
            printf 'stdout:%s\n' "$out" >&3
        } 4>&1 | base64 $wrap_flag
    ) || fail 'encoding stderr'
    printf 'stderr:%s\n' "$err" >&3
}

# Point FD 3 at this substitution's stdout. Control records may arrive in
# different orders; parse by tag and distinguish missing records from empty
# streams. The literal newline is the only field separator for this pass.
records=$(capture 3>&1)
status=missing
code=missing
prepared=false
expired=false
out_eof=false
err_eof=false
IFS='
'
for record in $records; do
    case "$record" in
        status:*) status=${record#*:} ;;
        code:*) code=${record#*:} ;;
        prepared) prepared=true ;;
        expired) expired=true ;;
        out-eof) out_eof=true ;;
        err-eof) err_eof=true ;;
        stdout:*) out=${record#*:} ;;
        stderr:*) err=${record#*:} ;;
        *) fail 'invalid capture record' ;;
    esac
done
unset IFS
# ${name+x} expands to x even if the encoder produced an empty string.
[ "${out+x}${err+x}" = xx ] || fail 'incomplete capture'
# Exit 137 can mean escalation or an unrelated KILL. Require evidence
# of the preceding TERM (GNU/uutils) or ALRM (BusyBox) for this ambiguous
# status. A supervisor killed independently of the deadline is a runner error.
case "$backend:$status" in
    gnu:124|uutils:124|perl:124) expired=true ;;
    gnu:137|uutils:137|busybox:137) [ "$expired" = true ] || fail 'interrupted supervisor' ;;
    *:0) ;;
    *) fail 'command supervision' ;;
esac
if [ "$expired" = true ]; then
    # The shell itself may have exited before a descendant released the pipes.
    # Timeout takes precedence over any code already collected in that case.
    code=null
else
    [ "$prepared" = true ] || fail 'preparing command or environment'
    [ "$code" != missing ] || fail 'missing exit code'
    [ "$backend" = none ] || [ "$out_eof:$err_eof" = true:true ] || fail 'incomplete relay'
fi

# Reconstruct opt-in files from the encoded bytes, before Terraform normalizes
# line endings. date +%s gives whole-second precision even though both runners
# report the duration in milliseconds.
if [ -n "$debug_path" ]; then
    if [ "$raw" = true ]; then
        decode "$out" > "$debug_path/stdout"
        decode "$err" > "$debug_path/stderr"
    fi
    printf 'elapsed_ms=%s\nexit_code=%s\ntimed_out=%s\ncleanup=complete\nphase=complete\n' \
        "$((($(date +%s) - started) * 1000))" "$code" "$expired" >> "$debug_path/metadata.log"
fi
# Keep raw diagnostics byte-exact. Only the Terraform text result can lose a
# trailing partial character, and only when the supervisor stopped the writer.
if [ "$expired" = true ]; then
    out=$(complete_utf8 "$out")
    err=$(complete_utf8 "$err")
fi
# The external provider requires a map of strings, including "null" and
# "true"/"false". Base64 and the fixed status tokens need no JSON escaping.
printf '{"stdout":"%s","stderr":"%s","exit_code":"%s","timed_out":"%s"}\n' "$out" "$err" "$code" "$expired"
