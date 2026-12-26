/* Tests of the change to the processor table on an ordinary PC: built with ASan and UBSan, no UEFI needed. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../src/madt.h"

#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))

static const uint32_t core1[] = {2, 3};
static int failed, passed;

static void check(int ok, const char *fmt, ...)
{
	va_list ap;

	if (ok) {
		passed++;
		return;
	}
	failed++;
	va_start(ap, fmt);
	fputs("FAILED: ", stdout);
	vprintf(fmt, ap);
	putchar('\n');
	va_end(ap);
}

static uint8_t sum(const uint8_t *t, size_t len)
{
	uint8_t s = 0;

	while (len--)
		s = (uint8_t)(s + *t++);
	return s;
}

static void fix_sum(uint8_t *t, size_t len)
{
	t[9] = 0;
	t[9] = (uint8_t)-sum(t, len);
}

static void put32(uint8_t *p, uint32_t v)
{
	memcpy(p, &v, 4);
}

static size_t load(const char *path, uint8_t **out)
{
	uint8_t buf[4096];
	FILE *f = fopen(path, "rb");
	size_t n;

	if (!f) {
		perror(path);
		exit(2);
	}
	n = fread(buf, 1, sizeof(buf), f);
	fclose(f);
	*out = malloc(n); /* the exact size: ASan catches any access beyond the end */
	memcpy(*out, buf, n);
	return n;
}

static uint8_t *copy(const uint8_t *t, size_t len)
{
	uint8_t *c = malloc(len);

	memcpy(c, t, len);
	return c;
}

/* How many processors the last call has seen. */
static uint32_t seen;

static enum madt_result hide(uint8_t *t, size_t len, const uint32_t *ids, unsigned int n, uint32_t count, uint32_t boot)
{
	seen = 12345;
	return madt_hide(t, len, ids, n, count, boot, &seen);
}

/*
 * A real table: GMKtec NucBox M7 Ultra, BIOS 1.04. The expected bytes are the ones that let Windows and Linux start on
 * that PC on 26 December 2026.
 */
static void test_real_table(const uint8_t *real, size_t len)
{
	uint8_t *t = copy(real, len);
	size_t i;

	check(len == 0xe8 && t[9] == 0x07 && sum(t, len) == 0, "wrong sample table");
	check(hide(t, len, core1, 2, 16, 0) == MADT_HIDDEN, "real table: core 1 not hidden");
	check(seen == 16, "real table: %u processors seen, expected 16", seen);
	for (i = 0; i < len; i++) {
		uint8_t want = i == 9 ? 0x09 : i == 0x40 || i == 0x48 ? 0 : real[i];

		check(t[i] == want, "real table: byte %#zx = %#x, expected %#x", i, t[i], want);
	}
	check(sum(t, len) == 0, "real table: checksum");

	uint8_t *again = copy(t, len);

	check(hide(t, len, core1, 2, 16, 0) == MADT_ALREADY, "second call: expected ALREADY");
	check(seen == 16, "second call: %u processors seen, hidden ones must count", seen);
	check(!memcmp(t, again, len), "the second call changed the table");
	free(again);
	free(t);
}

/* A call that must return want and change nothing. */
static void untouched(uint8_t *t, size_t len, const uint32_t *ids, unsigned int n, uint32_t boot, enum madt_result want,
		      const char *what)
{
	uint8_t *before = copy(t, len);
	enum madt_result got = hide(t, len, ids, n, 16, boot);

	check(got == want, "%s: got %d, expected %d", what, got, want);
	check(!memcmp(t, before, len), "%s: the table has changed", what);
	free(before);
}

static void test_refusals(const uint8_t *real, size_t len)
{
	static const uint32_t absent[] = {40, 41}, all[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15};
	uint8_t *t = copy(real, len);

	untouched(t, len, core1, 2, 2, MADT_REFUSED, "boot processor 2");
	untouched(t, len, core1, 2, 3, MADT_REFUSED, "boot processor 3");
	untouched(t, len, all, ARRAY_SIZE(all), 0, MADT_REFUSED, "all processors");
	untouched(t, len, core1, 2, 77, MADT_REFUSED, "the boot processor is not in the table");
	untouched(t, len, absent, 2, 0, MADT_NO_CPU, "no such processors");
	check(seen == 16, "no such processors: %u seen", seen);
	untouched(t, len - 1, core1, 2, 0, MADT_BAD, "the table is longer than the memory");
	check(seen == 0, "damaged table: %u processors seen", seen);
	untouched(t, 43, core1, 2, 0, MADT_BAD, "shorter than the header");
	untouched(t, 4, core1, 2, 0, MADT_BAD, "only the signature");
	untouched(t, 0, core1, 2, 0, MADT_BAD, "empty");
	free(t);

	/* Any damaged byte breaks the checksum. */
	for (size_t i = 0; i < len; i++) {
		t = copy(real, len);
		t[i] ^= 0x11;
		untouched(t, len, core1, 2, 0, MADT_BAD, "damaged byte");
		free(t);
	}
}

