#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dirent.h>
#import <fcntl.h>
#import <stdarg.h>
#import <sys/stat.h>
#import <unistd.h>
#import "fishhook.h"

@interface NSUserDefaults (LiveContainerPrivate)
+ (NSString *)lcAppGroupPath;
+ (NSString *)lcGuestAppId;
+ (bool)isSharedApp;
+ (NSDictionary *)guestAppInfo;
@end

typedef id (*CFPrefsInitIMP)(id, SEL, CFStringRef, CFStringRef, bool, CFStringRef, id);
static CFPrefsInitIMP gAppleCFPrefsInitIMP = NULL;
static SEL gCFPrefsOrigSel = NULL;

static NSString *gTweaksRootPath = nil;
static NSString *gRootFSPath = nil;
static NSString *gSharedContainerPath = nil;
static NSString *gSharedPrefsPath = nil;
static NSString *gGuestAppHomePath = nil;
static NSString *gGuestAppBundleId = nil;
static NSString *gGlobalTweaksPath = nil;
static NSString *gGuestTweakFolderPath = nil;
static NSString *gShimPrefsFilePath = nil;
static NSString *gShimLogFilePath = nil;

static BOOL gShimEnabled = YES;
static BOOL gVirtualRootFSEnabled = YES;
static BOOL gSharedPrefsEnabled = YES;
static BOOL gUsrLibFallbackEnabled = YES;
static BOOL gDebugLogEnabled = NO;

static void LCJBLog(NSString *format, ...) {
    if (!gDebugLogEnabled || !gShimLogFilePath) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", gGuestAppBundleId ?: @"?", msg];
    FILE *fp = fopen(gShimLogFilePath.UTF8String, "a");
    if (fp) {
        fputs(line.UTF8String, fp);
        fclose(fp);
    }
}

static void LCJBErrorLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[LCJBShim][ERR] %@", msg);
    if (!gShimLogFilePath) return;
    NSString *line = [NSString stringWithFormat:@"[%@] [ERR] %@\n", gGuestAppBundleId ?: @"?", msg];
    FILE *fp = fopen(gShimLogFilePath.UTF8String, "a");
    if (fp) {
        fputs(line.UTF8String, fp);
        fclose(fp);
    }
}

static void LCJBLoadPrefs(void) {
    if (!gShimPrefsFilePath) return;
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:gShimPrefsFilePath];
    if (![dict isKindOfClass:NSDictionary.class]) return;
    if (dict[@"enabled"] != nil) gShimEnabled = [dict[@"enabled"] boolValue];
    if (dict[@"virtualRootFS"] != nil) gVirtualRootFSEnabled = [dict[@"virtualRootFS"] boolValue];
    if (dict[@"sharedPrefs"] != nil) gSharedPrefsEnabled = [dict[@"sharedPrefs"] boolValue];
    if (dict[@"usrLibFallback"] != nil) gUsrLibFallbackEnabled = [dict[@"usrLibFallback"] boolValue];
    if (dict[@"debugLog"] != nil) gDebugLogEnabled = [dict[@"debugLog"] boolValue];
}

#pragma mark - Path Redirection

static NSString *LCResolveVirtualPath(NSString *path) {
    if (!path || path.length == 0 || !gRootFSPath || !gVirtualRootFSEnabled) {
        return path;
    }

    if ([path hasPrefix:gTweaksRootPath] || (gGuestAppHomePath && [path hasPrefix:gGuestAppHomePath])) {
        return path;
    }

    NSString *normalized = path;
    BOOL wasRootless = NO;
    if ([normalized isEqualToString:@"/var/jb"]) {
        return gRootFSPath;
    } else if ([normalized hasPrefix:@"/var/jb/"]) {
        normalized = [normalized substringFromIndex:7];
        wasRootless = YES;
    }

    // 1. Dữ liệu Preferences hardcode (/var/mobile/Library/Preferences/...) -> SharedPrefs
    if ([normalized hasPrefix:@"/var/mobile/Library/Preferences/"]) {
        NSString *rel = [normalized substringFromIndex:@"/var/mobile/Library/Preferences/".length];
        return [gSharedPrefsPath stringByAppendingPathComponent:rel];
    }
    if ([normalized isEqualToString:@"/var/mobile/Library/Preferences"]) {
        return gSharedPrefsPath;
    }

    // 2. Dữ liệu runtime (/var/mobile/Library/Application Support/...) -> Container riêng của Guest App
    if ([normalized hasPrefix:@"/var/mobile/Library/Application Support/"]) {
        if (gGuestAppHomePath) {
            NSString *rel = [normalized substringFromIndex:@"/var/mobile/Library/Application Support/".length];
            return [[gGuestAppHomePath stringByAppendingPathComponent:@"Library/Application Support"] stringByAppendingPathComponent:rel];
        }
    }

    // 3. Tài nguyên tĩnh & PreferenceLoader / PreferenceBundles -> RootFS ảo dùng chung
    NSArray<NSString *> *virtualPrefixes = @[
        @"/Library/Application Support",
        @"/Library/PreferenceLoader",
        @"/Library/PreferenceBundles",
        @"/Library/Themes",
        @"/Library/MobileSubstrate"
    ];

    for (NSString *prefix in virtualPrefixes) {
        if ([normalized isEqualToString:prefix] || [normalized hasPrefix:[prefix stringByAppendingString:@"/"]]) {
            return [gRootFSPath stringByAppendingString:normalized];
        }
    }

    if (gUsrLibFallbackEnabled && [normalized hasPrefix:@"/usr/lib/"]) {
        NSString *fileName = normalized.lastPathComponent;
        NSArray<NSString *> *candidates = @[
            [gRootFSPath stringByAppendingString:normalized],
            gGlobalTweaksPath ? [gGlobalTweaksPath stringByAppendingPathComponent:fileName] : @"",
            gGuestTweakFolderPath ? [gGuestTweakFolderPath stringByAppendingPathComponent:fileName] : @"",
            [gTweaksRootPath stringByAppendingPathComponent:fileName]
        ];
        for (NSString *candidate in candidates) {
            if (candidate.length > 0 && access(candidate.UTF8String, F_OK) == 0) {
                LCJBLog(@"usr/lib -> %@", candidate);
                return candidate;
            }
        }
    }

    if (wasRootless) {
        NSString *candidate = [gRootFSPath stringByAppendingString:normalized];
        if (access(candidate.UTF8String, F_OK) == 0) {
            LCJBLog(@"rootless -> %@", candidate);
            return candidate;
        }
    }

    return path;
}

