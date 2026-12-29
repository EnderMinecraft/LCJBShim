#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <libkern/OSByteOrder.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <zlib.h>
#import <compression.h>

// Minimal runtime protocols matching LiveContainer's LCUITweakHelper & NSUserDefaults hooks.
@interface NSUserDefaults (LCToolsLCPrivate)
+ (NSString *)lcAppUrlScheme;
+ (NSString *)lcAppGroupPath;
@end

@interface NSObject (LCToolsHelperPrivate)
+ (void)registerTabBarItem:(UIViewController * (^)(void))vcBuilder
                       tag:(NSString *)tag
                tabBarText:(NSString *)tabBarText
         tabBarSystemImage:(NSString *)tabBarSystemImage;
+ (void)registerSettingsPage:(UIViewController * (^)(void))builder;
+ (BOOL)setBadge:(NSString *)text forTab:(NSString *)tag;
@end

static NSString *const kLCToolsTabTag = @"lctools";
static NSString *const kLCToolsPrefsDomain = @"com.3nderdev.lctoolsaddon";
static NSString *const kLCToolsPinnedAppsKey = @"pinnedBundleIDs";
static NSString *const kLCToolsHiddenAppsKey = @"hiddenBundleIDs";
static NSString *const kLCToolsSortModeKey = @"appsSortMode";

typedef NS_ENUM(NSInteger, LCToolsAppFilter) {
    LCToolsAppFilterAll = 0,
    LCToolsAppFilterPinned = 1,
    LCToolsAppFilterTweaks = 2,
    LCToolsAppFilterCrashes = 3
};

typedef NS_ENUM(NSInteger, LCToolsAppSort) {
    LCToolsAppSortPinnedFirst = 0,
    LCToolsAppSortNameAsc = 1,
    LCToolsAppSortMostCrashes = 2,
    LCToolsAppSortBundleID = 3
};

#pragma mark - Shared Paths

static NSString *LCToolsDocumentsPath(void) {
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
}

static NSString *LCToolsApplicationsPath(void) {
    NSString *docs = LCToolsDocumentsPath();
    return docs ? [docs stringByAppendingPathComponent:@"Applications"] : nil;
}

static NSString *LCToolsTweaksRootPath(void) {
    NSString *docs = LCToolsDocumentsPath();
    return docs ? [docs stringByAppendingPathComponent:@"Tweaks"] : nil;
}

static NSString *LCToolsGlobalTweaksPath(void) {
    NSString *root = LCToolsTweaksRootPath();
    return root ? [root stringByAppendingPathComponent:@"global"] : nil;
}

static NSString *LCToolsUIAddOnsPath(void) {
    NSString *root = LCToolsTweaksRootPath();
    return root ? [root stringByAppendingPathComponent:@"UIAddOns"] : nil;
}

static NSString *LCToolsRootFSPath(void) {
    NSString *root = LCToolsTweaksRootPath();
    return root ? [root stringByAppendingPathComponent:@"RootFS"] : nil;
}

static NSString *LCToolsSharedPrefsPath(void) {
    NSString *root = LCToolsTweaksRootPath();
    return root ? [root stringByAppendingPathComponent:@"SharedContainer/Library/Preferences"] : nil;
}

static NSString *LCToolsShimPrefsPath(void) {
    NSString *prefs = LCToolsSharedPrefsPath();
    return prefs ? [prefs stringByAppendingPathComponent:@"com.lcjbshim.prefs.plist"] : nil;
}

static NSString *LCToolsShimLogPath(void) {
    NSString *root = LCToolsTweaksRootPath();
    return root ? [root stringByAppendingPathComponent:@"lcjbshim.log"] : nil;
}

static NSUserDefaults *LCToolsDefaults(void) {
    return [[NSUserDefaults alloc] initWithSuiteName:kLCToolsPrefsDomain];
}

static NSArray<NSString *> *LCToolsCrashLogDirs(void) {
    NSString *docs = LCToolsDocumentsPath();
    NSString *root = LCToolsTweaksRootPath();
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (root) {
        [dirs addObject:[root stringByAppendingPathComponent:@"SharedContainer/Library/Logs/LCCrashCatcher"]];
        [dirs addObject:[root stringByAppendingPathComponent:@"RootFS/var/mobile/Library/Logs/LCCrashCatcher"]];
    }
    if (docs) {
        [dirs addObject:[docs stringByAppendingPathComponent:@"Logs/LCCrashCatcher"]];
    }
    return dirs;
}

static NSArray<NSDictionary<NSString *, id> *> *LCToolsCollectCrashLogsForBundle(NSString *bundleIDFilter) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary<NSString *, id> *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *lowerFilter = bundleIDFilter.lowercaseString;

    for (NSString *dir in LCToolsCrashLogDirs()) {
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *name in names) {
            if ([name hasPrefix:@"."]) continue;
            if (lowerFilter.length > 0 && ![name.lowercaseString containsString:lowerFilter]) continue;
            NSString *full = [dir stringByAppendingPathComponent:name];
            if ([seen containsObject:full]) continue;
            [seen addObject:full];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if ([attrs[NSFileType] isEqualToString:NSFileTypeDirectory]) continue;
            [items addObject:@{
                @"name": name,
                @"path": full,
                @"date": attrs[NSFileModificationDate] ?: [NSDate distantPast],
                @"size": attrs[NSFileSize] ?: @0
            }];
        }
    }

    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]];
    }];
    return items;
}

static NSArray<NSDictionary<NSString *, id> *> *LCToolsCollectCrashLogs(void) {
    return LCToolsCollectCrashLogsForBundle(nil);
}

static BOOL LCToolsBadgeEnabled(void) {
    NSUserDefaults *ud = LCToolsDefaults();
    return [ud objectForKey:@"showCrashBadge"] == nil || [ud boolForKey:@"showCrashBadge"];
}

static void LCToolsUpdateTabBadge(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class helper = objc_getClass("LCUITweakHelper");
        if (!helper || ![helper respondsToSelector:@selector(setBadge:forTab:)]) return;
        if (!LCToolsBadgeEnabled()) {
            [helper setBadge:nil forTab:kLCToolsTabTag];
            return;
        }
        NSUInteger count = LCToolsCollectCrashLogs().count;
        NSString *badge = count > 0 ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : nil;
        [helper setBadge:badge forTab:kLCToolsTabTag];
    });
}

#pragma mark - Guest App Discovery Helpers

static NSArray<NSString *> *LCToolsActiveDylibsInFolder(NSString *folderPath) {
    if (!folderPath) return @[];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:folderPath error:nil] ?: @[];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *item in items) {
        if ([item hasSuffix:@".disabled"]) continue;
        if ([item hasSuffix:@".dylib"] || [item hasSuffix:@".framework"]) {
            [result addObject:item];
        }
    }
    [result sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return result;
}

static NSArray<NSDictionary<NSString *, id> *> *LCToolsDiscoverGuestApps(void) {
    NSString *appsDir = LCToolsApplicationsPath();
    if (!appsDir) return @[];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:appsDir error:nil] ?: @[];
    NSArray<NSDictionary<NSString *, id> *> *allLogs = LCToolsCollectCrashLogs();

    NSMutableArray<NSDictionary<NSString *, id> *> *apps = [NSMutableArray array];
    for (NSString *entry in entries) {
        if (![entry hasSuffix:@".app"]) continue;
        NSString *appPath = [appsDir stringByAppendingPathComponent:entry];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"Info.plist"]] ?: @{};
        NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};

        NSString *bundleID = lcInfo[@"LCOrignalBundleIdentifier"]
            ?: info[@"CFBundleIdentifier"]
            ?: [entry stringByDeletingPathExtension];
        NSString *displayName = info[@"CFBundleDisplayName"]
            ?: info[@"CFBundleName"]
            ?: [entry stringByDeletingPathExtension];
        NSString *version = info[@"CFBundleShortVersionString"] ?: @"";
        NSString *tweakFolder = [lcInfo[@"LCTweakFolder"] isKindOfClass:NSString.class] ? lcInfo[@"LCTweakFolder"] : @"";

        NSString *lowerBID = bundleID.lowercaseString;
        NSUInteger crashCount = 0;
        for (NSDictionary *log in allLogs) {
            if (lowerBID.length > 0 && [[log[@"name"] lowercaseString] containsString:lowerBID]) {
                crashCount++;
            }
        }

        [apps addObject:@{
            @"name": displayName,
            @"bundleID": bundleID,
            @"version": version,
            @"path": appPath,
            @"tweakFolder": tweakFolder,
            @"crashCount": @(crashCount)
        }];
    }
    return apps;
}

static NSSet<NSString *> *LCToolsStringSetForKey(NSString *key) {
    NSArray *arr = [LCToolsDefaults() arrayForKey:key];
    return arr ? [NSSet setWithArray:arr] : [NSSet set];
}

static void LCToolsSetStringInDefaultsSet(NSString *key, NSString *value, BOOL included) {
    if (!key || !value.length) return;
    NSMutableSet<NSString *> *set = [LCToolsStringSetForKey(key) mutableCopy];
    if (included) {
        [set addObject:value];
    } else {
        [set removeObject:value];
    }
    NSUserDefaults *ud = LCToolsDefaults();
    [ud setObject:set.allObjects forKey:key];
    [ud synchronize];
}

