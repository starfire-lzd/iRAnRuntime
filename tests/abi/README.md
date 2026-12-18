# Kernel ABI records

`memory_entry_protection.c` records memory-entry creation and source mapping
protection, including execution from a text mapping. `dyldinfo.c` records
TASK_DYLD_INFO layout, image visibility, read-overwrite, fork and exec behavior.
Both sources and their XNU records originate in iDroid.

Run from the repository root on an Apple silicon Mac:

```sh
tests/abi/check.sh xnu
tests/abi/check.sh build
```

`xnu` builds and runs both tests on the Mac and compares their observations to
`expected/`. `build` creates signed iOS guest programs in `build/abi/guest/`.
Install those programs into the prepared guest root's `/usr/local/bin/` and run
under this repository's ikernel with a dedicated scratch directory. Save complete
stdout/stderr as `memory_entry_protection.log` and `dyldinfo.log` in a records
directory, then run `tests/abi/check.sh compare RECORD_DIRECTORY`. A missing final
record or any changed observation fails the comparison.