static NSURL *LCResolveVirtualURL(NSURL *url) {
    if (url && url.isFileURL) {
        NSString *resolved = LCResolveVirtualPath(url.path);
        if (resolved && ![resolved isEqualToString:url.path]) {
            return [NSURL fileURLWithPath:resolved];
        }
    }
    return url;
}

static const char *LCResolveVirtualCPath(const char *path, char *buffer, size_t bufsize) {
    if (!path || path[0] != '/') return path;
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) return path;
        NSString *resolved = LCResolveVirtualPath(nsPath);
        if (resolved == nsPath || [resolved isEqualToString:nsPath]) {
            return path;
        }
        if (resolved.length < bufsize) {
            strlcpy(buffer, resolved.UTF8String, bufsize);
            return buffer;
        }
    }
    return path;
}

#pragma mark - C / POSIX Rebinding (JITLess-safe via fishhook)

static int (*orig_open)(const char *path, int oflag, ...);
static FILE *(*orig_fopen)(const char *filename, const char *mode);
static int (*orig_stat)(const char *path, struct stat *buf);
static int (*orig_lstat)(const char *path, struct stat *buf);
static int (*orig_access)(const char *path, int mode);
static DIR *(*orig_opendir)(const char *filename);
static void *(*orig_dlopen)(const char *path, int mode);

static int hook_open(const char *path, int oflag, ...) {
    char buf[PATH_MAX];
    const char *resolved = LCResolveVirtualCPath(path, buf, sizeof(buf));
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode_t mode = (mode_t)va_arg(ap, int);
        va_end(ap);
        return orig_open(resolved, oflag, mode);
    }
    return orig_open(resolved, oflag);
}

static FILE *hook_fopen(const char *filename, const char *mode) {
    char buf[PATH_MAX];
    return orig_fopen(LCResolveVirtualCPath(filename, buf, sizeof(buf)), mode);
}

static int hook_stat(const char *path, struct stat *buf) {
    char tmp[PATH_MAX];
    return orig_stat(LCResolveVirtualCPath(path, tmp, sizeof(tmp)), buf);
}

static int hook_lstat(const char *path, struct stat *buf) {
    char tmp[PATH_MAX];
    return orig_lstat(LCResolveVirtualCPath(path, tmp, sizeof(tmp)), buf);
}

static int hook_access(const char *path, int mode) {
    char tmp[PATH_MAX];
    return orig_access(LCResolveVirtualCPath(path, tmp, sizeof(tmp)), mode);
}

static DIR *hook_opendir(const char *filename) {
    char tmp[PATH_MAX];
    return orig_opendir(LCResolveVirtualCPath(filename, tmp, sizeof(tmp)));
}

static void *hook_dlopen(const char *path, int mode) {
    char tmp[PATH_MAX];
    const char *resolved = LCResolveVirtualCPath(path, tmp, sizeof(tmp));
    void *handle = orig_dlopen(resolved, mode);
    if (!handle && gDebugLogEnabled && resolved) {
        const char *err = dlerror();
        LCJBLog(@"dlopen FAIL (%s): %s", resolved, err ?: "unknown");
    }
    return handle;
}

#pragma mark - Swizzle Helpers

static void LCSwizzleInstanceMethod(Class cls, SEL origSel, SEL swizzledSel) {
    if (!cls) return;
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizzledSel);
    if (!origMethod || !swizMethod) return;

    if (class_addMethod(cls, origSel, method_getImplementation(swizMethod), method_getTypeEncoding(swizMethod))) {
        class_replaceMethod(cls, swizzledSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizMethod);
    }
}

static void LCSwizzleClassMethod(Class cls, SEL origSel, SEL swizzledSel) {
    if (!cls) return;
    Class metaCls = object_getClass((id)cls);
    LCSwizzleInstanceMethod(metaCls, origSel, swizzledSel);
}

#pragma mark - CFPrefsPlistSource (NSUserDefaults / CFPreferences Redirect)

static BOOL LCIsAppleDomain(NSString *domain) {
    return [domain hasPrefix:@"com.apple."] ||
           [domain hasPrefix:@"group.com.apple."] ||
           [domain hasPrefix:@"systemgroup.com.apple."];
}

@implementation NSObject (LCJBPrefsHook)