#pragma mark - Pure Mach-O Patcher (LC_LOAD_DYLIB /usr/lib -> @rpath + LC_RPATH)

static BOOL LCToolsIsSystemDylib(NSString *path) {
    if (!path) return YES;
    BOOL isUsrLib = [path hasPrefix:@"/usr/lib/"];
    BOOL isRootlessLib = [path hasPrefix:@"/var/jb/usr/lib/"];
    BOOL isRootlessSub = [path hasPrefix:@"/var/jb/Library/Frameworks/"] || [path hasPrefix:@"/Library/Frameworks/"];
    if (!isUsrLib && !isRootlessLib && !isRootlessSub) return YES;
    if (isUsrLib) {
        NSString *name = path.lastPathComponent;
        NSArray<NSString *> *systemPrefixes = @[
            @"libSystem", @"libobjc", @"libc++", @"libz", @"libsqlite3",
            @"libxml2", @"libiconv", @"libcompression", @"libbsm",
            @"libresolv", @"libswift", @"libdispatch", @"libcore", @"libnetwork"
        ];
        for (NSString *prefix in systemPrefixes) {
            if ([name hasPrefix:prefix]) return YES;
        }
    }
    return NO;
}

static NSString *LCToolsPatchMachOFile(NSString *filePath, NSInteger *patchedCountOut) {
    NSData *orig = [NSData dataWithContentsOfFile:filePath];
    if (orig.length < sizeof(struct mach_header_64)) {
        return @"File is too small to be a valid Mach-O binary.";
    }
    NSMutableData *data = [orig mutableCopy];
    uint8_t *bytes = (uint8_t *)data.mutableBytes;
    uint32_t magic = *(uint32_t *)bytes;

    NSMutableArray<NSNumber *> *sliceOffsets = [NSMutableArray array];
    if (magic == MH_MAGIC_64) {
        [sliceOffsets addObject:@0];
    } else if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        BOOL swap = (magic == FAT_CIGAM);
        struct fat_header *fh = (struct fat_header *)bytes;
        uint32_t nfat = swap ? OSSwapBigToHostInt32(fh->nfat_arch) : fh->nfat_arch;
        if (sizeof(struct fat_header) + nfat * sizeof(struct fat_arch) > data.length) {
            return @"Corrupt FAT Mach-O header.";
        }
        struct fat_arch *archs = (struct fat_arch *)(bytes + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = swap ? OSSwapBigToHostInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = swap ? OSSwapBigToHostInt32(archs[i].offset) : archs[i].offset;
            if (cputype == CPU_TYPE_ARM64 && offset + sizeof(struct mach_header_64) <= data.length) {
                [sliceOffsets addObject:@(offset)];
            }
        }
    } else {
        return @"Unsupported Mach-O format (expected arm64 or universal FAT binary).";
    }

    if (sliceOffsets.count == 0) {
        return @"No arm64 slice found in binary.";
    }

    NSInteger patchedCount = 0;
    NSMutableString *summary = [NSMutableString string];

    for (NSNumber *offsetNum in sliceOffsets) {
        uint32_t sliceOff = offsetNum.unsignedIntValue;
        struct mach_header_64 *mh = (struct mach_header_64 *)(bytes + sliceOff);
        if (mh->magic != MH_MAGIC_64) continue;

        uint32_t cmdOff = sliceOff + sizeof(struct mach_header_64);
        uint32_t endOff = cmdOff + mh->sizeofcmds;
        if (endOff > data.length) continue;

        uint32_t firstSegFileOff = UINT32_MAX;
        BOOL hasLoaderRpath = NO;
        BOOL hasParentRpath = NO;

        for (uint32_t i = 0; i < mh->ncmds; i++) {
            if (cmdOff + sizeof(struct load_command) > data.length) break;
            struct load_command *lc = (struct load_command *)(bytes + cmdOff);
            if (lc->cmdsize < sizeof(struct load_command) || cmdOff + lc->cmdsize > endOff) break;

            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                struct segment_command_64 *seg = (struct segment_command_64 *)lc;
                struct section_64 *sects = (struct section_64 *)((uint8_t *)seg + sizeof(struct segment_command_64));
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    if (sects[s].offset > 0 && sects[s].size > 0 && sects[s].offset < firstSegFileOff) {
                        firstSegFileOff = sects[s].offset;
                    }
                }
            } else if (lc->cmd == LC_RPATH && lc->cmdsize >= sizeof(struct rpath_command)) {
                struct rpath_command *rc = (struct rpath_command *)lc;
                uint32_t strOff = rc->path.offset;
                if (strOff < lc->cmdsize) {
                    const char *str = (const char *)lc + strOff;
                    if (strcmp(str, "@loader_path") == 0) hasLoaderRpath = YES;
                    if (strcmp(str, "@loader_path/../../../..") == 0) hasParentRpath = YES;
                }
            } else if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB) {
                if (lc->cmdsize >= sizeof(struct dylib_command)) {
                    struct dylib_command *dc = (struct dylib_command *)lc;
                    uint32_t strOff = dc->dylib.name.offset;
                    if (strOff < lc->cmdsize) {
                        char *str = (char *)lc + strOff;
                        size_t maxLen = lc->cmdsize - strOff;
                        NSString *dylibPath = [NSString stringWithUTF8String:str];
                        if (dylibPath && !LCToolsIsSystemDylib(dylibPath)) {
                            NSString *newPath = [NSString stringWithFormat:@"@rpath/%@", dylibPath.lastPathComponent];
                            if (newPath.length + 1 <= maxLen) {
                                memset(str, 0, maxLen);
                                strlcpy(str, newPath.UTF8String, maxLen);
                                patchedCount++;
                                [summary appendFormat:@"Rewrote %@ -> %@\n", dylibPath, newPath];
                            }
                        }
                    }
                }
            }
            cmdOff += lc->cmdsize;
        }

        NSArray<NSString *> *neededRpaths = @[
            hasLoaderRpath ? @"" : @"@loader_path",
            hasParentRpath ? @"" : @"@loader_path/../../../.."
        ];
        for (NSString *rpath in neededRpaths) {
            if (rpath.length == 0) continue;
            uint32_t strLen = (uint32_t)rpath.length + 1;
            uint32_t rawSize = (uint32_t)sizeof(struct rpath_command) + strLen;
            uint32_t alignedSize = (rawSize + 7) & ~7u;
            uint32_t avail = (firstSegFileOff != UINT32_MAX && firstSegFileOff > endOff - sliceOff)
                ? (firstSegFileOff - (endOff - sliceOff)) : 0;
            if (avail >= alignedSize && endOff + alignedSize <= data.length) {
                struct rpath_command *rc = (struct rpath_command *)(bytes + endOff);
                memset(rc, 0, alignedSize);
                rc->cmd = LC_RPATH;
                rc->cmdsize = alignedSize;
                rc->path.offset = sizeof(struct rpath_command);
                memcpy((uint8_t *)rc + sizeof(struct rpath_command), rpath.UTF8String, strLen);
                mh->ncmds += 1;
                mh->sizeofcmds += alignedSize;
                endOff += alignedSize;
                patchedCount++;
                [summary appendFormat:@"Added LC_RPATH %@\n", rpath];
            }
        }
    }

    if (patchedCount > 0) {
        NSError *writeErr = nil;
        if (![data writeToFile:filePath options:NSDataWritingAtomic error:&writeErr]) {
            return [NSString stringWithFormat:@"Failed to save patched binary: %@", writeErr.localizedDescription];
        }
    }
    if (patchedCountOut) *patchedCountOut = patchedCount;
    return summary.length > 0 ? summary : @"No non-system /usr/lib dependencies required patching.";
}

#pragma mark - .deb Unpacker (ar + gzip/xz + tar) & Import Pipeline