/* Entries of a wrong length under a correct checksum: no endless loop and no step outside the table. */
static void test_broken_entries(const uint8_t *real, size_t len)
{
	static const uint8_t lens[] = {0, 1, 2, 3, 7, 9, 200, 255};

	for (size_t i = 0; i < ARRAY_SIZE(lens); i++) {
		uint8_t *t = copy(real, len);

		t[0x3c + 1] = lens[i]; /* the length of the entry of processor 2 */
		fix_sum(t, len);
		untouched(t, len, core1, 2, 0, MADT_BAD, "wrong length of a processor entry");
		free(t);

		t = copy(real, len);
		t[len - 10 + 1] = lens[i] == 9 ? 11 : lens[i]; /* the last entry of the table */
		fix_sum(t, len);
		untouched(t, len, core1, 2, 0, MADT_BAD, "wrong length of the last entry");
		free(t);
	}

	/* The last entry is cut after one byte: it has a type but no length. */
	uint8_t *t = malloc(len + 1);

	memcpy(t, real, len);
	t[len] = 0;
	put32(t + 4, (uint32_t)len + 1);
	fix_sum(t, len + 1);
	untouched(t, len + 1, core1, 2, 0, MADT_BAD, "cut entry");
	free(t);
}

static void test_variants(const uint8_t *real, size_t len)
{
	uint8_t *t = copy(real, len);

	/* The number of processors is right, but one id is missing, so the ids have been given out anew. */
	t[0x44 + 3] = 0x63;
	fix_sum(t, len);
	untouched(t, len, core1, 2, 0, MADT_NO_CPU, "only thread 2");
	check(seen == 16, "only thread 2: %u seen", seen);
	free(t);

	t = copy(real, len);
	t[0x3c + 3] = 0x63;
	fix_sum(t, len);
	untouched(t, len, core1, 2, 0, MADT_NO_CPU, "only thread 3");
	check(seen == 16, "only thread 3: %u seen", seen);
	free(t);

	/* With SMT switched off in the BIOS thread 3 is gone too, but the number tells the reason. */
	t = copy(real, len);
	t[0x44 + 3] = 0x63;
	t[0x48] = 0;
	fix_sum(t, len);
	untouched(t, len, core1, 2, 0, MADT_OTHER, "SMT switched off");
	check(seen == 15, "SMT switched off: %u seen", seen);
	free(t);

	/* A duplicate id in the list still hides both threads. */
	static const uint32_t dup[] = {2, 2, 3};

	t = copy(real, len);
	check(hide(t, len, dup, ARRAY_SIZE(dup), 16, 0) == MADT_HIDDEN && !t[0x40] && !t[0x48] && !sum(t, len),
	      "duplicate id in list");
	check(seen == 16, "duplicate id in list: %u seen", seen);
	free(t);

	/* Online Capable (bit 1) goes too: otherwise the OS could start the processor later. */
	t = copy(real, len);
	t[0x40] = 3;
	t[0x48] = 2;
	fix_sum(t, len);
	check(hide(t, len, core1, 2, 16, 0) == MADT_HIDDEN && !t[0x40] && !t[0x48] && !sum(t, len), "Online Capable");
	free(t);

	/* One of the two threads is hidden already: hide the other. */
	t = copy(real, len);
	t[0x40] = 0;
	fix_sum(t, len);
	check(hide(t, len, core1, 2, 16, 0) == MADT_HIDDEN && !t[0x40] && !t[0x48] && !sum(t, len), "half of a core");
	free(t);

	/* x2APIC entries (type 9). */
	size_t xlen = 44 + 3 * 16;

	t = calloc(1, xlen);
	memcpy(t, real, 44);
	put32(t + 4, (uint32_t)xlen);
	for (uint32_t i = 0; i < 3; i++) {
		uint8_t *e = t + 44 + 16 * i;

		e[0] = 9;
		e[1] = 16;
		put32(e + 4, i + 1); /* ids 1, 2, 3 */
		put32(e + 8, 1);
		put32(e + 12, i + 1);
	}
	fix_sum(t, xlen);
	check(hide(t, xlen, core1, 2, 3, 1) == MADT_HIDDEN && t[44 + 8] == 1 && !t[60 + 8] && !t[76 + 8] && !sum(t, xlen),
	      "x2APIC entries");
	check(hide(t, xlen, core1, 2, 3, 1) == MADT_ALREADY, "x2APIC entries: second call");

	/* x2APIC with one of the two ids missing: right count, still refused with NO_CPU. */
	uint8_t *x = copy(t, xlen), *xbefore;

	put32(x + 44 + 16 + 8, 1);
	put32(x + 44 + 32 + 4, 99);
	put32(x + 44 + 32 + 8, 1);
	fix_sum(x, xlen);
	xbefore = copy(x, xlen);
	check(hide(x, xlen, core1, 2, 3, 1) == MADT_NO_CPU && seen == 3 && !memcmp(x, xbefore, xlen), "x2APIC: only thread 2");
	free(xbefore);
	free(x);

	x = copy(t, xlen);
	put32(x + 44 + 16 + 4, 99);
	put32(x + 44 + 16 + 8, 1);
	put32(x + 44 + 32 + 8, 1);
	fix_sum(x, xlen);
	xbefore = copy(x, xlen);
	check(hide(x, xlen, core1, 2, 3, 1) == MADT_NO_CPU && seen == 3 && !memcmp(x, xbefore, xlen), "x2APIC: only thread 3");
	free(xbefore);
	free(x);
	free(t);
}

