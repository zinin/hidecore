/* Tests of the settings file on an ordinary PC: built with ASan and UBSan, no UEFI needed. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../src/config.h"

#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))

static int failed, passed;

static void check(int ok, const char *what, const char *detail)
{
	if (ok) {
		passed++;
		return;
	}
	failed++;
	printf("FAILED: %s: %s\n", what, detail);
}

/* The parser gets an allocation of the exact size, so ASan catches any read beyond the end. */
static bool parse(const char *text, size_t len, char **copy, struct config *c)
{
	*copy = malloc(len ? len : 1);
	memcpy(*copy, text, len);
	return config_parse(*copy, len, c);
}

static void test_good(void)
{
	static const struct {
		const char *text, *cpu;
		unsigned int n;
		uint32_t ids[3];
	} good[] = {
		{"cpu=AMD Ryzen 7 PRO 6850U with Radeon Graphics\nthreads=16\napic=2,3\n",
		 "AMD Ryzen 7 PRO 6850U with Radeon Graphics", 2, {2, 3}},
		{"apic=2,3\nthreads=16\ncpu=X 1\n", "X 1", 2, {2, 3}},
		{"cpu=X\nthreads=16\napic=2,3", "X", 2, {2, 3}},                    /* no line end at the end */
		{"cpu=X\r\nthreads=16\r\napic=2,3\r\n", "X", 2, {2, 3}},            /* saved in Windows */
		{"# note\n\n  # more\ncpu=X\n\t\nthreads=16\napic=7\n", "X", 1, {7}}, /* comments and empty lines */
		{" cpu = X  1 \t\n threads =\t16 \n apic\t= 10 ,  11,\t12 \n", "X  1", 3, {10, 11, 12}}, /* spaces around */
		{"cpu=A=B\nthreads=16\napic=0\n", "A=B", 1, {0}},
		{"cpu=X\nthreads=16\napic=4294967295,007\n", "X", 2, {4294967295U, 7}},
	};

	for (size_t i = 0; i < ARRAY_SIZE(good); i++) {
		struct config c;
		char *copy;
		bool ok = parse(good[i].text, strlen(good[i].text), &copy, &c);

		check(ok, "refused a good file", good[i].text);
		if (ok) {
			check(c.cpu_len == strlen(good[i].cpu) && !memcmp(c.cpu, good[i].cpu, c.cpu_len), "wrong processor name",
			      good[i].text);
			check(c.threads == 16, "wrong number of threads", good[i].text);
			check(c.n_ids == good[i].n && !memcmp(c.ids, good[i].ids, good[i].n * sizeof(c.ids[0])), "wrong list of ids",
			      good[i].text);
		}
		free(copy);
	}
}

static void test_bad(void)
{
	static const char *const bad[] = {
		"", "\n", "# only a comment\n",
		"threads=16\napic=2,3\n", "cpu=X\napic=2,3\n", "cpu=X\nthreads=16\n", /* something is missing */
		"cpu=\nthreads=16\napic=2,3\n", "cpu=  \nthreads=16\napic=2,3\n",    /* empty values */
		"cpu=X\nthreads=\napic=2,3\n", "cpu=X\nthreads=16\napic=\n", "cpu=X\nthreads=16\napic= \n",
		"cpu=X\nthreads=16\napic=2\napic=3\n", "cpu=X\ncpu=Y\nthreads=16\napic=2\n", /* the same setting twice */
		"cpu=X\nthreads=16\nthreads=16\napic=2\n",
		"cpu=X\nthreads=0\napic=2,3\n", "cpu=X\nthreads=16,16\napic=2,3\n", "cpu=X\nthreads=all\napic=2,3\n",
		"cpu=X\nthreads=16\napic=2,3\ncores=1\n", "cpu=X\nthreads=16\napic=2,3\nhide\n",
		"cpu=X\nthreads=16\napic=2,3\n=\n", "cpux=X\nthreads=16\napic=2,3\n",
		"CPU=X\nthreads=16\napic=2,3\n", "ap=X\ncpu=X\nthreads=16\napic=2\n",
		"cpu=X\nthreads=16\napic=2,,3\n", "cpu=X\nthreads=16\napic=,2\n", "cpu=X\nthreads=16\napic=2,\n",
		"cpu=X\nthreads=16\napic=2 3\n", "cpu=X\nthreads=16\napic=0x2\n", "cpu=X\nthreads=16\napic=-2\n",
		"cpu=X\nthreads=16\napic=2-3\n", "cpu=X\nthreads=16\napic=2a\n", "cpu=X\nthreads=16\napic=2;3\n",
		"cpu=X\nthreads=16\napic=4294967296\n",             /* more than 32 bits */
		"cpu=X\nthreads=16\napic=99999999999999999999\n",
		"\xef\xbb\xbf" "cpu=X\nthreads=16\napic=2,3\n",     /* a byte order mark from an editor */
	};
	static const char utf16[] = "c\0p\0u\0=\0X\0\n\0t\0h\0r\0e\0a\0d\0s\0=\0004\0\n\0a\0p\0i\0c\0=\0002\0\n";
	struct config c;
	char *copy;

	for (size_t i = 0; i < ARRAY_SIZE(bad); i++) {
		check(!parse(bad[i], strlen(bad[i]), &copy, &c), "accepted a bad file", bad[i]);
		free(copy);
	}
	check(!parse(utf16, sizeof(utf16), &copy, &c), "accepted a bad file", "UTF-16");
	free(copy);
}