- (id)lcjb_initWithDomain:(CFStringRef)domain
                       user:(CFStringRef)user
                     byHost:(bool)host
              containerPath:(CFStringRef)containerPath
      containingPreferences:(id)arg5 {
    NSString *nsDomain = (__bridge NSString *)domain;
    if (nsDomain && !LCIsAppleDomain(nsDomain)) {
        // Nếu domain khác app đang chạy (tức là domain của tweak), gọi thẳng IMP gốc của Apple với gSharedContainerPath
        if (!gGuestAppBundleId || ![nsDomain isEqualToString:gGuestAppBundleId]) {
            if (user == kCFPreferencesAnyUser) {
                user = kCFPreferencesCurrentUser;
            }
            if (gAppleCFPrefsInitIMP) {
                return gAppleCFPrefsInitIMP(self, gCFPrefsOrigSel, domain, user, host, (__bridge CFStringRef)gSharedContainerPath, arg5);
            }
            return [self lcjb_initWithDomain:domain
                                        user:user
                                      byHost:host
                               containerPath:(__bridge CFStringRef)gSharedContainerPath
                       containingPreferences:arg5];
        }
    }
    return [self lcjb_initWithDomain:domain
                                user:user
                              byHost:host
                       containerPath:containerPath
               containingPreferences:arg5];
}

@end

#pragma mark - Foundation / UIKit Hooks

@implementation NSBundle (LCJBShim)

+ (instancetype)lcjb_bundleWithPath:(NSString *)path {
    return [self lcjb_bundleWithPath:LCResolveVirtualPath(path)];
}

+ (instancetype)lcjb_bundleWithURL:(NSURL *)url {
    return [self lcjb_bundleWithURL:LCResolveVirtualURL(url)];
}

- (instancetype)lcjb_initWithPath:(NSString *)path {
    return [self lcjb_initWithPath:LCResolveVirtualPath(path)];
}

- (instancetype)lcjb_initWithURL:(NSURL *)url {
    return [self lcjb_initWithURL:LCResolveVirtualURL(url)];
}

- (BOOL)lcjb_loadAndReturnError:(NSError **)error {
    NSString *bPath = self.bundlePath ?: @"";
    BOOL isTracked = (gRootFSPath && [bPath hasPrefix:gRootFSPath]) ||
                     (gTweaksRootPath && [bPath hasPrefix:gTweaksRootPath]) ||
                     [bPath hasPrefix:@"/Library/PreferenceBundles"];
    NSError *localError = nil;
    BOOL ok = [self lcjb_loadAndReturnError:&localError];
    if (!ok && isTracked) {
        NSString *execPath = self.executablePath ?: @"(nil)";
        NSString *dlErr = @"";
        if (self.executablePath && access(self.executablePath.UTF8String, F_OK) == 0) {
            void *(*dlopenFn)(const char *, int) = orig_dlopen ?: dlopen;
            void *h = dlopenFn(self.executablePath.UTF8String, RTLD_LAZY);
            if (!h) {
                const char *errC = dlerror();
                dlErr = errC ? [NSString stringWithUTF8String:errC] : @"unknown";
            } else {
                dlErr = @"(dlopen succeeded directly!)";
            }
        }
        LCJBErrorLog(@"Bundle load FAILED: %@ | exec=%@ | NSError=%@ (%@:%ld) | dlerror=%@",
                     bPath, execPath,
                     localError.localizedDescription ?: @"(nil)",
                     localError.domain ?: @"(nil)",
                     (long)localError.code,
                     dlErr);
    }
    if (error) {
        *error = localError;
    }
    return ok;
}

@end

@implementation NSFileManager (LCJBShim)

- (BOOL)lcjb_fileExistsAtPath:(NSString *)path {
    return [self lcjb_fileExistsAtPath:LCResolveVirtualPath(path)];
}

- (BOOL)lcjb_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory {
    return [self lcjb_fileExistsAtPath:LCResolveVirtualPath(path) isDirectory:isDirectory];
}

- (NSArray<NSString *> *)lcjb_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    return [self lcjb_contentsOfDirectoryAtPath:LCResolveVirtualPath(path) error:error];
}

- (NSArray<NSString *> *)lcjb_subpathsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    return [self lcjb_subpathsOfDirectoryAtPath:LCResolveVirtualPath(path) error:error];
}

- (NSDictionary<NSFileAttributeKey, id> *)lcjb_attributesOfItemAtPath:(NSString *)path error:(NSError **)error {
    return [self lcjb_attributesOfItemAtPath:LCResolveVirtualPath(path) error:error];
}

@end

@implementation NSDictionary (LCJBShim)

+ (id)lcjb_dictionaryWithContentsOfFile:(NSString *)path {
    return [self lcjb_dictionaryWithContentsOfFile:LCResolveVirtualPath(path)];
}

+ (id)lcjb_dictionaryWithContentsOfURL:(NSURL *)url error:(NSError **)error {
    return [self lcjb_dictionaryWithContentsOfURL:LCResolveVirtualURL(url) error:error];
}

- (id)lcjb_initWithContentsOfFile:(NSString *)path {
    return [self lcjb_initWithContentsOfFile:LCResolveVirtualPath(path)];
}

@end

@implementation NSData (LCJBShim)

+ (instancetype)lcjb_dataWithContentsOfFile:(NSString *)path {
    return [self lcjb_dataWithContentsOfFile:LCResolveVirtualPath(path)];
}

+ (instancetype)lcjb_dataWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    return [self lcjb_dataWithContentsOfFile:LCResolveVirtualPath(path) options:readOptionsMask error:errorPtr];
}

+ (instancetype)lcjb_dataWithContentsOfURL:(NSURL *)url options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    return [self lcjb_dataWithContentsOfURL:LCResolveVirtualURL(url) options:readOptionsMask error:errorPtr];
}

- (instancetype)lcjb_initWithContentsOfFile:(NSString *)path {
    return [self lcjb_initWithContentsOfFile:LCResolveVirtualPath(path)];
}

- (instancetype)lcjb_initWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    return [self lcjb_initWithContentsOfFile:LCResolveVirtualPath(path) options:readOptionsMask error:errorPtr];
}

@end

