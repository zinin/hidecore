# hidecore: a UEFI driver that hides broken CPU cores from the operating system. See README.md.
VERSION := 2.0
GNUEFI_INC ?= /usr/include/efi
GNUEFI_LIB ?= /usr/lib

CC := gcc
WARN := -std=c11 -Wall -Wextra -Wconversion -Werror
# -march: some compilers build for newer processors by default, and on an older one such a driver would crash before the menu.
EFI_CFLAGS := $(WARN) -O2 -march=x86-64 -ffreestanding -fpic -fshort-wchar -fno-stack-protector -fcf-protection=none \
	-mno-red-zone -mgeneral-regs-only -DGNU_EFI_USE_MS_ABI -isystem $(GNUEFI_INC) -isystem $(GNUEFI_INC)/x86_64
# The startup code of gnu-efi calls _entry, before version 3.0.16 it was efi_main.
EFI_LDFLAGS := -nostdlib -znocombreloc -znoexecstack -shared -Bsymbolic --no-undefined --build-id=none \
	-e efi_start --defsym=efi_main=_entry -T $(GNUEFI_LIB)/elf_x86_64_efi.lds $(GNUEFI_LIB)/crt0-efi-x86_64.o
TEST_CFLAGS := $(filter-out -Wconversion,$(WARN)) -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all

.PHONY: all dist test vm-test lint clean
.SECONDARY:

all: build/hidecore.efi

build:
	mkdir -p $@

build/%.o: src/%.c src/config.h src/madt.h Makefile | build
	$(CC) $(EFI_CFLAGS) -DHIDECORE_VERSION='"$(VERSION)"' -c -o $@ $<

build/start.o: src/start.S Makefile | build
	$(CC) -c -o $@ $<

build/fwsim.o: tests/qemu/fwsim.c Makefile | build
	$(CC) $(EFI_CFLAGS) -c -o $@ $<

build/hidecore.so: build/start.o build/hidecore.o build/config.o build/madt.o
build/fwsim.so: build/start.o build/fwsim.o
build/hidecore.so build/fwsim.so:
	ld $(EFI_LDFLAGS) $^ -L $(GNUEFI_LIB) -lgnuefi -o $@

%.efi: %.so
	objcopy -j .text -j .data -j .dynamic -j .dynsym -j .rela -j .rodata -j .reloc \
		--output-target efi-bsdrv-x86_64 $< $@

build/test_%: tests/test_%.c src/%.c src/%.h Makefile | build
	$(CC) $(TEST_CFLAGS) -o $@ tests/test_$*.c src/$*.c

build/test_entry: tests/test_entry.c Makefile | build
	$(CC) $(TEST_CFLAGS) -DGNU_EFI_USE_MS_ABI -isystem $(GNUEFI_INC) -isystem $(GNUEFI_INC)/x86_64 -o $@ $<

# The archive for a release. All files in it get the time of the last commit, so anyone can build the same archive and compare.
dist: build/hidecore.efi hidecore.sh grub/05_hidecore README.md README.ru.md docs/story.md docs/story.ru.md LICENSE NOTICE
	tar -cf build/hidecore.tar --owner=0 --group=0 --numeric-owner --mode=a+rX,u+w,go-w --mtime=@$$(git log -1 --format=%ct) \
		--transform='s,^build/,,;s,^,hidecore/,' $^
	gzip -9nf build/hidecore.tar

test: build/test_config build/test_madt build/test_entry build/hidecore.efi
	build/test_config
	build/test_madt
	build/test_entry
	tests/test_installer.sh
	tests/test_grub.sh

# The driver, the installer and the GRUB script in virtual machines with UEFI firmware. README.md lists the packages.
vm-test: build/hidecore.efi build/fwsim.efi
	tests/qemu/run.py

lint:
	shellcheck hidecore.sh grub/05_hidecore tests/test_installer.sh tests/test_grub.sh
	shellcheck -s sh -e SC2013 tests/qemu/init
	python3 -m py_compile tests/qemu/run.py

clean:
	rm -rf build tests/qemu/__pycache__
