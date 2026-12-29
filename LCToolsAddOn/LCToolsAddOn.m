#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <libkern/OSByteOrder.h>
#import <dlfcn.h>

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
    if (!path || ![path hasPrefix:@"/usr/lib/"]) return YES;
    NSString *name = path.lastPathComponent;
    NSArray<NSString *> *systemPrefixes = @[
        @"libSystem", @"libobjc", @"libc++", @"libz", @"libsqlite3",
        @"libxml2", @"libiconv", @"libcompression", @"libbsm",
        @"libresolv", @"libswift", @"libdispatch", @"libcore", @"libnetwork"
    ];
    for (NSString *prefix in systemPrefixes) {
        if ([name hasPrefix:prefix]) return YES;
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
        case 3: return 2; // Import .dylib to global / UIAddOns
        case 4: return 1; // Shared Preferences backup/viewer
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"Apps";
        case 1: return @"Diagnostics";
        case 2: return @"LCJBShim";
        case 3: return @"Dylib Importer & Patcher";
        case 4: return @"Backups & Preferences";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 3) {
        return @"Rewrites non-system /usr/lib dependencies to @rpath and adds @loader_path RPATHs. Open Tweaks / Add-ons and tap Sign after importing.";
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
        _pendingImportDestDir = (indexPath.row == 0) ? LCToolsGlobalTweaksPath() : LCToolsUIAddOnsPath();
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
    if (!src || !_pendingImportDestDir) return;

    NSString *name = src.lastPathComponent;
    if (![name.pathExtension.lowercaseString isEqualToString:@"dylib"]) {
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
    NSString *msg = [NSString stringWithFormat:@"Saved to %@/%@\n\n%@\n\nNow sign it in LiveContainer.",
                     _pendingImportDestDir.lastPathComponent, name, patchLog];
    [self showAlert:(patchedCount > 0 ? @"Imported & Patched" : @"Imported") message:msg];
    [self refreshAll];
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