@implementation UIImage (LCJBShim)

+ (UIImage *)lcjb_imageWithContentsOfFile:(NSString *)path {
    return [self lcjb_imageWithContentsOfFile:LCResolveVirtualPath(path)];
}

@end

#pragma mark - Legacy UIApplication Compatibility (iOS 13+ / Scene-based)

@implementation UIApplication (LCJBShimLegacy)

- (id)lcjb_legacyStatusBar {
    return nil;
}

- (id)lcjb_legacyStatusBarWindow {
    return nil;
}

@end

#pragma mark - TweakSettings Utility & iOS 18+ SplitView Fix

@implementation NSObject (LCTweakSettingsHook)

- (void)lcjb_handleActionForType:(NSString *)actionType {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *keyWindow = nil;
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in scene.windows) {
                    if (w.isKeyWindow) { keyWindow = w; break; }
                }
            }
            if (keyWindow) break;
        }
        UIViewController *topVC = keyWindow.rootViewController;
        while (topVC.presentedViewController) topVC = topVC.presentedViewController;

        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"LiveContainer"
                             message:[NSString stringWithFormat:@"Hành động '%@' không khả dụng trong sandbox. Vui lòng đóng và mở lại app đích trong LiveContainer để áp dụng cài đặt.", actionType]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [topVC presentViewController:alert animated:YES completion:nil];
    });
}

- (BOOL)lcjb_splitViewController:(UISplitViewController *)splitViewController
 collapseSecondaryViewController:(UIViewController *)secondaryViewController
       ontoPrimaryViewController:(UIViewController *)primaryViewController {
    BOOL origResult = [self lcjb_splitViewController:splitViewController
                     collapseSecondaryViewController:secondaryViewController
                           ontoPrimaryViewController:primaryViewController];
    if ([secondaryViewController isKindOfClass:UINavigationController.class]) {
        UINavigationController *secNav = (UINavigationController *)secondaryViewController;
        id blankVC = nil;
        @try {
            blankVC = [self valueForKey:@"_blankListController"];
        } @catch (NSException *ignored) {}
        if (secNav.viewControllers.count == 0 ||
            (secNav.viewControllers.count == 1 && blankVC && secNav.viewControllers.firstObject == blankVC)) {
            return YES;
        }
    }
    return origResult;
}

- (void)lcjb_setViewControllers:(NSArray<UIViewController *> *)viewControllers animated:(BOOL)animated {
    if (viewControllers.count == 0) {
        return;
    }
    [self lcjb_setViewControllers:viewControllers animated:animated];
}

@end

#pragma mark - Preference Bundle Load Diagnostics

@protocol LCJB_TSListControllerProtocol <NSObject>
@optional
- (id)specifierAtIndexPath:(NSIndexPath *)indexPath;
@end

@protocol LCJB_PSSpecifierDiagProtocol <NSObject>
@optional
- (id)propertyForKey:(NSString *)key;
- (NSString *)name;
- (Class)detailControllerClass;
@end

@interface LCJBErrorViewController : UIViewController
@property (nonatomic, copy) NSString *diagnosticTitle;
@property (nonatomic, copy) NSString *diagnosticText;
@end

@implementation LCJBErrorViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.diagnosticTitle ?: @"Bundle Load Error";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Copy"
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(lcjb_copyDiagnostic)];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.editable = NO;
    tv.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    tv.textColor = [UIColor labelColor];
    tv.backgroundColor = [UIColor secondarySystemBackgroundColor];
    tv.layer.cornerRadius = 10.0;
    tv.textContainerInset = UIEdgeInsetsMake(12.0, 10.0, 12.0, 10.0);
    tv.text = self.diagnosticText ?: @"No diagnostic details available.";
    [self.view addSubview:tv];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:g.topAnchor constant:12.0],
        [tv.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12.0],
        [tv.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12.0],
        [tv.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12.0]
    ]];
}

