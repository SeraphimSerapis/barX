#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// YES when this macOS ships MenuBarClientCore's assessment-mode allow-list (macOS 27 and later).
BOOL BXMenuBarAllowListIsAvailable(void);

/// Restricts the menu bar to Apple's own items plus the apps in `bundleIdentifiers`. On success the
/// completion receives an opaque token. The restriction lasts until the token is invalidated or this
/// process exits, whichever comes first. The completion runs on an arbitrary queue.
void BXMenuBarAllowListActivate(NSArray<NSString *> *bundleIdentifiers,
                                void (^completion)(id _Nullable token, NSError *_Nullable error));

/// Restricts the menu bar to the specified `systemItems` plus the apps in `bundleIdentifiers`.
/// On success the completion receives an opaque token. The restriction lasts until the token is
/// invalidated or this process exits, whichever comes first. The completion runs on an arbitrary queue.
void BXMenuBarAllowListActivateWithSystemItems(
    NSArray<NSNumber *> *systemItems,
    NSArray<NSString *> *bundleIdentifiers,
    void (^completion)(id _Nullable token, NSError *_Nullable error));

void BXMenuBarAllowListInvalidate(id token);

/// YES when the private Accessibility Live Activity setter for Protection Override is resolvable.
/// Returns YES even when the getter is absent so callers can still write and verify via `defaults export`.
BOOL BXProtectionOverrideIsAvailable(void);

/// Reads whether the Live Activity indicator is hidden for `clientID`. Returns NO if unavailable.
BOOL BXProtectionOverrideIsLiveActivityHidden(NSString *clientID);

/// Sets whether the Live Activity indicator is hidden for `clientID`. Returns YES if the setter was invoked.
BOOL BXProtectionOverrideSetLiveActivityHidden(NSString *clientID, BOOL hidden);

/// Posts a Darwin notification by name via `<notify.h>`.
void BXPostDarwinNotification(NSString *name);

NS_ASSUME_NONNULL_END
