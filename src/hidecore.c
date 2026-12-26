/*
 * hidecore: a UEFI driver that hides broken CPU cores from the operating system.
 *
 * The firmware starts it from a Driver#### entry before any boot loader. The driver reads hidecore.cfg from its own disk,
 * finds the ACPI table of processors (MADT) in memory and marks the listed threads as absent. Linux and Windows take the
 * list of processors from this table, so they never start the hidden threads.
 *
 * The table may appear, or be written anew, after the driver has started. So the change is repeated twice: when the firmware
 * is ready to boot (ReadyToBoot) and when each following file is loaded. If the threads are hidden already, repeating changes
 * nothing. Both steps are needed: AMI Aptio V in the NucBox M7 Ultra publishes the table in its own ReadyToBoot handler, and
 * loads the OS loader sometimes after that event and sometimes before it.
 *
 * A boot loader can start the driver as well. With the option "now" the driver succeeds only if the threads are hidden.
 *
 * Several copies may be started one after another: a trial, the installed driver, the one from the boot loader. The first copy
 * that has found settings for this processor stays in memory, and the others leave, even if the table did not suit it: a trial
 * that hides nothing keeps the installed driver out for that one start.
 *
 * The outcome can be read in the OS: the UEFI variable HideCoreStatus, or HideCoreTrial if this was a trial. They live until
 * the next reset.
 */
#include <efi.h>

#include "config.h"
#include "madt.h"

#ifndef HIDECORE_VERSION
#define HIDECORE_VERSION "dev"
#endif

#define LOAD_OPTION_ACTIVE 1
#define MAX_TABLE 0x10000 /* a table of processors longer than 64 KiB is garbage */
#define RSDP_LENGTH 36
#define ACPI_HEADER 36

enum phase { AT_LOAD, AT_READY, AT_IMAGE, PHASES };
enum outcome { NO_ACPI = MADT_REFUSED + 1, NO_MADT, MANY_TABLES, NOT_RUN };

static const char *phase_name[PHASES] = {" load=", " ready=", " image="};
static const char *const outcome_name[] = {
	[MADT_HIDDEN] = "hidden", [MADT_ALREADY] = "already", [MADT_NO_CPU] = "no-cpu", [MADT_OTHER] = "other-cores",
	[MADT_BAD] = "bad-table", [MADT_REFUSED] = "refused", [NO_ACPI] = "no-acpi", [NO_MADT] = "no-madt",
	[MANY_TABLES] = "many-tables",
};

#define TRACE_STEPS 12 /* later steps are not written down; that does not affect the table */
#define STEP_LENGTH 18 /* the longest ones: " ready=other-cores", " image=other-cores", " ready=many-tables", " image=many-tables" */

static CHAR16 config_path[] = L"\\EFI\\hidecore\\hidecore.cfg";
static CHAR16 trial_path[] = L"\\EFI\\hidecore\\trial.cfg";
static const CHAR16 trial_file[] = L"trial.efi";
static const char option_once[] = "hidecore-once"; /* a trial: hidecore.sh puts this at the end of the entry, without a zero */
static const CHAR16 option_now[] = L"now";         /* passed by GRUB, with the zero */

static EFI_GUID acpi20_guid = ACPI_20_TABLE_GUID;
static EFI_GUID loaded_image_guid = EFI_LOADED_IMAGE_PROTOCOL_GUID;
static EFI_GUID file_system_guid = EFI_SIMPLE_FILE_SYSTEM_PROTOCOL_GUID;
static EFI_GUID global_guid = EFI_GLOBAL_VARIABLE;
static EFI_GUID ready_to_boot_guid = {0x7ce88fb3, 0x4bd7, 0x4679, {0x87, 0xa8, 0xa8, 0xd8, 0xde, 0xe5, 0x0d, 0x2b}};
/* Our own GUID, a4bfba73-bf5e-454c-b243-cc53d1ff88ab: for the status variables and for the mark of the copy that stays. */
static EFI_GUID own_guid = {0xa4bfba73, 0xbf5e, 0x454c, {0xb2, 0x43, 0xcc, 0x53, 0xd1, 0xff, 0x88, 0xab}};

static EFI_SYSTEM_TABLE *st;
static EFI_EVENT after_ready;
static struct config config;
static UINT32 boot_id;
static unsigned int last[PHASES] = {NOT_RUN, NOT_RUN, NOT_RUN};
static unsigned int last_outcome = NOT_RUN;
static char trace[TRACE_STEPS * STEP_LENGTH + 1];
static unsigned int steps;
static UINT32 patched;
static UINT32 threads;
static UINT64 madt_address;
static CHAR16 *status_name = L"HideCoreStatus";
static BOOLEAN hidden; /* the last look at the table: is everything hidden? The copy that stays shows this to the others */

