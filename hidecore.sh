#!/bin/sh
# Installs the hidecore UEFI driver and shows what it does. Run it as root, in Linux, on the PC with the broken core.
#
#   hidecore.sh list                    cores of this PC: their CPU numbers in Linux and their APIC ids
#   hidecore.sh install [--once] [IDS]  hide the threads with these APIC ids, for example 2,3; without IDS the same as last
#                                       time; --once is a trial: the firmware starts the driver only one time, and a driver
#                                       that is installed already stays as it is
#   hidecore.sh remove                  remove the driver
#   hidecore.sh status                  what is installed and what the driver did during this start
#
# The EFI system partition is expected in /boot/efi, /efi or /boot. If it is mounted elsewhere, add --esp DIR.
set -eu

LABEL='hidecore: hide broken CPU cores'
DIR=EFI/hidecore
VARS=/sys/firmware/efi/efivars
STATUS=$VARS/HideCoreStatus-a4bfba73-bf5e-454c-b243-cc53d1ff88ab
TRIAL=$VARS/HideCoreTrial-a4bfba73-bf5e-454c-b243-cc53d1ff88ab
SECURE_BOOT=$VARS/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c

die() {
	echo "hidecore: $*" >&2
	exit 1
}

usage() {
	sed -n '4,/^set /s/^# \{0,1\}//p' "$0" >&2
	exit 2
}

# The device mounted in directory $1, if it has a FAT file system.
fat_device() {
	awk -v dir="$1" '$2 == dir && $3 == "vfat" { print $1 }' /proc/mounts
}

find_esp() {
	if [ -n "$esp" ]; then set -- "$esp"; else set -- /boot/efi /efi /boot; fi
	for esp; do
		if [ -d "$esp/EFI" ] && [ -n "$(fat_device "$esp")" ]; then
			return
		fi
	done
	die "there is no EFI system partition in $*; mount it and add --esp DIR"
}

# A line per core that Linux sees: name, CPU numbers, APIC ids. The PC starts on the first of them.
cores() {
	awk -F '[ \t]*:[ \t]*' '
		$1 == "processor" { cpu = $2; name = "?" }
		$1 == "physical id" { socket = $2 ? $2 "/" : "" }
		$1 == "core id" { name = socket $2 }
		$1 == "apicid" {
			if (name in ids) {
				cpus[name] = cpus[name] "," cpu
				ids[name] = ids[name] "," $2
			} else {
				order[++n] = name
				cpus[name] = cpu
				ids[name] = $2
			}
		}
		END { for (i = 1; i <= n; i++) print order[i], cpus[order[i]], ids[order[i]] }' /proc/cpuinfo
}

# A line per thread in the ACPI table of processors, hidden ones too: its APIC id, then 1 if it is marked as present.
table() {
	od -An -v -tu1 /sys/firmware/acpi/tables/APIC | awk '
		{ for (i = 1; i <= NF; i++) b[n++] = $i }
		END {
			for (o = 44; o + 1 < n && b[o + 1] > 1; o += b[o + 1])
				if (b[o] == 0) print b[o + 3], b[o + 4] % 2
				else if (b[o] == 9) print b[o + 4] + 256 * (b[o + 5] + 256 * (b[o + 6] + 256 * b[o + 7])), b[o + 8] % 2
		}'
}

# How many threads this PC has. If the driver ran during this start, it counted them before it hid any. Otherwise nobody has
# hidden any, except perhaps the threads $1.
threads() {
	n=$(cat "$TRIAL" "$STATUS" 2>/dev/null | tr '\0' ' ' | sed -n 's/.* threads=\([1-9][0-9]*\) .*/\1/p' | head -n 1)
	[ -n "$n" ] || n=$(table | awk -v ids=",$1," '$2 || index(ids, "," $1 ",") { n++ } END { print n }')
	echo "$n"
}

cpu_name() {
	sed -n 's/^model name[[:blank:]]*: //p' /proc/cpuinfo | head -n 1
}

# Did the driver work as a trial during this start?
trial_ran() {
	[ -f "$TRIAL" ] && ! grep -q stopped= "$TRIAL"
}

# The settings that count now: those of the trial if it ran during this start, or if nothing else is installed.
settings() {
	if [ -f "$esp/$DIR/trial.cfg" ] && { trial_ran || ! [ -f "$esp/$DIR/hidecore.cfg" ]; }; then
		echo "$esp/$DIR/trial.cfg"
	else
		echo "$esp/$DIR/hidecore.cfg"
	fi
}

