#import <Cocoa/Cocoa.h>
#import <Sparkle/Sparkle.h>

static void pass(void) {
    puts("Menu test passed");
    exit(0);
}

static void captureMenu(NSMenu *menu, NSString *directory) {
    NSString *path = [directory stringByAppendingPathComponent:@"updater-menu.png"];
    NSSize size = menu.size;
    NSTask *capture = [NSTask new];
    capture.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
    capture.arguments = @[@"-x", [NSString stringWithFormat:@"-R80,80,%.0f,%.0f", size.width + 40, size.height + 40], path];
    NSError *error = nil;
    if (![capture launchAndReturnError:&error]) {
        NSLog(@"Could not capture menu: %@", error);
        exit(1);
    }
    [capture waitUntilExit];
    if (capture.terminationStatus != 0) exit(1);
}

// Drive the packaged app's own menu without requiring Accessibility permission on the runner.
__attribute__((constructor)) static void testMenu(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *phase = NSProcessInfo.processInfo.environment[@"MENU_TEST"];
        NSString *screenshots = NSProcessInfo.processInfo.environment[@"PULL_LIST_SCREENSHOTS"];
        __block BOOL toggled = NO;
        __block NSInteger attempts = 0;
        [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *timer) {
            NSMenu *menu = NSApp.mainMenu.itemArray.firstObject.submenu;
            [menu update];
            if (++attempts == 50) {
                for (NSMenuItem *item in menu.itemArray) {
                    NSLog(@"%@ enabled=%d hidden=%d state=%ld", item.title, item.enabled, item.hidden, (long)item.state);
                }
                NSLog(@"Menu did not reach %@ (toggled=%d)", phase, toggled);
                exit(1);
            }
            if (![menu itemWithTitle:@"Sign Out of GitHub"]) return;
            BOOL capture = screenshots.length && [phase isEqualToString:@"disable"] && !toggled;
            NSTimer *close = [NSTimer timerWithTimeInterval:capture ? 0.5 : 0.1 repeats:NO block:^(NSTimer *unused) {
                if (capture) captureMenu(menu, screenshots);
                [menu cancelTracking];
            }];
            [NSRunLoop.mainRunLoop addTimer:close forMode:NSEventTrackingRunLoopMode];
            // AppKit measures from the bottom left, screencapture from the top left.
            NSPoint origin = NSMakePoint(100, NSMaxY(NSScreen.screens.firstObject.frame) - 100);
            [menu popUpMenuPositioningItem:nil atLocation:origin inView:nil];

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
