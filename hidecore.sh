#!/bin/sh
# Installs the hidecore UEFI driver and shows what it does. Run it as root, in Linux, on the PC with the broken core.
#
#   hidecore.sh list                    cores of this PC: their CPU numbers in Linux and their APIC ids
#   hidecore.sh install [--once] [IDS]  hide the threads with these APIC ids, for example 2,3; without IDS the same as last
#                                       time, those of a trial only if it has just worked; --once is a trial: the firmware
#                                       starts the driver only one time, and a driver that is installed already stays as it is
#   hidecore.sh remove                  remove the driver
#   hidecore.sh status                  what is installed and what the driver did during this start
#
# The EFI system partition is expected in /boot/efi, /efi or /boot. If it is mounted elsewhere, add --esp DIR.
set -eu

LABEL='hidecore: hide broken CPU cores'
DIR=EFI/hidecore
VARS=/sys/firmware/efi/efivars
CPUINFO=/proc/cpuinfo
SMT=/sys/devices/system/cpu/smt/control
MADT=/sys/firmware/acpi/tables/APIC
MOUNTS=/proc/mounts
# Every file in efivarfs begins with four bytes of attributes.
STATUS=$VARS/HideCoreStatus-a4bfba73-bf5e-454c-b243-cc53d1ff88ab
TRIAL=$VARS/HideCoreTrial-a4bfba73-bf5e-454c-b243-cc53d1ff88ab
SECURE_BOOT=$VARS/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c

# Paths of UEFI contain backslashes, and echo would interpret them in some shells.
die() {
	printf '%s\n' "hidecore: $*" >&2
	exit 1
}

usage() {
	sed -n '4,/^set /s/^# \{0,1\}//p' "$0" >&2
	exit 2
}

# The device mounted in directory $1, if it has a FAT file system.
fat_device() {
	HIDECORE_DIR=$1 awk '
		{
			gsub(/\\040/, " ", $2)
			if ($2 == ENVIRON["HIDECORE_DIR"]) dev = ($3 == "vfat" ? $1 : "")
		}
		END { if (dev) print dev }' "$MOUNTS"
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
		END { for (i = 1; i <= n; i++) print order[i], cpus[order[i]], ids[order[i]] }' "$CPUINFO"
}

# A line per thread in the ACPI table of processors, hidden ones too: its APIC id, then its flag bits (0 absent or hidden,
# 1 or 3 enabled, 2 online-capable).
table() {
	od -An -v -tu1 "$MADT" | awk '
		{ for (i = 1; i <= NF; i++) b[n++] = $i }
		END {
			for (o = 44; o + 1 < n && b[o + 1] > 1; o += b[o + 1]) {
				if (b[o] == 0 && b[o + 3] != 255)
					print b[o + 3], b[o + 4] % 4
				else if (b[o] == 9) {
					id = b[o + 4] + 256 * (b[o + 5] + 256 * (b[o + 6] + 256 * b[o + 7]))
					if (id != 4294967295) print id, b[o + 8] % 4
				}
			}
		}'
}

# How many threads this PC has. If the driver hid anything during this start, it counted them before it hid any. Otherwise
# nobody has hidden any, except perhaps the threads $1.
threads() {
	n=$(cat "$TRIAL" "$STATUS" 2>/dev/null | tr '\0' ' ' | sed -n '/=hidden/s/.* threads=\([1-9][0-9]*\) .*/\1/p' | head -n 1)
	[ -n "$n" ] || n=$(table | awk -v ids=",$1," '$2 % 2 || index(ids, "," $1 ",") { n++ } END { print n }')
	echo "$n"
}

cpu_name() {
	sed -n 's/^model name[[:blank:]]*: //p' "$CPUINFO" | head -n 1
}

# Did the driver hide threads as a trial during this start?
trial_ran() {
	[ -f "$TRIAL" ] && grep -q =hidden "$TRIAL"
}

# The settings that count now: those of the trial if it ran during this start, or if nothing else is installed.
settings() {
	if [ -f "$esp/$DIR/trial.cfg" ] && { trial_ran || ! [ -f "$esp/$DIR/hidecore.cfg" ]; }; then
		echo "$esp/$DIR/trial.cfg"
	else
		echo "$esp/$DIR/hidecore.cfg"
	fi
}

