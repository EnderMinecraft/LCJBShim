UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
  SDK_PATH ?= $(shell xcrun --sdk iphoneos --show-sdk-path)
  ifeq ($(origin CC),default)
    CC := xcrun --sdk iphoneos clang
  endif
  STRIP     ?= xcrun strip
  ARCHFLAGS := -arch arm64 -miphoneos-version-min=15.0
else
  TOOLCHAIN_BIN ?= $(THEOS)/toolchain/linux/iphone/bin
  SDK_PATH      ?= $(shell ls -d $(THEOS)/sdks/iPhoneOS*.sdk 2>/dev/null | sort -V | tail -n 1)
  ifeq ($(origin CC),default)
    CC := $(TOOLCHAIN_BIN)/clang
  endif
  STRIP         ?= $(firstword $(wildcard $(TOOLCHAIN_BIN)/strip $(TOOLCHAIN_BIN)/arm64-apple-darwin-strip))
  ARCHFLAGS     := -target arm64-apple-ios15.0
endif

CFLAGS := $(ARCHFLAGS) -isysroot $(SDK_PATH) -O2 -Wall -fobjc-arc
OUT_DIR := build

all: $(OUT_DIR)/LCToolsAddOn.dylib

$(OUT_DIR)/LCToolsAddOn.dylib: LCToolsAddOn.m
	@mkdir -p $(OUT_DIR)
	@echo "Using CC=$(CC) SDK_PATH=$(SDK_PATH)"
	$(CC) $(CFLAGS) -dynamiclib -install_name @rpath/LCToolsAddOn.dylib \
		-framework Foundation -framework UIKit -framework CoreFoundation -framework CoreGraphics -framework UniformTypeIdentifiers -framework Security -lz -lcompression \
		LCToolsAddOn.m -o $@
	@if [ -n "$(STRIP)" ] && command -v $(firstword $(STRIP)) >/dev/null 2>&1; then $(STRIP) -x $@ || true; fi

clean:
	rm -rf $(OUT_DIR)