static UINT32 get32(const UINT8 *p)
{
	return p[0] | (UINT32)p[1] << 8 | (UINT32)p[2] << 16 | (UINT32)p[3] << 24;
}

static UINT64 get64(const UINT8 *p)
{
	return get32(p) | (UINT64)get32(p + 4) << 32;
}

static UINT8 sum(const UINT8 *t, UINT32 len)
{
	UINT8 s = 0;

	while (len--)
		s = (UINT8)(s + *t++);
	return s;
}

static BOOLEAN same(const void *a, const void *b, UINTN len)
{
	const UINT8 *x = a, *y = b;

	while (len--)
		if (*x++ != *y++)
			return FALSE;
	return TRUE;
}

static void cpuid(UINT32 leaf, UINT32 r[4])
{
	__asm__ volatile("cpuid" : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3]) : "a"(leaf), "c"(0));
}

static BOOLEAN right_cpu(void)
{
	UINT32 name[12], r[4];

	cpuid(0x80000000, r);
	if (r[0] < 0x80000004)
		return FALSE;
	for (UINT32 i = 0; i < 3; i++)
		cpuid(0x80000002 + i, name + 4 * i);
	return config_cpu_is(&config, (const char *)name, sizeof(name));
}

/* The APIC id of the processor this code runs on. Leaf 11 gives all 32 bits of it, leaf 1 only the lower eight. */
static UINT32 this_cpu(void)
{
	UINT32 r[4];

	cpuid(0, r);
	if (r[0] >= 11) {
		cpuid(11, r);
		if (r[1])
			return r[3];
	}
	cpuid(1, r);
	return r[1] >> 24;
}

/* Read the settings from the disk this driver was loaded from. Returns what is wrong, or NULL. */
static const char *read_config(EFI_HANDLE disk, CHAR16 *path)
{
	static char text[4096];
	EFI_SIMPLE_FILE_SYSTEM_PROTOCOL *fs;
	EFI_FILE_PROTOCOL *root, *file;
	UINTN size = sizeof(text);
	EFI_STATUS status;

	if (EFI_ERROR(st->BootServices->HandleProtocol(disk, &file_system_guid, (VOID **)&fs)) ||
	    EFI_ERROR(fs->OpenVolume(fs, &root)))
		return "no-config";
	status = root->Open(root, &file, path, EFI_FILE_MODE_READ, 0);
	if (!EFI_ERROR(status)) {
		status = file->Read(file, &size, text);
		file->Close(file);
	}
	root->Close(root);
	if (EFI_ERROR(status))
		return "no-config";
	if (size == sizeof(text) || !config_parse(text, size, &config))
		return "bad-config";
	return right_cpu() ? NULL : "other-cpu";
}

static unsigned int hide(void)
{
	const UINT8 *rsdp = NULL, *xsdt;
	UINT8 *madt = NULL;
	unsigned int out;
	UINT32 len, seen;

	for (UINTN i = 0; i < st->NumberOfTableEntries; i++)
		if (same(&st->ConfigurationTable[i].VendorGuid, &acpi20_guid, sizeof(acpi20_guid)))
			rsdp = st->ConfigurationTable[i].VendorTable;
	if (!rsdp || !same(rsdp, "RSD PTR ", 8) || rsdp[15] < 2 || sum(rsdp, 20))
		return NO_ACPI;
	len = get32(rsdp + 20);
	if (len < RSDP_LENGTH || len > MAX_TABLE || sum(rsdp, len))
		return NO_ACPI;
	xsdt = (const UINT8 *)get64(rsdp + 24);
	if (!xsdt || !same(xsdt, "XSDT", 4))
		return NO_ACPI;
	len = get32(xsdt + 4);
	if (len < ACPI_HEADER || len > MAX_TABLE || sum(xsdt, len))
		return NO_ACPI;

	/* Which of several tables a system reads is not certain, and in doubt nothing is changed. */
	for (UINT32 o = ACPI_HEADER; o + 8 <= len; o += 8) {
		UINT8 *t = (UINT8 *)get64(xsdt + o);

		if (!t || !same(t, "APIC", 4))
			continue;
		if (madt && madt != t)
			return MANY_TABLES;
		madt = t;
	}
	if (!madt)
		return NO_MADT;
	madt_address = (UINT64)madt;
	out = madt_hide(madt, MAX_TABLE, config.ids, config.n_ids, config.threads, boot_id, &seen);
	if (out == MADT_HIDDEN)
		patched++;
	if (seen)
		threads = seen;
	return out;
}

