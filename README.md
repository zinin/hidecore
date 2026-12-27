🇬🇧 English | [🇷🇺 Русский](README.ru.md)

# hidecore

**One core of your processor is broken, the PC crashes while it starts, and the BIOS cannot switch off a single core. hidecore
hides that core from Linux and Windows. The PC works again, with one core less.**

hidecore is a small UEFI driver. The firmware starts it from the disk before any boot loader, so it does not matter which
system you start or how. The operating systems need no changes, and the BIOS is not reflashed: hidecore is a file on the disk and
one entry in the firmware's list of drivers.

It was made for a GMKtec NucBox M7 Ultra mini PC (Ryzen 7 PRO 6850U) that crashed on almost every start:

| Core 1 | Windows 11 | Linux |
|---|---|---|
| visible | 0 of 3 starts | 0 of 2 starts |
| hidden | 12 of 12 | 11 of 11 |

In seven of the twenty-three starts with the core hidden, GRUB had hidden it with a few commands; in the other sixteen the driver
did. One of these came after a night switched off.

How we found the broken core, and the surprises the BIOS had for the driver: **[the whole story](docs/story.md)**.

> **State of the project.** Version 2.0 has run on one real PC so far, the owner's: the firmware has started it there with Linux
> and with Windows, and GRUB with Linux. Everything else has been tested in virtual machines, with Linux.

## Is this your case?

A broken core is likely if most of this is true:

- The BIOS and the boot menu work. The crash or the freeze comes in the first seconds of the start of the operating system. A
  system that gets through the start mostly works.
- Both Windows and Linux crash, and the messages vary: `IRQL_NOT_LESS_OR_EQUAL`, `HYPERVISOR_ERROR`,
  `KERNEL_SECURITY_CHECK_FAILURE`, page faults, panics in random places.
- memtest86+ finds no errors. Other memory, another disk, a new BIOS version do not help.
- Linux starts every time with the kernel parameter `idle=poll`.

This is a suspicion and not a proof. The proof is that the crashes stop when the core is hidden.

hidecore cannot help if the PC crashes before the operating system starts, or if the broken core is the one the PC starts on
(usually core 0): that core cannot be hidden.

## Find the broken core

1. **Get Linux to start.** A live system on a USB stick will do. In the GRUB menu press `e`, add `idle=poll` to the end of the
   line that begins with `linux`, press Ctrl+X. If that does not help, try `maxcpus=1`.
2. **Look for processor numbers in the traces of old crashes:**
   ```bash
   sudo grep -rhE 'CPU: [0-9]+ ' /var/lib/systemd/pstore/            # saved kernel panics
   journalctl -k | grep -E 'CPU: [0-9]+ |mce:|Hardware Error'        # warnings of this start; with -b -1, of the last one
   ```
   In Windows look for WHEA-Logger events in the system log, some of them name an APIC ID.
3. **Trust the first trace of every crash.** The broken core spoils data, and a healthy core may stumble over it later. In our
   logs all the first traces came from CPU 2 and CPU 3, but Windows crashed on five different processors.
4. **Find out the APIC ids of that core.** hidecore needs them, and they are not always the same as the CPU numbers in Linux. Here
   is another PC, where CPU 2 has APIC id 4:
   ```
   $ ./hidecore.sh list
   core   CPUs       APIC ids
   0      0,8        0,1        the PC starts on this core, it cannot be hidden
   1      1,9        2,3
   2      2,10       4,5
   ```
   If Linux runs with `maxcpus=1`, use `sudo ./hidecore.sh list`: it also prints the APIC ids of all processors in the order of
   their CPU numbers. The first one belongs to CPU 0, the third one to CPU 2.

No traces at all? Hide the cores one after another. With eight cores that takes seven attempts at most.

## Install

You need a PC with UEFI and an x86-64 processor, **Secure Boot switched off** (the driver is not signed), and Linux, at least from
a USB stick. The commands are for Ubuntu and Debian. We have built the driver on Ubuntu 24.04 and 26.04, Debian 13, and Arch Linux.
`efibootmgr` must be version 18 or newer.

If Windows on this PC uses BitLocker, have the recovery key ready: the driver changes what the TPM measures. Also switch off
Fast Startup in Windows: it resumes a saved session, and that session remembers all the cores.