setting() {
	sed -n "s/^$1=//p" "$(settings)" 2>/dev/null | tr -d '\r'
}

# How many of the APIC ids $1 are in the list $2.
count() {
	n=0
	for id in $(echo "$1" | tr , ' '); do
		case ",$2," in *",$id,"*) n=$((n + 1)) ;; esac
	done
	echo "$n"
}

check_ids() {
	case $ids in '' | *[!0-9,]* | ,* | *, | *,,*) die "APIC ids are numbers with commas between them, for example 2,3" ;; esac
	total=$(count "$ids" "$ids")
	[ "$(count "$ids" "$(table | cut -d ' ' -f 1 | tr '\n' ',')")" = "$total" ] ||
		die "not all of these APIC ids exist on this PC: $ids; see: hidecore.sh list"
	first=1
	cores | while read -r name _ core; do
		given=$(count "$core" "$ids")
		if [ "$given" -gt 0 ]; then
			[ -z "$first" ] || die "core $name cannot be hidden: the PC starts on it"
			[ "$given" = "$(count "$core" "$core")" ] || die "threads $core are one core, name all of them"
		fi
		first=
	done || exit 1
}

# Numbers of the Driver#### entries that start our file $1.efi.
entries() {
	efibootmgr --driver --verbose | grep -i "hidecore\\\\$1\\.efi" | sed -n 's/^Driver\([0-9A-Fa-f]\{4\}\).*/\1/p'
}

delete_entries() {
	for n; do
		efibootmgr --quiet --driver --bootnum "$n" --delete-bootnum
	done
}

install_driver() {
	here=$(dirname "$(readlink -f "$0")")
	driver=$here/hidecore.efi
	[ -f "$driver" ] || driver=$here/build/hidecore.efi
	[ -f "$driver" ] || die "there is no hidecore.efi next to this script: build it with make"
	efibootmgr --help 2>&1 | grep -q -- --full-dev-path || die "efibootmgr is too old: version 18 or newer is needed"
	if [ -f "$SECURE_BOOT" ] && [ "$(od -An -tu1 -j4 -N1 "$SECURE_BOOT" | tr -d ' ')" = 1 ]; then
		die "Secure Boot is on: the firmware will not start an unsigned driver"
	fi
	if [ -z "$ids" ]; then
		ids=$(setting apic)
		[ -n "$ids" ] || die "name the APIC ids to hide, for example 2,3; see: hidecore.sh list"
		[ "$(setting cpu)/$(setting threads)" = "$(cpu_name)/$(threads "$ids")" ] ||
			die "APIC ids $ids were chosen for another processor or another number of threads: name the ids"
	fi
	check_ids

	part=$(basename "$(readlink -f "$(fat_device "$esp")")")
	num=$(cat "/sys/class/block/$part/partition" 2>/dev/null) || die "$part is not a partition of a disk"
	disk=/dev/$(basename "$(dirname "$(readlink -f "/sys/class/block/$part")")")

	name=hidecore
	[ -z "$once" ] || name=trial
	mkdir -p "$esp/$DIR"
	cp "$driver" "$esp/$DIR/new.efi"
	{
		echo '# What hidecore hides from the operating system. "hidecore.sh install" writes this file.'
		echo "cpu=$(cpu_name)"
		echo "threads=$(threads "$ids")"
		echo "apic=$ids"
	} >"$esp/$DIR/new.cfg"
	sync
	mv -f "$esp/$DIR/new.efi" "$esp/$DIR/$name.efi"
	mv -f "$esp/$DIR/new.cfg" "$esp/$DIR/$name.cfg"
	sync

	# First the new entry, then away with the old ones: a full variable storage must not leave the PC without the driver.
	old=$(entries $name)
	# The path must be complete, from the PCI bus on: some firmware does not expand the short form HD(...) for drivers.
	set -- --driver --create --disk "$disk" --part "$num" --full-dev-path --loader "\\EFI\\hidecore\\$name.efi" --label "$LABEL"
	if [ -n "$once" ]; then
		out=$(printf hidecore-once | efibootmgr "$@" --append-binary-args - 2>&1) || die "no new entry in the firmware: $out"
	else
		out=$(efibootmgr "$@" 2>&1) || die "no new entry in the firmware: $out"
	fi
	new=$(entries $name | grep -vxF "$old" || true)
	order=$(efibootmgr --driver | sed -n 's/^DriverOrder: //p')
	case ",$order," in *",${new:-none},"*) ;; *) die "the firmware did not accept the new entry: $out" ;; esac
	# shellcheck disable=SC2086 # a list of numbers
	delete_entries $old
	[ -n "$once" ] || end_trial
}

