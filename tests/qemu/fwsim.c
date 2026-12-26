/*
 * Only for the tests in QEMU: plays inconvenient firmware. The options of its Driver#### entry give the mode (only the first
 * letter is checked):
 *   late        there is no table of processors before ReadyToBoot (AMI Aptio V in the NucBox M7 Ultra behaves like this);
 *   restore     on ReadyToBoot processors 2 and 3 are enabled again (the firmware rewrites the table before the boot);
 *   full        until ReadyToBoot the variables Driver#### cannot be written, as if the variable storage were full;
 *   xsdt        at load the checksum of the XSDT is wrong, on ReadyToBoot it is computed anew;
 *   pointer     at load the checksum of the first 20 bytes of the RSDP is wrong, on ReadyToBoot both checksums are computed anew;
 *   nooptions   until ReadyToBoot StartImage clears LoadOptions and LoadOptionsSize of the image it starts;
 *   incomplete  at load processor 1 has no flags in the table, on ReadyToBoot its Enabled flag is set again;
 *   smt         at load processors 1 and 3 have no flags in the table and stay so, as if SMT were switched off in the BIOS;
 *   always      whenever a file is loaded, processors 2 and 3 are enabled again;
 *   twin        at load puts a copy of the MADT into the XSDT alongside the real one, so there are two APIC tables.
 * With a capital letter (Late, Restore) the same happens after all ReadyToBoot handlers.
 */
#include <efi.h>

static EFI_GUID acpi20_guid = ACPI_20_TABLE_GUID;
static EFI_GUID loaded_image_guid = EFI_LOADED_IMAGE_PROTOCOL_GUID;
static EFI_GUID ready_to_boot_guid = {0x7ce88fb3, 0x4bd7, 0x4679, {0x87, 0xa8, 0xa8, 0xd8, 0xde, 0xe5, 0x0d, 0x2b}};
static EFI_SYSTEM_TABLE *st;
static EFI_EVENT after[2];
static EFI_SET_VARIABLE set_variable;
static EFI_IMAGE_START start_image;
static UINT8 *madt;
static char mode;

static UINT8 sum(const UINT8 *t, UINT32 len)
{
	UINT8 s = 0;

	while (len--)
		s = (UINT8)(s + *t++);
	return s;
}

static void fix_sum(UINT8 *t, UINT32 len, UINT32 offset)
{
	t[offset] = 0;
	t[offset] = (UINT8)-sum(t, len);
}

static EFI_STATUS EFIAPI storage_full(CHAR16 *name, EFI_GUID *vendor, UINT32 attributes, UINTN size, VOID *data)
{
	return name[0] == 'D' ? EFI_OUT_OF_RESOURCES : set_variable(name, vendor, attributes, size, data);
}

static EFI_STATUS EFIAPI drop_options(EFI_HANDLE image, UINTN *exit_data_size, CHAR16 **exit_data)
{
	EFI_LOADED_IMAGE_PROTOCOL *li;

	if (!EFI_ERROR(st->BootServices->HandleProtocol(image, &loaded_image_guid, (VOID **)&li))) {
		li->LoadOptions = NULL;
		li->LoadOptionsSize = 0;
	}
	return start_image(image, exit_data_size, exit_data);
}

static UINT8 *find_rsdp(void)
{
	for (UINTN i = 0; i < st->NumberOfTableEntries; i++)
		if (*(UINT32 *)&st->ConfigurationTable[i].VendorGuid == acpi20_guid.Data1)
			return st->ConfigurationTable[i].VendorTable;
	return NULL;
}

static UINT8 *find_xsdt(void)
{
	UINT8 *rsdp = find_rsdp();

	return rsdp ? *(UINT8 **)(rsdp + 24) : NULL;
}

static UINT8 *find_madt(void)
{
	UINT8 *xsdt = find_xsdt();

	if (!xsdt)
		return NULL;
	for (UINT32 o = 36; o < *(UINT32 *)(xsdt + 4); o += 8) {
		UINT8 *t = (UINT8 *)*(UINT64 __attribute__((aligned(4))) *)(xsdt + o);
		if (*(UINT32 *)t == 0x43495041) /* "APIC" */
			return t;
	}
	return NULL;
}

static void set_flags(UINT8 *m, UINT32 mask, UINT8 flags)
{
	UINT32 len = *(UINT32 *)(m + 4);

	for (UINT32 e = 44; e < len; e += m[e + 1])
		if (m[e] == 0 && m[e + 3] < 32 && (mask & (1U << m[e + 3])))
			m[e + 4] = flags;
	fix_sum(m, len, 9);
}

