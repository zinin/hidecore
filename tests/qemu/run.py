#!/usr/bin/env python3
"""Tests of hidecore in QEMU with OVMF: a real UEFI boot, the Driver#### entry, the installer, and Linux at the end.

Each case is a chain of starts of the same machine: its disk and UEFI variables survive between them. Linux prints how many
processors it sees, and the script compares that with the expectation. A case may begin where another one ended (after), so
the installation is not repeated. Run: make vm-test, or tests/qemu/run.py [part of a case name ...].

By default everything is emulated in one thread. ACCEL=kvm is faster, but on the author's PC machines under KVM sometimes hung
in the firmware, even without the driver.
"""
import glob
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
BUILD = os.path.join(ROOT, "build")
OUT = os.path.join(BUILD, "qemu")
OVMF = "/usr/share/OVMF"
# The signed GRUB of Debian and Ubuntu always contains this module: its own loader of EFI files, which refuses drivers. The GRUB of
# the test machines contains it too, if this distribution has it.
PEIMAGE = os.path.exists("/usr/lib/grub/x86_64-efi/peimage.mod")
ACCEL = os.environ.get("ACCEL", "tcg,thread=single")  # with several threads the Linux kernel crashes now and then
JOBS = int(os.environ.get("JOBS", min(8, os.cpu_count() or 1)))
BOOT_TIMEOUT = int(os.environ.get("BOOT_TIMEOUT", "60"))

CPU = "AMD Ryzen 7 PRO 6850U with Radeon Graphics"
OTHER_CPU = "AMD Ryzen 7 8845HS w/ Radeon 780M Graphics"
PRODUCT = "Test PC"
ESP_ID = "1234-ABCD"
SMP = "4,sockets=1,cores=2,threads=2"
GAPS = "6,sockets=2,cores=3,threads=1"  # APIC ids 0, 1, 2, 4, 5, 6: the sixth processor is not number 5
FOUR_CORES = "8,sockets=1,cores=4,threads=2"
ALL = set(range(4))
HIDDEN = ALL - {2, 3}
EIGHT = set(range(8))
# Started by GRUB. With peimage it is GRUB that loads the kernel afterwards, so the driver does not see one more file (image=).
NOW = r"now=hidden patched=1 .*" if PEIMAGE else r"now=hidden image=already patched=1 .*"


def boot(step="check", *, cpus=None, status=None, trial="", before=None, active=None, order=None, files=None, output=None,
         grub=None, idle="", manual=False, bare=False, **machine):
    """One start of the machine: the step to do inside and what must be visible there.

    cpus is the set of APIC ids that Linux sees; status and trial are what the driver reports, "" if it was not started, or not
    as a trial; before and order are DriverOrder before and after the step, active is the list of enabled Driver#### entries
    before it; files is what lies in EFI/hidecore after the step; output is a part of the step's output. grub switches
    grub/05_hidecore on in the boot menu, its value is the expected $hidecore, idle is the expected $safe_idle; bare does it in a
    GRUB without the module peimage. manual runs the GRUB commands from README.md instead and expects GRUB to continue afterwards.
    """
    return {"step": step, "cpus": cpus, "says": {"status": status, "trial": trial}, "output": output,
            "menu": "manual" if manual else ("bare" if bare else "grub") if grub else "plain", "machine": machine,
            "same": {"boot_order": "same", "order_before": before, "active": active, "order_after": order,
                     "files": files, "grub": "manual" if manual else grub, "idle": idle if grub else None}}


def case(*boots, after=None):
    return {"boots": boots, "after": after}


