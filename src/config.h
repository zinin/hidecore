/*
 * The settings file, hidecore.cfg: which threads to hide and on which processor.
 *
 *   # a comment
 *   cpu=AMD Ryzen 7 PRO 6850U with Radeon Graphics
 *   threads=16
 *   apic=2,3
 *
 * There is nothing of UEFI here, so the same code goes into the driver and into an ordinary test program
 * (tests/test_config.c).
 */
#ifndef HIDECORE_CONFIG_H
#define HIDECORE_CONFIG_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define CONFIG_MAX_IDS 64

struct config {
	const char *cpu; /* the processor's name: a piece of the file's text, without a zero at the end */
	size_t cpu_len;
	uint32_t threads;             /* how many threads the PC has, with the hidden ones */
	uint32_t ids[CONFIG_MAX_IDS]; /* APIC ids of the threads to hide */
	unsigned int n_ids;
};

/* Read the settings. False means that something in the file is unclear: then nothing may be hidden. */
bool config_parse(const char *text, size_t len, struct config *c);

/* Is this the processor from the settings? name is what CPUID returns: len bytes, padded with zeros or spaces. */
bool config_cpu_is(const struct config *c, const char *name, size_t len);

#endif