static NSString *LCToolsTrimString(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static uint64_t LCToolsParseOctal(const char *buf, size_t len) {
    uint64_t val = 0;
    for (size_t i = 0; i < len; i++) {
        char c = buf[i];
        if (c == ' ' || c == '\0') {
            if (val > 0) break;
            continue;
        }
        if (c < '0' || c > '7') break;
        val = (val << 3) + (uint64_t)(c - '0');
    }
    return val;
}

static NSData *LCToolsDecompressGzip(NSData *src, NSString **errOut) {
    if (src.length == 0) return [NSData data];
    z_stream strm;
    memset(&strm, 0, sizeof(strm));
    strm.next_in = (Bytef *)src.bytes;
    strm.avail_in = (uInt)src.length;
    if (inflateInit2(&strm, 16 + MAX_WBITS) != Z_OK) {
        if (errOut) *errOut = @"Failed to initialize gzip decompressor.";
        return nil;
    }

    NSMutableData *out = [NSMutableData dataWithCapacity:src.length * 3];
    uint8_t chunk[65536];
    int ret = Z_OK;
    do {
        strm.next_out = chunk;
        strm.avail_out = sizeof(chunk);
        ret = inflate(&strm, Z_NO_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END) {
            inflateEnd(&strm);
            if (errOut) *errOut = [NSString stringWithFormat:@"gzip inflate error (%d).", ret];
            return nil;
        }
        size_t have = sizeof(chunk) - strm.avail_out;
        if (have > 0) [out appendBytes:chunk length:have];
    } while (ret != Z_STREAM_END);

    inflateEnd(&strm);
    return out;
}

static NSData *LCToolsDecompressXZ(NSData *src, NSString **errOut) {
    if (src.length == 0) return [NSData data];
    compression_stream strm;
    compression_status status = compression_stream_init(&strm, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA);
    if (status != COMPRESSION_STATUS_OK) {
        if (errOut) *errOut = @"Failed to initialize XZ/LZMA2 decompressor.";
        return nil;
    }

    strm.src_ptr = (const uint8_t *)src.bytes;
    strm.src_size = src.length;
    NSMutableData *out = [NSMutableData dataWithCapacity:src.length * 4];
    uint8_t chunk[65536];

    do {
        strm.dst_ptr = chunk;
        strm.dst_size = sizeof(chunk);
        status = compression_stream_process(&strm, COMPRESSION_STREAM_FINALIZE);
        if (status == COMPRESSION_STATUS_ERROR) {
            compression_stream_destroy(&strm);
            if (errOut) *errOut = @"XZ/LZMA2 decompression failed (corrupt or unsupported stream).";
            return nil;
        }
        size_t have = sizeof(chunk) - strm.dst_size;
        if (have > 0) [out appendBytes:chunk length:have];
    } while (status == COMPRESSION_STATUS_OK);

    compression_stream_destroy(&strm);
    return out;
}

static BOOL LCToolsExtractTarData(NSData *tarData, NSString *destDir, NSString **errOut) {
    if (tarData.length < 512) {
        if (errOut) *errOut = @"Tar archive is too small or empty.";
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];

    const uint8_t *bytes = (const uint8_t *)tarData.bytes;
    size_t len = tarData.length;
    size_t off = 0;
    NSString *gnuLongName = nil;

    while (off + 512 <= len) {
        const char *hdr = (const char *)(bytes + off);
        BOOL allZero = YES;
        for (int i = 0; i < 512; i++) {
            if (hdr[i] != 0) { allZero = NO; break; }
        }
        if (allZero) break;

        uint64_t size = LCToolsParseOctal(hdr + 124, 12);
        char typeflag = hdr[156];
        off += 512;

        if (off + size > len) {
            if (errOut) *errOut = @"Truncated tar entry data.";
            return NO;
        }

        NSString *entryName = gnuLongName;
        gnuLongName = nil;
        if (!entryName) {
            char nameBuf[101];
            memcpy(nameBuf, hdr, 100);
            nameBuf[100] = '\0';
            NSString *baseName = [NSString stringWithUTF8String:nameBuf] ?: @"";

            char prefixBuf[156];
            memcpy(prefixBuf, hdr + 345, 155);
            prefixBuf[155] = '\0';
            NSString *prefix = (strncmp(hdr + 257, "ustar", 5) == 0) ? ([NSString stringWithUTF8String:prefixBuf] ?: @"") : @"";

            entryName = (prefix.length > 0)
                ? [prefix stringByAppendingPathComponent:baseName]
                : baseName;
        }

        if (typeflag == 'L') {
            // GNU LongName record
            NSData *nameData = [NSData dataWithBytes:bytes + off length:(NSUInteger)size];
            NSString *str = [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding];
            if (str) {
                gnuLongName = [str stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0\r\n"]];
            }
        } else if (typeflag == '0' || typeflag == '\0' || typeflag == '5') {
            // Normalize relative path and guard against traversal
            while ([entryName hasPrefix:@"./"]) entryName = [entryName substringFromIndex:2];
            while ([entryName hasPrefix:@"/"]) entryName = [entryName substringFromIndex:1];
            NSArray<NSString *> *parts = entryName.pathComponents;
            BOOL safe = (entryName.length > 0);
            for (NSString *p in parts) {
                if ([p isEqualToString:@".."]) { safe = NO; break; }
            }
            if (safe) {
                NSString *target = [destDir stringByAppendingPathComponent:entryName];
                if (typeflag == '5') {
                    [fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:nil];
                } else {
                    NSString *parent = target.stringByDeletingLastPathComponent;
                    [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
                    NSData *fileData = [NSData dataWithBytes:bytes + off length:(NSUInteger)size];
                    NSError *wErr = nil;
                    if (![fileData writeToFile:target options:NSDataWritingAtomic error:&wErr]) {
                        if (errOut) *errOut = [NSString stringWithFormat:@"Failed writing %@: %@", entryName, wErr.localizedDescription];
                        return NO;
                    }
                    uint64_t mode = LCToolsParseOctal(hdr + 100, 8);
                    if (mode > 0) {
                        [fm setAttributes:@{NSFilePosixPermissions: @(mode & 0777)} ofItemAtPath:target error:nil];
                    }
                }
            }
        }
        // Advance to next 512-byte boundary
        size_t padded = (size_t)((size + 511) & ~511ULL);
        off += padded;
    }
    return YES;
}

static NSDictionary<NSString *, NSData *> *LCToolsParseArArchive(NSData *debData, NSString **errOut) {
    static const char kArMagic[8] = "!<arch>\n";
    if (debData.length < 8 || memcmp(debData.bytes, kArMagic, 8) != 0) {
        if (errOut) *errOut = @"Not a valid .deb (ar) archive.";
        return nil;
    }
    const uint8_t *bytes = (const uint8_t *)debData.bytes;
    size_t len = debData.length;
    size_t off = 8;
    NSMutableDictionary<NSString *, NSData *> *members = [NSMutableDictionary dictionary];

    while (off + 60 <= len) {
        const char *hdr = (const char *)(bytes + off);
        if (hdr[58] != '`' || hdr[59] != '\n') break;

        char nameBuf[17];
        memcpy(nameBuf, hdr, 16);
        nameBuf[16] = '\0';
        NSString *name = LCToolsTrimString([NSString stringWithUTF8String:nameBuf] ?: @"");
        if ([name hasSuffix:@"/"]) name = [name substringToIndex:name.length - 1];

        char sizeBuf[11];
        memcpy(sizeBuf, hdr + 48, 10);
        sizeBuf[10] = '\0';
        unsigned long long memberSize = strtoull(sizeBuf, NULL, 10);
        off += 60;

        if (off + memberSize > len) {
            if (errOut) *errOut = @"Truncated .deb archive member.";
            return nil;
        }
        members[name] = [NSData dataWithBytes:bytes + off length:(NSUInteger)memberSize];
        off += (size_t)memberSize;
        if (off & 1) off++; // 2-byte alignment
    }
    return members;
}

static NSData *LCToolsDecompressTarMember(NSString *memberName, NSData *data, NSString **errOut) {
    if ([memberName hasSuffix:@".tar"]) {
        return data;
    } else if ([memberName hasSuffix:@".tar.gz"]) {
        return LCToolsDecompressGzip(data, errOut);
    } else if ([memberName hasSuffix:@".tar.xz"]) {
        return LCToolsDecompressXZ(data, errOut);
    } else {
        if (errOut) *errOut = [NSString stringWithFormat:@"Unsupported archive compression: %@ (supported: .tar, .tar.gz, .tar.xz).", memberName];
        return nil;
    }
}

static BOOL LCToolsTryAutoSignURL(NSURL *targetURL, NSString **diagOut) {
    if (!targetURL) return NO;
    Class lcUtils = NSClassFromString(@"LCUtils");
    if (!lcUtils) {
        if (diagOut) *diagOut = @"LCUtils class not found in host process.";
        return NO;
    }
    Class meta = object_getClass(lcUtils);
    unsigned int count = 0;
    Method *methods = class_copyMethodList(meta, &count);
    NSMutableArray<NSString *> *foundSignSelectors = [NSMutableArray array];

    SEL matchedSel = NULL;
    unsigned int matchedArgs = 0;
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        NSString *selName = NSStringFromSelector(sel);
        if ([selName rangeOfString:@"signTweak" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [foundSignSelectors addObject:selName];
            unsigned int nArgs = method_getNumberOfArguments(methods[i]); // includes self, _cmd
            if (!matchedSel && ([selName isEqualToString:@"signTweaksWithTweakFolderUrl:forceSign:completionHandler:"] ||
                                [selName isEqualToString:@"signTweaksAt:forceSign:completionHandler:"] ||
                                [selName isEqualToString:@"signTweaksWithUrl:forceSign:completionHandler:"] ||
                                [selName isEqualToString:@"signTweaks:forceSign:completionHandler:"] ||
                                [selName isEqualToString:@"signTweaks:completionHandler:"])) {
                matchedSel = sel;
                matchedArgs = nArgs;
            }
        }
    }
    if (methods) free(methods);

    if (!matchedSel) {
        if (diagOut) {
            *diagOut = foundSignSelectors.count > 0
                ? [NSString stringWithFormat:@"Unrecognized LCUtils selector(s): %@", [foundSignSelectors componentsJoinedByString:@", "]]
                : @"No signTweaks selector exposed on LCUtils.";
        }
        return NO;
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL signedOK = YES;
    __block NSString *errText = nil;
    void (^completion)(NSError * _Nullable) = ^(NSError * _Nullable err) {
        if (err) {
            signedOK = NO;
            errText = err.localizedDescription;
        }
        dispatch_semaphore_signal(sem);
    };

    if (matchedArgs == 5) {
        // self, _cmd, NSURL *, BOOL, completion
        void (*fn)(id, SEL, NSURL *, BOOL, void (^)(NSError *)) = (void *)objc_msgSend;
        fn(lcUtils, matchedSel, targetURL, YES, completion);
    } else if (matchedArgs == 4) {
        // self, _cmd, NSURL *, completion
        void (*fn)(id, SEL, NSURL *, void (^)(NSError *)) = (void *)objc_msgSend;
        fn(lcUtils, matchedSel, targetURL, completion);
    } else {
        if (diagOut) *diagOut = [NSString stringWithFormat:@"Unexpected arg count (%u) for %@", matchedArgs, NSStringFromSelector(matchedSel)];
        return NO;
    }

    dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC));
    long waited = dispatch_semaphore_wait(sem, timeout);
    if (waited != 0) {
        if (diagOut) *diagOut = @"Auto-sign timed out.";
        return NO;
    }
    if (!signedOK && diagOut) {
        *diagOut = errText ?: @"Signer returned an error.";
    }
    return signedOK;
}

static NSString *LCToolsFindExistingSubdir(NSString *root, NSArray<NSString *> *candidates) {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *rel in candidates) {
        NSString *full = [root stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            return full;
        }
    }
    return nil;
}

static NSDictionary<NSString *, id> *LCToolsInspectExtractedDeb(NSString *extractDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dynDir = LCToolsFindExistingSubdir(extractDir, @[
        @"Library/MobileSubstrate/DynamicLibraries",
        @"var/jb/Library/MobileSubstrate/DynamicLibraries",
        @"usr/lib/TweakInject",
        @"var/jb/usr/lib/TweakInject"
    ]);
    NSString *prefBundlesDir = LCToolsFindExistingSubdir(extractDir, @[
        @"Library/PreferenceBundles",
        @"var/jb/Library/PreferenceBundles"
    ]);
    NSString *prefLoaderDir = LCToolsFindExistingSubdir(extractDir, @[
        @"Library/PreferenceLoader/Preferences",
        @"var/jb/Library/PreferenceLoader/Preferences"
    ]);
    NSString *appSupportDir = LCToolsFindExistingSubdir(extractDir, @[
        @"Library/Application Support",
        @"var/jb/Library/Application Support"
    ]);

    NSMutableArray<NSString *> *dylibs = [NSMutableArray array];
    NSMutableOrderedSet<NSString *> *filterBundles = [NSMutableOrderedSet orderedSet];
    NSInteger filterPlistCount = 0;

    if (dynDir) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dynDir error:nil] ?: @[];
        for (NSString *name in items) {
            NSString *ext = name.pathExtension.lowercaseString;
            NSString *full = [dynDir stringByAppendingPathComponent:name];
            if ([ext isEqualToString:@"dylib"]) {
                [dylibs addObject:full];
            } else if ([ext isEqualToString:@"plist"]) {
                filterPlistCount++;
                NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:full];
                NSDictionary *filter = [plist[@"Filter"] isKindOfClass:NSDictionary.class] ? plist[@"Filter"] : nil;
                NSArray *bundles = [filter[@"Bundles"] isKindOfClass:NSArray.class] ? filter[@"Bundles"] : nil;
                for (id b in bundles) {
                    if ([b isKindOfClass:NSString.class] && [(NSString *)b length] > 0) {
                        [filterBundles addObject:b];
                    }
                }
            }
        }
    }

    NSMutableArray<NSString *> *prefBundles = [NSMutableArray array];
    if (prefBundlesDir) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:prefBundlesDir error:nil] ?: @[];
        for (NSString *name in items) {
            if ([name.pathExtension.lowercaseString isEqualToString:@"bundle"]) {
                [prefBundles addObject:[prefBundlesDir stringByAppendingPathComponent:name]];
            }
        }
    }

    NSMutableArray<NSString *> *prefLoaderPlists = [NSMutableArray array];
    if (prefLoaderDir) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:prefLoaderDir error:nil] ?: @[];
        for (NSString *name in items) {
            if ([name.pathExtension.lowercaseString isEqualToString:@"plist"]) {
                [prefLoaderPlists addObject:[prefLoaderDir stringByAppendingPathComponent:name]];
            }
        }
    }

    NSMutableArray<NSString *> *appSupportItems = [NSMutableArray array];
    if (appSupportDir) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:appSupportDir error:nil] ?: @[];
        for (NSString *name in items) {
            [appSupportItems addObject:[appSupportDir stringByAppendingPathComponent:name]];
        }
    }

    return @{
        @"dylibs": dylibs,
        @"prefBundles": prefBundles,
        @"prefLoaderPlists": prefLoaderPlists,
        @"appSupportItems": appSupportItems,
        @"filterBundles": filterBundles.array ?: @[],
        @"filterPlistCount": @(filterPlistCount),
    };
}

