🇬🇧 English | [🇷🇺 Русский](story.ru.md)

# Blue screens, kernel panics, and one broken core

How a mini PC that crashed on almost every start turned out to have one bad processor core, and how a small UEFI driver put
the PC back to work.

The patient is a GMKtec NucBox M7 Ultra: Ryzen 7 PRO 6850U, 8 cores, 16 threads, Windows 11 and Ubuntu side by side. It had
worked for a long time without trouble. In the autumn of 2026 it began to crash while starting: at first now and then, by
the end of November almost every time.

## The symptoms

The BIOS and the boot menu always worked. The crash came in the first seconds after them, while the operating system was
starting. Windows showed all sorts of blue screens: `KERNEL_SECURITY_CHECK_FAILURE`, `HYPERVISOR_ERROR`,
`IRQL_NOT_LESS_OR_EQUAL`, `PFN_LIST_CORRUPT`. Linux ended in a kernel panic. A system that got through the start usually kept
working, even under load. Only once did Windows crash later, after seven hours.

## What was not to blame

| Suspect | What we tried | What happened |
|---|---|---|
| Windows | starting Linux on the same PC | it crashed too |
| Memory | memtest86+ on all 16 threads; each module alone in each slot | no errors; the crashes stayed |
| BIOS | an update from version 1.02 to 1.04 | the crashes stayed |
| Turbo mode, deep sleep states, power saving of the memory and of the voltage regulator | switching each of them off in the BIOS | the crashes stayed |
| Disks | a fresh Windows on another disk | it crashed too |

The last proof came from a new mini PC. With the old disks it worked normally, while the old box crashed with another disk and
other memory. So the fault was in the box itself: in the processor or in its power supply on the board.

## The first clue: do not let it sleep

One kernel parameter changed everything. With `idle=poll` Linux started every time. A processor core with nothing to do
normally goes into a light sleep and wakes up at the next event, many times per second. With `idle=poll` it stays awake and
spins in a loop. So something went wrong at the moment of waking up.

It was a clue but not a cure. A processor that never sleeps is hot and noisy, and a similar setting in Windows did not save
the start.

## The crutch: warming up

A cold PC crashed more often. After a memory test, which heats the processor, three starts in a row succeeded. So for two
weeks the PC started in two stages: Linux with `idle=poll` warmed the chip up to about 75 °C, then restarted the PC into
Windows by itself. That worked six times out of seven.

At the end of December it stopped working. Even after 87 °C, none of five starts succeeded: three of Windows and two of
Linux.

## The second clue: always the same core

Linux writes down which processor complains, and it can keep the last messages of a panic in the UEFI variables (`pstore`).
We put the earliest trace of every crash side by side:

| When | Processor | What was wrong |
|---|---|---|
| 29 November, 12:30 | CPU 3 | the state of a timer was `0x8003` instead of `3` |
| 29 November, 12:30 | CPU 2 | the mask of pending soft interrupts was `0x8000` instead of `0` |
| 29 November, 12:49 | CPU 2 | a counter of a task, `migration_disabled`, was not zero |
| 26 December, 11:23 | CPU 3 | the mask of pending soft interrupts was `0x8080` instead of `0x80` |

CPU 2 and CPU 3 are two threads of one physical core, core 1. And in every value that the log shows, the same bit is set where
it should not be: bit 15, `0x8000`.

This is what that single bit does:

```
UBSAN: array-index-out-of-bounds in .../include/linux/kernel_stat.h:62:2
index 15 is out of range for type 'unsigned int [10]'
BUG: kernel NULL pointer dereference, address: 0000000000000000
#PF: supervisor instruction fetch in kernel mode
RIP: 0010:0x0
Kernel panic - not syncing: Fatal exception in interrupt
```

Linux has ten kinds of soft interrupts. The mask said that number 15 was pending. The kernel looked for its handler beyond the
end of the list, found zero there and jumped to address zero.

The Windows crash dumps told the same story. In one of them, a pointer that should have been empty was `0x8000`. In three
others, the hypervisor went far beyond the end of an array, just as it would with an extra bit 15 in the index.

Why did we not see it earlier? Because the crashes themselves were scattered: six Windows crashes happened on five different
processors. The broken core spoils a value in memory, and a healthy core stumbles over it later. Only the first trace points at
the culprit.

## The test: hide the core

The BIOS of this PC cannot switch off a single core, not even in its hidden menus. But the operating system does not look for
processors by itself. It reads their list from a table that the BIOS prepares in memory (ACPI MADT). Every thread has an entry
there with the flag "enabled". Clear the flag, correct the checksum, and for the operating system the core does not exist.