CASES = {
    # Without the driver the machine must see all processors, otherwise the other checks mean nothing.
    "install": case(
        boot("install 2,3", cpus=ALL, status="", before="", order="0000", files="hidecore.cfg hidecore.efi",
             # AMI firmware needs the complete path, from PciRoot on
             output=r"Driver0000\* hidecore: .*\tPciRoot\((.*\n)*.*2,3 are visible")),
    "the driver works; install again with the same ids": case(
        boot("install", cpus=HIDDEN,
             status=r"load=hidden ready=already image=already patched=1 threads=4 apic=2,3 madt=0x[0-9a-f]+",
             before="0000", order="0001", files="hidecore.cfg hidecore.efi", output=r"2,3 are hidden"),
        boot("status", cpus=HIDDEN, status=r"load=hidden .*", output=r"2,3 are hidden"),
        after="install"),
    "half of a hidden core is refused": case(
        boot("fails: install 2", cpus=HIDDEN, status=r"load=hidden .* apic=2,3 .*",
             output=r"threads 2,3 are one core, name all of them"),
        boot(cpus=HIDDEN, status=r"load=hidden .* apic=2,3 .*"),
        after="install"),
    "remove": case(
        boot("remove", cpus=HIDDEN, before="0000", order="", files=""),
        boot(cpus=ALL, status="", before=""),
        after="install"),
    "list of cores": case(boot("list", cpus=ALL, output=r"\| 0 +0,1 +0,1 .*\n\| 1 +2,3 +2,3\n")),
    "the broken core is switched off in Linux": case(
        boot("switched-off", cpus=ALL, smp="4,maxcpus=8,sockets=1,cores=4,threads=2",
             output=r"\| 0 +0,1 +0,1 .*\n\| .*switched off.*\n"
                    r"\| APIC ids of all processors, in the order of their CPU numbers: 0 1 2 3\n(.*\n)*"
                    r"\| Run it with sudo to see the APIC ids of all processors\.\n(.*\n)*"
                    r"\| hidecore: threads 2,3 are one core, name all of them\n(.*\n)*.*2,3 are visible"),
        boot(cpus=HIDDEN, status=r"load=hidden .*", smp="4,maxcpus=8,sockets=1,cores=4,threads=2")),
    "APIC ids are not CPU numbers": case(
        boot("install 5", cpus={0, 1, 2, 4, 5, 6}, smp=GAPS, output=r"5 are visible"),
        boot("list", cpus={0, 1, 2, 4, 6}, smp=GAPS, output=r"\| 1/0 +3 +4\n\| 1/2 +4 +6\n\| .*has hidden")),
    "commands that must be refused": case(boot("refuse", order="", files="", output=r"at most 64")),
    "EFI partition mounted elsewhere": case(
        boot("elsewhere", cpus=ALL, order="0000", files="hidecore.cfg hidecore.efi"),
        boot(cpus=HIDDEN, status=r"load=hidden .*")),
    "full EFI partition": case(boot("full-esp", cpus=ALL, order="", files="")),
    "firmware ignores DriverOrder": case(
        boot("no-order", cpus=ALL, order="", output=r"did not accept the new entry")),
    "blanks in the settings file": case(
        boot("spaced-settings", cpus=HIDDEN, status=r"load=hidden .*", output=r"2,3 are hidden"),
        boot(cpus=HIDDEN, status=r"load=hidden .*"),
        after="install"),

    "trial: one start, then without the driver": case(
        boot("install --once 2,3", cpus=ALL, status="", order="0000", files="trial.cfg trial.efi",
             output=r"The firmware has not started the trial yet\."),
        boot("status", cpus=HIDDEN, status="", trial=r"load=hidden ready=already image=already patched=1 threads=4 .*",
             before="0000", active="", output=r"This start was the trial\.\n(.*\n)*.*2,3 are hidden"),
        boot("status", cpus=ALL, status="", before="0000", active="", output=r"trial has not worked(.*\n)*.*2,3 are visible"),
        boot("fails: install", cpus=ALL, status="", before="0000", active="",
             output=r"the trial has not hidden the threads 2,3 during this start; to install them for good all the same, name them")),
    "trial, then for good": case(
        boot("install --once 2,3", cpus=ALL, status="", order="0000"),
        boot("install", cpus=HIDDEN, status="", trial=r"load=hidden .*", active="", order="0001",
             files="hidecore.cfg hidecore.efi",
             output=r"What the trial did during this start:\n\|   hidecore .*load=hidden .*\n"
                    r"\| This start was the trial\.\n(.*\n)*.*2,3 are hidden"),
        boot(cpus=HIDDEN, status=r"load=hidden .*", active="0001")),
    "a trial does not touch the installed driver": case(
        boot("install --once", cpus=HIDDEN, order="0001,0000", files="hidecore.cfg hidecore.efi trial.cfg trial.efi"),
        # the trial comes first, then the firmware loads the installed driver, and that is the step "image"
        boot(cpus=HIDDEN, status="", trial=r"load=hidden image=already ready=already patched=1 .*", active="0000",
             grub="hidden"),
        boot(cpus=HIDDEN, status=r"load=hidden .*", active="0000", grub="hidden"),
        after="install"),
    "one core after another": case(  # while a core is hidden, the PC still has eight threads
        boot("install --once 2,3", cpus=EIGHT, smp=FOUR_CORES),
        boot("install --once 4,5", cpus=EIGHT - {2, 3}, status="", trial=r"load=hidden .*", smp=FOUR_CORES),
        boot("install", cpus=EIGHT - {4, 5}, status="", trial=r"load=hidden .* threads=8 .*", smp=FOUR_CORES),
        boot(cpus=EIGHT - {4, 5}, status=r"load=hidden .*", smp=FOUR_CORES)),
    "install with four cores": case(boot("install 2,3", cpus=EIGHT, smp=FOUR_CORES)),
    "a forgotten trial does not replace the installed settings": case(
        boot("install --once 4,5", cpus=EIGHT - {2, 3}, status=r"load=hidden .*", smp=FOUR_CORES, output=r"2,3 are hidden"),
        boot("status", cpus=EIGHT - {4, 5}, status="", trial=r"load=hidden .*", smp=FOUR_CORES, output=r"4,5 are hidden"),
        boot("install", cpus=EIGHT - {2, 3}, status=r"load=hidden .*", smp=FOUR_CORES,
             output=r"\| Settings:\n\| +cpu=.*\n\| +threads=8\n\| +apic=2,3\n"),
        after="install with four cores"),
    "GRUB: a trial with more cores than are installed": case(
        boot("install --once 2,3,4,5", cpus=EIGHT - {2, 3}, status=r"load=hidden .*", smp=FOUR_CORES),
        boot(cpus={0, 1, 6, 7}, status="", trial=r"load=hidden .*", grub="hidden", smp=FOUR_CORES),
        after="install with four cores"),
    "firmware variable storage is full during install": case(
        boot("full-vars", cpus=EIGHT - {2, 3}, status=r"load=hidden .* apic=2,3 .*", smp=FOUR_CORES,
             before="0000", order="0000", files="hidecore.cfg hidecore.efi",
             output=r"Could not prepare Driver variable: No space left on device"),
        boot(cpus=EIGHT - {2, 3}, status=r"load=hidden .* apic=2,3 .*", smp=FOUR_CORES),
        after="install with four cores"),
    "a trial leaves other drivers alone": case(
        boot("sim-late-once", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status="", trial=r"load=no-madt ready=hidden .*", before="0000,0001", active="0000")),
    "a trial that cannot switch itself off": case(
        boot("sim-full-once", cpus=ALL, order="0000,0001"),
        boot(cpus=ALL, status="", trial="stopped=trial-failed", active="0000 0001")),
    "the trial fails, the installed driver works": case(
        boot("sim-full-both", cpus=ALL, order="0000,0002,0001"),
        boot("status", cpus=HIDDEN, status=r"load=hidden .*", trial="stopped=trial-failed",
             output=r"trial has not worked(.*\n)*.*2,3 are hidden")),
    "trial when the firmware drops load options": case(
        boot("sim-nooptions-once", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status="", trial=r"load=hidden .*", active="0000"),
        boot(cpus=ALL, status="", trial="")),

    # The driver must stand aside and must not disturb the boot.
    "no settings file": case(
        boot("delete-settings", cpus=HIDDEN, files="hidecore.efi"),
        boot(cpus=ALL, status="stopped=no-config"),
        after="install"),
    "damaged settings file": case(
        boot("damage-settings", cpus=HIDDEN),
        boot(cpus=ALL, status="stopped=bad-config"),
        after="install"),
    "no driver file": case(
        boot("delete-driver", cpus=HIDDEN, files="hidecore.cfg", order="0000"),
        boot(cpus=ALL, status="", before="0000"),
        after="install"),
    "another processor": case(boot("fails: install", cpus=ALL, status="stopped=other-cpu", cpu=OTHER_CPU), after="install"),
    "another number of cores": case(
        boot("install 4,5", cpus=EIGHT, smp=FOUR_CORES),
        boot("fails: install", cpus=set(range(6)), smp="6,sockets=1,cores=3,threads=2",
             status=r"load=other-cores ready=other-cores image=other-cores patched=0 .*")),
    "only two threads": case(
        boot("status", cpus={0, 1}, status=r"load=no-cpu ready=no-cpu image=no-cpu patched=0 .*",
             smp="2,sockets=1,cores=1,threads=2",
             output=r"There are no threads with APIC ids 2,3 in the ACPI table of processors\."),
        after="install"),
    "the settings name the core the PC starts on": case(
        boot("hide-boot-core", cpus=HIDDEN),
        boot(cpus=ALL, status=r"load=refused ready=refused image=refused patched=0 .*"),
        after="install"),
    "no ACPI": case(  # how many processors Linux finds then does not matter
        boot(status=r"load=no-acpi ready=no-(acpi|madt) image=no-(acpi|madt) patched=0 .*", machine="q35,acpi=off"),
        after="install"),

    # Inconvenient firmware (tests/qemu/fwsim.c). If it is earlier in DriverOrder, its ReadyToBoot handler runs after ours.
    "the table appears on ReadyToBoot": case(
        boot("sim-late-first", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status=r"load=no-madt ready=hidden image=already patched=1 .*")),
    "the table appears after ReadyToBoot": case(
        boot("sim-Late-first", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status=r"load=no-madt ready=no-madt image=hidden( image=already)? patched=1 .*")),
    "firmware brings the core back on ReadyToBoot": case(
        boot("sim-restore-first", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status=r"load=hidden ready=hidden image=already patched=2 .*")),
    "firmware brings the core back after ReadyToBoot": case(
        boot("sim-Restore-first", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status=r"load=hidden ready=already image=hidden( image=already)? patched=2 .*")),
    "firmware brings the core back, our driver is first": case(
        boot("sim-restore-last", cpus=ALL, order="0001,0000"),
        boot(cpus=HIDDEN, status=r"load=hidden image=already ready=hidden image=already patched=2 .*")),
    "damaged XSDT checksum before ReadyToBoot": case(
        boot("sim-xsdt-first", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status=r"load=no-acpi ready=hidden image=already patched=1 .*")),
    "damaged RSDP checksum before ReadyToBoot": case(
        boot("sim-pointer-first", cpus=ALL, order="0000,0001"),
        boot(cpus=HIDDEN, status=r"load=no-acpi ready=hidden image=already patched=1 .*")),
    "incomplete table before ReadyToBoot": case(
        boot("sim-incomplete-first", cpus=ALL, order="0000,0001"),
        boot("install", cpus=HIDDEN, status=r"load=other-cores ready=hidden image=already patched=1 threads=4 .*")),
    "SMT switched off in the BIOS": case(
        boot("sim-smt-first", cpus=ALL, order="0000,0001"),
        boot("status", cpus={0, 2}, status=r"load=other-cores ready=other-cores image=other-cores patched=0 threads=3 .*",
             output=r"Threads with APIC ids 3 are hidden\.\n\| Threads with APIC ids 2 are visible\."),
        boot("install 2", cpus={0, 2}),
        # install puts the new entry before fwsim in DriverOrder, so SMT is switched off after load and hidden on ReadyToBoot
        boot(cpus={0}, status=r"load=other-cores image=other-cores ready=hidden image=already patched=1 threads=2 .*")),
    "firmware brings the core back on every loaded file": case(
        boot("sim-always-first", cpus=ALL, order="0000,0001"),
        # the files are our driver itself, GRUB, the driver once more from GRUB, and the kernel if GRUB leaves it to the firmware
        boot(cpus=HIDDEN, status=rf"load=hidden ready=already image=hidden patched={3 if PEIMAGE else 4} .*", grub="hidden")),
    "several tables of processors": case(
        boot("sim-twin-first", cpus=ALL, order="0000,0001"),
        boot("fails: install 2,3", cpus=ALL,
             status=r"load=many-tables ready=many-tables image=many-tables patched=0 .*",
             output=r"several ACPI tables of processors")),

    # The second line of defence, grub/05_hidecore.
    "GRUB: the firmware has started the driver": case(
        boot(cpus=HIDDEN, status=r"load=hidden ready=already image=already patched=1 .*", grub="hidden"), after="install"),
    "GRUB: the firmware has forgotten the driver": case(
        boot("forget", cpus=HIDDEN, order=""),
        boot(cpus=HIDDEN, status=NOW, before="", grub="hidden"),
        boot(cpus=HIDDEN, status=r"now=hidden image=already patched=1 .*", before="", grub="hidden", bare=True),
        after="install"),
    "GRUB: the driver cannot hide the core": case(
        boot("forget", cpus=HIDDEN, order=""),
        boot(status=r"now=no-cpu patched=0 .*", grub="visible", idle="idle=poll", smp="2,sockets=1,cores=1,threads=2"),
        after="install"),
    "GRUB: neither the firmware's copy nor GRUB's can hide the core": case(
        boot(status=r"load=no-cpu ready=no-cpu image=no-cpu patched=0 .*", grub="visible", idle="idle=poll",
             smp="2,sockets=1,cores=1,threads=2"),
        after="install"),
    "GRUB: another processor": case(
        boot(cpus=ALL, status="stopped=other-cpu", grub="visible", idle="idle=poll", cpu=OTHER_CPU), after="install"),
    "GRUB: the driver has been removed": case(
        boot("remove", cpus=HIDDEN, order="", files=""),
        boot(cpus=ALL, status="", grub="visible", idle="idle=poll"),
        after="install"),
    "GRUB: another computer": case(
        boot("forget", cpus=HIDDEN, order=""),
        boot(cpus=ALL, status="", grub="other", product="Other PC"),
        after="install"),
    "GRUB: manual trial commands from README": case(
        boot("forget", cpus=HIDDEN, order=""),
        # after these commands GRUB does without peimage, and the firmware loads the kernel
        boot(cpus=HIDDEN, status=r"now=hidden image=already patched=1 .*", before="", manual=True),
        after="install"),
}


