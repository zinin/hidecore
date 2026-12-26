#!/bin/sh
# Fast tests for the decisions of hidecore.sh, on fake files and across installed awk implementations.
set -eu

here=$(dirname "$0")
script=$here/../hidecore.sh
grep -q '^command=' "$script" || { echo "FAILED: no command= line in $script" >&2; exit 1; }
eval "$(sed '/^command=/,$d' "$script")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
CPUINFO=$tmp/cpuinfo
# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
SMT=$tmp/smt
# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
MADT=$tmp/madt
# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
MOUNTS=$tmp/mounts
# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
STATUS=$tmp/status
# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
TRIAL=$tmp/trial
# shellcheck disable=SC2034 # used by the functions loaded from hidecore.sh
esp=$tmp/esp
cfg_dir=$esp/EFI/hidecore

# shellcheck disable=SC2329 # overrides efibootmgr for functions loaded from hidecore.sh
efibootmgr() { :; }

put_bytes() {
	fmt=''
	for b; do fmt="$fmt\\$(printf '%03o' "$b")"; done
	# shellcheck disable=SC2059 # octal escapes built from byte values
	printf "$fmt"
}

put32() {
	v=$1
	put_bytes $((v & 255)) $(((v >> 8) & 255)) $(((v >> 16) & 255)) $(((v >> 24) & 255))
}

# Fake ACPI MADT from id:flags pairs (type 0 up to 255, type 9 above 255).
write_madt() {
	len=44
	for entry; do
		id=${entry%:*}
		if [ "$id" -le 255 ]; then len=$((len + 8)); else len=$((len + 16)); fi
	done
	{
		printf 'APIC'
		put32 "$len"
		put_bytes 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
		for entry; do
			id=${entry%:*}
			flags=${entry#*:}
			if [ "$id" -le 255 ]; then
				put_bytes 0 8 0 "$id" "$flags" 0 0 0
			else
				put_bytes 9 16 0 0
				put32 "$id"
				put_bytes "$flags" 0 0 0 0 0 0 0
			fi
		done
	} >"$MADT"
}

# Fake /proc/cpuinfo from cpu:package:core:apic entries.
write_cpuinfo() {
	{
		for entry; do
			rest=$entry
			cpu=${rest%%:*}
			rest=${rest#*:}
			pkg=${rest%%:*}
			rest=${rest#*:}
			core=${rest%%:*}
			apic=${rest#*:}
			printf 'processor\t: %s\nmodel name\t: Test CPU\nphysical id\t: %s\ncore id\t\t: %s\napicid\t\t: %s\n\n' \
				"$cpu" "$pkg" "$core" "$apic"
		done
	} >"$CPUINFO"
}

# Fake efivarfs variable: four bytes of attributes followed by the text line.
write_var() {
	{
		put_bytes 7 0 0 0
		printf '%s\n' "$2"
	} >"$1"
}

expect_eq() {
	label=$1
	got=$2
	want=$3
	checks=$((checks + 1))
	if [ "$got" != "$want" ]; then
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): got '$got', expected '$want'"
	fi
}

expect_has() {
	label=$1
	text=$2
	want=$3
	checks=$((checks + 1))
	case $text in
	*"$want"*) ;;
	*)
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): got '$text', expected containing '$want'"
		;;
	esac
}

expect_not() {
	label=$1
	text=$2
	forbid=$3
	checks=$((checks + 1))
	case $text in
	*"$forbid"*)
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): got '$text', expected without '$forbid'"
		;;
	esac
}

expect_accept() {
	label=$1
	# shellcheck disable=SC2034 # read by check_ids in hidecore.sh
	ids=$2
	checks=$((checks + 1))
	if out=$( (check_ids) 2>&1 ); then
		return 0
	fi
	failed=$((failed + 1))
	echo "FAILED: $label ($impl): got error '$out', expected accept"
}

expect_refuse() {
	label=$1
	# shellcheck disable=SC2034 # read by check_ids in hidecore.sh
	ids=$2
	want=$3
	checks=$((checks + 1))
	if out=$( (check_ids) 2>&1 ); then
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): accepted, expected refusal containing '$want'"
		return 0
	fi
	case $out in
	*"$want"*) ;;
	*)
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): got '$out', expected containing '$want'"
		;;
	esac
}

