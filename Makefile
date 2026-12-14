SDK_PATH := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC := xcrun --sdk iphoneos clang
CFLAGS := -arch arm64 -isysroot $(SDK_PATH) -miphoneos-version-min=15.0 -fobjc-arc -O2 -Wall

OUT_DIR := build/Tweaks
ROOTFS_DIR := $(OUT_DIR)/RootFS

all: $(OUT_DIR)/LCJBShim.dylib $(OUT_DIR)/DemoTweak.dylib $(OUT_DIR)/libSandy.dylib rootfs

$(OUT_DIR)/LCJBShim.dylib: LCJBShim/LCJBShim.m LCJBShim/fishhook.c LCJBShim/fishhook.h
	@mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) -dynamiclib -install_name @rpath/LCJBShim.dylib \
		-framework Foundation -framework UIKit -framework CoreFoundation \
		LCJBShim/LCJBShim.m LCJBShim/fishhook.c -o $@
	xcrun strip -x $@

$(OUT_DIR)/DemoTweak.dylib: DemoTweak/DemoTweak.m
	@mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) -dynamiclib -install_name @rpath/DemoTweak.dylib \
		-framework Foundation -framework UIKit \
		DemoTweak/DemoTweak.m -o $@
	xcrun strip -x $@

$(OUT_DIR)/libSandy.dylib: libSandy/libSandy.c
	@mkdir -p $(OUT_DIR)
	$(CC) -arch arm64 -isysroot $(SDK_PATH) -miphoneos-version-min=15.0 -O2 -Wall \
		-dynamiclib -install_name @rpath/libSandy.dylib \
		libSandy/libSandy.c -o $@
	xcrun strip -x $@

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