/*
 * The settings were written for a PC with another number of threads. For example, SMT was switched off in the BIOS after that:
 * then eight processors are left, and ids 2 and 3 may be two healthy cores.
 */
static void test_other_number(const uint8_t *real, size_t len)
{
	static const uint32_t wrong[] = {0, 8, 14, 15, 17};
	uint8_t *t = copy(real, len);

	for (size_t i = 0; i < ARRAY_SIZE(wrong); i++) {
		check(hide(t, len, core1, 2, wrong[i], 0) == MADT_OTHER, "expected %u processors: expected OTHER", wrong[i]);
		check(seen == 16, "expected %u processors: %u seen", wrong[i], seen);
		check(!memcmp(t, real, len), "expected %u processors: the table has changed", wrong[i]);
	}
	for (size_t i = 8; i < 16; i++)
		t[0x2c + 8 * i + 4] = i % 2 ? 2 : 0; /* absent, and "may be plugged in later" does not count either */
	fix_sum(t, len);
	untouched(t, len, core1, 2, 0, MADT_OTHER, "half of the processors are gone");
	check(seen == 8, "half of the processors are gone: %u seen", seen);
	check(hide(t, len, core1, 2, 8, 0) == MADT_HIDDEN, "eight processors, and eight are expected");
	check(hide(t, len, core1, 2, 8, 0) == MADT_ALREADY, "eight processors, hidden ones count too");
	free(t);
}

/* Random damage under a correct checksum: only the flags of processors 2 and 3 and the checksum may ever change. */
static void test_fuzz(const uint8_t *real, size_t len, unsigned int rounds)
{
	unsigned int results[6] = {0};

	srand(1);
	for (unsigned int r = 0; r < rounds; r++) {
		uint8_t *t = copy(real, len), *before;
		unsigned int n = 1 + (unsigned int)rand() % 4;
		enum madt_result got;
		int bad = 0;

		while (n--)
			t[rand() % 3 ? 44 + (size_t)rand() % (len - 44) : (size_t)rand() % len] = (uint8_t)rand();
		if (rand() % 8)
			fix_sum(t, len);
		before = copy(t, len);
		got = hide(t, len, core1, 2, 16, 0);
		results[got]++;
		if (got != MADT_HIDDEN) {
			bad = !!memcmp(t, before, len);
		} else {
			unsigned int flags = 0, ids_seen = 0;

			for (size_t o = 44; o < len; o += before[o + 1]) {
				int is2 = (before[o] == 0 && before[o + 3] == 2) ||
					  (before[o] == 9 && !before[o + 5] && !before[o + 6] && !before[o + 7] &&
					   before[o + 4] == 2);
				int is3 = (before[o] == 0 && before[o + 3] == 3) ||
					  (before[o] == 9 && !before[o + 5] && !before[o + 6] && !before[o + 7] &&
					   before[o + 4] == 3);
				int hit = is2 || is3;
				size_t f = o + (before[o] == 9 ? 8 : 4);

				ids_seen |= (unsigned int)is2 | ((unsigned int)is3 << 1);
				for (size_t i = o; i < o + before[o + 1]; i++) {
					if (hit && i == f) {
						bad |= t[i] != (before[i] & ~3);
						flags |= before[i] & 3;
					} else {
						bad |= t[i] != before[i];
					}
				}
			}
			for (size_t i = 0; i < 44; i++)
				bad |= i != 9 && t[i] != before[i];
			bad |= sum(t, len) || !flags || ids_seen != 3;
		}
		if (bad) {
			check(0, "random damage: round %u, result %d", r, got);
			break;
		}
		free(before);
		free(t);
	}
	passed += (int)rounds;
	for (size_t i = 0; i < ARRAY_SIZE(results); i++)
		check(i == MADT_ALREADY || results[i], "random damage never gave result %zu", i);
	printf("random damage: hidden %u, already %u, no such cpu %u, another number %u, bad table %u, refused %u\n", results[0],
	       results[1], results[2], results[3], results[4], results[5]);
}

int main(int argc, char **argv)
{
	uint8_t *real;
	size_t len = load(argc > 1 ? argv[1] : "tests/fixtures/madt-nucbox-m7-ultra.bin", &real);

	test_real_table(real, len);
	test_refusals(real, len);
	test_broken_entries(real, len);
	test_variants(real, len);
	test_other_number(real, len);
	test_fuzz(real, len, 300000);
	free(real);
	printf("%s: %d checks, %d failed\n", failed ? "BAD" : "ok", passed + failed, failed);
	return failed ? 1 : 0;
}
