#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static BOOL gShownOnce = NO;

#pragma mark - Đăng ký động Preference Controller (không cần binary trong .bundle -> chạy tốt trên JITLess)

static id DemoTweakSpecifiersIMP(id self, SEL _cmd) {
    Ivar ivar = class_getInstanceVariable([self class], "_specifiers");
    id existing = ivar ? object_getIvar(self, ivar) : nil;
    if (!existing) {
        SEL loadSel = NSSelectorFromString(@"loadSpecifiersFromPlistName:target:");
        if ([self respondsToSelector:loadSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            existing = [self performSelector:loadSel withObject:@"Root" withObject:self];
#pragma clang diagnostic pop
            if (ivar && existing) {
                object_setIvar(self, ivar, existing);
            }
        }
    }
    return existing;
}

static void RegisterDemoTweakPrefsControllerIfNeeded(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.creaturecoding.tweaksettings"]) {
        return;
    }
    dlopen("/System/Library/PrivateFrameworks/Preferences.framework/Preferences", RTLD_LAZY);
    Class psListCls = NSClassFromString(@"PSListController");
    if (psListCls && !NSClassFromString(@"DemoTweakPrefsController")) {
        Class cls = objc_allocateClassPair(psListCls, "DemoTweakPrefsController", 0);
        if (cls) {
            class_addMethod(cls, NSSelectorFromString(@"specifiers"), (IMP)DemoTweakSpecifiersIMP, "@@:");
            objc_registerClassPair(cls);
        }
    }
}

#pragma mark - Tweak Hook

@implementation UIViewController (LCDemoTweak)

- (void)lcdt_viewDidAppear:(BOOL)animated {
    [self lcdt_viewDidAppear:animated];

    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.creaturecoding.tweaksettings"]) {
        return;
    }

    if (gShownOnce) return;

    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:@"com.demo.lctweak"];
    BOOL enabled = [prefs objectForKey:@"enabled"] ? [prefs boolForKey:@"enabled"] : YES;
    if (!enabled) return;

    NSString *customText = [prefs stringForKey:@"bannerText"];
    if (!customText.length) {
        customText = @"Default Text";
    }

    NSString *appSupportStatus = @"❌ Không đọc được";
    NSData *jsonData = [NSData dataWithContentsOfFile:@"/Library/Application Support/DemoTweak/config.json"];
    if (jsonData) {
        NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
        if (dict[@"author"]) {
            appSupportStatus = [NSString stringWithFormat:@"✅ OK (author: %@)", dict[@"author"]];
        }
    }

    gShownOnce = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *msg = [NSString stringWithFormat:@"Prefs text: %@\nAppSupport: %@", customText, appSupportStatus];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"DemoTweak Active"
                                                                       message:msg
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

@end

__attribute__((constructor))
static void DemoTweakInit(void) {
    RegisterDemoTweakPrefsControllerIfNeeded();

    Method orig = class_getInstanceMethod(UIViewController.class, @selector(viewDidAppear:));
    Method swiz = class_getInstanceMethod(UIViewController.class, @selector(lcdt_viewDidAppear:));
    if (orig && swiz) {
        method_exchangeImplementations(orig, swiz);
    }
}