static NSString *LCToolsNormalizePrefLoaderPlist(NSString *plistPath, NSString *destPath, NSArray<NSString *> *installedBundleNames) {
    (void)installedBundleNames;
    NSMutableDictionary *root = [[NSDictionary dictionaryWithContentsOfFile:plistPath] mutableCopy];
    if (!root) {
        // Fallback: raw copy if plist couldn't be parsed as a dictionary
        [NSFileManager.defaultManager copyItemAtPath:plistPath toPath:destPath error:nil];
        return nil;
    }

    NSMutableDictionary *entry = [root[@"entry"] isKindOfClass:NSDictionary.class] ? [root[@"entry"] mutableCopy] : nil;
    BOOL changed = NO;
    if (entry) {
        NSString *bundleVal = [entry[@"bundle"] isKindOfClass:NSString.class] ? entry[@"bundle"] : nil;
        if (bundleVal) {
            if ([bundleVal hasPrefix:@"/var/jb/"]) {
                bundleVal = [bundleVal substringFromIndex:7];
                changed = YES;
            }
            if ([bundleVal hasPrefix:@"/Library/PreferenceBundles/"]) {
                bundleVal = bundleVal.lastPathComponent.stringByDeletingPathExtension;
                changed = YES;
            } else if ([bundleVal.pathExtension.lowercaseString isEqualToString:@"bundle"]) {
                bundleVal = bundleVal.stringByDeletingPathExtension;
                changed = YES;
            }
            entry[@"bundle"] = bundleVal;
        }
        // Strip rootless prefix from icon path if present
        NSString *iconVal = [entry[@"icon"] isKindOfClass:NSString.class] ? entry[@"icon"] : nil;
        if (iconVal && [iconVal hasPrefix:@"/var/jb/"]) {
            entry[@"icon"] = [iconVal substringFromIndex:7];
            changed = YES;
        }
        root[@"entry"] = entry;
    }

    [root writeToFile:destPath atomically:YES];
    return changed ? destPath.lastPathComponent : nil;
}