/* As many ids as fit, and one more. */
static void test_long_list(void)
{
	char text[1024] = "cpu=X\nthreads=99\napic=0";
	struct config c;
	char *copy;

	for (int i = 1; i < CONFIG_MAX_IDS; i++)
		sprintf(text + strlen(text), ",%d", i);
	check(parse(text, strlen(text), &copy, &c), "refused a good file", "the longest list");
	check(c.n_ids == CONFIG_MAX_IDS && c.ids[CONFIG_MAX_IDS - 1] == CONFIG_MAX_IDS - 1, "wrong list of ids", "the longest list");
	free(copy);
	strcat(text, ",99");
	check(!parse(text, strlen(text), &copy, &c), "accepted a bad file", "a list that is too long");
	free(copy);
}

/* The processor gives its name as 48 bytes, padded with zeros and sometimes with spaces. */
static void test_cpu_name(void)
{
	static const struct {
		const char *setting, *name;
		bool same;
	} names[] = {
		{"AMD Ryzen 7 PRO 6850U with Radeon Graphics", "AMD Ryzen 7 PRO 6850U with Radeon Graphics", true},
		{"AMD Ryzen 7 PRO 6850U with Radeon Graphics", "AMD Ryzen 7 PRO 6850U with Radeon Graphics     ", true},
		{"Intel(R) Xeon(R) CPU           X5650  @ 2.67GHz", "Intel(R) Xeon(R) CPU           X5650  @ 2.67GHz", true},
		{"Intel(R) Core(TM) i5 CPU", "       Intel(R) Core(TM) i5 CPU", true},
		{"123456789012345678901234567890123456789012345678", "123456789012345678901234567890123456789012345678", true},
		{"AMD Ryzen 7 PRO 6850U", "AMD Ryzen 7 PRO 6850U with Radeon Graphics", false},
		{"AMD Ryzen 7 PRO 6850U with Radeon Graphics", "AMD Ryzen 7 PRO 6850U", false},
		{"AMD Ryzen 7 PRO 6850U with Radeon Graphics", "AMD Ryzen 7 8845HS w/ Radeon 780M Graphics", false},
		{"X", "", false},
		{"X", "    ", false},
	};

	for (size_t i = 0; i < ARRAY_SIZE(names); i++) {
		struct config c = {.cpu = names[i].setting, .cpu_len = strlen(names[i].setting)};
		char *cpuid = calloc(1, 48);

		memcpy(cpuid, names[i].name, strlen(names[i].name));
		check(config_cpu_is(&c, cpuid, 48) == names[i].same, "wrong answer about the processor", names[i].name);
		free(cpuid);
	}
}

/* Random damage: whatever comes in, no crash, no endless loop, and an accepted file has a name and at least one id. */
static void test_fuzz(unsigned int rounds)
{
	static const char good[] = "# hidecore\r\ncpu=AMD Ryzen 7 PRO 6850U\r\nthreads=16\r\napic=2, 3,4294967295\r\n";
	static const char alphabet[] = "0123456789,,==\n\n\r\t  #apicu\0\xff";
	unsigned int accepted = 0, refused = 0;

	srand(1);
	for (unsigned int r = 0; r < rounds; r++) {
		size_t len = rand() % 4 ? sizeof(good) - 1 : (size_t)rand() % sizeof(good);
		char text[sizeof(good)];
		struct config c;
		char *copy;

		memcpy(text, good, sizeof(good));
		for (int n = rand() % 5; n && len; n--)
			text[(size_t)rand() % len] = alphabet[(size_t)rand() % (sizeof(alphabet) - 1)];
		if (parse(text, len, &copy, &c)) {
			accepted++;
			if (!c.n_ids || c.n_ids > CONFIG_MAX_IDS || !c.threads || !c.cpu_len || c.cpu < copy ||
			    c.cpu + c.cpu_len > copy + len) {
				check(0, "random damage", "accepted without a name, threads or ids");
				break;
			}
		} else {
			refused++;
		}
		free(copy);
	}
	passed += (int)rounds;
	check(accepted && refused, "random damage", "only one kind of answer");
	printf("random damage: accepted %u, refused %u\n", accepted, refused);
}

int main(void)
{
	test_good();
	test_bad();
	test_long_list();
	test_cpu_name();
	test_fuzz(300000);
	printf("%s: %d checks, %d failed\n", failed ? "BAD" : "ok", passed + failed, failed);
	return failed ? 1 : 0;
}
