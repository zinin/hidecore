#!/bin/sh
# Fast tests for what grub/05_hidecore writes into the boot menu. What GRUB does with it is tested in virtual machines.
set -eu

script=$(dirname "$0")/../grub/05_hidecore
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
checks=0
mkdir "$tmp/modules"
echo 'grub_quote() { cat; }' >"$tmp/grub-mkconfig_lib" # so that the test works without GRUB

# The menu goes to $tmp/menu, the messages to $tmp/messages.
generate() {
	env pkgdatadir="$tmp" HIDECORE_GRUB_MODULES="$tmp/modules" HIDECORE_PRODUCT="Test PC" HIDECORE_ESP_UUID=1234-ABCD \
		sh "$script" >"$tmp/menu" 2>"$tmp/messages"
}

check() {
	what=$1
	shift
	checks=$((checks + 1))
	"$@" || {
		echo "FAILED: $what" >&2
		cat "$tmp/menu" "$tmp/messages" >&2
		exit 1
	}
}

# What the menu does with the driver, in the order of the script.
steps() {
	grep -oE 'rmmod peimage|chainloader /EFI/hidecore/hidecore.efi now|if boot|insmod peimage' "$tmp/menu" | tr '\n' ','
}

check "no error" generate
check "no messages" [ ! -s "$tmp/messages" ]
check "the driver is started" [ "$(steps)" = "chainloader /EFI/hidecore/hidecore.efi now,if boot," ]

# The signed GRUB of Debian and Ubuntu refuses drivers as long as its module peimage is loaded.
: >"$tmp/modules/peimage.mod"
check "with peimage: no error" generate
check "peimage is unloaded before the driver is started and comes back afterwards" \
	[ "$(steps)" = "rmmod peimage,chainloader /EFI/hidecore/hidecore.efi now,if boot,insmod peimage," ]
if command -v grub-script-check >/dev/null; then
	check "GRUB understands the menu" grub-script-check "$tmp/menu"
fi
echo "ok: $checks checks, 0 failed (05_hidecore)"