GRUB can write to memory, so for the first test it changed the table with a few commands. Without warming up and without
`idle=poll`, Linux started five times out of five. In four of these starts we also made the cores fall asleep and wake up as
often as possible for 15 seconds: no errors. Then Windows started too, and worked.

## The driver, and three surprises

GRUB helps only when the PC starts through GRUB. Choose Windows in the BIOS boot menu, and the broken core is back. UEFI has a
better place for such a job: `Driver####` entries, small drivers that the firmware starts before any boot loader. hidecore is
such a driver.

The firmware (AMI Aptio V) had three surprises in store:

1. **It wants the full path.** `efibootmgr` writes a short path by default. This firmware completes it for boot entries but,
   judging by its code, not for drivers.
2. **The table does not exist yet.** The firmware publishes it at the last moment, when it announces ReadyToBoot, and does so
   after our handler of the same event has run. So the driver goes to the end of the queue, and checks once more every time
   the firmware loads a file.
3. **The firmware does not forget.** For the first trial the driver was supposed to remove itself from the list of drivers. The
   firmware kept the list. Now the driver switches off its own entry instead, and that works.

## The result

Starts on the real PC from 25 to 27 December 2026, without `idle=poll`:

| Core 1 | System | Conditions | Successful starts |
|---|---|---|---|
| visible | Windows | after warming up to 68–87 °C | 0 of 3 |
| visible | Linux | after warming up to 85–87 °C | 0 of 2 |
| hidden by GRUB | Linux | no warming up | 6 of 6 |
| hidden by the driver | Linux | no warming up | 5 of 5 |
| hidden by GRUB | Windows | no warming up | 1 of 1 |
| hidden by the driver | Windows | no warming up | 10 of 10 |
| hidden by the driver | Windows | after nine hours switched off | 1 of 1 |

A core that corrupts data may have damaged files, so we checked the disks: 374 GB on btrfs, two NTFS volumes, and the system
files of Windows. No damage was found.

## The fourth surprise

The first driver had the numbers of this one core built in. Version 2.0 reads them from a file, so that others can use it. It had
passed all its tests in virtual machines. On the real PC the firmware started it at once. GRUB, the second line of defence, did
not: the core stayed visible, and Linux started with the spare parameter `idle=poll`, as planned for such a case.

The log of the TPM, which records everything that takes part in a start, showed the place: GRUB had read the file and refused it.
Since version 2.12, the GRUB of Debian and Ubuntu does not leave EFI files to the firmware. It loads them itself, with the module
`peimage`, and this module takes applications but no drivers. The GRUB in our virtual machines had been put together for the tests,
without it. After `rmmod peimage` the same file works, in the virtual machines and on the real PC.

Other PCs would have fared worse. On Ubuntu 24.04 and Debian 13 the module does not recover from such a refusal, and GRUB cannot
load Linux either.

## The fifth surprise

The same evening the owner connected a graphics card, an RTX 3090, to the OCuLink port. Now GRUB refused to start Windows: core 1
"could not be hidden". But it was hidden. With the card in place, this BIOS puts the table of processors 4 KB lower in memory. The
driver looks for the table in every start, so it had found it there. The GRUB script on this PC was still the first one, older
than this repository. It looked at a fixed address, found something else, and raised a false alarm.

The script in this repository knows no addresses, it asks the driver. With it Windows started, with the card and seven cores.

## What we do not know

- **Why the core broke.** In late September and early October the emergency thermal protection of the processor tripped. Core 5
  has a weakness too: one line of its L1 cache fails, and error correction repairs the data. The processor itself rates cores 1
  and 5 as its two fastest. It looks like wear, but that is a guess.
- **Whether it will get worse.** hidecore repairs nothing. If another core fails, it can be hidden in the same way.

## What we would do sooner next time

1. Read the processor number in the first trace of every crash, not in the last one.
2. Make Linux keep early panics: on Ubuntu, add `efi_pstore` to `/etc/initramfs-tools/modules` and run `update-initramfs -u`.
3. Try the disks and the memory in another PC. That separates the box from everything else.
4. Treat a parameter that helps, like `idle=poll`, as a clue and not as a cure.
5. Test with the GRUB that people have on their disks, not with one put together for the tests.
6. Look the table up in every start and never write its address down: one more card in the PC can move it.

## Who is "we"

The owner of the PC, who swapped the hardware, watched the screen, and made the decisions; and Claude, an AI model by
Anthropic, which read the logs, studied the firmware, and wrote the code and this text.