static NSString *LCToolsInstallExtractedDeb(NSDictionary<NSString *, id> *info, NSString *targetFolderPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *rootFS = LCToolsRootFSPath();
    if (!targetFolderPath || !rootFS) return @"LiveContainer Tweaks path is unavailable.";

    [fm createDirectoryAtPath:targetFolderPath withIntermediateDirectories:YES attributes:nil error:nil];

    NSArray<NSString *> *dylibs = info[@"dylibs"] ?: @[];
    NSArray<NSString *> *prefBundles = info[@"prefBundles"] ?: @[];
    NSArray<NSString *> *prefLoaderPlists = info[@"prefLoaderPlists"] ?: @[];
    NSArray<NSString *> *appSupportItems = info[@"appSupportItems"] ?: @[];
    NSInteger skippedFilters = [info[@"filterPlistCount"] integerValue];

    NSMutableArray<NSURL *> *urlsToSign = [NSMutableArray array];
    NSInteger totalPatches = 0;
    NSInteger installedDylibs = 0;
    NSInteger installedBundles = 0;
    NSInteger installedLoaders = 0;
    NSMutableArray<NSString *> *normalizedLoaders = [NSMutableArray array];

    // 1. Install & patch .dylibs (skip filter .plist files!)
    for (NSString *src in dylibs) {
        NSString *dst = [targetFolderPath stringByAppendingPathComponent:src.lastPathComponent];
        [fm removeItemAtPath:dst error:nil];
        if ([fm copyItemAtPath:src toPath:dst error:nil]) {
            installedDylibs++;
            NSInteger pCount = 0;
            LCToolsPatchMachOFile(dst, &pCount);
            totalPatches += pCount;
            [urlsToSign addObject:[NSURL fileURLWithPath:dst]];
        }
    }

    // 2. Install & patch PreferenceBundles -> RootFS/Library/PreferenceBundles/
    NSString *destBundlesDir = [rootFS stringByAppendingPathComponent:@"Library/PreferenceBundles"];
    NSMutableArray<NSString *> *installedBundleNames = [NSMutableArray array];
    if (prefBundles.count > 0) {
        [fm createDirectoryAtPath:destBundlesDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    for (NSString *srcBundle in prefBundles) {
        NSString *bundleName = srcBundle.lastPathComponent;
        NSString *dstBundle = [destBundlesDir stringByAppendingPathComponent:bundleName];
        [fm removeItemAtPath:dstBundle error:nil];
        if ([fm copyItemAtPath:srcBundle toPath:dstBundle error:nil]) {
            installedBundles++;
            [installedBundleNames addObject:bundleName.stringByDeletingPathExtension];
            // Patch the bundle Mach-O executable if found
            NSDictionary *bInfo = [NSDictionary dictionaryWithContentsOfFile:[dstBundle stringByAppendingPathComponent:@"Info.plist"]];
            NSString *execName = [bInfo[@"CFBundleExecutable"] isKindOfClass:NSString.class] ? bInfo[@"CFBundleExecutable"] : bundleName.stringByDeletingPathExtension;
            NSString *execPath = [dstBundle stringByAppendingPathComponent:execName];
            if ([fm fileExistsAtPath:execPath]) {
                NSInteger pCount = 0;
                LCToolsPatchMachOFile(execPath, &pCount);
                totalPatches += pCount;
                [urlsToSign addObject:[NSURL fileURLWithPath:execPath]];
            }
        }
    }

    // 3. Install & normalize PreferenceLoader plists -> RootFS/Library/PreferenceLoader/Preferences/
    NSString *destLoaderDir = [rootFS stringByAppendingPathComponent:@"Library/PreferenceLoader/Preferences"];
    if (prefLoaderPlists.count > 0) {
        [fm createDirectoryAtPath:destLoaderDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    for (NSString *srcPlist in prefLoaderPlists) {
        NSString *dstPlist = [destLoaderDir stringByAppendingPathComponent:srcPlist.lastPathComponent];
        [fm removeItemAtPath:dstPlist error:nil];
        NSString *norm = LCToolsNormalizePrefLoaderPlist(srcPlist, dstPlist, installedBundleNames);
        if (norm) [normalizedLoaders addObject:norm];
        if ([fm fileExistsAtPath:dstPlist]) installedLoaders++;
    }

    // 4. Copy Application Support assets -> RootFS/Library/Application Support/
    if (appSupportItems.count > 0) {
        NSString *destAppSupport = [rootFS stringByAppendingPathComponent:@"Library/Application Support"];
        [fm createDirectoryAtPath:destAppSupport withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *srcItem in appSupportItems) {
            NSString *dstItem = [destAppSupport stringByAppendingPathComponent:srcItem.lastPathComponent];
            [fm removeItemAtPath:dstItem error:nil];
            [fm copyItemAtPath:srcItem toPath:dstItem error:nil];
        }
    }

    // 5. Try host auto-signing via LCUtils
    NSInteger signedCount = 0;
    NSString *signDiag = nil;
    for (NSURL *u in urlsToSign) {
        NSString *oneDiag = nil;
        if (LCToolsTryAutoSignURL(u, &oneDiag)) {
            signedCount++;
        } else if (!signDiag && oneDiag) {
            signDiag = oneDiag;
        }
    }

    NSMutableString *msg = [NSMutableString string];
    [msg appendFormat:@"Folder: Tweaks/%@\n", targetFolderPath.lastPathComponent];
    [msg appendFormat:@"Dylibs installed: %ld\n", (long)installedDylibs];
    [msg appendFormat:@"Preference bundles: %ld\n", (long)installedBundles];
    [msg appendFormat:@"PreferenceLoader plists: %ld\n", (long)installedLoaders];
    if (normalizedLoaders.count > 0) {
        [msg appendFormat:@"Normalized entries: %@\n", [normalizedLoaders componentsJoinedByString:@", "]];
    }
    [msg appendFormat:@"Filter plists skipped: %ld\n", (long)skippedFilters];
    [msg appendFormat:@"Mach-O patches applied: %ld\n", (long)totalPatches];
    if (urlsToSign.count > 0) {
        if (signedCount == (NSInteger)urlsToSign.count) {
            [msg appendFormat:@"Signing: Auto-signed %ld/%ld binaries.", (long)signedCount, (long)urlsToSign.count];
        } else {
            [msg appendFormat:@"Signing: %ld/%ld auto-signed.\nTap Sign in LiveContainer (%@).",
             (long)signedCount, (long)urlsToSign.count, signDiag ?: @"manual sign needed"];
        }
    }
    return msg;
}

static NSArray<NSString *> *LCToolsExistingTweakFolders(void) {
    NSString *root = LCToolsTweaksRootPath();
    if (!root) return @[];
    NSSet *reserved = [NSSet setWithObjects:@"global", @"UIAddOns", @"RootFS", @"SharedContainer", nil];
    NSArray<NSString *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in items) {
        if ([name hasPrefix:@"."] || [reserved containsObject:name]) continue;
        NSString *full = [root stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            [out addObject:name];
        }
    }
    [out sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return out;
}

#pragma mark - Text Viewer Controller

@interface LCToolsTextViewController : UIViewController
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *initialText;
@property (nonatomic, assign) BOOL allowClear;
@property (nonatomic, copy) void (^onClear)(void);
@end

@implementation LCToolsTextViewController {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.pageTitle ?: @"Viewer";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    NSMutableArray<UIBarButtonItem *> *right = [NSMutableArray array];
    [right addObject:[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                   target:self
                                                                   action:@selector(shareText:)]];
    [right addObject:[[UIBarButtonItem alloc] initWithTitle:@"Copy"
                                                      style:UIBarButtonItemStylePlain
                                                     target:self
                                                     action:@selector(copyText)]];
    if (self.allowClear) {
        [right addObject:[[UIBarButtonItem alloc] initWithTitle:@"Clear"
                                                          style:UIBarButtonItemStylePlain
                                                         target:self
                                                         action:@selector(clearText)]];
    }
    self.navigationItem.rightBarButtonItems = right;

    _textView = [[UITextView alloc] initWithFrame:CGRectZero];
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    _textView.editable = NO;
    _textView.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    _textView.textColor = [UIColor labelColor];
    _textView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    _textView.layer.cornerRadius = 10.0;
    _textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);

    NSString *content = self.initialText;
    if (!content && self.filePath) {
        content = [NSString stringWithContentsOfFile:self.filePath encoding:NSUTF8StringEncoding error:nil];
    }
    _textView.text = content.length > 0 ? content : @"(Empty)";
    [self.view addSubview:_textView];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_textView.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
        [_textView.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_textView.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_textView.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12]
    ]];
}

- (void)copyText {
    [UIPasteboard generalPasteboard].string = _textView.text ?: @"";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Copied"
                                                               message:@"Content copied to clipboard."
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)shareText:(UIBarButtonItem *)sender {
    id item = (self.filePath && [NSFileManager.defaultManager fileExistsAtPath:self.filePath])
        ? [NSURL fileURLWithPath:self.filePath]
        : (_textView.text ?: @"");
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[item] applicationActivities:nil];
    vc.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)clearText {
    if (self.onClear) {
        self.onClear();
    } else if (self.filePath) {
        [NSFileManager.defaultManager removeItemAtPath:self.filePath error:nil];
    }
    _textView.text = @"(Empty)";
    LCToolsUpdateTabBadge();
}

@end

#pragma mark - Crash Logs List Controller

@interface LCToolsCrashLogsController : UITableViewController
@property (nonatomic, copy) NSString *bundleIDFilter;
@end

@implementation LCToolsCrashLogsController {
    NSMutableArray<NSDictionary<NSString *, id> *> *_logs;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.bundleIDFilter.length > 0 ? self.bundleIDFilter : @"Crash Logs";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Clear All"
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(confirmClearAll)];
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadLogs) forControlEvents:UIControlEventValueChanged];
    [self reloadLogs];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadLogs];
}

- (void)reloadLogs {
    _logs = [LCToolsCollectCrashLogsForBundle(self.bundleIDFilter) mutableCopy];
    [self.tableView reloadData];
    [self.refreshControl endRefreshing];
    LCToolsUpdateTabBadge();
}

- (void)confirmClearAll {
    if (_logs.count == 0) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Clear Crash Logs?"
                                                               message:(self.bundleIDFilter.length > 0
                                                                        ? @"Deletes saved logs for this app."
                                                                        : @"Deletes all saved LCCrashCatcher logs.")
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        for (NSDictionary *item in _logs) {
            [NSFileManager.defaultManager removeItemAtPath:item[@"path"] error:nil];
        }
        [self reloadLogs];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, (NSInteger)_logs.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (_logs.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = @"No crash logs found.";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *item = _logs[indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = item[@"name"];
    cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateStyle = NSDateFormatterMediumStyle;
    fmt.timeStyle = NSDateFormatterShortStyle;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  •  %.1f KB",
                                 [fmt stringFromDate:item[@"date"]],
                                 [item[@"size"] doubleValue] / 1024.0];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_logs.count == 0) return;
    NSDictionary *item = _logs[indexPath.row];
    LCToolsTextViewController *vc = [[LCToolsTextViewController alloc] init];
    vc.pageTitle = item[@"name"];
    vc.filePath = item[@"path"];
    [self.navigationController pushViewController:vc animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return _logs.count > 0;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (style == UITableViewCellEditingStyleDelete && indexPath.row < (NSInteger)_logs.count) {
        [NSFileManager.defaultManager removeItemAtPath:_logs[indexPath.row][@"path"] error:nil];
        [self reloadLogs];
    }
}

@end

#pragma mark - App Manager (Context Actions, Pin/Hide, Sort, Filter)

@interface LCToolsAppsController : UITableViewController <UISearchResultsUpdating>
@end

@implementation LCToolsAppsController {
    NSArray<NSDictionary<NSString *, id> *> *_allApps;
    NSArray<NSDictionary<NSString *, id> *> *_filteredApps;
    UISearchController *_searchController;
    UISegmentedControl *_filterControl;
    BOOL _showHidden;
    LCToolsAppSort _sortMode;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Apps Manager";
    _sortMode = (LCToolsAppSort)[LCToolsDefaults() integerForKey:kLCToolsSortModeKey];

    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"Search app name or bundle ID";
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;

    _filterControl = [[UISegmentedControl alloc] initWithItems:@[@"All", @"Pinned", @"Tweaks", @"Crashes"]];
    _filterControl.selectedSegmentIndex = LCToolsAppFilterAll;
    [_filterControl addTarget:self action:@selector(applyFiltersAndReload) forControlEvents:UIControlEventValueChanged];
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 48)];
    _filterControl.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:_filterControl];
    [NSLayoutConstraint activateConstraints:@[
        [_filterControl.topAnchor constraintEqualToAnchor:header.topAnchor constant:8],
        [_filterControl.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [_filterControl.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [_filterControl.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-8]
    ]];
    self.tableView.tableHeaderView = header;

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadApps) forControlEvents:UIControlEventValueChanged];

    [self updateSortMenu];
    [self reloadApps];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadApps];
}

