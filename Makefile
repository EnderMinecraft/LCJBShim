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

COMMON_CFLAGS := $(ARCHFLAGS) -isysroot $(SDK_PATH) -O2 -Wall
CFLAGS        := $(COMMON_CFLAGS) -fobjc-arc

OUT_DIR    := build/Tweaks
ROOTFS_DIR := $(OUT_DIR)/RootFS

all: $(OUT_DIR)/LCJBShim.dylib $(OUT_DIR)/DemoTweak.dylib $(OUT_DIR)/libSandy.dylib rootfs

$(OUT_DIR)/LCJBShim.dylib: LCJBShim/LCJBShim.m LCJBShim/fishhook.c LCJBShim/fishhook.h
	@mkdir -p $(OUT_DIR)
	@echo "Using CC=$(CC) SDK_PATH=$(SDK_PATH)"
	$(CC) $(CFLAGS) -dynamiclib -install_name @rpath/LCJBShim.dylib \
		-framework Foundation -framework UIKit -framework CoreFoundation -framework CoreGraphics \
		LCJBShim/LCJBShim.m LCJBShim/fishhook.c -o $@
	@if [ -n "$(STRIP)" ] && command -v $(firstword $(STRIP)) >/dev/null 2>&1; then $(STRIP) -x $@ || true; fi

$(OUT_DIR)/DemoTweak.dylib: DemoTweak/DemoTweak.m
	@mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) -dynamiclib -install_name @rpath/DemoTweak.dylib \
		-framework Foundation -framework UIKit \
		DemoTweak/DemoTweak.m -o $@
	@if [ -n "$(STRIP)" ] && command -v $(firstword $(STRIP)) >/dev/null 2>&1; then $(STRIP) -x $@ || true; fi

$(OUT_DIR)/libSandy.dylib: libSandy/libSandy.c
	@mkdir -p $(OUT_DIR)
	$(CC) $(COMMON_CFLAGS) -dynamiclib -install_name @rpath/libSandy.dylib \
		libSandy/libSandy.c -o $@
	@if [ -n "$(STRIP)" ] && command -v $(firstword $(STRIP)) >/dev/null 2>&1; then $(STRIP) -x $@ || true; fi

rootfs:
	@mkdir -p "$(ROOTFS_DIR)/Library/PreferenceLoader/Preferences"
	@mkdir -p "$(ROOTFS_DIR)/Library/PreferenceBundles/DemoTweakPrefs.bundle"
	@mkdir -p "$(ROOTFS_DIR)/Library/Application Support/DemoTweak"
	cp DemoTweak/Resources/DemoTweak.plist "$(ROOTFS_DIR)/Library/PreferenceLoader/Preferences/DemoTweak.plist"
	cp LCJBShim/Resources/LCJBShim.plist "$(ROOTFS_DIR)/Library/PreferenceLoader/Preferences/LCJBShim.plist"
	cp DemoTweak/Resources/BundleInfo.plist "$(ROOTFS_DIR)/Library/PreferenceBundles/DemoTweakPrefs.bundle/Info.plist"
	cp DemoTweak/Resources/Root.plist "$(ROOTFS_DIR)/Library/PreferenceBundles/DemoTweakPrefs.bundle/Root.plist"
	cp DemoTweak/Resources/config.json "$(ROOTFS_DIR)/Library/Application Support/DemoTweak/config.json"

clean:
	rm -rf build