- (void)lcjb_copyDiagnostic {
    [UIPasteboard generalPasteboard].string = self.diagnosticText ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Copied"
                                                                   message:@"Diagnostic log copied to clipboard."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

static NSString *LCJBCheckPreferenceBundle(id specifier) {
    if (!specifier || ![specifier respondsToSelector:@selector(propertyForKey:)]) return nil;
    id<LCJB_PSSpecifierDiagProtocol> spec = (id<LCJB_PSSpecifierDiagProtocol>)specifier;
    NSString *lazyPath = [spec propertyForKey:@"lazy-bundle"];
    if (![lazyPath isKindOfClass:NSString.class] || lazyPath.length == 0) {
        return nil;
    }

    NSString *resolvedPath = LCResolveVirtualPath(lazyPath);
    NSMutableArray<NSString *> *issues = [NSMutableArray array];
    NSMutableString *report = [NSMutableString string];

    NSString *name = ([spec respondsToSelector:@selector(name)] ? [spec name] : nil) ?: @"(unnamed)";
    NSString *detailName = [spec propertyForKey:@"detail"];
    NSBundle *bundle = [NSBundle bundleWithPath:resolvedPath];
    NSDictionary *info = bundle.infoDictionary;
    NSString *execName = info[@"CFBundleExecutable"];
    NSString *principalName = info[@"NSPrincipalClass"];
    NSString *execPath = bundle.executablePath;
    NSString *rootPlistPath = [resolvedPath stringByAppendingPathComponent:@"Root.plist"];
    BOOL rootPlistExists = [NSFileManager.defaultManager fileExistsAtPath:rootPlistPath];
    NSDictionary *rootPlist = rootPlistExists ? [NSDictionary dictionaryWithContentsOfFile:rootPlistPath] : nil;
    NSUInteger rootItemCount = [rootPlist[@"items"] isKindOfClass:NSArray.class] ? [rootPlist[@"items"] count] : 0;

    Class psListCls = NSClassFromString(@"PSListController");
    Class psViewCls = NSClassFromString(@"PSViewController");

    [report appendFormat:@"Entry: %@\n", name];
    [report appendFormat:@"lazy-bundle: %@\n", lazyPath];
    [report appendFormat:@"Resolved path: %@\n", resolvedPath];
    [report appendFormat:@"Bundle exists: %@\n", [NSFileManager.defaultManager fileExistsAtPath:resolvedPath] ? @"YES" : @"NO"];
    [report appendFormat:@"CFBundleExecutable: %@\n", execName ?: @"(missing)"];
    [report appendFormat:@"Executable path: %@\n", execPath ?: @"(missing)"];
    [report appendFormat:@"Executable exists: %@\n", (execPath && access(execPath.UTF8String, F_OK) == 0) ? @"YES" : @"NO"];
    [report appendFormat:@"NSPrincipalClass: %@\n", principalName ?: @"(missing)"];
    [report appendFormat:@"entry.detail: %@\n", detailName ?: @"(missing)"];
    [report appendFormat:@"Root.plist exists: %@ (items=%lu)\n", rootPlistExists ? @"YES" : @"NO", (unsigned long)rootItemCount];
    [report appendFormat:@"PSListController loaded: %@\n", psListCls ? @"YES" : @"NO"];
    [report appendFormat:@"PSViewController loaded: %@\n", psViewCls ? @"YES" : @"NO"];
    [report appendString:@"\n"];

    if (!bundle) {
        [issues addObject:@"NSBundle returned nil for resolved path."];
    } else if (execPath && access(execPath.UTF8String, F_OK) == 0) {
        if (!bundle.isLoaded) {
            NSError *loadErr = nil;
            BOOL loaded = [bundle loadAndReturnError:&loadErr];
            [report appendFormat:@"-[NSBundle loadAndReturnError:]: %@\n", loaded ? @"YES" : @"NO"];
            if (!loaded) {
                [report appendFormat:@"  NSError: %@ (%@:%ld)\n",
                    loadErr.localizedDescription ?: @"(nil)",
                    loadErr.domain ?: @"(nil)",
                    (long)loadErr.code];
                void *(*dlopenFn)(const char *, int) = orig_dlopen ?: dlopen;
                void *h = dlopenFn(execPath.UTF8String, RTLD_LAZY);
                if (!h) {
                    const char *errC = dlerror();
                    NSString *dlErr = errC ? [NSString stringWithUTF8String:errC] : @"unknown";
                    [report appendFormat:@"  dlerror(): %@\n", dlErr];
                    [issues addObject:[NSString stringWithFormat:@"dlopen failed: %@", dlErr]];
                } else {
                    [report appendString:@"  dlopen(): succeeded directly\n"];
                }
            }
        } else {
            [report appendString:@"Bundle already loaded: YES\n"];
        }
    } else {
        [issues addObject:@"Bundle executable file is missing."];
    }

    Class detailCls = nil;
    if ([detailName isKindOfClass:NSString.class] && detailName.length > 0) {
        detailCls = NSClassFromString(detailName);
    }
    if (!detailCls && bundle.isLoaded) {
        detailCls = bundle.principalClass;
    }
    if (!detailCls && [spec respondsToSelector:@selector(detailControllerClass)]) {
        detailCls = [spec detailControllerClass];
    }

    [report appendFormat:@"Resolved detail class: %@\n", detailCls ? NSStringFromClass(detailCls) : @"(nil)"];
    if (detailCls && psViewCls) {
        BOOL isSub = [detailCls isSubclassOfClass:psViewCls];
        [report appendFormat:@"Is PSViewController subclass: %@\n", isSub ? @"YES" : @"NO"];
        if (!isSub) {
            [issues addObject:[NSString stringWithFormat:@"%@ is not a subclass of PSViewController.", NSStringFromClass(detailCls)]];
        }
    } else if (!detailCls) {
        [issues addObject:@"Could not resolve detail / NSPrincipalClass after loading bundle."];
    }

    if (issues.count == 0) {
        return nil;
    }

    [report appendString:@"\nSummary:\n"];
    for (NSString *issue in issues) {
        [report appendFormat:@"- %@\n", issue];
    }
    return report;
}

@implementation NSObject (LCJBTSRootListHook)

- (void)lcjb_ts_tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
        id spec = [(id<LCJB_TSListControllerProtocol>)self specifierAtIndexPath:indexPath];
        NSString *diag = LCJBCheckPreferenceBundle(spec);
        if (diag) {
            LCJBErrorLog(@"Preference bundle diagnostic:\n%@", diag);
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            LCJBErrorViewController *errVC = [[LCJBErrorViewController alloc] init];
            NSString *name = ([spec respondsToSelector:@selector(name)] ? [(id<LCJB_PSSpecifierDiagProtocol>)spec name] : nil) ?: @"Bundle";
            errVC.diagnosticTitle = [NSString stringWithFormat:@"%@ (Error)", name];
            errVC.diagnosticText = diag;
            UIViewController *vcSelf = (UIViewController *)self;
            if (vcSelf.navigationController) {
                [vcSelf.navigationController pushViewController:errVC animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:errVC];
                [vcSelf presentViewController:nav animated:YES completion:nil];
            }
            return;
        }
    }
    [self lcjb_ts_tableView:tableView didSelectRowAtIndexPath:indexPath];
}

@end

#pragma mark - Dynamic LCJBShimPrefsController (TweakSettings UI)