- (void)updateSortMenu {
    __weak typeof(self) weakSelf = self;
    NSArray<UIAction *> *actions = @[
        [UIAction actionWithTitle:@"Pinned First"
                            image:[UIImage systemImageNamed:@"pin"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf setSortMode:LCToolsAppSortPinnedFirst]; }],
        [UIAction actionWithTitle:@"Name (A–Z)"
                            image:[UIImage systemImageNamed:@"textformat"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf setSortMode:LCToolsAppSortNameAsc]; }],
        [UIAction actionWithTitle:@"Most Crashes"
                            image:[UIImage systemImageNamed:@"exclamationmark.triangle"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf setSortMode:LCToolsAppSortMostCrashes]; }],
        [UIAction actionWithTitle:@"Bundle ID"
                            image:[UIImage systemImageNamed:@"barcode"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf setSortMode:LCToolsAppSortBundleID]; }],
        [UIAction actionWithTitle:(_showHidden ? @"Hide Hidden Apps" : @"Show Hidden Apps")
                            image:[UIImage systemImageNamed:(_showHidden ? @"eye.slash" : @"eye")]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf toggleShowHidden]; }]
    ];
    UIMenu *menu = [UIMenu menuWithTitle:@"Sort & Display" children:actions];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.up.arrow.down.circle"]
                 menu:menu];
}

- (void)setSortMode:(LCToolsAppSort)mode {
    _sortMode = mode;
    NSUserDefaults *ud = LCToolsDefaults();
    [ud setInteger:mode forKey:kLCToolsSortModeKey];
    [ud synchronize];
    [self applyFiltersAndReload];
}

- (void)toggleShowHidden {
    _showHidden = !_showHidden;
    [self updateSortMenu];
    [self applyFiltersAndReload];
}

- (void)reloadApps {
    _allApps = LCToolsDiscoverGuestApps();
    [self applyFiltersAndReload];
    [self.refreshControl endRefreshing];
}

- (void)applyFiltersAndReload {
    NSSet<NSString *> *pinned = LCToolsStringSetForKey(kLCToolsPinnedAppsKey);
    NSSet<NSString *> *hidden = LCToolsStringSetForKey(kLCToolsHiddenAppsKey);
    LCToolsAppFilter filter = (LCToolsAppFilter)_filterControl.selectedSegmentIndex;
    NSString *query = [_searchController.searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].lowercaseString;

    NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];
    for (NSDictionary *app in _allApps) {
        NSString *bid = app[@"bundleID"];
        BOOL isPinned = [pinned containsObject:bid];
        BOOL isHidden = [hidden containsObject:bid];
        NSString *tweakFolder = app[@"tweakFolder"];
        NSUInteger crashes = [app[@"crashCount"] unsignedIntegerValue];

        if (isHidden && !_showHidden) continue;
        if (filter == LCToolsAppFilterPinned && !isPinned) continue;
        if (filter == LCToolsAppFilterTweaks && tweakFolder.length == 0) continue;
        if (filter == LCToolsAppFilterCrashes && crashes == 0) continue;

        if (query.length > 0) {
            BOOL matchesName = [[app[@"name"] lowercaseString] containsString:query];
            BOOL matchesBID = [bid.lowercaseString containsString:query];
            if (!matchesName && !matchesBID) continue;
        }
        [result addObject:app];
    }

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        if (_sortMode == LCToolsAppSortPinnedFirst) {
            BOOL pinA = [pinned containsObject:a[@"bundleID"]];
            BOOL pinB = [pinned containsObject:b[@"bundleID"]];
            if (pinA != pinB) return pinA ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }
        if (_sortMode == LCToolsAppSortMostCrashes) {
            NSUInteger cA = [a[@"crashCount"] unsignedIntegerValue];
            NSUInteger cB = [b[@"crashCount"] unsignedIntegerValue];
            if (cA != cB) return cA > cB ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }
        if (_sortMode == LCToolsAppSortBundleID) {
            return [a[@"bundleID"] localizedCaseInsensitiveCompare:b[@"bundleID"]];
        }
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];

    _filteredApps = result;
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self applyFiltersAndReload];
}