def sh(*cmd, **kw):
    return subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kw).stdout


def copy_with_libs(prog, root):
    """A program and its libraries, at the same paths as on this PC."""
    files = [prog] + re.findall(r"(/\S+) \(0x", sh("ldd", prog).decode())
    for f in files:
        dst = root + f
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy(os.path.realpath(f), dst)


def build_initrd(kernel):
    root = os.path.join(OUT, "initrd")
    shutil.rmtree(root, ignore_errors=True)
    for d in ("bin", "proc", "sys", "dev", "modules"):
        os.makedirs(os.path.join(root, d))
    shutil.copy("/usr/bin/busybox", root + "/bin/busybox")
    for f in (HERE + "/init", ROOT + "/hidecore.sh", BUILD + "/hidecore.efi", BUILD + "/fwsim.efi"):
        shutil.copy(f, root)
    copy_with_libs("/usr/bin/efibootmgr", root)
    order = []
    for name in ("nvme", "vfat", "nls_iso8859-1", "efivarfs"):
        for line in sh("modprobe", "--show-depends", "-S", kernel, name).decode().splitlines():
            if not line.startswith("insmod"):
                continue  # built into the kernel
            path = line.split()[1]
            ko = os.path.basename(path).removesuffix(".zst")
            if ko in order:
                continue
            order.append(ko)
            if path.endswith(".zst"):
                sh("zstd", "-dqf", path, "-o", f"{root}/modules/{ko}")
            else:
                shutil.copy(path, f"{root}/modules/{ko}")
    with open(root + "/modules/order", "w") as f:
        f.write("\n".join(order) + "\n")
    names = sh("find", ".", cwd=root)
    with open(OUT + "/initrd.img", "wb") as f:
        subprocess.run(["cpio", "--quiet", "-H", "newc", "-o"], input=names, stdout=f, cwd=root, check=True)