@protocol LCJB_PSSpecifierProtocol <NSObject>
- (void)setProperty:(id)property forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
- (void)setButtonAction:(SEL)action;
@end

@interface NSObject (LCJBPreferencesPrivate)
+ (id<LCJB_PSSpecifierProtocol>)preferenceSpecifierNamed:(NSString *)title target:(id)target set:(SEL)set get:(SEL)get detail:(Class)detail cell:(NSInteger)cell edit:(Class)edit;
+ (id<LCJB_PSSpecifierProtocol>)groupSpecifierWithName:(NSString *)name;
@end

static id lcjb_prefs_specifiers(id self, SEL _cmd) {
    NSArray *existing = [self valueForKey:@"_specifiers"];
    if (existing) return existing;

    Class PSSpecifierCls = NSClassFromString(@"PSSpecifier");
    if (!PSSpecifierCls) return @[];

    NSMutableArray *specs = [NSMutableArray array];

    id<LCJB_PSSpecifierProtocol> grp1 = [PSSpecifierCls groupSpecifierWithName:@"LCJBShim"];
    [grp1 setProperty:@"Changes take effect after relaunching the target app in LiveContainer." forKey:@"footerText"];
    [specs addObject:grp1];

    NSArray *items = @[
        @{@"label": @"Enabled", @"key": @"enabled", @"default": @YES},
        @{@"label": @"Virtual RootFS (/var/jb, /Library)", @"key": @"virtualRootFS", @"default": @YES},
        @{@"label": @"Shared Preferences (SharedContainer)", @"key": @"sharedPrefs", @"default": @YES},
        @{@"label": @"Runtime /usr/lib Fallback", @"key": @"usrLibFallback", @"default": @YES},
        @{@"label": @"Debug Log (Tweaks/lcjbshim.log)", @"key": @"debugLog", @"default": @NO},
    ];

    for (NSDictionary *item in items) {
        id<LCJB_PSSpecifierProtocol> spec = [PSSpecifierCls preferenceSpecifierNamed:item[@"label"]
                                                    target:self
                                                       set:@selector(lcjb_setPreferenceValue:specifier:)
                                                       get:@selector(lcjb_readPreferenceValue:)
                                                    detail:Nil
                                                      cell:6 /* PSSwitchCell */
                                                      edit:Nil];
        [spec setProperty:item[@"key"] forKey:@"key"];
        [spec setProperty:item[@"default"] forKey:@"default"];
        [specs addObject:spec];
    }

    id<LCJB_PSSpecifierProtocol> grp2 = [PSSpecifierCls groupSpecifierWithName:@"Diagnostics"];
    [specs addObject:grp2];

    id<LCJB_PSSpecifierProtocol> clearBtn = [PSSpecifierCls preferenceSpecifierNamed:@"Clear Debug Log"
                                                    target:self
                                                       set:NULL
                                                       get:NULL
                                                    detail:Nil
                                                      cell:13 /* PSButtonCell */
                                                      edit:Nil];
    if ([clearBtn respondsToSelector:@selector(setButtonAction:)]) {
        [clearBtn setButtonAction:@selector(lcjb_clearDebugLog:)];
    }
    [specs addObject:clearBtn];

    [self setValue:[specs copy] forKey:@"_specifiers"];
    return [self valueForKey:@"_specifiers"];
}

static id lcjb_prefs_readValue(id self, SEL _cmd, id<LCJB_PSSpecifierProtocol> specifier) {
    NSString *key = [specifier propertyForKey:@"key"];
    NSDictionary *dict = gShimPrefsFilePath ? [NSDictionary dictionaryWithContentsOfFile:gShimPrefsFilePath] : nil;
    if (key && dict[key] != nil) {
        return dict[key];
    }
    return [specifier propertyForKey:@"default"];
}

static void lcjb_prefs_setValue(id self, SEL _cmd, id value, id<LCJB_PSSpecifierProtocol> specifier) {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key || !gShimPrefsFilePath) return;
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:gShimPrefsFilePath] ?: [NSMutableDictionary dictionary];
    if (value) {
        dict[key] = value;
    } else {
        [dict removeObjectForKey:key];
    }
    [dict writeToFile:gShimPrefsFilePath atomically:YES];
    LCJBLoadPrefs();
}

