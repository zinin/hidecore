/*
 * Only for the tests in QEMU: plays inconvenient firmware. The options of its Driver#### entry give the mode:
 *   late     there is no table of processors before ReadyToBoot (AMI Aptio V in the NucBox M7 Ultra behaves like this);
 *   restore  on ReadyToBoot processors 2 and 3 are enabled again (the firmware rewrites the table before the boot);
 *   full     until ReadyToBoot the variables Driver#### cannot be written, as if the variable storage were full.
 * With a capital letter (Late, Restore) the same happens after all ReadyToBoot handlers.
 */
#include <efi.h>

static EFI_GUID acpi20_guid = ACPI_20_TABLE_GUID;
static EFI_GUID loaded_image_guid = EFI_LOADED_IMAGE_PROTOCOL_GUID;
static EFI_GUID ready_to_boot_guid = {0x7ce88fb3, 0x4bd7, 0x4679, {0x87, 0xa8, 0xa8, 0xd8, 0xde, 0xe5, 0x0d, 0x2b}};
static EFI_SYSTEM_TABLE *st;
static EFI_EVENT after[2];
static EFI_SET_VARIABLE set_variable;
static UINT8 *madt;
static BOOLEAN late;

static EFI_STATUS EFIAPI storage_full(CHAR16 *name, EFI_GUID *vendor, UINT32 attributes, UINTN size, VOID *data)
{
	return name[0] == 'D' ? EFI_OUT_OF_RESOURCES : set_variable(name, vendor, attributes, size, data);
}

static UINT8 *find_madt(void)
{
	UINT8 *rsdp = NULL, *xsdt, *t;

	for (UINTN i = 0; i < st->NumberOfTableEntries; i++)
		if (*(UINT32 *)&st->ConfigurationTable[i].VendorGuid == acpi20_guid.Data1)
			rsdp = st->ConfigurationTable[i].VendorTable;
	if (!rsdp)
		return NULL;
	xsdt = *(UINT8 **)(rsdp + 24);
	for (UINT32 o = 36; o < *(UINT32 *)(xsdt + 4); o += 8) {
		t = (UINT8 *)*(UINT64 __attribute__((aligned(4))) *)(xsdt + o);
		if (*(UINT32 *)t == 0x43495041) /* "APIC" */
			return t;
	}
	return NULL;
}

static VOID EFIAPI act(EFI_EVENT event, VOID *context)
{
	UINT32 len = *(UINT32 *)(madt + 4);
	UINT8 s = 0;

	(void)event;
	(void)context;
	if (set_variable) {
		st->RuntimeServices->SetVariable = set_variable;
		return;
	}
	if (late) {
		madt[0] = 'A';
		return;
	}
	for (UINT32 e = 44; e < len; e += madt[e + 1])
		if (madt[e] == 0 && (madt[e + 3] == 2 || madt[e + 3] == 3))
			madt[e + 4] = 1;
	madt[9] = 0;
	for (UINT32 i = 0; i < len; i++)
		s = (UINT8)(s + madt[i]);
	madt[9] = (UINT8)-s;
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
	EFI_EVENT ready;
	char mode;

	st = system_table;
	st->BootServices->HandleProtocol(image, &loaded_image_guid, (VOID **)&self);
	mode = self->LoadOptionsSize ? *(char *)self->LoadOptions : 0;
	madt = find_madt();
	if (!madt)
		return EFI_NOT_FOUND;
	if (mode == 'f') {
		set_variable = st->RuntimeServices->SetVariable;
		st->RuntimeServices->SetVariable = storage_full;
	}
	late = mode == 'l' || mode == 'L';
	if (late)
		madt[0] = 'X';
	st->BootServices->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, wait, NULL, &after[0]);
	st->BootServices->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, act, NULL, &after[1]);
	return st->BootServices->CreateEventEx(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, mode == 'L' || mode == 'R' ? wait : act, NULL,
					       &ready_to_boot_guid, &ready);
}
