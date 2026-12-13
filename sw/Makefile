CROSS_COMPILE ?= aarch64-none-linux-gnu-
CC = $(CROSS_COMPILE)gcc
CFLAGS ?= -O3 -march=armv8.2-a -Wall -Wextra
FPGA_FLAGS = -std=c11 -ffp-contract=off -fno-fast-math
SOURCES = main.c model.c tokenizer.c driver.c classifier_store.c
HEADERS = runtime.h classifier64.h build_id.h
KDIR ?= /lib/modules/$(shell uname -r)/build
ARCH ?= arm64

.PHONY: all module clean clean-module
all: run_fpga

run_fpga: $(SOURCES) $(HEADERS)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(FPGA_FLAGS) $(SOURCES) $(LDFLAGS) -lm -o $@

module:
	$(MAKE) -C kernel KDIR="$(KDIR)" ARCH=$(ARCH) CROSS_COMPILE="$(CROSS_COMPILE)"

clean:
	rm -f run_fpga

clean-module:
	$(MAKE) -C kernel clean KDIR="$(KDIR)" ARCH=$(ARCH) CROSS_COMPILE="$(CROSS_COMPILE)"