setting_in() {
	[ -f "$2" ] || return 0
	tr -d '\r' <"$2" | sed -n "/^[[:blank:]]*$1[[:blank:]]*=/ { s///; s/^[[:blank:]]*//; s/[[:blank:]]*$//; p; }"
}

setting() {
	setting_in "$1" "$(settings)"
}

in_list() {
	case ",$2," in *",$1,"*) return 0 ;; esac
	return 1
}

# How many of the APIC ids $1 are in the list $2.
count() {
	n=0
	for id in $(echo "$1" | tr , ' '); do
		in_list "$id" "$2" && n=$((n + 1)) || true
	done
	echo "$n"
}

# Which off threads in the table belong to hidecore: "*" (version 1.1, which did not write apic=), a comma-separated list of
# APIC ids, or empty.
our_hidden() {
	if [ -f "$TRIAL" ] || [ -f "$STATUS" ]; then
		lines=$(cat "$TRIAL" "$STATUS" 2>/dev/null | tr '\0' ' ' | grep '=hidden' || true)
		[ -n "$lines" ] || return 0
		if printf '%s\n' "$lines" | grep -qv ' apic='; then
			echo '*'
			return 0
		fi
		printf '%s\n' "$lines" | sed -n 's/.* apic=\([0-9,]*\).*/\1/p' | tr '\n' ','
	else
		{
			setting_in apic "$esp/$DIR/hidecore.cfg"
			setting_in apic "$esp/$DIR/trial.cfg"
		} | sed 's/[[:blank:]]*,[[:blank:]]*/,/g' | tr '\n' ','
	fi
}

check_ids() {
	case $ids in '' | *[!0-9,]* | ,* | *, | *,,*) die "APIC ids are numbers with commas between them, for example 2,3" ;; esac
	total=$(count "$ids" "$ids")
	# CONFIG_MAX_IDS in src/config.h
	[ "$total" -le 64 ] || die "too many APIC ids: at most 64 can be hidden"
	if [ ! -f "$MADT" ] && [ -f "${MADT}1" ]; then
		die "this PC has several ACPI tables of processors, hidecore cannot work with that"
	fi
	t=$(table)
	all_ids=$(printf '%s\n' "$t" | cut -d ' ' -f 1 | tr '\n' ',')
	[ "$(count "$ids" "$all_ids")" = "$total" ] ||
		die "not all of these APIC ids exist on this PC: $ids; see: hidecore.sh list"
	linux_cores=$(cores)
	first=1
	printf '%s\n' "$linux_cores" | while read -r name _ core; do
		given=$(count "$core" "$ids")
		if [ "$given" -gt 0 ]; then
			[ -z "$first" ] || die "core $name cannot be hidden: the PC starts on it"
			[ "$given" = "$(count "$core" "$core")" ] || die "threads $core are one core, name all of them"
		fi
		first=
	done || exit 1

	# /proc/cpuinfo omits threads that Linux does not run on (maxcpus=1, nosmt, offline CPUs, or threads hidecore already hid).
	# Check each named id against the ACPI table too, and pair SMT siblings by the lowest bit when Linux does not see both.
	on_ids=$(printf '%s\n' "$t" | awk '$2 { print $1 }' | tr '\n' ',')
	ours=$(our_hidden)
	linux_ids=$(printf '%s\n' "$linux_cores" | cut -d ' ' -f 3 | tr '\n' ',')
	boot_line=$(printf '%s\n' "$linux_cores" | head -n 1)
	boot_core=${boot_line%% *}
	boot_ids=${boot_line##* }
	boot_id=${boot_ids%%,*}
	smt=1
	[ "$(cat "$SMT" 2>/dev/null || true)" != notsupported ] || smt=
	for id in $(echo "$ids" | tr , ' '); do
		if ! in_list "$id" "$on_ids" && [ "$ours" != '*' ] && ! in_list "$id" "$ours"; then
			die "the thread with APIC id $id is switched off on this PC, and not by hidecore"
		fi
		[ -n "$smt" ] || continue
		neighbour=$((id ^ 1))
		if in_list "$id" "$linux_ids" && in_list "$neighbour" "$linux_ids"; then
			continue
		fi
		if [ "$id" = "$boot_id" ] || [ "$neighbour" = "$boot_id" ]; then
			die "core $boot_core cannot be hidden: the PC starts on it"
		fi
		if in_list "$neighbour" "$on_ids" ||
			{ in_list "$neighbour" "$all_ids" && { [ "$ours" = '*' ] || in_list "$neighbour" "$ours"; }; }; then
			if ! in_list "$neighbour" "$ids"; then
				if [ "$id" -lt "$neighbour" ]; then pair="$id,$neighbour"; else pair="$neighbour,$id"; fi
				die "threads $pair are one core, name all of them"
			fi
		fi
	done
}

