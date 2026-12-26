#include "madt.h"

#define MADT_ENTRIES 44 /* entries follow the ACPI header (36 bytes), the LAPIC address and the flags */
#define TABLE_SUM 9     /* the checksum byte in the ACPI header */

#define ENTRY_LAPIC 0  /* a processor: length 8, the APIC id is byte 3, the flags start at byte 4 */
#define ENTRY_X2APIC 9 /* a processor with an id above 254: length 16, the id starts at byte 4, the flags at byte 8 */

#define CPU_ENABLED 1U
#define CPU_ONLINE_CAPABLE 2U

static uint32_t get32(const uint8_t *p)
{
	return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint8_t sum(const uint8_t *t, size_t len)
{
	uint8_t s = 0;

	while (len--)
		s = (uint8_t)(s + *t++);
	return s;
}

static int listed(uint32_t id, const uint32_t *ids, unsigned int n_ids)
{
	while (n_ids--)
		if (ids[n_ids] == id)
			return 1;
	return 0;
}

/* Decode one MADT entry. Returns 1 for a processor (id and flags pointer set), 0 for other types, -1 if damaged. */
static int entry_cpu(uint8_t *e, size_t left, uint32_t *id, uint8_t **flags)
{
	if (left < 2 || e[1] < 2 || e[1] > left)
		return -1;
	if (e[0] == ENTRY_LAPIC) {
		if (e[1] != 8)
			return -1;
		*id = e[3];
		*flags = e + 4;
		return 1;
	}
	if (e[0] == ENTRY_X2APIC) {
		if (e[1] != 16)
			return -1;
		*id = get32(e + 4);
		*flags = e + 8;
		return 1;
	}
	return 0;
}

/* Every id in ids must appear in at least one processor entry of the checked table, with or without flags. */
static int all_found(uint8_t *table, size_t len, const uint32_t *ids, unsigned int n_ids)
{
	for (unsigned int i = 0; i < n_ids; i++) {
		int here = 0;

		for (size_t o = MADT_ENTRIES; o < len; o += table[o + 1]) {
			uint32_t id;
			uint8_t *flags;

			if (entry_cpu(table + o, len - o, &id, &flags) == 1 && id == ids[i]) {
				here = 1;
				break;
			}
		}
		if (!here)
			return 0;
	}
	return 1;
}

enum madt_result madt_hide(uint8_t *table, size_t max, const uint32_t *ids, unsigned int n_ids, uint32_t count,
			   uint32_t boot_id, uint32_t *seen)
{
	unsigned int found = 0, others = 0, visible = 0, boot_ok = 0;
	size_t len, o;

	*seen = 0;
	if (max < MADT_ENTRIES || table[0] != 'A' || table[1] != 'P' || table[2] != 'I' || table[3] != 'C')
		return MADT_BAD;
	len = get32(table + 4);
	if (len < MADT_ENTRIES || len > max || sum(table, len))
		return MADT_BAD;

	/* The first pass checks every entry and changes nothing. The second one clears the flags. */
	for (int change = 0; change < 2; change++) {
		for (o = MADT_ENTRIES; o < len; o += table[o + 1]) {
			uint8_t *flags;
			uint32_t id;
			int kind = entry_cpu(table + o, len - o, &id, &flags);

			if (kind < 0)
				return MADT_BAD;
			if (!kind)
				continue;
			if (!listed(id, ids, n_ids)) {
				others += *flags & CPU_ENABLED;
				boot_ok |= id == boot_id && (*flags & CPU_ENABLED);
				continue;
			}
			found++;
			visible += !!(*flags & (CPU_ENABLED | CPU_ONLINE_CAPABLE));
			if (change)
				*flags &= (uint8_t)~(CPU_ENABLED | CPU_ONLINE_CAPABLE);
		}
		if (change)
			break;
		*seen = found + others;
		if (!found)
			return MADT_NO_CPU;
		if (*seen != count)
			return MADT_OTHER;
		if (!all_found(table, len, ids, n_ids))
			return MADT_NO_CPU;
		if (!boot_ok)
			return MADT_REFUSED;
		if (!visible)
			return MADT_ALREADY;
	}
	table[TABLE_SUM] = (uint8_t)(table[TABLE_SUM] - sum(table, len));
	return MADT_HIDDEN;
}