- (void)openCrashLogsForApp:(NSDictionary *)app {
    LCToolsCrashLogsController *vc = [[LCToolsCrashLogsController alloc] init];
    vc.bundleIDFilter = app[@"bundleID"];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openSharedPrefsForApp:(NSDictionary *)app {
    NSString *bid = app[@"bundleID"];
    NSString *prefsDir = LCToolsSharedPrefsPath();
    NSString *path = prefsDir ? [prefsDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", bid]] : nil;
    if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"No Shared Prefs"
                                                                   message:[NSString stringWithFormat:@"No %@.plist found in SharedContainer/Library/Preferences.", bid]
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
    LCToolsTextViewController *vc = [[LCToolsTextViewController alloc] init];
    vc.pageTitle = path.lastPathComponent;
    vc.filePath = path;
    vc.initialText = dict ? dict.description : nil;
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)showActiveTweaksForApp:(NSDictionary *)app {
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"App: %@\nBundle ID: %@\n\n", app[@"name"], app[@"bundleID"]];

    NSArray<NSString *> *globalTweaks = LCToolsActiveDylibsInFolder(LCToolsGlobalTweaksPath());
    [text appendFormat:@"Global Tweaks (Tweaks/global/):\n"];
    if (globalTweaks.count == 0) {
        [text appendString:@"  (none)\n"];
    } else {
        for (NSString *t in globalTweaks) {
            [text appendFormat:@"  • %@\n", t];
        }
    }

    NSString *folder = app[@"tweakFolder"];
    [text appendFormat:@"\nAssigned Tweak Folder: %@\n", folder.length > 0 ? folder : @"(none)"];
    if (folder.length > 0) {
        NSString *folderPath = [LCToolsTweaksRootPath() stringByAppendingPathComponent:folder];
        NSArray<NSString *> *perApp = LCToolsActiveDylibsInFolder(folderPath);
        if (perApp.count == 0) {
            [text appendString:@"  (empty)\n"];
        } else {
            for (NSString *t in perApp) {
                [text appendFormat:@"  • %@\n", t];
            }
        }
    }

    LCToolsTextViewController *vc = [[LCToolsTextViewController alloc] init];
    vc.pageTitle = @"Active Tweaks";
    vc.initialText = text;
    [self.navigationController pushViewController:vc animated:YES];
}

- (NSArray<UIAction *> *)actionsForApp:(NSDictionary *)app {
    NSString *bid = app[@"bundleID"];
    BOOL isPinned = [LCToolsStringSetForKey(kLCToolsPinnedAppsKey) containsObject:bid];
    BOOL isHidden = [LCToolsStringSetForKey(kLCToolsHiddenAppsKey) containsObject:bid];
    __weak typeof(self) weakSelf = self;

    return @[
        [UIAction actionWithTitle:@"View App Crash Logs"
                            image:[UIImage systemImageNamed:@"exclamationmark.triangle"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf openCrashLogsForApp:app]; }],
        [UIAction actionWithTitle:@"Inspect Shared Prefs"
                            image:[UIImage systemImageNamed:@"slider.horizontal.3"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf openSharedPrefsForApp:app]; }],
        [UIAction actionWithTitle:@"Show Active Tweaks"
                            image:[UIImage systemImageNamed:@"puzzlepiece.extension"]
                       identifier:nil
                          handler:^(UIAction *action) { [weakSelf showActiveTweaksForApp:app]; }],
        [UIAction actionWithTitle:(isPinned ? @"Unpin App" : @"Pin App")
                            image:[UIImage systemImageNamed:(isPinned ? @"pin.slash" : @"pin")]
                       identifier:nil
                          handler:^(UIAction *action) {
                              LCToolsSetStringInDefaultsSet(kLCToolsPinnedAppsKey, bid, !isPinned);
                              [weakSelf applyFiltersAndReload];
                          }],
        [UIAction actionWithTitle:(isHidden ? @"Unhide App" : @"Hide App")
                            image:[UIImage systemImageNamed:(isHidden ? @"eye" : @"eye.slash")]
                       identifier:nil
                          handler:^(UIAction *action) {
                              LCToolsSetStringInDefaultsSet(kLCToolsHiddenAppsKey, bid, !isHidden);
                              [weakSelf applyFiltersAndReload];
                          }]
    ];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, (NSInteger)_filteredApps.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (_filteredApps.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = @"No matching guest apps.";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    NSDictionary *app = _filteredApps[indexPath.row];
    NSString *bid = app[@"bundleID"];
    BOOL isPinned = [LCToolsStringSetForKey(kLCToolsPinnedAppsKey) containsObject:bid];
    BOOL isHidden = [LCToolsStringSetForKey(kLCToolsHiddenAppsKey) containsObject:bid];
    NSUInteger crashes = [app[@"crashCount"] unsignedIntegerValue];
    NSString *folder = app[@"tweakFolder"];

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSMutableString *title = [app[@"name"] mutableCopy];
    if (isPinned) [title insertString:@"★ " atIndex:0];
    if (isHidden) [title appendString:@" (Hidden)"];
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];

    NSMutableArray<NSString *> *meta = [NSMutableArray arrayWithObject:bid];
    if (folder.length > 0) [meta addObject:[NSString stringWithFormat:@"Tweaks: %@", folder]];
    if (crashes > 0) [meta addObject:[NSString stringWithFormat:@"%lu crash%@", (unsigned long)crashes, crashes == 1 ? @"" : @"es"]];
    cell.detailTextLabel.text = [meta componentsJoinedByString:@"  •  "];
    cell.detailTextLabel.textColor = crashes > 0 ? [UIColor systemOrangeColor] : [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_filteredApps.count == 0) return;
    NSDictionary *app = _filteredApps[indexPath.row];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:app[@"name"]
                                                                   message:app[@"bundleID"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (UIAction *act in [self actionsForApp:app]) {
        [sheet addAction:[UIAlertAction actionWithTitle:act.title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [act performWithSender:nil target:nil];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    sheet.popoverPresentationController.sourceView = cell ?: self.view;
    sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
  contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                      point:(CGPoint)point {
    if (_filteredApps.count == 0) return nil;
    NSDictionary *app = _filteredApps[indexPath.row];
    NSArray<UIAction *> *actions = [self actionsForApp:app];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
                                                        return [UIMenu menuWithTitle:app[@"name"] children:actions];
                                                    }];
}

@end

#pragma mark - Shared Preferences Backup Controller

@interface LCToolsPrefsListController : UITableViewController
@end

@implementation LCToolsPrefsListController {
    NSArray<NSString *> *_files;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Shared Preferences";
    [self reloadFiles];
}

- (void)reloadFiles {
    NSString *dir = LCToolsSharedPrefsPath();
    NSArray *all = dir ? ([NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil] ?: @[]) : @[];
    _files = [all sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, (NSInteger)_files.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (_files.count == 0) {
        cell.textLabel.text = @"No preference plists found.";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.textLabel.text = _files[indexPath.row];
        cell.textLabel.font = [UIFont systemFontOfSize:14];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_files.count == 0) return;
    NSString *name = _files[indexPath.row];
    NSString *path = [LCToolsSharedPrefsPath() stringByAppendingPathComponent:name];
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
    LCToolsTextViewController *vc = [[LCToolsTextViewController alloc] init];
    vc.pageTitle = name;
    vc.filePath = path;
    vc.initialText = dict ? dict.description : nil;
    [self.navigationController pushViewController:vc animated:YES];
}

@end

#pragma mark - Add-On Settings Page

@interface LCToolsSettingsController : UITableViewController
@end

@implementation LCToolsSettingsController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Tools Settings";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"Shows the number of saved LCCrashCatcher logs on the Tools tab badge.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = @"Show Crash Log Badge";
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectZero];
    sw.on = LCToolsBadgeEnabled();
    [sw addTarget:self action:@selector(toggleBadge:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (void)toggleBadge:(UISwitch *)sender {
    NSUserDefaults *ud = LCToolsDefaults();
    [ud setBool:sender.on forKey:@"showCrashBadge"];
    [ud synchronize];
    LCToolsUpdateTabBadge();
}

@end

#pragma mark - Main Merged Tools Tab Controller

@interface LCToolsViewController : UITableViewController <UIDocumentPickerDelegate>
@end

@implementation LCToolsViewController {
    NSArray<NSDictionary *> *_shimToggles;
    NSString *_pendingImportDestDir;
    BOOL _pendingImportIsDeb;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Tools";
    _shimToggles = @[
        @{@"label": @"Enabled", @"key": @"enabled", @"default": @YES},
        @{@"label": @"Virtual RootFS (/var/jb, /Library)", @"key": @"virtualRootFS", @"default": @YES},
        @{@"label": @"Shared Preferences", @"key": @"sharedPrefs", @"default": @YES},
        @{@"label": @"Runtime /usr/lib Fallback", @"key": @"usrLibFallback", @"default": @YES},
        @{@"label": @"Debug Log (lcjbshim.log)", @"key": @"debugLog", @"default": @NO},
    ];
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(refreshAll) forControlEvents:UIControlEventValueChanged];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshAll];
}

- (void)refreshAll {
    [self.tableView reloadData];
    [self.refreshControl endRefreshing];
    LCToolsUpdateTabBadge();
}

- (NSDictionary *)loadShimPrefs {
    NSString *path = LCToolsShimPrefsPath();
    return (path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil) ?: @{};
}

- (void)setShimPref:(NSString *)key value:(id)value {
    NSString *path = LCToolsShimPrefsPath();
    if (!path || !key) return;
    NSString *dir = [path stringByDeletingLastPathComponent];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableDictionary *dict = [[self loadShimPrefs] mutableCopy];
    dict[key] = value;
    [dict writeToFile:path atomically:YES];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1; // Apps Manager
        case 1: return 2; // Crash Logs + Shim Log
        case 2: return _shimToggles.count;
        case 3: return 3; // Import .deb + Import .dylib to global / UIAddOns
        case 4: return 1; // Shared Preferences backup/viewer
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"Apps";
        case 1: return @"Diagnostics";
        case 2: return @"LCJBShim";
        case 3: return @"Tweak Importer & Patcher";
        case 4: return @"Backups & Preferences";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 3) {
        return @"Imports .deb packages (skips filter plists, normalizes PreferenceLoader entries, patches Mach-O headers, and tries host auto-signing). You choose global or per-app folder on import.";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        cell.textLabel.text = @"Apps Manager";
        cell.imageView.image = [UIImage systemImageNamed:@"square.grid.2x2"];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu apps", (unsigned long)LCToolsDiscoverGuestApps().count];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == 1) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Crash Logs";
            cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)LCToolsCollectCrashLogs().count];
        } else {
            cell.textLabel.text = @"LCJBShim Log";
            cell.imageView.image = [UIImage systemImageNamed:@"doc.text"];
            NSString *logPath = LCToolsShimLogPath();
            BOOL exists = logPath && [NSFileManager.defaultManager fileExistsAtPath:logPath];
            cell.detailTextLabel.text = exists ? @"View" : @"Empty";
        }
        return cell;
    }

    if (indexPath.section == 2) {
        NSDictionary *item = _shimToggles[indexPath.row];
        NSDictionary *prefs = [self loadShimPrefs];
        BOOL val = prefs[item[@"key"]] != nil ? [prefs[item[@"key"]] boolValue] : [item[@"default"] boolValue];
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = item[@"label"];
        UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectZero];
        sw.tag = indexPath.row;
        sw.on = val;
        [sw addTarget:self action:@selector(shimSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    if (indexPath.section == 3) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Import .deb Package";
            cell.imageView.image = [UIImage systemImageNamed:@"doc.zipper"];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"Import & Patch .dylib → global/";
            cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.down"];
        } else {
            cell.textLabel.text = @"Import & Patch .dylib → UIAddOns/";
            cell.imageView.image = [UIImage systemImageNamed:@"puzzlepiece.extension"];
        }
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.textLabel.text = @"Shared Preferences";
    cell.imageView.image = [UIImage systemImageNamed:@"externaldrive"];
    NSString *dir = LCToolsSharedPrefsPath();
    NSUInteger count = dir ? ([NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil].count) : 0;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu files", (unsigned long)count];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)shimSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)_shimToggles.count) return;
    NSString *key = _shimToggles[sender.tag][@"key"];
    [self setShimPref:key value:@(sender.on)];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        [self.navigationController pushViewController:[[LCToolsAppsController alloc] init] animated:YES];
    } else if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            [self.navigationController pushViewController:[[LCToolsCrashLogsController alloc] init] animated:YES];
        } else {
            LCToolsTextViewController *vc = [[LCToolsTextViewController alloc] init];
            vc.pageTitle = @"lcjbshim.log";
            vc.filePath = LCToolsShimLogPath();
            vc.allowClear = YES;
            [self.navigationController pushViewController:vc animated:YES];
        }
    } else if (indexPath.section == 3) {
        if (indexPath.row == 0) {
            _pendingImportIsDeb = YES;
            _pendingImportDestDir = nil;
        } else {
            _pendingImportIsDeb = NO;
            _pendingImportDestDir = (indexPath.row == 1) ? LCToolsGlobalTweaksPath() : LCToolsUIAddOnsPath();
        }
        [self presentDylibPicker];
    } else if (indexPath.section == 4) {
        [self.navigationController pushViewController:[[LCToolsPrefsListController alloc] init] animated:YES];
    }
}

