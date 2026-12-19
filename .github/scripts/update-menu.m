#import <Cocoa/Cocoa.h>
#import <Sparkle/Sparkle.h>

static void pass(void) {
    puts("Menu test passed");
    exit(0);
}

// Drive the packaged app's own menu without requiring Accessibility permission on the runner.
__attribute__((constructor)) static void testMenu(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *phase = NSProcessInfo.processInfo.environment[@"MENU_TEST"];
        __block BOOL toggled = NO;
        [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *timer) {
            NSMenu *menu = NSApp.mainMenu.itemArray.firstObject.submenu;
            [menu update];
            if (![menu itemWithTitle:@"Sign Out of GitHub"]) return;

            NSMenuItem *check = [menu itemWithTitle:@"Check for Updates…"];
            NSMenuItem *toggle = [menu itemWithTitle:@"Automatically Update Pull List"];
            if ([phase isEqualToString:@"manual"]) {
                if (check || toggle) {
                    NSLog(@"Unexpected updater controls in manual build");
                    exit(1);
                }
                pass();
            }
            if (!check.enabled || !toggle.enabled || check.hidden || toggle.hidden) return;

            if ([phase isEqualToString:@"disable"]) {
                if (!toggled && toggle.state == NSControlStateValueOn) {
                    toggled = YES;
                    [menu performActionForItemAtIndex:[menu indexOfItem:toggle]];
                } else if (toggled && toggle.state == NSControlStateValueOff) {
                    [NSUserDefaults.standardUserDefaults synchronize];
                    pass();
                }
                return;
            }

            if (toggle.state != NSControlStateValueOff) {
                NSLog(@"Automatic updates did not stay disabled after relaunch");
                exit(1);
            }
            [timer invalidate];
            [NSNotificationCenter.defaultCenter addObserverForName:SUUpdaterDidNotFindUpdateNotification
                object:nil queue:nil usingBlock:^(NSNotification *note) {
                    SPUUpdater *updater = note.object;
                    if (!updater.automaticallyChecksForUpdates && !updater.automaticallyDownloadsUpdates &&
                        [note.userInfo[SPUNoUpdateFoundUserInitiatedKey] boolValue] &&
                        [note.userInfo[SPUNoUpdateFoundReasonKey] isEqual:@(SPUNoUpdateFoundReasonOnLatestVersion)]) {
                        pass();
                    }
                    NSLog(@"Unexpected update result: %@", note.userInfo);
                    exit(1);
                }];
            [menu performActionForItemAtIndex:[menu indexOfItem:check]];
        }];
    });
}