# Numbers of the Driver#### entries that start \EFI\hidecore\$1.efi, with $2 = '\*' only of the active ones. Entries on other
# partitions count too, on purpose: the broken core belongs to the PC and not to a disk, so there must be only one driver, and an
# entry that points to a partition or a slot that no longer exists cannot be recognised by anything but this path. What stands
# before and after the path depends on the version of libefivar (for example / or File(...)).
entries() {
	efibootmgr --driver --verbose | grep -i "\\\\EFI\\\\hidecore\\\\$1\\.efi" | sed -n "s/^Driver\([0-9A-Fa-f]\{4\}\)${2:-}.*/\1/p"
}

delete_entries() {
	for n; do
		efibootmgr --quiet --driver --bootnum "$n" --delete-bootnum
	done
}

# The APIC ids from the last settings, for "install" without ids.
last_ids() {
	file=$(settings)
	last=$(setting_in apic "$file" | sed 's/[[:blank:]]*,[[:blank:]]*/,/g')
	[ -n "$last" ] || die "name the APIC ids to hide, for example 2,3; see: hidecore.sh list"
	[ "$(setting_in cpu "$file")/$(setting_in threads "$file")" = "$(cpu_name)/$(threads "$last")" ] ||
		die "APIC ids $last were chosen for another processor or another number of threads: name the ids"
	if [ -z "${once:-}" ] && [ "$file" = "$esp/$DIR/trial.cfg" ]; then
		tried=''
		if trial_ran; then
			tried=$(tr '\0' ' ' <"$TRIAL" | sed -n '/=hidden/s/.* apic=\([0-9,]*\).*/\1/p')
		fi
		[ "$tried" = "$last" ] ||
			die "the trial has not hidden the threads $last during this start; to install them for good all the same, name them"
	fi
	echo "$last"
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
		ids=$(last_ids)
	fi
	check_ids

	part=$(basename "$(readlink -f "$(fat_device "$esp")")")
	num=$(cat "/sys/class/block/$part/partition" 2>/dev/null) || die "$part is not a partition of a disk"
	disk=/dev/$(basename "$(dirname "$(readlink -f "/sys/class/block/$part")")")

	name=hidecore
	[ -z "$once" ] || name=trial
	mkdir -p "$esp/$DIR"
	trap 'rm -f "$esp/$DIR/new.efi" "$esp/$DIR/new.cfg"; rmdir "$esp/$DIR" 2>/dev/null || true' EXIT
	cp "$driver" "$esp/$DIR/new.efi"
	{
		echo '# What hidecore hides from the operating system. "hidecore.sh install" writes this file.'
		echo "cpu=$(cpu_name)"
		echo "threads=$(threads "$ids")"
		echo "apic=$ids"
	} >"$esp/$DIR/new.cfg"
	sync

	# First the new entry, then the new files in place, then away with the old entries: whatever the firmware refuses, what was
	# installed before goes on working. Two entries for the same file are harmless: the second copy of the driver leaves at once.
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
	case ",$order," in
	*",${new:-none},"*) ;;
	*)
		# shellcheck disable=SC2086 # a list of numbers
		delete_entries $new 2>/dev/null || true
		die "the firmware did not accept the new entry: $out"
		;;
	esac
	mv -f "$esp/$DIR/new.efi" "$esp/$DIR/$name.efi"
	mv -f "$esp/$DIR/new.cfg" "$esp/$DIR/$name.cfg"
	sync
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
	rm -f "$esp/$DIR/hidecore.efi" "$esp/$DIR/hidecore.cfg" "$esp/$DIR/new.efi" "$esp/$DIR/new.cfg"
	rmdir "$esp/$DIR" 2>/dev/null || true
	if [ -e /etc/grub.d/05_hidecore ]; then
		echo "Now delete /etc/grub.d/05_hidecore too and update the GRUB menu."
	fi
}

