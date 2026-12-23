# Bug - Started without standard descriptors, `read` prints the journal into its own lock file

## TL;DR

- **What failed:** when a process starts `coppiz read` with descriptors 0, 1
  and 2 closed, the first file the command opens becomes standard output. That
  file is `CLI.LOCK` in the data directory, so the records are written there.
- **Impact:** `CLI.LOCK` grows by about the size of the output. The command ends
  with exit status 1, because the lock file is closed before the last bytes are
  written, and with standard error closed nobody learns why. The journal is not
  touched.
- **Resolution:** open. Present in v0.12.0 and on the current branch.

## Status

Open - 2026-12-24. Confirmed on v0.12.0.

## Symptom and impact

`CLI.LOCK` is normally empty. A supervisor or a `cron` wrapper that closes the
standard descriptors instead of pointing them at `/dev/null` fills it. The lock
still works, because only the file's lock is used and never its content.

## Reproduction

```sh
data=$(mktemp -d)
coppiz init --dir "$data" --journal main
head -c 100000 /dev/zero | tr '\0' a | coppiz append --dir "$data" --journal main --payload-file -
wc -c "$data/CLI.LOCK"
coppiz read --dir "$data" --journal main 0<&- 1>&- 2>&-
wc -c "$data/CLI.LOCK"
```

Expected: 0 bytes both times. Actual: 0, then 100,044. Output that fits the
buffer never reaches the file: with a payload of two bytes it stayed empty.

## Root cause

The operating system hands out the lowest free descriptor. With 0, 1 and 2
free, the files a command opens take exactly those numbers, and the command
then writes its result to number 1.

## Resolution

None yet. Opening `/dev/null` on every closed standard descriptor before
anything else would fix it for all commands.

## Verification

The commands above. After them, `head` still printed the right position.

## Follow-up

Other commands that print were not tried one by one. The mechanism is the same.

## References

- Investigation: none
- Code: `src/main.zig` (`main`, `cliLock`, `cmdRead`)
- Related: [redirected output overwrote earlier writes](2026-12-16-redirected-cli-output-overwrites-earlier-writes.md)
