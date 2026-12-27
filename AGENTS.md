# hidecore

A UEFI driver that hides broken CPU cores from the operating system. `README.md` says what it does, how it is installed and what
its status line means: read it before any change.

## Rules

- **When in doubt, the driver changes nothing.** A PC that starts with a broken core is better than one that does not start. Do not
  relax a check to make something work: add the case to the tests and find out why the table or the file did not pass.
- **Decisions live where they can be tested.** `src/madt.c` (the table) and `src/config.c` (the settings) contain nothing of UEFI and
  have tests with sanitizers; what the installer decides is tested in `tests/test_installer.sh`. The driver, what the installer
  does, and the GRUB script are tested in virtual machines. A change starts with a test that fails.
- **Somebody's PC is not a test bench.** Installing the driver, restarting, any change on a real PC: only after its owner has
  agreed to exactly that. A new build goes to a real PC with `--once` first.
- **Say what has run on real hardware and what has not.** Passing `make vm-test` is not a hardware test. The state is in `README.md`.
- **Both languages change together:** `README.md` with `README.ru.md`, `docs/story.md` with `docs/story.ru.md`. Everything else, code,
  comments, messages and commits, is in English.

## Commands

| Command | What it does |
|---|---|
| `make` | builds `build/hidecore.efi` |
| `make lint` | shellcheck and the syntax of the test script |
| `make test` | the table, the settings file, the entry point, the decisions of the installer and the GRUB script, seconds |
| `make vm-test` | everything in QEMU with OVMF, a few minutes; `JOBS=12` runs more machines at once |
| `tests/qemu/run.py GRUB` | only the cases with this word in the name |
| `make dist` | packs `build/hidecore.tar.gz`, the archive for a release |

The first four pass before a commit that touches `src/`, `tests/`, `grub/` or `hidecore.sh`.

A release is the tag `v` + `VERSION` from the `Makefile` with this archive, always under this name, because `README.md` links to it.
The notes of the release name the SHA-256 of its `hidecore.efi` and say what this very file has run on.

## Easy to break

- **The full path in `Driver####`.** AMI firmware does not complete the short form `HD(...)` for drivers. OVMF does, so in a virtual
  machine a driver with a short path works, and only the check of the path itself fails.
- **All three steps are needed** (`load`, `ready`, `image`). AMI Aptio V publishes the table on ReadyToBoot and loads the OS loader
  sometimes after that event, sometimes before it. ReadyToBoot handlers run in no particular order, so ours sends a second event to
  the end of the queue.
- **Several copies of the driver in one start are normal:** a trial, the installed one, the one from GRUB. The first copy that has
  found settings for this processor marks itself with a protocol and stays even if the table does not suit it, so a trial that hides
  nothing keeps the installed driver out for that one start. Later ones do nothing, and GRUB's copy only passes on whether the
  threads are hidden.
- **A trial has everything of its own:** `trial.efi`, `trial.cfg`, the variable `HideCoreTrial`. It never replaces the installed driver,
  because GRUB may start that one, and it must not go on if it could not switch its entry off.
- **The signed GRUB of Debian and Ubuntu refuses drivers** since version 2.12. It loads EFI files itself, with its module `peimage`,
  which takes only applications. Hence `rmmod peimage` before `chainloader`, in `grub/05_hidecore` and in the commands in `README.md`.
  The GRUB of the test machines has this module in it too: without it every test passed, and the real PC failed.
- **While threads are hidden, the table does not show how many there are.** The driver counts them before it hides any and writes the
  number into its status, and the installer takes it from there. The driver also writes which ids it hides (`apic=`), so the
  installer can tell its own hidden threads from those the BIOS has switched off.
- **The entry point is `efi_start` in `src/start.S`:** the startup code of gnu-efi loses RSI and RDI, which firmware expects back.
- **The driver must not touch its options after `_entry` returns:** GRUB frees them.
- **APIC ids, CPU numbers in Linux and processor numbers in Windows are three different things.** The driver and its settings know only
  APIC ids. These may move to other cores when SMT or cores are switched in the BIOS, hence `threads=` in the settings.
- **`/proc/cpuinfo` shows only the processors that Linux runs on.** Whether a thread is hidden can be read only from the table.
- **`-march=x86-64` must stay:** the compiler of Ubuntu's `amd64v3` packages, which GitHub's runner uses, builds for newer processors
  by default. With the flag its driver is the same, byte for byte, as the one from ordinary Ubuntu.
- **`objcopy` needs `--output-target`:** with `--target`, recent binutils do not recognise the input file.
- **QEMU in the tests is ended with SIGTERM.** After SIGKILL files may be missing from its disk, and the next start does not find the
  driver. It runs in one thread: with several, the Linux kernel crashes now and then.