# A title and the lines that follow it, or "none".
show() {
	echo "$1"
	if [ -n "$2" ]; then printf '%s\n' "$2" | sed 's/^/  /'; else echo "  none"; fi
}

show_status() {
	show "Driver entries in the firmware, a star marks an active one:" "$(efibootmgr --driver | grep '^Driver[0-9A-Fa-f]\{4\}')"
	show "Files in $esp/$DIR:" "$(ls "$esp/$DIR" 2>/dev/null)"
	show "Settings:" "$(grep -v '^#' "$esp/$DIR/hidecore.cfg" 2>/dev/null)"
	show "What the driver did during this start:" "$(tail -c +5 "$STATUS" 2>/dev/null)"
	if [ -f "$esp/$DIR/trial.cfg" ]; then
		show "Settings of the trial:" "$(grep -v '^#' "$esp/$DIR/trial.cfg")"
	fi
	if [ -f "$esp/$DIR/trial.cfg" ] || [ -f "$TRIAL" ]; then
		show "What the trial did during this start:" "$(tail -c +5 "$TRIAL" 2>/dev/null)"
		if trial_ran; then
			echo "This start was the trial."
		elif [ ! -f "$TRIAL" ] && [ -n "$(entries trial '\*')" ]; then
			# The driver switches the entry of a trial off before it does anything else.
			echo "The firmware has not started the trial yet."
		else
			echo "The trial has not worked during this start."
		fi
	fi
	echo "Linux runs on $(grep -c '^processor' "$CPUINFO") threads."
	ids=$(setting apic | sed 's/[[:blank:]]*,[[:blank:]]*/,/g')
	[ -n "$ids" ] || return 0
	if [ ! -f "$MADT" ] && [ -f "${MADT}1" ]; then
		echo "This PC has several ACPI tables of processors, hidecore cannot work with that."
		return 0
	fi
	t=$(table)
	if [ -z "$t" ]; then
		echo "The ACPI table of processors cannot be read."
		return 0
	fi
	printf '%s\n' "$t" | awk -v ids="$ids" '
		{ if ($2 || !($1 in seen)) seen[$1] = $2 }
		END {
			n = split(ids, a, ",")
			for (i = 1; i <= n; i++) {
				id = a[i]
				if (!(id in seen)) absent = (absent != "" ? absent "," : "") id
				else if (seen[id]) visible = (visible != "" ? visible "," : "") id
				else hidden = (hidden != "" ? hidden "," : "") id
			}
			if (hidden != "") print "Threads with APIC ids " hidden " are hidden."
			if (visible != "") print "Threads with APIC ids " visible " are visible."
			if (absent != "") print "There are no threads with APIC ids " absent " in the ACPI table of processors."
		}'
}

# APIC ids of all enabled processors, in the order in which Linux numbers them: processor 0 (the boot processor) first, then the
# remaining Enabled entries in the order of the ACPI table. Online-Capable-only entries do not get a CPU number at boot.
cpu_order() {
	boot=$(awk -F '[ \t]*:[ \t]*' '$1 == "processor" { p = $2 } $1 == "apicid" && p == 0 { print $2; exit }' "$CPUINFO")
	table | awk -v boot="$boot" '
		$2 % 2 {
			if ($1 == boot && first == "") first = $1
			else rest = (rest != "" ? rest " " : "") $1
		}
		END {
			if (first != "" && rest != "") print first " " rest
			else if (first != "") print first
			else if (rest != "") print rest
		}'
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
		if [ "$(id -u)" = 0 ]; then
			echo "APIC ids of all processors, in the order of their CPU numbers: $(cpu_order)"
		else
			echo "Run it with sudo to see the APIC ids of all processors."
		fi
	fi
}

command=${1:-}
[ $# -eq 0 ] || shift
once='' esp='' ids=''
while [ $# -gt 0 ]; do
	case $1 in
	--once) once=1 ;;
	--esp)
		[ $# -gt 1 ] && [ -n "$2" ] || usage
		esp=$(readlink -f -- "$2") || esp=$2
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