static void lcjb_prefs_clearLog(id self, SEL _cmd, id specifier) {
    if (gShimLogFilePath) {
        [NSFileManager.defaultManager removeItemAtPath:gShimLogFilePath error:nil];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LCJBShim"
                                                                   message:@"Debug log cleared."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [(UIViewController *)self presentViewController:alert animated:YES completion:nil];
}

static void LCJBRegisterPrefsController(void) {
    Class psList = NSClassFromString(@"PSListController");
    if (!psList || NSClassFromString(@"LCJBShimPrefsController")) return;

    Class cls = objc_allocateClassPair(psList, "LCJBShimPrefsController", 0);
    if (!cls) return;

    class_addMethod(cls, @selector(specifiers), (IMP)lcjb_prefs_specifiers, "@@:");
    class_addMethod(cls, @selector(lcjb_readPreferenceValue:), (IMP)lcjb_prefs_readValue, "@@:@");
    class_addMethod(cls, @selector(lcjb_setPreferenceValue:specifier:), (IMP)lcjb_prefs_setValue, "v@:@@");
    class_addMethod(cls, @selector(lcjb_clearDebugLog:), (IMP)lcjb_prefs_clearLog, "v@:@");
    objc_registerClassPair(cls);
}

#pragma mark - Constructor

__attribute__((constructor))
static void LCJBShimInit(void) {
    @autoreleasepool {
        const char *homeC = getenv("HOME");
        if (homeC) {
            gGuestAppHomePath = [NSString stringWithUTF8String:homeC];
        }

        if ([NSUserDefaults respondsToSelector:@selector(lcGuestAppId)]) {
            gGuestAppBundleId = [NSUserDefaults lcGuestAppId];
        }
        if (!gGuestAppBundleId) {
            gGuestAppBundleId = NSBundle.mainBundle.bundleIdentifier;
        }

        const char *lcHomeC = getenv("LC_HOME_PATH");
        NSString *privateTweaks = lcHomeC ? [[NSString stringWithUTF8String:lcHomeC] stringByAppendingPathComponent:@"Documents/Tweaks"] : nil;
        NSString *sharedTweaks = nil;
        if ([NSUserDefaults respondsToSelector:@selector(lcAppGroupPath)]) {
            NSString *groupPath = [NSUserDefaults lcAppGroupPath];
            if (groupPath.length > 0) {
                sharedTweaks = [groupPath stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
            }
        }

        NSFileManager *fm = NSFileManager.defaultManager;
        if ([NSUserDefaults respondsToSelector:@selector(isSharedApp)] && [NSUserDefaults isSharedApp] && sharedTweaks) {
            gTweaksRootPath = sharedTweaks;
        } else if (sharedTweaks && [fm fileExistsAtPath:[sharedTweaks stringByAppendingPathComponent:@"RootFS"]]) {
            gTweaksRootPath = sharedTweaks;
        } else {
            gTweaksRootPath = privateTweaks ?: sharedTweaks;
        }

        if (!gTweaksRootPath) return;

        // LiveContainer (post-add-on update) stores global tweaks under Tweaks/global
        // and selected per-app tweak folders under Tweaks/<LCTweakFolder>.
        gGlobalTweaksPath = [gTweaksRootPath stringByAppendingPathComponent:@"global"];
        if ([NSUserDefaults respondsToSelector:@selector(guestAppInfo)]) {
            NSDictionary *info = [NSUserDefaults guestAppInfo];
            NSString *folderName = [info isKindOfClass:NSDictionary.class] ? info[@"LCTweakFolder"] : nil;
            if ([folderName isKindOfClass:NSString.class] && folderName.length > 0) {
                gGuestTweakFolderPath = [gTweaksRootPath stringByAppendingPathComponent:folderName];
            }
        }

        gRootFSPath = [gTweaksRootPath stringByAppendingPathComponent:@"RootFS"];
        gSharedContainerPath = [gTweaksRootPath stringByAppendingPathComponent:@"SharedContainer"];
        gSharedPrefsPath = [gSharedContainerPath stringByAppendingPathComponent:@"Library/Preferences"];
        gShimPrefsFilePath = [gSharedPrefsPath stringByAppendingPathComponent:@"com.lcjbshim.prefs.plist"];
        gShimLogFilePath = [gTweaksRootPath stringByAppendingPathComponent:@"lcjbshim.log"];

        NSArray<NSString *> *dirs = @[
            [gRootFSPath stringByAppendingPathComponent:@"Library/Application Support"],
            [gRootFSPath stringByAppendingPathComponent:@"Library/PreferenceLoader/Preferences"],
            [gRootFSPath stringByAppendingPathComponent:@"Library/PreferenceBundles"],
            gSharedPrefsPath
        ];
        for (NSString *dir in dirs) {
            if (![fm fileExistsAtPath:dir]) {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            }
        }

        LCJBLoadPrefs();
        LCJBRegisterPrefsController();
        if (!gShimEnabled) {
            NSLog(@"[LCJBShim] Disabled via com.lcjbshim.prefs.plist");
            return;
        }

        // 1. Hook CFPrefsPlistSource & giữ lại IMP gốc của Apple từ hook_initWithDomain của LiveContainer
        Class cfPrefsClass = gSharedPrefsEnabled ? NSClassFromString(@"CFPrefsPlistSource") : Nil;
        if (cfPrefsClass) {
            gCFPrefsOrigSel = NSSelectorFromString(@"initWithDomain:user:byHost:containerPath:containingPreferences:");
            SEL lcHookSel = NSSelectorFromString(@"hook_initWithDomain:user:byHost:containerPath:containingPreferences:");
            Method lcHookMethod = class_getInstanceMethod(cfPrefsClass, lcHookSel);
            if (lcHookMethod) {
                gAppleCFPrefsInitIMP = (CFPrefsInitIMP)method_getImplementation(lcHookMethod);
            }

            SEL swizInit = @selector(lcjb_initWithDomain:user:byHost:containerPath:containingPreferences:);
            Method m = class_getInstanceMethod(NSObject.class, swizInit);
            class_addMethod(cfPrefsClass, swizInit, method_getImplementation(m), method_getTypeEncoding(m));
            LCSwizzleInstanceMethod(cfPrefsClass, gCFPrefsOrigSel, swizInit);
        }

        // 2. Hook Foundation & UIKit
        LCSwizzleClassMethod(NSBundle.class, @selector(bundleWithPath:), @selector(lcjb_bundleWithPath:));
        LCSwizzleClassMethod(NSBundle.class, @selector(bundleWithURL:), @selector(lcjb_bundleWithURL:));
        LCSwizzleInstanceMethod(NSBundle.class, @selector(initWithPath:), @selector(lcjb_initWithPath:));
        LCSwizzleInstanceMethod(NSBundle.class, @selector(initWithURL:), @selector(lcjb_initWithURL:));
        LCSwizzleInstanceMethod(NSBundle.class, @selector(loadAndReturnError:), @selector(lcjb_loadAndReturnError:));

        LCSwizzleInstanceMethod(NSFileManager.class, @selector(fileExistsAtPath:), @selector(lcjb_fileExistsAtPath:));
        LCSwizzleInstanceMethod(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:), @selector(lcjb_fileExistsAtPath:isDirectory:));
        LCSwizzleInstanceMethod(NSFileManager.class, @selector(contentsOfDirectoryAtPath:error:), @selector(lcjb_contentsOfDirectoryAtPath:error:));
        LCSwizzleInstanceMethod(NSFileManager.class, @selector(subpathsOfDirectoryAtPath:error:), @selector(lcjb_subpathsOfDirectoryAtPath:error:));
        LCSwizzleInstanceMethod(NSFileManager.class, @selector(attributesOfItemAtPath:error:), @selector(lcjb_attributesOfItemAtPath:error:));

        LCSwizzleClassMethod(NSDictionary.class, @selector(dictionaryWithContentsOfFile:), @selector(lcjb_dictionaryWithContentsOfFile:));
        LCSwizzleClassMethod(NSDictionary.class, @selector(dictionaryWithContentsOfURL:error:), @selector(lcjb_dictionaryWithContentsOfURL:error:));
        LCSwizzleInstanceMethod(NSDictionary.class, @selector(initWithContentsOfFile:), @selector(lcjb_initWithContentsOfFile:));

        LCSwizzleClassMethod(NSData.class, @selector(dataWithContentsOfFile:), @selector(lcjb_dataWithContentsOfFile:));
        LCSwizzleClassMethod(NSData.class, @selector(dataWithContentsOfFile:options:error:), @selector(lcjb_dataWithContentsOfFile:options:error:));
        LCSwizzleClassMethod(NSData.class, @selector(dataWithContentsOfURL:options:error:), @selector(lcjb_dataWithContentsOfURL:options:error:));
        LCSwizzleInstanceMethod(NSData.class, @selector(initWithContentsOfFile:), @selector(lcjb_initWithContentsOfFile:));
        LCSwizzleInstanceMethod(NSData.class, @selector(initWithContentsOfFile:options:error:), @selector(lcjb_initWithContentsOfFile:options:error:));

        LCSwizzleClassMethod(UIImage.class, @selector(imageWithContentsOfFile:), @selector(lcjb_imageWithContentsOfFile:));
        LCSwizzleInstanceMethod(UIApplication.class, NSSelectorFromString(@"statusBar"), @selector(lcjb_legacyStatusBar));
        LCSwizzleInstanceMethod(UIApplication.class, NSSelectorFromString(@"statusBarWindow"), @selector(lcjb_legacyStatusBarWindow));

        // 3. Hooks riêng cho TweakSettings
        Class tsDelegate = NSClassFromString(@"TSAppDelegate");
        if (tsDelegate) {
            SEL origAction = NSSelectorFromString(@"handleActionForType:");
            SEL swizAction = @selector(lcjb_handleActionForType:);
            Method m = class_getInstanceMethod(NSObject.class, swizAction);
            class_addMethod(tsDelegate, swizAction, method_getImplementation(m), method_getTypeEncoding(m));
            LCSwizzleInstanceMethod(tsDelegate, origAction, swizAction);
        }

        Class tsNavMgr = NSClassFromString(@"TSRootNavigationManager");
        if (tsNavMgr) {
            SEL origCollapse = @selector(splitViewController:collapseSecondaryViewController:ontoPrimaryViewController:);
            SEL swizCollapse = @selector(lcjb_splitViewController:collapseSecondaryViewController:ontoPrimaryViewController:);
            Method m = class_getInstanceMethod(NSObject.class, swizCollapse);
            class_addMethod(tsNavMgr, swizCollapse, method_getImplementation(m), method_getTypeEncoding(m));
            LCSwizzleInstanceMethod(tsNavMgr, origCollapse, swizCollapse);
        }

        Class tsRootList = NSClassFromString(@"TSRootListController");
        if (tsRootList) {
            SEL origSelect = @selector(tableView:didSelectRowAtIndexPath:);
            SEL swizSelect = @selector(lcjb_ts_tableView:didSelectRowAtIndexPath:);
            Method m = class_getInstanceMethod(NSObject.class, swizSelect);
            class_addMethod(tsRootList, swizSelect, method_getImplementation(m), method_getTypeEncoding(m));
            LCSwizzleInstanceMethod(tsRootList, origSelect, swizSelect);
        }

        Class tsPrefsRoot = NSClassFromString(@"TSPrefsRootController");
        if (tsPrefsRoot) {
            SEL origSetVC = @selector(setViewControllers:animated:);
            SEL swizSetVC = @selector(lcjb_setViewControllers:animated:);
            Method m = class_getInstanceMethod(NSObject.class, swizSetVC);
            class_addMethod(tsPrefsRoot, swizSetVC, method_getImplementation(m), method_getTypeEncoding(m));
            LCSwizzleInstanceMethod(tsPrefsRoot, origSetVC, swizSetVC);
        }

        // 4. Rebind C/POSIX symbols qua fishhook
        struct rebinding rebindings[] = {
            {"open", (void *)hook_open, (void **)&orig_open},
            {"fopen", (void *)hook_fopen, (void **)&orig_fopen},
            {"stat", (void *)hook_stat, (void **)&orig_stat},
            {"lstat", (void *)hook_lstat, (void **)&orig_lstat},
            {"access", (void *)hook_access, (void **)&orig_access},
            {"opendir", (void *)hook_opendir, (void **)&orig_opendir},
            {"dlopen", (void *)hook_dlopen, (void **)&orig_dlopen}
        };
        rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        NSLog(@"[LCJBShim] Initialized! RootFS=%@, SharedPrefs=%@", gRootFSPath, gSharedPrefsPath);
    }
}
