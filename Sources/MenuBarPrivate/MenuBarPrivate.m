#import "MenuBarPrivate.h"

#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <notify.h>

#if !__has_feature(objc_arc)
#error "MenuBarPrivate relies on ARC for init and block ownership"
#endif

// macOS 27 draws every status item inside one MenuBarAgent-owned bar, so the old trick of widening a
// separator item no longer pushes other icons off screen. The one mechanism left is the allow-list
// behind assessment (exam) mode in the private MenuBarClientCore framework. It is resolved at runtime
// so a macOS release that renames or removes it reports "unavailable" instead of crashing at launch.
// See docs/decisions.md.
static NSString *const BXFrameworkPath =
    @"/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore";
static NSString *const BXConfigurationClassName = @"MBAssessmentModeConfiguration";
static NSString *const BXAssertionClassName = @"MBAssessmentModeAssertion";

static const char *const BXAccessibilityLibPath = "/usr/lib/libAccessibility.dylib";

typedef Boolean (*BXAXLiveActivityGetter)(CFStringRef clientID);
typedef void (*BXAXLiveActivitySetter)(CFStringRef clientID, Boolean hidden);

static BXAXLiveActivityGetter gLiveActivityGetter = NULL;
static BXAXLiveActivitySetter gLiveActivitySetter = NULL;

// Declared, never implemented: lets ARC apply init-family and block ownership rules to the private
// selectors instead of guessing through a cast objc_msgSend.
@interface NSObject (BXMenuBarClientCore)
- (instancetype)initWithAllowedSystemItems:(NSArray<NSNumber *> *)systemItems
                  allowedBundleIdentifiers:(NSArray<NSString *> *)bundleIdentifiers;
- (void)activateWithConfiguration:(id)configuration
                completionHandler:(void (^)(NSError *_Nullable error))completionHandler;
@end

static NSError *BXError(NSString *reason) {
    return [NSError errorWithDomain:@"BarX.MenuBarAllowList"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey : reason}];
}

// Apple's own items (clock, Wi-Fi, Control Center, Screen Mirroring, ...) are addressed by number
// rather than bundle. Unknown numbers are ignored, so 0..<256 keeps all of them visible on macOS 27.
static NSArray<NSNumber *> *BXSystemItems(void) {
    NSMutableArray<NSNumber *> *items = [NSMutableArray arrayWithCapacity:256];
    for (NSInteger i = 0; i < 256; i++) {
        [items addObject:@(i)];
    }
    return items;
}

static void BXLoadProtectionOverrideSymbols(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      void *handle = dlopen(BXAccessibilityLibPath, RTLD_NOW | RTLD_LOCAL);
      if (!handle) {
          return;
      }
      gLiveActivityGetter =
          (BXAXLiveActivityGetter)dlsym(handle, "_AXAPIUsageLiveActivityHiddenForClient");
      gLiveActivitySetter =
          (BXAXLiveActivitySetter)dlsym(handle, "_AXAPIUsageSetLiveActivityHiddenForClient");
    });
}

BOOL BXMenuBarAllowListIsAvailable(void) {
    static BOOL available = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      if (!dlopen(BXFrameworkPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL)) {
          return;
      }
      Class configuration = NSClassFromString(BXConfigurationClassName);
      Class assertion = NSClassFromString(BXAssertionClassName);
      available =
          configuration && assertion &&
          [configuration instancesRespondToSelector:@selector(initWithAllowedSystemItems:allowedBundleIdentifiers:)] &&
          [assertion instancesRespondToSelector:@selector(activateWithConfiguration:completionHandler:)] &&
          [assertion instancesRespondToSelector:@selector(invalidate)];
    });
    return available;
}

void BXMenuBarAllowListActivate(NSArray<NSString *> *bundleIdentifiers,
                                void (^completion)(id _Nullable token, NSError *_Nullable error)) {
    BXMenuBarAllowListActivateWithSystemItems(BXSystemItems(), bundleIdentifiers, completion);
}

void BXMenuBarAllowListActivateWithSystemItems(
    NSArray<NSNumber *> *systemItems,
    NSArray<NSString *> *bundleIdentifiers,
    void (^completion)(id _Nullable token, NSError *_Nullable error)) {
    if (!BXMenuBarAllowListIsAvailable()) {
        completion(nil, BXError(@"This version of macOS has no menu bar allow-list."));
        return;
    }
    @try {
        // The framework indexes into both lists, so they must be arrays, not sets.
        id configuration = [[NSClassFromString(BXConfigurationClassName) alloc]
            initWithAllowedSystemItems:[systemItems copy]
              allowedBundleIdentifiers:[bundleIdentifiers copy]];
        id assertion = [[NSClassFromString(BXAssertionClassName) alloc] init];
        if (!configuration || !assertion) {
            completion(nil, BXError(@"Could not create the menu bar allow-list."));
            return;
        }
        [assertion activateWithConfiguration:configuration
                           completionHandler:^(NSError *_Nullable error) {
                             completion(error ? nil : assertion, error);
                           }];
    } @catch (NSException *exception) {
        completion(nil, BXError([NSString stringWithFormat:@"%@: %@", exception.name, exception.reason]));
    }
}

void BXMenuBarAllowListInvalidate(id token) {
    @try {
        if ([token respondsToSelector:@selector(invalidate)]) {
            [token invalidate];
        }
    } @catch (NSException *exception) {
        NSLog(@"BarX: invalidating the menu bar allow-list raised %@: %@", exception.name, exception.reason);
    }
}

BOOL BXProtectionOverrideIsAvailable(void) {
    BXLoadProtectionOverrideSymbols();
    return gLiveActivitySetter != NULL;
}

BOOL BXProtectionOverrideIsLiveActivityHidden(NSString *clientID) {
    if (clientID.length == 0) {
        return NO;
    }
    BXLoadProtectionOverrideSymbols();
    if (!gLiveActivityGetter) {
        return NO;
    }
    return gLiveActivityGetter((__bridge CFStringRef)clientID) != 0;
}

BOOL BXProtectionOverrideSetLiveActivityHidden(NSString *clientID, BOOL hidden) {
    if (clientID.length == 0) {
        return NO;
    }
    BXLoadProtectionOverrideSymbols();
    if (!gLiveActivitySetter) {
        return NO;
    }
    gLiveActivitySetter((__bridge CFStringRef)clientID, hidden ? 1 : 0);
    return YES;
}

void BXPostDarwinNotification(NSString *name) {
    if (name.length == 0) {
        return;
    }
    const char *cName = name.UTF8String;
    if (cName) {
        notify_post(cName);
    }
}