static char *put(char *to, const char *from)
{
	while (*from)
		*to++ = *from++;
	return to;
}

static char *put_number(char *to, UINT64 v, unsigned int base)
{
	char digits[20];
	unsigned int n = 0;

	do {
		digits[n++] = "0123456789abcdef"[v % base];
		v /= base;
	} while (v);
	while (n)
		*to++ = digits[--n];
	return to;
}

/*
 * The line looks like "hidecore 2.0: load=no-madt ready=hidden image=already patched=1 threads=16 apic=2,3 madt=0x92f58000". The
 * steps stand in the order of time; a step is left out only if its outcome repeats both its own last one and the last one
 * overall. If the driver could not begin, the line is "hidecore 2.0: stopped=no-config" (or bad-config, other-cpu, trial-failed).
 */
static void report(const char *stopped)
{
	static char text[sizeof(trace) + CONFIG_MAX_IDS * 11 + 128];
	char *p = put(text, "hidecore " HIDECORE_VERSION ":");

	if (stopped) {
		p = put(put(p, " stopped="), stopped);
	} else {
		p = put(p, trace);
		p = put_number(put(p, " patched="), patched, 10);
		p = put_number(put(p, " threads="), threads, 10);
		p = put(p, " apic=");
		for (unsigned int i = 0; i < config.n_ids; i++) {
			if (i)
				*p++ = ',';
			p = put_number(p, config.ids[i], 10);
		}
		p = put_number(put(p, " madt=0x"), madt_address, 16);
	}
	*p++ = '\n';
	st->RuntimeServices->SetVariable(status_name, &own_guid,
					 EFI_VARIABLE_BOOTSERVICE_ACCESS | EFI_VARIABLE_RUNTIME_ACCESS, (UINTN)(p - text),
					 text);
}

static void write_down(enum phase phase, unsigned int out)
{
	static char *end = trace;

	hidden = out == MADT_HIDDEN || out == MADT_ALREADY;
	if (out != last[phase] || out != last_outcome) {
		last[phase] = last_outcome = out;
		if (steps++ < TRACE_STEPS)
			end = put(put(end, phase_name[phase]), outcome_name[out]);
	}
	report(NULL);
}

/*
 * ReadyToBoot handlers run in no particular order, and ours may run before the one that publishes the table. So it only puts
 * another event at the end of the queue: that one comes after all other handlers.
 */
static VOID EFIAPI on_ready(EFI_EVENT event, VOID *context)
{
	(void)event;
	(void)context;
	st->BootServices->SignalEvent(after_ready);
}

static VOID EFIAPI on_after_ready(EFI_EVENT event, VOID *context)
{
	(void)event;
	(void)context;
	write_down(AT_READY, hide());
}

static VOID EFIAPI on_image(EFI_EVENT event, VOID *context)
{
	(void)event;
	(void)context;
	write_down(AT_IMAGE, hide());
}

/*
 * A trial: before anything else the driver switches its own Driver#### entry off, so if the PC hangs later, the next start
 * goes without it. If that fails, there must be no trial. Deleting DriverOrder instead does not work: the firmware of the
 * NucBox M7 Ultra keeps it.
 */
static BOOLEAN switch_off_trial(void)
{
	const UINTN tail = sizeof(option_once) - 1;
	static UINT8 entry[1024];
	EFI_RUNTIME_SERVICES *rt = st->RuntimeServices;
	CHAR16 name[] = L"Driver0000";
	BOOLEAN done = FALSE;

	for (UINT32 n = 0; n < 0x40; n++) {
		UINTN size = sizeof(entry);
		UINT32 attributes = 0;

		name[8] = (CHAR16)("0123456789ABCDEF"[n >> 4]);
		name[9] = (CHAR16)("0123456789ABCDEF"[n & 15]);
		if (EFI_ERROR(rt->GetVariable(name, &global_guid, &attributes, &size, entry)) || size < 4 + tail)
			continue;
		if (!(entry[0] & LOAD_OPTION_ACTIVE) || !same(entry + size - tail, option_once, tail))
			continue;
		entry[0] &= (UINT8)~LOAD_OPTION_ACTIVE;
		if (EFI_ERROR(rt->SetVariable(name, &global_guid, attributes, size, entry)))
			return FALSE;
		done = TRUE;
	}
	return done;
}

