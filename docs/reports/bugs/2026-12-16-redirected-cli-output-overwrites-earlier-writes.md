# Bug - Redirected CLI output overwrites earlier writes

## TL;DR

A Coppiz command sharing a redirected file with other commands could
overwrite an earlier line. CLI output now respects the inherited file
position and advances it for the next writer.

## Status

Resolved in v0.10.0.

## Symptom and impact

With v0.9.0, redirecting a command group into one file lost part of the
first line. Both standard output and standard error were affected.

## Reproduction

Use a temporary file and a single redirection around the group.

```sh
log=$(mktemp)
{
  printf 'earlier line\n'
  coppiz --version
  printf 'after version\n'
} > "$log"
cat "$log"
```

The expected order is the earlier line, the version and the final line.
The previous writer put the version at byte zero and left the descriptor
position unchanged.

## Root cause

Zig's default file writer prefers positional writes. A regular file
supports them, so CLI output started at offset zero. Pipes hid the defect
because they forced the fallback to streaming writes.

## Resolution

Use `writerStreaming` for stdout and stderr throughout the CLI. Journal
file operations and the format of each command's output stay unchanged.

## Verification

The process-level tests `redirected CLI output preserves and advances
inherited file offsets` and `redirected CLI output leaves earlier
diagnostics intact` failed before the change and passed after it. They
redirect a child process to an already-open regular file and check the
bytes written before and after the child.

## Follow-up

Keep both regular-file tests alongside the existing pipe tests.

## References

[CLI and process-level tests](../../../src/main.zig)

https://github.com/ywy50/coppiz/pull/243