expect_last_ids() {
	label=$1
	# shellcheck disable=SC2034 # read by last_ids in hidecore.sh
	once=$2
	want=$3
	checks=$((checks + 1))
	if out=$( (last_ids) 2>&1 ); then
		if [ "$out" != "$want" ]; then
			failed=$((failed + 1))
			echo "FAILED: $label ($impl): got '$out', expected '$want'"
		fi
		return 0
	fi
	failed=$((failed + 1))
	echo "FAILED: $label ($impl): got error '$out', expected '$want'"
}

expect_last_ids_fail() {
	label=$1
	# shellcheck disable=SC2034 # read by last_ids in hidecore.sh
	once=$2
	want=$3
	checks=$((checks + 1))
	if out=$( (last_ids) 2>&1 ); then
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): got '$out', expected refusal containing '$want'"
		return 0
	fi
	case $out in
	*"$want"*) ;;
	*)
		failed=$((failed + 1))
		echo "FAILED: $label ($impl): got '$out', expected containing '$want'"
		;;
	esac
}

run_checks() {
	rm -rf "$esp" "$STATUS" "$TRIAL" "$MADT" "${MADT}1" "${MADT}2" "$CPUINFO" "$MOUNTS" "$SMT"
	mkdir -p "$cfg_dir"
	echo on >"$SMT"

	# 1. SMT, four cores, APIC ids 0..7.
	write_madt 0:1 1:1 2:1 3:1 4:1 5:1 6:1 7:1
	write_cpuinfo 0:0:0:0 1:0:1:2 2:0:2:4 3:0:3:6 4:0:0:1 5:0:1:3 6:0:2:5 7:0:3:7
	expect_accept "smt: 2,3" "2,3"
	expect_accept "smt: 2,3,6,7" "2,3,6,7"
	expect_refuse "smt: half core 2" "2" "threads 2,3 are one core"
	expect_refuse "smt: boot thread 1" "1" "core 0 cannot be hidden"
	expect_refuse "smt: boot core 0,1" "0,1" "core 0 cannot be hidden"
	expect_refuse "smt: missing id 40" "2,3,40" "not all of these APIC ids exist"
	expect_refuse "smt: empty list" "" "numbers with commas"
	expect_refuse "smt: double comma" "2,,3" "numbers with commas"
	expect_refuse "smt: leading comma" ",2" "numbers with commas"
	expect_refuse "smt: range syntax" "2-3" "numbers with commas"
	expect_refuse "smt: 65 ids" "$(seq -s , 65)" "at most 64"

	# 2. Non-SMT, two packages, APIC ids 0, 1, 2, 4, 5, 6.
	write_madt 0:1 1:1 2:1 4:1 5:1 6:1
	write_cpuinfo 0:0:0:0 1:0:1:1 2:0:2:2 3:1:0:4 4:1:1:5 5:1:2:6
	expect_accept "non-smt: 5" "5"
	expect_refuse "non-smt: boot core 0" "0" "core 0 cannot be hidden"

	# 3. APIC ids above 255 (x2APIC, type 9).
	write_madt 0:1 1:1 256:1 257:1
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:256 3:0:1:257
	expect_accept "x2apic: 256,257" "256,257"
	expect_eq "x2apic: threads" "$(threads "")" "4"

	# 4. Empty padding entries (0:0 twice, 255:0 twice, 4294967295:0).
	write_madt 0:1 1:1 2:1 3:1 0:0 0:0 255:0 255:0 4294967295:0
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:2 3:0:1:3
	expect_accept "padded: 2,3" "2,3"
	expect_refuse "padded: placeholder 255" "255" "not all of these APIC ids exist"
	expect_refuse "padded: placeholder 4294967295" "4294967295" "not all of these APIC ids exist"
	expect_eq "padded: empty entries not counted" "$(threads "")" "4"

	# 5. threads().
	write_madt 0:1 1:1 2:1 3:1 4:1 5:1 6:1 7:1
	rm -f "$STATUS" "$TRIAL"
	expect_eq "threads: untouched table" "$(threads "")" "8"

	write_madt 0:1 1:1 2:0 3:0 4:1 5:1 6:1 7:1
	write_var "$STATUS" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 madt=0x1000"
	expect_eq "threads: from status with =hidden" "$(threads "4,5")" "8"

	write_madt 0:1 1:1 2:1 3:1 4:0 5:0
	write_var "$STATUS" "hidecore 2.0: load=other-cores ready=other-cores image=other-cores patched=0 threads=5 madt=0x1000"
	expect_eq "threads: ignore status without =hidden" "$(threads "2")" "4"

	write_madt 0:1 1:1 2:0 3:0 4:1 5:1 6:1 7:1
	write_var "$TRIAL" "hidecore 2.0: stopped=trial-failed"
	write_var "$STATUS" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 madt=0x1000"
	expect_eq "threads: trial stopped, installed hid" "$(threads "4,5")" "8"

	# 6. settings().
	rm -f "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg" "$STATUS" "$TRIAL"
	: >"$cfg_dir/hidecore.cfg"
	expect_eq "settings: only hidecore.cfg" "$(settings)" "$cfg_dir/hidecore.cfg"

	rm -f "$cfg_dir/hidecore.cfg"
	: >"$cfg_dir/trial.cfg"
	expect_eq "settings: only trial.cfg" "$(settings)" "$cfg_dir/trial.cfg"

	: >"$cfg_dir/hidecore.cfg"
	expect_eq "settings: both, no trial" "$(settings)" "$cfg_dir/hidecore.cfg"

	write_var "$TRIAL" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=4 madt=0x1000"
	expect_eq "settings: both, trial ran" "$(settings)" "$cfg_dir/trial.cfg"

	write_var "$TRIAL" "hidecore 2.0: stopped=trial-failed"
	expect_eq "settings: both, trial stopped" "$(settings)" "$cfg_dir/hidecore.cfg"

	# 7. setting(): blanks, CR LF, comments.
	rm -f "$cfg_dir/trial.cfg" "$STATUS" "$TRIAL"
	printf '# cpu=wrong\r\n# apic=99\r\n  cpu = Test CPU  \r\n\tthreads = 8 \r\n apic = 2 , 3 \r\n' >"$cfg_dir/hidecore.cfg"
	expect_eq "setting: cpu" "$(setting cpu)" "Test CPU"
	expect_eq "setting: threads" "$(setting threads)" "8"
	expect_eq "setting: apic" "$(setting apic | sed 's/[[:blank:]]*,[[:blank:]]*/,/g')" "2,3"

	# 8. show_status(): hidden, visible (flags 1, 2, 3), absent, mixed, duplicate id.
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:2 3:0:1:3
	printf 'cpu=Test CPU\nthreads=4\napic=2,3\n' >"$cfg_dir/hidecore.cfg"

	write_madt 0:1 1:1 2:0 3:0
	out=$(show_status)
	expect_has "status: hidden" "$out" "Threads with APIC ids 2,3 are hidden."
	expect_not "status: hidden not visible" "$out" "are visible."
	expect_not "status: hidden not absent" "$out" "There are no threads"

	for fl in 1 2 3; do
		write_madt 0:1 1:1 "2:$fl" "3:$fl"
		out=$(show_status)
		expect_has "status: visible flag $fl" "$out" "Threads with APIC ids 2,3 are visible."
		expect_not "status: visible flag $fl not hidden" "$out" "are hidden."
	done

	write_madt 0:1 1:1
	out=$(show_status)
	expect_has "status: absent" "$out" "There are no threads with APIC ids 2,3 in the ACPI table of processors."
	expect_not "status: absent not hidden" "$out" "are hidden."

	printf 'cpu=Test CPU\nthreads=4\napic = 2, 3, 9\n' >"$cfg_dir/hidecore.cfg"
	write_madt 0:1 1:1 2:0 3:2
	out=$(show_status)
	expect_has "status: mixed hidden" "$out" "Threads with APIC ids 2 are hidden."
	expect_has "status: mixed visible" "$out" "Threads with APIC ids 3 are visible."
	expect_has "status: mixed absent" "$out" "There are no threads with APIC ids 9 in the ACPI table of processors."

	printf 'cpu=Test CPU\nthreads=4\napic=2\n' >"$cfg_dir/hidecore.cfg"
	write_madt 0:1 1:1 2:1 2:0
	out=$(show_status)
	expect_has "status: dup id 1 then 0" "$out" "Threads with APIC ids 2 are visible."
	expect_not "status: dup id 1 then 0 not hidden" "$out" "are hidden."

	write_madt 0:1 1:1 2:0 2:1
	out=$(show_status)
	expect_has "status: dup id 0 then 1" "$out" "Threads with APIC ids 2 are visible."
	expect_not "status: dup id 0 then 1 not hidden" "$out" "are hidden."

	# 9. fat_device().
	cat >"$MOUNTS" <<-'END'
		/dev/sda1 /mnt/my\040esp vfat rw 0 0
		/dev/nvme0n1p1 /mnt/stacked vfat rw 0 0
		/dev/nvme0n1p2 /mnt/stacked vfat rw 0 0
		/dev/sdb1 /mnt/covered vfat rw 0 0
		tmpfs /mnt/covered tmpfs rw 0 0
	END
	expect_eq "fat_device: space in dir" "$(fat_device "/mnt/my esp")" "/dev/sda1"
	expect_eq "fat_device: last vfat mount wins" "$(fat_device "/mnt/stacked")" "/dev/nvme0n1p2"
	expect_eq "fat_device: non-vfat on top" "$(fat_device "/mnt/covered")" ""

	# 10. Threads that Linux does not see (maxcpus=1, nosmt, offline CPUs, already hidden, BIOS-disabled).
	# maxcpus=1 with SMT on, 8 threads, Linux sees only processor 0 (id 0).
	rm -f "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg" "$STATUS" "$TRIAL"
	echo on >"$SMT"
	write_madt 0:1 1:1 2:1 3:1 4:1 5:1 6:1 7:1
	write_cpuinfo 0:0:0:0
	expect_accept "maxcpus=1 smt: 2,3" "2,3"
	expect_refuse "maxcpus=1 smt: 2" "2" "threads 2,3 are one core"
	expect_refuse "maxcpus=1 smt: 3" "3" "threads 2,3 are one core"
	expect_refuse "maxcpus=1 smt: 1" "1" "core 0 cannot be hidden"
	expect_refuse "maxcpus=1 smt: 0,1" "0,1" "core 0 cannot be hidden"
	expect_refuse "maxcpus=1 smt: 2,3,4" "2,3,4" "threads 4,5 are one core"

	# Same with $SMT missing (assume SMT).
	rm -f "$SMT"
	expect_accept "maxcpus=1 no-smt-file: 2,3" "2,3"
	expect_refuse "maxcpus=1 no-smt-file: 2" "2" "threads 2,3 are one core"
	expect_refuse "maxcpus=1 no-smt-file: 3" "3" "threads 2,3 are one core"
	expect_refuse "maxcpus=1 no-smt-file: 1" "1" "core 0 cannot be hidden"
	expect_refuse "maxcpus=1 no-smt-file: 0,1" "0,1" "core 0 cannot be hidden"
	expect_refuse "maxcpus=1 no-smt-file: 2,3,4" "2,3,4" "threads 4,5 are one core"

	# Processor without SMT (notsupported), ids 0..3, Linux sees only processor 0.
	echo notsupported >"$SMT"
	write_madt 0:1 1:1 2:1 3:1
	write_cpuinfo 0:0:0:0
	expect_accept "maxcpus=1 no smt: 3" "3"
	expect_accept "maxcpus=1 no smt: 1" "1"

	# Thread 3 alone switched off in Linux.
	echo on >"$SMT"
	write_madt 0:1 1:1 2:1 3:1
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:2
	expect_refuse "offline thread 3: 2" "2" "threads 2,3 are one core"
	expect_accept "offline thread 3: 2,3" "2,3"

	# 2 and 3 hidden by the driver (status variable with apic=2,3).
	write_madt 0:1 1:1 2:0 3:0 4:1 5:1 6:1 7:1
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:2:4 3:0:2:5 4:0:3:6 5:0:3:7
	rm -f "$TRIAL"
	write_var "$STATUS" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 apic=2,3 madt=0x1000"
	expect_accept "hidden in status: 2,3" "2,3"
	expect_accept "hidden in status: 4,5" "4,5"
	expect_refuse "hidden in status: 2" "2" "threads 2,3 are one core"
	expect_refuse "hidden in status: 3" "3" "threads 2,3 are one core"

	# Same with the report in the trial's variable.
	rm -f "$STATUS"
	write_var "$TRIAL" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 apic=2,3 madt=0x1000"
	expect_accept "hidden in trial: 2,3" "2,3"
	expect_accept "hidden in trial: 4,5" "4,5"
	expect_refuse "hidden in trial: 2" "2" "threads 2,3 are one core"
	expect_refuse "hidden in trial: 3" "3" "threads 2,3 are one core"

	# Version 1.1 status line (no apic=) and no settings file.
	rm -f "$TRIAL" "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg"
	write_var "$STATUS" "hidecore 1.1: load=no-madt ready=hidden image=already patched=1 madt=0x1000"
	expect_accept "hidden v1.1: 2,3" "2,3"
	expect_refuse "hidden v1.1: 2" "2" "threads 2,3 are one core"

	# 2 and 3 off, no variables at all: accepted with hidecore.cfg, refused without it.
	rm -f "$STATUS" "$TRIAL"
	printf 'cpu=Test CPU\nthreads=8\napic=2,3\n' >"$cfg_dir/hidecore.cfg"
	expect_accept "off with cfg only: 2,3" "2,3"
	rm -f "$cfg_dir/hidecore.cfg"
	expect_refuse "off without vars or cfg: 2,3" "2,3" "switched off on this PC, and not by hidecore"

	# Entries 12 and 13 never switched on: refused alone and also when 2,3 are hidden by hidecore.
	write_madt 0:1 1:1 2:0 3:0 4:1 5:1 12:0 13:0
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:2:4 3:0:2:5
	rm -f "$STATUS" "$TRIAL" "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg"
	expect_refuse "bios-off 12,13 alone" "12,13" "APIC id 12 is switched off on this PC, and not by hidecore"
	write_var "$STATUS" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=6 apic=2,3 madt=0x1000"
	expect_refuse "bios-off 12,13 while 2,3 hidden" "12,13" "APIC id 12 is switched off on this PC, and not by hidecore"

	# SMT switched off in the BIOS: odd ids off in table, driver has not hidden anything.
	write_madt 0:1 1:0 2:1 3:0 4:1 5:0
	write_cpuinfo 0:0:0:0 1:0:1:2 2:0:2:4
	rm -f "$STATUS" "$TRIAL" "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg"
	expect_accept "smt off in bios: 2" "2"

	# 11. Several ACPI tables of processors (APIC1 and APIC2, no APIC).
	write_madt 0:1 1:1 2:1 3:1
	cp "$MADT" "${MADT}1"
	cp "$MADT" "${MADT}2"
	rm -f "$MADT"
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:2 3:0:1:3
	printf 'cpu=Test CPU\nthreads=4\napic=2,3\n' >"$cfg_dir/hidecore.cfg"
	expect_refuse "many tables: 2,3" "2,3" "several ACPI tables of processors"
	out=$(show_status)
	expect_has "many tables: status" "$out" "several ACPI tables of processors"
	rm -f "${MADT}1" "${MADT}2"

	# 12. trial_ran() and last_ids().
	write_madt 0:1 1:1 2:0 3:0 4:1 5:1 6:1 7:1
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:2:4 3:0:2:5 4:0:3:6 5:0:3:7
	rm -f "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg" "$STATUS" "$TRIAL"

	printf 'cpu=Test CPU\nthreads=8\napic=2,3\n' >"$cfg_dir/trial.cfg"
	write_var "$TRIAL" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 apic=2,3 madt=0x1000"
	expect_eq "trial_ran: hidden" "$(trial_ran && echo yes || echo no)" "yes"
	expect_last_ids "last_ids: trial worked" "" "2,3"

	printf 'cpu=Test CPU\nthreads=8\n apic = 2, 3 \n' >"$cfg_dir/trial.cfg"
	expect_last_ids "last_ids: trial worked with blanks" "" "2,3"

	printf 'cpu=Test CPU\nthreads=8\napic=2,3\n' >"$cfg_dir/trial.cfg"
	rm -f "$TRIAL"
	expect_eq "trial_ran: missing" "$(trial_ran && echo yes || echo no)" "no"
	expect_last_ids_fail "last_ids: trial only, no var" "" \
		"the trial has not hidden the threads 2,3 during this start; to install them for good all the same, name them"
	expect_last_ids "last_ids: trial only, no var, --once" "1" "2,3"

	write_var "$TRIAL" "hidecore 2.0: stopped=trial-failed"
	expect_eq "trial_ran: stopped" "$(trial_ran && echo yes || echo no)" "no"
	expect_last_ids_fail "last_ids: trial failed" "" "the trial has not hidden the threads 2,3 during this start"

	printf 'cpu=Test CPU\nthreads=8\napic=4,5\n' >"$cfg_dir/trial.cfg"
	write_var "$TRIAL" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 apic=2,3 madt=0x1000"
	expect_last_ids_fail "last_ids: trial hid other ids" "" "the trial has not hidden the threads 4,5 during this start"

	write_madt 0:1 1:1 2:1 3:1 4:1 5:1 6:1 7:1
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:2 3:0:1:3 4:0:2:4 5:0:2:5 6:0:3:6 7:0:3:7
	printf 'cpu=Test CPU\nthreads=8\napic=2,3\n' >"$cfg_dir/hidecore.cfg"
	printf 'cpu=Test CPU\nthreads=8\napic=4,5\n' >"$cfg_dir/trial.cfg"
	rm -f "$TRIAL"
	expect_last_ids "last_ids: both files, no trial var" "" "2,3"

	write_madt 0:1 1:1 2:1 3:1 4:0 5:0 6:1 7:1
	write_var "$TRIAL" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=8 apic=4,5 madt=0x1000"
	expect_last_ids "last_ids: both files, trial hid 4,5" "" "4,5"

	write_madt 0:1 1:1 2:1 3:1 4:1 5:1 6:1 7:1
	write_var "$TRIAL" "hidecore 2.0: load=other-cores ready=other-cores image=other-cores patched=0 threads=6 apic=4,5 madt=0x1000"
	expect_eq "trial_ran: refused" "$(trial_ran && echo yes || echo no)" "no"
	expect_last_ids "last_ids: both files, trial refused" "" "2,3"

	rm -f "$cfg_dir/hidecore.cfg" "$cfg_dir/trial.cfg" "$TRIAL"
	expect_last_ids_fail "last_ids: no file" "" "name the APIC ids to hide"

	# 13. entries(): match the whole \EFI\hidecore\<name>.efi path, case-insensitively, across partitions and libefivar formats.
	# shellcheck disable=SC2329 # overrides efibootmgr for entries()
	efibootmgr() {
		p='PciRoot(0x0)/Pci(0x2,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00)/HD(1,GPT,cb79d794-d861-423b-9b5b-3dd50c9f17c9,0x800,0x3c000)'
		p2='PciRoot(0x0)/Pci(0x3,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00)/HD(2,GPT,11111111-2222-3333-4444-555555555555,0x800,0x3c000)'
		printf 'DriverOrder: 0000,0001\n'
		printf 'Driver0000* hidecore: hide broken CPU cores\t%s/\\EFI\\hidecore\\hidecore.efi\n' "$p"
		printf 'Driver0001* hidecore: hide broken CPU cores\t%s/\\EFI\\hidecore\\trial.efihidecore-once\n' "$p"
		printf 'Driver0002  hidecore: hide broken CPU cores\t%s/\\efi\\HIDECORE\\hidecore.efi\n' "$p2"
		printf 'Driver0003* other\t%s/\\EFI\\other\\hidecore\\hidecore.efi\n' "$p"
		printf 'Driver0004* tools\t%s/\\tools\\hidecore\\hidecore.efi\n' "$p"
	}
	expect_eq "entries: hidecore" "$(entries hidecore | xargs)" "0000 0002"
	expect_eq "entries: trial" "$(entries trial | xargs)" "0001"

	# Older libefivar wraps the path in File(...).
	# shellcheck disable=SC2329 # overrides efibootmgr for entries()
	efibootmgr() {
		p='PciRoot(0x0)/Pci(0x2,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00)/HD(1,GPT,cb79d794-d861-423b-9b5b-3dd50c9f17c9,0x800,0x3c000)'
		p2='PciRoot(0x0)/Pci(0x3,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00)/HD(2,GPT,11111111-2222-3333-4444-555555555555,0x800,0x3c000)'
		printf 'DriverOrder: 0000,0001\n'
		printf 'Driver0000* hidecore: hide broken CPU cores\t%s/File(\\EFI\\hidecore\\hidecore.efi)\n' "$p"
		printf 'Driver0001* hidecore: hide broken CPU cores\t%s/File(\\EFI\\hidecore\\trial.efi)hidecore-once\n' "$p"
		printf 'Driver0002  hidecore: hide broken CPU cores\t%s/File(\\efi\\HIDECORE\\hidecore.efi)\n' "$p2"
		printf 'Driver0003* other\t%s/File(\\EFI\\other\\hidecore\\hidecore.efi)\n' "$p"
		printf 'Driver0004* tools\t%s/File(\\tools\\hidecore\\hidecore.efi)\n' "$p"
	}
	expect_eq "entries (File): hidecore" "$(entries hidecore | xargs)" "0000 0002"
	expect_eq "entries (File): trial" "$(entries trial | xargs)" "0001"

	# What show_status() says about the trial. A trial that crashed the PC must not look like one that never started.
	printf 'cpu=Test CPU\nthreads=4\napic=2,3\n' >"$cfg_dir/trial.cfg"
	write_madt 0:1 1:1 2:1 3:1
	write_cpuinfo 0:0:0:0 1:0:0:1 2:0:1:2 3:0:1:3
	for star in '*' ' '; do
		# shellcheck disable=SC2329 # overrides efibootmgr for show_status()
		efibootmgr() {
			printf 'DriverOrder: 0000,0001\n'
			printf 'Driver0000* hidecore: hide broken CPU cores\tHD(1)/\\EFI\\hidecore\\hidecore.efi\n'
			printf 'Driver0001%s hidecore: hide broken CPU cores\tHD(1)/\\EFI\\hidecore\\trial.efihidecore-once\n' "$star"
		}
		rm -f "$TRIAL"
		out=$(show_status)
		if [ "$star" = '*' ]; then
			expect_has "status: path with a backslash before t" "$out" '\EFI\hidecore\trial.efi'
			expect_has "status: trial never started" "$out" "The firmware has not started the trial yet."
			expect_not "status: trial never started, not a failure" "$out" "The trial has not worked"
		else
			expect_has "status: trial switched itself off, no report" "$out" "The trial has not worked during this start."
			expect_not "status: trial switched itself off, was started" "$out" "has not started the trial"
		fi
		write_var "$TRIAL" "hidecore 2.0: stopped=trial-failed"
		expect_has "status: trial failed" "$(show_status)" "The trial has not worked during this start."
		write_var "$TRIAL" "hidecore 2.0: load=hidden ready=already image=already patched=1 threads=4 apic=2,3 madt=0x1000"
		expect_has "status: trial worked" "$(show_status)" "This start was the trial."
	done
	rm -f "$TRIAL" "$cfg_dir/trial.cfg"
	# shellcheck disable=SC2329 # restores empty stub for functions loaded from hidecore.sh
	efibootmgr() { :; }

	# 14. cpu_order(): boot processor first, then remaining Enabled entries in table order.
	write_madt 0:1 2:1 4:1 6:1 1:1 3:1 5:1 7:1 0:0 0:0
	write_cpuinfo 0:0:0:0
	expect_eq "cpu_order: boot id 0" "$(cpu_order)" "0 2 4 6 1 3 5 7"

	write_cpuinfo 0:0:0:4
	expect_eq "cpu_order: boot id 4" "$(cpu_order)" "4 0 2 6 1 3 5 7"

	write_madt 0:1 1:0 2:2 3:3 4:0 5:2
	write_cpuinfo 0:0:0:0
	expect_eq "cpu_order: skip flags 0 and 2" "$(cpu_order)" "0 3"
}

orig_path=$PATH
any_failed=0
tested=0

for impl in mawk gawk busybox; do
	bin=$(command -v "$impl" 2>/dev/null) || continue
	tested=$((tested + 1))
	mkdir -p "$tmp/bin-$impl"
	ln -sf "$bin" "$tmp/bin-$impl/awk"
	PATH="$tmp/bin-$impl:$orig_path"
	hash -r
	checks=0
	failed=0
	run_checks
	if [ "$failed" -eq 0 ]; then
		echo "ok: $checks checks, 0 failed ($impl)"
	else
		echo "BAD: $checks checks, $failed failed ($impl)"
		any_failed=1
	fi
done

if [ "$tested" -eq 0 ]; then
	echo "FAILED: none of mawk, gawk or busybox is installed" >&2
	exit 1
fi
exit "$any_failed"