1. Get the driver. In the archive of the [latest release](https://github.com/zinin/hidecore/releases/latest) it is ready for use:
   ```bash
   sudo apt install efibootmgr wget
   wget https://github.com/zinin/hidecore/releases/latest/download/hidecore.tar.gz
   tar xf hidecore.tar.gz
   cd hidecore
   ```
   Or build it yourself:
   ```bash
   sudo apt install build-essential gnu-efi efibootmgr git
   git clone https://github.com/zinin/hidecore
   cd hidecore
   make
   ```
2. Try it. With `--once` the firmware starts the driver only one time. The driver switches its own entry off before doing
   anything else, so if the PC hangs, turn the power off and on, and the next start goes without it:
   ```bash
   sudo ./hidecore.sh install --once 2,3      # the APIC ids of your broken core
   sudo reboot
   sudo ./hidecore.sh status                  # "This start was the trial." "Threads with APIC ids 2,3 are hidden."
   ```
   If the PC hung or restarted by itself before the boot menu, the driver does not suit it: `sudo ./hidecore.sh remove`.
3. Install it for good:
   ```bash
   sudo ./hidecore.sh install                 # the same ids as last time
   ```
   Run this during the start in which the trial has worked; in a later start the script asks for the ids again, because it can no
   longer know how the trial ended.
4. Restart several times without `idle=poll`, also after a night switched off. If the crashes are back, it is another core or
   not a core at all.

From a live system, mount the EFI system partition of the PC first and name it: `sudo mount /dev/nvme0n1p1 /mnt`, then
`sudo ./hidecore.sh install --once --esp /mnt 2,3`.

**After a BIOS update or reset, and after moving the disk to another slot, run `sudo ./hidecore.sh install` again.** The firmware
keeps the entry in its own memory, together with the full path to the disk.

If you switch SMT or single cores on or off in the BIOS, the APIC ids may move to other cores. The driver notices that the number of
threads is different and does nothing. Find the ids again with `hidecore.sh list` and install with them.

A new version or other ids can be tried with `--once` too: the installed driver and its settings stay in place. In that one start
the trial works instead of the installed driver: if it hides nothing, all cores are visible. To remove the driver:
`sudo ./hidecore.sh remove`.

### GRUB as the second line of defence

If the firmware forgets the driver, the broken core comes back without a warning. If your PC starts through GRUB, let GRUB check:

```bash
sudo cp grub/05_hidecore /etc/grub.d/
sudo update-grub
```

GRUB then starts the driver itself if the firmware has not done so. This is also the way to go if your firmware does not start
drivers from disks at all. In virtual machines it works with the GRUB of Ubuntu 24.04 and 26.04, Debian 13 and Fedora 43.

If the core cannot be hidden, the menu gets the variable `safe_idle` with the value `idle=poll`. To start Linux with it, add it to
this line in `/etc/default/grub`, in single quotes, and run `sudo update-grub` again:

```
GRUB_CMDLINE_LINUX='${safe_idle}'
```

The menu remembers the name of the PC, so that the driver is not started on another one. A BIOS update may change that name, so run
`sudo update-grub` after it, too.

**If your firmware does not start drivers**, a trial with `--once` never happens: even after the restart `hidecore.sh status` says
"The firmware has not started the trial yet." Do not copy `05_hidecore` yet, because GRUB would start the driver every time and
before the menu. Start it once by hand first:

1. `sudo ./hidecore.sh install 2,3` puts the driver and its settings on the disk.
2. Restart, press `c` in the GRUB menu and type:
   ```
   search --file --set=root /EFI/hidecore/hidecore.efi
   rmmod peimage
   chainloader /EFI/hidecore/hidecore.efi now
   boot
   ```
   The second command is for Debian and Ubuntu: their GRUB refuses drivers as long as this module is loaded. If yours answers "no
   such module", just go on. If the prompt comes back after `boot` without an error, the core is hidden: press Esc and start the
   system. If the PC hangs, switch it off and on: nobody starts the driver again.
3. If `sudo ./hidecore.sh status` shows `now=hidden`, copy `05_hidecore` as described above.

## If the PC does not start any more

The firmware skips the driver if its file is missing. So take out the disk, connect it to another PC and delete the folder
`EFI/hidecore` from the EFI system partition. Or start Linux from a USB stick with that disk disconnected, and delete the entry:
`sudo efibootmgr --driver` shows its number, `sudo efibootmgr --driver --bootnum 0000 --delete-bootnum` deletes it.

If GRUB starts the driver and the PC hangs before the menu, start Linux from a USB stick and delete the folder `EFI/hidecore` from
the EFI system partition of the disk: GRUB goes on without the driver then.

## How it works

An operating system does not look for processors by itself. It reads their list from the ACPI table MADT, which the firmware
prepares in memory. hidecore clears the flag "enabled" of the listed threads and corrects the checksum. The change lives until the
next restart, when the driver makes it again.

```mermaid
flowchart LR
    A["The firmware connects<br>the devices"] --> B["It starts hidecore.efi<br>(Driver0000)"]
    B --> C["It publishes<br>the list of processors"]
    C --> D["hidecore marks<br>the broken core as absent"]
    D --> E["GRUB, Windows Boot Manager,<br>USB stick ..."]
    E --> F["Linux or Windows<br>sees 7 cores"]
```

The driver would rather do nothing than guess. It changes the table only if the settings file is clear, the processor and the number
of threads are the ones named there, the PC has a single table of processors with a correct checksum, all the threads to hide are in
it, and the PC does not start on one of them. Otherwise the PC starts as usual, with all cores.

The table is not always there when the driver starts, and firmware may write it anew. So the driver checks it three times: when it
starts, when the firmware is ready to boot, and when the firmware loads the next file. `hidecore.sh status` shows what happened.
This line is from the NucBox:

```
hidecore 2.0: load=no-madt image=no-madt ready=hidden image=already patched=1 threads=16 apic=2,3 madt=0x92f58000
```

| Word | Meaning |
|---|---|
| `load`, `ready`, `image` | when: the driver starts, the firmware is ready to boot, a file is loaded |
| `now` | the driver was started by GRUB and not by the firmware |
| `hidden`, `already` | the threads have been hidden at this step; were hidden before |
| `no-acpi`, `no-madt` | the table is not there yet, or the list of ACPI tables is damaged; the next step tries again |
| `no-cpu`, `other-cores`, `bad-table`, `many-tables`, `refused` | not all of these threads exist; another number of threads than at the installation; the table is damaged; the PC has several tables of processors and it is not known which one the system reads; the PC starts on one of these threads. Nothing was changed |
| `stopped=` | the driver did not begin: `no-config` or `bad-config`, the settings are missing or unclear; `other-cpu`, they are for another processor; `trial-failed`, a trial could not switch its entry off |
| `patched` | how many times the table was changed; more than 1 means that the firmware wrote it anew |
| `threads` | how many threads the PC has, with the hidden ones |
| `apic` | APIC ids of the threads the driver is to hide |

The settings lie next to the driver, in `EFI/hidecore/hidecore.cfg`:

```
cpu=AMD Ryzen 7 PRO 6850U with Radeon Graphics
threads=16
apic=2,3
```

## Limits and risks

- **It is a way around, not a repair.** A processor that has lost one core may lose another. Keep backups, and check your files: a
  core that corrupts data may have damaged them.
- **A driver that hangs stops the PC before the boot menu.** That is what `--once` is for. The way back is described above.
- **The firmware itself may still use the hidden core**, for example in system management mode.
- **Not every firmware starts drivers from disks.** It is a part of the UEFI specification, but we know only two that do: AMI Aptio V in
  the NucBox M7 Ultra and OVMF in virtual machines. If yours does not, use GRUB.
- **Not tested:** sleep and hibernation, Intel processors, several processors on one board.
- There is no warranty of any kind, see the [license](LICENSE).

Did it help on your PC, or did it not? Please [open an issue](https://github.com/zinin/hidecore/issues) and name the processor, the
board, the BIOS version, and the output of `hidecore.sh status`.

## Tests

```bash
make lint      # shellcheck
make test      # the settings file, the table (real, damaged, and 600 thousand random ones), the installer, the GRUB script
make vm-test   # the driver, the installer and GRUB in virtual machines with UEFI firmware, a few minutes
```

`make lint` needs `shellcheck`, `make vm-test` needs
`ovmf qemu-system-x86 qemu-utils mtools gdisk dosfstools busybox-static grub-efi-amd64-bin grub-common cpio zstd`. Among the cases
are firmware that publishes the table late or writes it anew, damaged settings, a wrong processor, and firmware that has forgotten
the driver.

## Similar projects and reports

- [Windows-Selective-CPU-Exclusion](https://github.com/GamerxD01/Windows-Selective-CPU-Exclusion): the same idea for a Ryzen 5
  6600H, with a separate GRUB that replaces the table. A report without code.
- [bc250-smart-core-unlock](https://github.com/aurora-0025/bc250-smart-core-unlock): unlocks the cores of the AMD BC-250 and hides
  the bad ones in the same table.
- A [Ryzen 7 7735HS](https://discussion.fedoraproject.org/t/repeated-kernel-panics-cpu-watchdog-timeouts-and-power-profile-freezes-on-ryzen-7-7735hs-also-occurring-on-windows-11/209002)
  whose three panics all came from CPU 6, and a [Ryzen 7 6800H](https://bbs.archlinux.org/viewtopic.php?id=314842) that crashes
  while starting. Nobody has confirmed the cause in these two threads.

## Made with AI

The code, the tests and these texts were written by Claude, an AI model by Anthropic. The owner of the PC made the decisions and did
everything that takes a pair of hands.

## License

[MIT](LICENSE). The driver also contains a little code of gnu-efi, see [NOTICE](NOTICE).
