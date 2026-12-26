// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#import <AppKit/AppKit.h>
#import <Sparkle/Sparkle.h>

// A previous build checks for an update without showing UI or downloading it.
@interface Probe : NSObject <SPUUpdaterDelegate>
@end

@implementation Probe
- (void)updater:(SPUUpdater *)updater didFindValidUpdate:(SUAppcastItem *)item {
    printf("%s %s\n", item.versionString.UTF8String, item.fileURL.absoluteString.UTF8String);
    exit(0);
}
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)check error:(NSError *)error {
    NSLog(@"Sparkle did not select the update: %@", error);
    exit(1);
}
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        __attribute__((objc_precise_lifetime)) Probe *probe = [Probe new];
        __attribute__((objc_precise_lifetime)) SPUStandardUpdaterController *controller =
            [[SPUStandardUpdaterController alloc] initWithStartingUpdater:NO updaterDelegate:probe userDriverDelegate:nil];
        NSError *error;
        if (![controller.updater startUpdater:&error]) {
            NSLog(@"Could not start Sparkle: %@", error);
            return 1;
        }
        [controller.updater checkForUpdateInformation];
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:25]];
        return 2;
    }
}