- (void)presentDylibPicker {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeData]
                            asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *src = urls.firstObject;
    if (!src) return;

    NSString *name = src.lastPathComponent;
    NSString *ext = name.pathExtension.lowercaseString;

    if (_pendingImportIsDeb) {
        if (![ext isEqualToString:@"deb"]) {
            [self showAlert:@"Unsupported File" message:@"Please select a .deb package."];
            return;
        }
        [self handleDebImportAtURL:src];
        return;
    }

    if (!_pendingImportDestDir) return;
    if (![ext isEqualToString:@"dylib"]) {
        [self showAlert:@"Unsupported File" message:@"Please select a .dylib file."];
        return;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:_pendingImportDestDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dest = [_pendingImportDestDir stringByAppendingPathComponent:name];
    [fm removeItemAtPath:dest error:nil];

    NSError *copyErr = nil;
    if (![fm copyItemAtPath:src.path toPath:dest error:&copyErr]) {
        [self showAlert:@"Import Failed" message:copyErr.localizedDescription ?: @"Unable to copy file."];
        return;
    }

    NSInteger patchedCount = 0;
    NSString *patchLog = LCToolsPatchMachOFile(dest, &patchedCount);
    NSString *signDiag = nil;
    BOOL signedOK = LCToolsTryAutoSignURL([NSURL fileURLWithPath:dest], &signDiag);
    NSString *signNote = signedOK
        ? @"Auto-signed via host LiveContainer."
        : [NSString stringWithFormat:@"Tap Sign in LiveContainer (%@).", signDiag ?: @"manual sign needed"];
    NSString *msg = [NSString stringWithFormat:@"Saved to %@/%@\n\n%@\n%@",
                     _pendingImportDestDir.lastPathComponent, name, patchLog, signNote];
    [self showAlert:(patchedCount > 0 ? @"Imported & Patched" : @"Imported") message:msg];
    [self refreshAll];
}

- (void)handleDebImportAtURL:(NSURL *)debURL {
    NSString *debName = debURL.lastPathComponent;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *debData = [NSData dataWithContentsOfURL:debURL];
        NSString *err = nil;
        NSDictionary<NSString *, NSData *> *members = debData ? LCToolsParseArArchive(debData, &err) : nil;
        if (!members) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlert:@"Unpack Failed" message:err ?: @"Unable to read .deb file."];
            });
            return;
        }

        NSString *dataKey = nil;
        for (NSString *k in members.allKeys) {
            if ([k hasPrefix:@"data.tar"]) { dataKey = k; break; }
        }
        if (!dataKey) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlert:@"Unpack Failed" message:@"No data.tar.* member found in .deb package."];
            });
            return;
        }

        NSData *tarData = LCToolsDecompressTarMember(dataKey, members[dataKey], &err);
        if (!tarData) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlert:@"Decompression Failed" message:err ?: @"Unsupported compression."];
            });
            return;
        }

        NSString *tmpDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"lctools_deb_%@", NSUUID.UUID.UUIDString]];
        if (!LCToolsExtractTarData(tarData, tmpDir, &err)) {
            [NSFileManager.defaultManager removeItemAtPath:tmpDir error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlert:@"Extract Failed" message:err ?: @"Failed extracting tar contents."];
            });
            return;
        }

        NSDictionary<NSString *, id> *info = LCToolsInspectExtractedDeb(tmpDir);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self promptFolderAndInstallDeb:debName info:info tempDir:tmpDir];
        });
    });
}

- (void)promptFolderAndInstallDeb:(NSString *)debName info:(NSDictionary<NSString *, id> *)info tempDir:(NSString *)tmpDir {
    NSArray<NSString *> *dylibs = info[@"dylibs"] ?: @[];
    NSArray<NSString *> *prefBundles = info[@"prefBundles"] ?: @[];
    NSArray<NSString *> *filterBundles = info[@"filterBundles"] ?: @[];
    NSInteger skippedFilters = [info[@"filterPlistCount"] integerValue];

    if (dylibs.count == 0 && prefBundles.count == 0) {
        [NSFileManager.defaultManager removeItemAtPath:tmpDir error:nil];
        [self showAlert:@"Nothing to Install" message:@"No tweak .dylib or .bundle files were found inside this .deb package."];
        return;
    }

    NSString *title = [NSString stringWithFormat:@"Install %@", debName];
    NSString *hint = [NSString stringWithFormat:@"%lu dylib(s), %lu pref bundle(s) • %ld filter plist(s) will be skipped",
                      (unsigned long)dylibs.count, (unsigned long)prefBundles.count, (long)skippedFilters];
    if (filterBundles.count > 0) {
        hint = [hint stringByAppendingFormat:@"\nTargets: %@", [filterBundles componentsJoinedByString:@", "]];
    }

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
                                                                   message:hint
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSString *tweaksRoot = LCToolsTweaksRootPath();

    void (^installToFolder)(NSString *) = ^(NSString *destPath) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *summary = LCToolsInstallExtractedDeb(info, destPath);
            [NSFileManager.defaultManager removeItemAtPath:tmpDir error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlert:@"Import Complete" message:summary];
                [self refreshAll];
            });
        });
    };

    // Suggest matching installed guest app folder(s) from in-memory filter plist
    NSArray<NSDictionary<NSString *, id> *> *apps = LCToolsDiscoverGuestApps();
    NSMutableSet<NSString *> *addedFolders = [NSMutableSet set];
    for (NSString *bid in filterBundles) {
        for (NSDictionary *app in apps) {
            if ([app[@"bundleID"] isEqualToString:bid]) {
                NSString *folder = [app[@"tweakFolder"] length] > 0 ? app[@"tweakFolder"] : bid;
                if ([addedFolders containsObject:folder]) continue;
                [addedFolders addObject:folder];
                NSString *label = [NSString stringWithFormat:@"Per-App: %@ (%@)", app[@"name"] ?: bid, folder];
                [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    installToFolder([tweaksRoot stringByAppendingPathComponent:folder]);
                }]];
            }
        }
    }

    // Global & UIAddOns
    [sheet addAction:[UIAlertAction actionWithTitle:@"Global (Tweaks/global/)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        installToFolder(LCToolsGlobalTweaksPath());
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Host UI Add-on (Tweaks/UIAddOns/)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        installToFolder(LCToolsUIAddOnsPath());
    }]];

    // Existing custom per-app folders (cap at 5 to keep sheet neat)
    NSArray<NSString *> *existing = LCToolsExistingTweakFolders();
    NSInteger shown = 0;
    for (NSString *folder in existing) {
        if ([addedFolders containsObject:folder] || shown >= 5) continue;
        shown++;
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Existing: Tweaks/%@/", folder]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            installToFolder([tweaksRoot stringByAppendingPathComponent:folder]);
        }]];
    }

    // New custom folder
    [sheet addAction:[UIAlertAction actionWithTitle:@"New Per-App Folder…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"New Tweak Folder"
                                                                        message:@"Enter a folder name under Documents/Tweaks/ (e.g. an app bundle ID or custom name)."
                                                                 preferredStyle:UIAlertControllerStyleAlert];
        [prompt addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = filterBundles.firstObject ?: @"com.example.app";
            tf.text = filterBundles.firstObject;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
        [prompt addAction:[UIAlertAction actionWithTitle:@"Install" style:UIAlertActionStyleDefault handler:^(UIAlertAction *ok) {
            NSString *raw = LCToolsTrimString(prompt.textFields.firstObject.text ?: @"");
            NSString *clean = [raw stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
            if (clean.length == 0) {
                [NSFileManager.defaultManager removeItemAtPath:tmpDir error:nil];
                return;
            }
            installToFolder([tweaksRoot stringByAppendingPathComponent:clean]);
        }]];
        [prompt addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *c) {
            [NSFileManager.defaultManager removeItemAtPath:tmpDir error:nil];
        }]];
        [self presentViewController:prompt animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *c) {
        [NSFileManager.defaultManager removeItemAtPath:tmpDir error:nil];
    }]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                                                               message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#pragma mark - Constructor

__attribute__((constructor))
static void LCToolsAddOnInit(void) {
    @autoreleasepool {
        if (![NSUserDefaults respondsToSelector:@selector(lcAppUrlScheme)] ||
            ![[NSUserDefaults lcAppUrlScheme] isEqualToString:@"livecontainer"]) {
            return;
        }
        Class helper = objc_getClass("LCUITweakHelper");
        if (!helper) return;

        if ([helper respondsToSelector:@selector(registerTabBarItem:tag:tabBarText:tabBarSystemImage:)]) {
            [helper registerTabBarItem:^UIViewController * {
                return [[UINavigationController alloc] initWithRootViewController:[[LCToolsViewController alloc] init]];
            }
                                   tag:kLCToolsTabTag
                            tabBarText:@"Tools"
                     tabBarSystemImage:@"wrench.and.screwdriver"];
        }

        if ([helper respondsToSelector:@selector(registerSettingsPage:)]) {
            [helper registerSettingsPage:^UIViewController * {
                return [[LCToolsSettingsController alloc] init];
            }];
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCToolsUpdateTabBadge();
        });
    }
}
