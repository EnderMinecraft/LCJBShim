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

#pragma mark - Shared Paths

static NSString *LCToolsDocumentsPath(void) {
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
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

static NSArray<NSDictionary<NSString *, id> *> *LCToolsCollectCrashLogs(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary<NSString *, id> *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    for (NSString *dir in LCToolsCrashLogDirs()) {
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *name in names) {
            if ([name hasPrefix:@"."]) continue;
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

static BOOL LCToolsBadgeEnabled(void) {
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kLCToolsPrefsDomain];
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

        // Append missing LC_RPATH commands if header padding permits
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
@end

@implementation LCToolsCrashLogsController {
    NSMutableArray<NSDictionary<NSString *, id> *> *_logs;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Crash Logs";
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
    _logs = [LCToolsCollectCrashLogs() mutableCopy];
    [self.tableView reloadData];
    [self.refreshControl endRefreshing];
    LCToolsUpdateTabBadge();
}

- (void)confirmClearAll {
    if (_logs.count == 0) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Clear All Crash Logs?"
                                                               message:@"Deletes all saved LCCrashCatcher logs."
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
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kLCToolsPrefsDomain];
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
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 2; // Crash Logs + Shim Log
        case 1: return _shimToggles.count;
        case 2: return 2; // Import .dylib to global / UIAddOns
        case 3: return 1; // Shared Preferences backup/viewer
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"Diagnostics";
        case 1: return @"LCJBShim";
        case 2: return @"Dylib Importer & Patcher";
        case 3: return @"Backups & Preferences";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 2) {
        return @"Rewrites non-system /usr/lib dependencies to @rpath and adds @loader_path RPATHs. Open Tweaks / Add-ons and tap Sign after importing.";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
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

    if (indexPath.section == 1) {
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

    if (indexPath.section == 2) {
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
        if (indexPath.row == 0) {
            [self.navigationController pushViewController:[[LCToolsCrashLogsController alloc] init] animated:YES];
        } else {
            LCToolsTextViewController *vc = [[LCToolsTextViewController alloc] init];
            vc.pageTitle = @"lcjbshim.log";
            vc.filePath = LCToolsShimLogPath();
            vc.allowClear = YES;
            [self.navigationController pushViewController:vc animated:YES];
        }
    } else if (indexPath.section == 2) {
        _pendingImportDestDir = (indexPath.row == 0) ? LCToolsGlobalTweaksPath() : LCToolsUIAddOnsPath();
        [self presentDylibPicker];
    } else if (indexPath.section == 3) {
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