def readme_grub_commands(path):
    with open(path) as f:
        text = f.read()
    m = re.search(r"[ \t]*```\n([ \t]*search [^\n]*\n(?:[ \t]*rmmod [^\n]*\n)?[ \t]*chainloader [^\n]*\n[ \t]*boot\n)[ \t]*```", text)
    if not m:
        sys.exit(f"manual GRUB commands not found in {path}")
    return [line.strip() for line in m.group(1).splitlines()]


def build_disk(kernel):
    vmlinuz = f"/boot/vmlinuz-{kernel}"
    with open(OUT + "/vmlinuz", "wb") as f:  # on Ubuntu only root may read the kernel
        subprocess.run([*([] if os.access(vmlinuz, os.R_OK) else ["sudo", "-n"]), "cat", vmlinuz], stdout=f, check=True)
    with open(OUT + "/hidecore.cfg", "wb") as f:
        f.write(sh(ROOT + "/grub/05_hidecore", env=dict(os.environ, HIDECORE_PRODUCT=PRODUCT, HIDECORE_ESP_UUID=ESP_ID)))
    with open(OUT + "/hidecore-noname.cfg", "wb") as f:
        out = sh(ROOT + "/grub/05_hidecore", env=dict(os.environ, HIDECORE_PRODUCT="", HIDECORE_ESP_UUID=ESP_ID))
        if b"smbios" in out:
            sys.exit("05_hidecore checks smbios even when the product name is unknown")
        f.write(out)
    manual = readme_grub_commands(ROOT + "/README.md")
    if manual != readme_grub_commands(ROOT + "/README.ru.md"):
        sys.exit("manual GRUB commands in README.md and README.ru.md differ")
    manual_block = "\n".join("    " + line for line in manual)
    with open(OUT + "/grub.cfg", "w") as f:
        f.write("insmod part_gpt\ninsmod fat\nsearch --no-floppy --file --set=esp /vmlinuz\n"
                "smbios --type 1 --get-string 6 --set hc_version\n"
                "set root=mine\n"
                'if [ "$hc_version" = bare ]; then\n'
                f"    {'rmmod peimage' if PEIMAGE else 'true'}\n"
                "    set hc_version=grub\n"
                "fi\n"
                'if [ "$hc_version" = grub ]; then\n'
                "    source ($esp)/hidecore.cfg\n"
                '    if [ "$root" != mine ]; then set hidecore="changed root"; fi\n'
                'elif [ "$hc_version" = manual ]; then\n'
                f"{manual_block}\n"
                "    set hidecore=manual\n"
                "fi\n"
                "set root=$esp\n"
                "linux /vmlinuz console=ttyS0 quiet panic=5 acpi_force_table_verification hc.grub=$hidecore "
                "hc.idle=$safe_idle\ninitrd /initrd.img\nboot\n")
    for cfg in ("hidecore.cfg", "hidecore-noname.cfg", "grub.cfg"):
        sh("grub-script-check", f"{OUT}/{cfg}")
    peimage = " peimage" if PEIMAGE else ""
    sh("grub-mkstandalone", "-O", "x86_64-efi", "-o", OUT + "/grub.efi", "--modules=part_gpt" + peimage,
       "--install-modules=normal configfile part_gpt part_msdos fat linux chain search search_fs_file search_fs_uuid test smbios"
       " true minicmd" + peimage, f"boot/grub/grub.cfg={OUT}/grub.cfg")
    esp, disk = OUT + "/esp.img", OUT + "/disk.img"
    for path, size in ((esp, 120 << 20), (disk, 124 << 20)):
        with open(path, "wb") as f:
            f.truncate(size)
    sh("mkfs.vfat", "-F", "32", "-i", ESP_ID.replace("-", ""), esp)
    sh("mmd", "-i", esp, "::/EFI", "::/EFI/BOOT")
    sh("mcopy", "-i", esp, OUT + "/grub.efi", "::/EFI/BOOT/BOOTX64.EFI")
    sh("mcopy", "-i", esp, OUT + "/vmlinuz", OUT + "/initrd.img", OUT + "/hidecore.cfg", "::/")
    sh("sgdisk", "-n", "1:2048:+120M", "-t", "1:ef00", disk)
    sh("dd", "if=" + esp, "of=" + disk, "bs=1M", "seek=1", "conv=notrunc,sparse")