/* Some firmware passes the whole Driver#### entry and not only the options at its end, so compare the end. */
static BOOLEAN options_end_with(const EFI_LOADED_IMAGE_PROTOCOL *self, const void *options, UINTN size)
{
	return self->LoadOptions && self->LoadOptionsSize >= size &&
	       same((const UINT8 *)self->LoadOptions + self->LoadOptionsSize - size, options, size);
}

/* Firmware might drop LoadOptions or pad them, leaving the name of the file as the only sign of a trial. */
static BOOLEAN is_trial_path(EFI_DEVICE_PATH *path)
{
	const UINTN name_len = sizeof(trial_file) - sizeof(CHAR16);
	const UINT8 *last_text = NULL;
	UINTN last_len = 0;

	if (!path)
		return FALSE;
	while (!IsDevicePathEnd(path)) {
		UINTN len = (UINTN)DevicePathNodeLength(path);

		if (len < sizeof(EFI_DEVICE_PATH))
			break;
		if (DevicePathType(path) == MEDIA_DEVICE_PATH && DevicePathSubType(path) == MEDIA_FILEPATH_DP) {
			last_text = (const UINT8 *)path + sizeof(EFI_DEVICE_PATH);
			last_len = len - sizeof(EFI_DEVICE_PATH);
		}
		path = NextDevicePathNode(path);
	}
	while (last_len >= sizeof(CHAR16) && !last_text[last_len - 2] && !last_text[last_len - 1])
		last_len -= sizeof(CHAR16);
	if (!last_text || last_len < name_len || !same(last_text + last_len - name_len, trial_file, name_len))
		return FALSE;
	if (last_len == name_len)
		return TRUE;
	if (last_len < name_len + sizeof(CHAR16))
		return FALSE;
	last_text += last_len - name_len - sizeof(CHAR16);
	return same(last_text, L"\\", sizeof(CHAR16)) || same(last_text, L"/", sizeof(CHAR16));
}

/* The startup code of gnu-efi calls this, so the calling convention is the ordinary one and not EFIAPI. */
EFI_STATUS _entry(EFI_HANDLE image, EFI_SYSTEM_TABLE *system_table)
{
	EFI_BOOT_SERVICES *bs = system_table->BootServices;
	EFI_LOADED_IMAGE_PROTOCOL *self;
	EFI_EVENT ready, loaded;
	const BOOLEAN *others_hidden;
	const char *problem;
	BOOLEAN trial, now;
	VOID *registration;

	st = system_table;
	if (EFI_ERROR(bs->HandleProtocol(image, &loaded_image_guid, (VOID **)&self)))
		return EFI_UNSUPPORTED;
	trial = options_end_with(self, option_once, sizeof(option_once) - 1) || is_trial_path(self->FilePath);
	now = options_end_with(self, option_now, sizeof(option_now));
	if (trial) {
		status_name = L"HideCoreTrial";
		if (!switch_off_trial()) {
			report("trial-failed");
			return EFI_UNSUPPORTED;
		}
	}

	/* If another copy is on guard already, it has just looked at the table again: the firmware has loaded a file, this one. */
	if (!EFI_ERROR(bs->LocateProtocol(&own_guid, NULL, (VOID **)&others_hidden))) {
		if (!now)
			return EFI_ALREADY_STARTED;
		return *others_hidden ? EFI_SUCCESS : EFI_NOT_FOUND;
	}

	problem = read_config(self->DeviceHandle, trial ? trial_path : config_path);
	if (problem) {
		report(problem);
		return EFI_UNSUPPORTED;
	}
	boot_id = this_cpu();
	if (now)
		phase_name[AT_LOAD] = " now=";
	write_down(AT_LOAD, hide());
	if (now && !hidden)
		return EFI_NOT_FOUND;

	/* From here on the driver stays in memory, so it must return success. */
	bs->InstallProtocolInterface(&image, &own_guid, EFI_NATIVE_INTERFACE, &hidden);
	if (!EFI_ERROR(bs->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, on_after_ready, NULL, &after_ready)))
		bs->CreateEventEx(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, on_ready, NULL, &ready_to_boot_guid, &ready);
	if (!EFI_ERROR(bs->CreateEvent(EVT_NOTIFY_SIGNAL, TPL_CALLBACK, on_image, NULL, &loaded)))
		bs->RegisterProtocolNotify(&loaded_image_guid, loaded, &registration);
	return EFI_SUCCESS;
}
