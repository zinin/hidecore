/*
 * Firmware calls a driver by the Microsoft x64 convention, so RSI and RDI must survive the call, unlike in Linux. This test
 * loads the finished hidecore.efi the way firmware does, starts it with firmware that refuses everything, and looks at the
 * registers.
 */
#include <efi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define RSI 0x1122334455667788ULL
#define RDI 0x99aabbccddeeff00ULL

/* Call entry(image, table) by the Microsoft convention with known RSI and RDI, and store what is in them afterwards. */
uint64_t call_entry(void *entry, void *image, void *table, uint64_t after[2]);
__asm__(".globl call_entry\n"
	"call_entry:\n"
	"	push %rbx\n"
	"	mov %rcx, %rbx\n"
	"	mov %rdi, %rax\n"
	"	mov %rsi, %rcx\n" /* the second argument, table, is in RDX already */
	"	movabs $0x1122334455667788, %rsi\n"
	"	movabs $0x99aabbccddeeff00, %rdi\n"
	"	sub $32, %rsp\n"
	"	call *%rax\n"
	"	add $32, %rsp\n"
	"	mov %rsi, (%rbx)\n"
	"	mov %rdi, 8(%rbx)\n"
	"	pop %rbx\n"
	"	ret\n");

static int calls;

static EFI_STATUS EFIAPI refuse(EFI_HANDLE handle, EFI_GUID *protocol, VOID **interface)
{
	(void)handle;
	(void)protocol;
	(void)interface;
	calls++;
	return EFI_UNSUPPORTED;
}

static uint32_t get32(const uint8_t *p)
{
	uint32_t v;

	memcpy(&v, p, 4);
	return v;
}

/* Lay the file out in memory as its headers say and return the address of the entry point. */
static uint8_t *load(const char *path)
{
	static uint8_t file[1 << 20];
	const uint8_t *pe, *section;
	uint8_t *image;
	FILE *f = fopen(path, "rb");
	size_t size;

	if (!f) {
		perror(path);
		exit(2);
	}
	size = fread(file, 1, sizeof(file), f);
	fclose(f);
	pe = file + get32(file + 0x3c);
	if (size < 0x200 || size == sizeof(file) || memcmp(pe, "PE\0", 4)) {
		printf("%s is not a PE file\n", path);
		exit(2);
	}
	image = mmap(NULL, get32(pe + 80), PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (image == MAP_FAILED) {
		perror("mmap");
		exit(2);
	}
	memcpy(image, file, get32(pe + 84));
	section = pe + 24 + (pe[20] | pe[21] << 8);
	for (int n = pe[6] | pe[7] << 8; n--; section += 40)
		memcpy(image + get32(section + 12), file + get32(section + 20), get32(section + 16));
	return image + get32(pe + 40);
}

int main(int argc, char **argv)
{
	EFI_BOOT_SERVICES services = {.HandleProtocol = refuse};
	EFI_SYSTEM_TABLE table = {.BootServices = &services};
	uint64_t after[2] = {0, 0};
	uint64_t status = call_entry(load(argc > 1 ? argv[1] : "build/hidecore.efi"), (void *)1, &table, after);
	int ok = EFI_ERROR(status) && calls == 1 && after[0] == RSI && after[1] == RDI;

	printf("%s: status %#llx, %d call of the firmware, RSI %s, RDI %s\n", ok ? "ok" : "BAD", (unsigned long long)status, calls,
	       after[0] == RSI ? "kept" : "LOST", after[1] == RDI ? "kept" : "LOST");
	return !ok;
}
