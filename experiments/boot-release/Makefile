CC ?= gcc
CFLAGS ?= -O2 -std=c11 -Wall -Wextra -Werror -D_GNU_SOURCE
LDFLAGS ?=

BUILD_DIR := build
TARGET := $(BUILD_DIR)/boot-release-probe

.PHONY: all clean test static-image

all: $(TARGET)

static-image:
	docker build -t localhost/boot-release-probe:v2 .

$(TARGET): src/boot_release_probe.c
	mkdir -p $(BUILD_DIR)
	$(CC) $(CFLAGS) $< -o $@ $(LDFLAGS)

test: $(TARGET)
	$(TARGET) --clock-bench 10000

clean:
	rm -f $(TARGET)