def power_on(work, n, b):
    """Start the machine, wait for the end of the step and return its output."""
    m = b["machine"]
    log = f"{work}/serial-{n}.log"
    smbios = {"manufacturer": "hidecore", "product": m.get("product", PRODUCT), "version": b["menu"],
              "serial": b["step"].replace(",", ",,")}
    qemu = subprocess.Popen(
        ["qemu-system-x86_64", "-machine", m.get("machine", "q35"), "-accel", ACCEL, "-m", "512",
         "-cpu", f"max,model-id={m.get('cpu', CPU)}", "-smp", m.get("smp", SMP),
         "-smbios", "type=1," + ",".join(f"{k}={v}" for k, v in smbios.items()),
         "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={OVMF}/OVMF_CODE_4M.fd",
         "-drive", f"if=pflash,format=raw,unit=1,file={work}/vars.fd",
         "-drive", f"if=none,id=d0,format=qcow2,file={work}/disk.qcow2", "-device", "nvme,drive=d0,serial=TEST",
         "-nic", "none", "-display", "none", "-monitor", "none", "-no-reboot", "-serial", f"file:{log}"],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    text, end = "", time.monotonic() + BOOT_TIMEOUT
    try:
        while "@@END" not in text and time.monotonic() < end and qemu.poll() is None:
            time.sleep(0.2)
            if os.path.exists(log):
                with open(log, errors="replace") as f:
                    text = f.read()
    finally:
        qemu.terminate()  # not kill: what the machine wrote to its disk might get lost
        try:
            err = qemu.communicate(timeout=10)[1].decode()
        except subprocess.TimeoutExpired:
            qemu.kill()
            err = qemu.communicate()[1].decode()
    if "@@END" not in text:
        raise RuntimeError(f"the machine did not get to the end in {BOOT_TIMEOUT} s, log {log}\n{err}{text[-1500:]}")
    return text.replace("\r", "").split("@@BEGIN\n")[-1].split("@@END")[0]


def problems(b, text):
    """What the machine saw differently from the expectation."""
    seen = dict(re.findall(r"^(\w+)=(.*)$", text, re.M))
    bad = []
    cpus = {int(x) for x in seen["apic"].split()}
    if b["cpus"] is not None:
        if cpus != b["cpus"] or int(seen["cpus"]) != len(b["cpus"]):
            bad.append(f"processors: {sorted(cpus)} ({seen['cpus']} in all), expected {sorted(b['cpus'])}")
        madt = bytes.fromhex(seen["madt"])
        if not madt or sum(madt) & 255:
            bad.append("wrong checksum of the table")
        if seen["acpi_warnings"]:
            bad.append(f"Linux complains about ACPI: {seen['acpi_warnings']}")
    for key, want in b["says"].items():
        if want is not None and not re.fullmatch(r"hidecore [\w.-]+: " + want if want else "", seen[key]):
            bad.append(f"{key} of the driver: \"{seen[key]}\", expected \"{want}\"")
    for key, want in b["same"].items():
        if want is not None and seen[key] != want:
            bad.append(f"{key}: \"{seen[key]}\", expected \"{want}\"")
    if seen["rc"] != "0":
        bad.append(f"the step ended with code {seen['rc']}:\n{text}")
    elif b["output"] and not re.search(b["output"], text):
        bad.append(f"no \"{b['output']}\" in the output:\n{text}")
    return bad, seen


def run_case(name, parent, vm_slots, results):
    work, started = tempfile.mkdtemp(prefix="case-", dir=OUT), time.monotonic()
    if parent:
        for f in ("vars.fd", "disk.qcow2"):
            shutil.copy(f"{parent}/{f}", work)
    else:
        shutil.copy(OVMF + "/OVMF_VARS_4M.fd", work + "/vars.fd")
        sh("qemu-img", "create", "-q", "-f", "qcow2", "-b", OUT + "/disk.img", "-F", "raw", work + "/disk.qcow2")
    lines, ok = [], True
    for n, b in enumerate(CASES[name]["boots"], 1):
        try:
            with vm_slots:
                bad, seen = problems(b, power_on(work, n, b))
            info = f"{seen['cpus']} processors; {seen['trial'] + seen['status'] or 'the driver was not started'}"
        except (RuntimeError, KeyError, ValueError) as e:
            bad, info = [f"{type(e).__name__}: {e}"], "failure"
        ok &= not bad
        lines.append(f"    start {n} ({b['step']}): {info}")
        lines += [f"      WRONG: {x}" for x in bad]
        if bad:
            break
    results[name] = ok
    if not ok:
        lines.append(f"    logs: {work}")
    print(f"{'ok  ' if ok else 'BAD '} {name} ({time.monotonic() - started:.0f} s)\n" + "\n".join(lines), flush=True)
    children = [threading.Thread(target=run_case, args=(c, work, vm_slots, results)) for c in CASES
                if ok and CASES[c]["after"] == name and c in results]
    for t in children:
        t.start()
    for t in children:
        t.join()
    if ok:
        shutil.rmtree(work)


def main():
    kernel, started = platform.release(), time.monotonic()
    chosen = {c for c in CASES if not sys.argv[1:] or any(a in c for a in sys.argv[1:])}
    chosen |= {CASES[c]["after"] for c in chosen} - {None}
    if not chosen:
        sys.exit("no such cases, there are:\n  " + "\n  ".join(CASES))
    os.makedirs(OUT, exist_ok=True)
    for old in glob.glob(OUT + "/case-*"):
        shutil.rmtree(old)
    build_initrd(kernel)
    build_disk(kernel)
    results, vm_slots = dict.fromkeys(chosen), threading.Semaphore(JOBS)
    roots = [threading.Thread(target=run_case, args=(c, None, vm_slots, results)) for c in chosen if not CASES[c]["after"]]
    for t in roots:
        t.start()
    for t in roots:
        t.join()
    outcome = list(results.values())
    print(f"{len(outcome)} cases: {outcome.count(True)} ok, {outcome.count(False)} bad, {outcome.count(None)} not run; "
          f"{time.monotonic() - started:.0f} s")
    sys.exit(outcome.count(True) != len(outcome))


if __name__ == "__main__":
    main()