end_trial() {
	# shellcheck disable=SC2046 # a list of numbers
	delete_entries $(entries trial)
	rm -f "$esp/$DIR/trial.efi" "$esp/$DIR/trial.cfg"
}

remove_driver() {
	end_trial
	# shellcheck disable=SC2046 # a list of numbers
	delete_entries $(entries hidecore)
	rm -f "$esp/$DIR/hidecore.efi" "$esp/$DIR/hidecore.cfg"
	rmdir "$esp/$DIR" 2>/dev/null || true
	if [ -e /etc/grub.d/05_hidecore ]; then
		echo "Now delete /etc/grub.d/05_hidecore too and update the GRUB menu."
	fi
}

# A title and the lines that follow it, or "none".
show() {
	echo "$1"
	if [ -n "$2" ]; then echo "$2" | sed 's/^/  /'; else echo "  none"; fi
}

show_status() {
	show "Driver entries in the firmware, a star marks an active one:" "$(efibootmgr --driver | grep '^Driver[0-9A-Fa-f]\{4\}')"
	show "Files in $esp/$DIR:" "$(ls "$esp/$DIR" 2>/dev/null)"
	show "Settings:" "$(grep -v '^#' "$esp/$DIR/hidecore.cfg" 2>/dev/null)"
	show "What the driver did during this start:" "$(tail -c +5 "$STATUS" 2>/dev/null)"
	if [ -f "$esp/$DIR/trial.cfg" ]; then
		show "Settings of the trial:" "$(grep -v '^#' "$esp/$DIR/trial.cfg")"
		show "What the trial did during this start:" "$(tail -c +5 "$TRIAL" 2>/dev/null)"
		if trial_ran; then echo "This start was the trial."; else echo "The trial has not worked during this start."; fi
	fi
	echo "Linux runs on $(grep -c '^processor' /proc/cpuinfo) threads."
	ids=$(setting apic)
	[ -n "$ids" ] || return 0
	present=$(table | sed -n 's/ 1$//p' | tr '\n' ',')
	if [ -z "$present" ]; then
		echo "The ACPI table of processors cannot be read."
	elif [ "$(count "$ids" "$present")" = 0 ]; then
		echo "Threads with APIC ids $ids are hidden."
	else
		echo "Threads with APIC ids $ids are visible."
	fi
}

list_cores() {
	cores | awk '
		BEGIN { row = "%-6s %-10s %-10s %s\n"; printf row, "core", "CPUs", "APIC ids", "" }
		{ printf row, $1, $2, $3, NR == 1 ? "the PC starts on this core, it cannot be hidden" : "" }' | sed 's/ *$//'
	if grep -qs =hidden "$TRIAL" "$STATUS"; then
		echo "Cores that hidecore has hidden are not in this list, see: hidecore.sh status"
	fi
	if grep -qs 0 /sys/devices/system/cpu/cpu[0-9]*/online; then
		echo "Processors that are switched off in Linux are not in this list."
		[ "$(id -u)" != 0 ] || echo "APIC ids of all processors: $(table | cut -d ' ' -f 1 | xargs)"
	fi
}

command=${1:-}
[ $# -eq 0 ] || shift
once='' esp='' ids=''
while [ $# -gt 0 ]; do
	case $1 in
	--once) once=1 ;;
	--esp)
		[ $# -gt 1 ] || usage
		esp=${2%/}
		shift
		;;
	-*) usage ;;
	*)
		[ -z "$ids" ] || usage
		ids=$1
		;;
	esac
	shift
done
case $command in
install) ;;
list | remove | status) [ -z "$once$ids" ] || usage ;;
*) usage ;;
esac

if [ "$command" = list ]; then
	list_cores
	exit
fi
[ "$(id -u)" = 0 ] || die "root rights are needed: run it with sudo"
[ -d "$VARS" ] || die "this system was not started through UEFI"
command -v efibootmgr >/dev/null || die "efibootmgr is not installed"
find_esp
case $command in
install)
	install_driver
	show_status
	echo "The driver starts together with the PC: restart it."
	;;
remove)
	remove_driver
	show_status
	;;
status) show_status ;;
esac