static VOID EFIAPI act(EFI_EVENT event, VOID *context)
{
	UINT8 *t;

	(void)event;
	(void)context;
	if (set_variable) {
		st->RuntimeServices->SetVariable = set_variable;
		return;
	}
	if (start_image) {
		st->BootServices->StartImage = start_image;
		return;
	}
	if (mode == 'l' || mode == 'L') {
		madt[0] = 'A';
		return;
	}
	if (mode == 'x') {
		t = find_xsdt();
		if (t)
			fix_sum(t, *(UINT32 *)(t + 4), 9);
		return;
	}
	if (mode == 'p') {
		t = find_rsdp();
		if (t) {
			fix_sum(t, 20, 8);
			fix_sum(t, *(UINT32 *)(t + 20), 32);
		}
		return;
	}
	t = find_madt();
	if (!t)
		return;
	if (mode == 'i')
		set_flags(t, 1U << 1, 1);
	else
		set_flags(t, (1U << 2) | (1U << 3), 1);
}

/* Go to the end of the queue twice: after every handler of ReadyToBoot, even after one that went there once itself. */
static VOID EFIAPI wait(EFI_EVENT event, VOID *context)
{
	(void)context;
	st->BootServices->SignalEvent(event == after[0] ? after[1] : after[0]);
}

EFI_STATUS _entry(EFI_HANDLE image, EFI_SYSTEM_TABLE *system_table)
{
	EFI_LOADED_IMAGE_PROTOCOL *self;
	EFI_EVENT ready, loaded;
	VOID *reg;
	UINT8 *t;

	st = system_table;
	st->BootServices->HandleProtocol(image, &loaded_image_guid, (VOID **)&self);
	mode = self->LoadOptionsSize ? *(char *)self->LoadOptions : 0;
	madt = find_madt();
	if (!madt)
		return EFI_NOT_FOUND;
	if (mode == 'f') {
		set_variable = st->RuntimeServices->SetVariable;
		st->RuntimeServices->SetVariable = storage_full;
	} else if (mode == 'n') {
		start_image = st->BootServices->StartImage;
		st->BootServices->StartImage = drop_options;
	} else if (mode == 'l' || mode == 'L') {
		madt[0] = 'X';
	} else if (mode == 'x') {
		t = find_xsdt();
		t[9]++;
	} else if (mode == 'p') {
		t = find_rsdp();
		t[8]++;
	} else if (mode == 'i') {
		set_flags(madt, 1U << 1, 0);
	} else if (mode == 's') {
		set_flags(madt, (1U << 1) | (1U << 3), 0);
		return EFI_SUCCESS;
	} else if (mode == 'a') {
		st->BootServices->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, act, NULL, &loaded);
		return st->BootServices->RegisterProtocolNotify(&loaded_image_guid, loaded, &reg);
	} else if (mode == 't') {
		UINT8 *xsdt = find_xsdt();
		UINT32 mlen = *(UINT32 *)(madt + 4), xlen = *(UINT32 *)(xsdt + 4);
		VOID *copy;

		if (EFI_ERROR(st->BootServices->AllocatePool(EfiACPIReclaimMemory, mlen, &copy)))
			return EFI_OUT_OF_RESOURCES;
		for (UINT32 i = 0; i < mlen; i++)
			((UINT8 *)copy)[i] = madt[i];
		/* Change OEM Table ID so Linux does not fold an identical copy into a single APIC file. */
		((UINT8 *)copy)[16] ^= 1;
		fix_sum(copy, mlen, 9);
		for (UINT32 o = 36; o + 8 <= xlen; o += 8) {
			UINT8 *p = (UINT8 *)*(UINT64 __attribute__((aligned(4))) *)(xsdt + o);
			UINT32 sig = *(UINT32 *)p;

			if (sig == 0x54454157 || sig == 0x54524742) { /* "WAET" or "BGRT" */
				*(UINT64 __attribute__((aligned(4))) *)(xsdt + o) = (UINT64)copy;
				fix_sum(xsdt, xlen, 9);
				return EFI_SUCCESS;
			}
		}
		return EFI_NOT_FOUND;
	}
	st->BootServices->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, wait, NULL, &after[0]);
	st->BootServices->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, act, NULL, &after[1]);
	return st->BootServices->CreateEventEx(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, mode == 'L' || mode == 'R' ? wait : act, NULL,
					       &ready_to_boot_guid, &ready);
}
