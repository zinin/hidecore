/*
 * The ACPI table of processors (MADT, signature "APIC"): mark logical processors as absent.
 *
 * There is nothing of UEFI here, so the same code goes into the driver and into an ordinary test program
 * (tests/test_madt.c).
 */
#ifndef HIDECORE_MADT_H
#define HIDECORE_MADT_H

#include <stddef.h>
#include <stdint.h>

enum madt_result {
	MADT_HIDDEN,  /* this call cleared the flags */
	MADT_ALREADY, /* the processors were hidden before, the table is untouched */
	MADT_NO_CPU,  /* some of these ids are not in the table, the table is untouched */
	MADT_OTHER,   /* the PC has another number of processors than expected, the table is untouched */
	MADT_BAD,     /* the table is damaged or unfamiliar, untouched */
	MADT_REFUSED, /* one of the processors to hide is the boot processor, the table is untouched */
};

/*
 * Clear the Enabled and Online Capable flags of the processors whose APIC ids are in ids, and fix the checksum. Every id in
 * ids must be present in the table; otherwise nothing is changed and MADT_NO_CPU is returned.
 * max is how many bytes may be read at table; boot_id is the APIC id of the processor that runs the boot. count is how many
 * processors the PC must have, with the hidden ones. If the number is different, somebody has changed the BIOS settings,
 * switched SMT off for example, and the same ids may belong to other cores now. seen gets the number that was found, 0 if the
 * table is damaged.
 * The table changes either completely or not at all, and only after all of it has been checked.
 */
enum madt_result madt_hide(uint8_t *table, size_t max, const uint32_t *ids, unsigned int n_ids, uint32_t count,
			   uint32_t boot_id, uint32_t *seen);

#endif
