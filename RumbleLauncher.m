#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <fcntl.h>
#import "GuardProtocol.h"
#import "SettingsUI.h"

static void showError(NSString *message) {
    [NSApplication sharedApplication];
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Death Stranding Rumble";
    alert.informativeText = message;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

static NSString *fileHash(NSString *path) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    for (;;) {
        @autoreleasepool {
        NSError *error = nil;
        NSData *data = [handle readDataUpToLength:1024 * 1024 error:&error];
        if (!data || error) {
            [handle closeFile];
            return nil;
        }
        if (!data.length) break;
        CC_SHA256_Update(&context, data.bytes, (CC_LONG)data.length);
        }
    }
    [handle closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *result = [NSMutableString stringWithCapacity:64];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [result appendFormat:@"%02x", digest[i]];
    return result;
}

static NSString *chooseGame(void) {
    [NSApplication sharedApplication];
    [NSApp activateIgnoringOtherApps:YES];
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Choose Death Stranding";
    panel.message = @"Select your original DeathStranding.app.";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.allowedFileTypes = @[@"app"];
    return [panel runModal] == NSModalResponseOK ? panel.URL.path : nil;
}

static void activateGame(pid_t pid) {
    [[NSRunningApplication runningApplicationWithProcessIdentifier:pid]
        activateWithOptions:NSApplicationActivateIgnoringOtherApps];
}

static void stopGame(NSTask *game) {
    if (game.running) [game terminate];
    [game waitUntilExit];
}

// Readability callbacks run off the main thread. Status and EOF share a lock.
static void consumeReports(NSData *chunk, NSMutableData *buffer, NSMutableDictionary *statusBox) {
    [buffer appendData:chunk];
    NSData *line;
    while ((line = DSGuardTakeLine(buffer))) {
        if (line.length > DSGuardFrameLimit) continue;
        NSString *text = [[NSString alloc] initWithData:line encoding:NSUTF8StringEncoding];
        if (![text hasPrefix:DSGuardReportPrefix]) continue;
        NSData *json = [[text substringFromIndex:DSGuardReportPrefix.length]
            dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *state = DSGuardDecode(json);
        NSString *kind = state[@"state"];
        if (!kind || ![@[@"checking", @"prompt", @"ready"] containsObject:kind]) continue;
        if (![state[@"id"] isKindOfClass:NSNumber.class] ||
            ![state[@"canCreate"] isKindOfClass:NSNumber.class]) continue;
        @synchronized (statusBox) { statusBox[@"value"] = state; }
    }
    if (buffer.length > DSGuardFrameLimit) [buffer setLength:0];
}

static void startReports(NSFileHandle *handle, NSMutableDictionary *statusBox) {
    NSMutableData *buffer = [NSMutableData data];
    handle.readabilityHandler = ^(NSFileHandle *input) {
        @autoreleasepool {
            NSData *chunk = [input availableData];
            if (chunk.length) {
                @synchronized (buffer) { consumeReports(chunk, buffer, statusBox); }
            } else {
                @synchronized (statusBox) { statusBox[@"closed"] = @YES; }
                input.readabilityHandler = nil;
            }
        }
    };
}

static void waitForSaveGuard(NSTask *game, NSMutableDictionary *statusBox, NSFileHandle *commands) {
    NSUInteger shown = 0;
    double began = NSProcessInfo.processInfo.systemUptime;
    while (game.running) {
        @autoreleasepool {
            NSDictionary *state;
            BOOL closed;
            @synchronized (statusBox) {
                state = statusBox[@"value"];
                closed = [statusBox[@"closed"] boolValue];
            }
            // READY is followed by a deliberate pipe close; it takes precedence.
            if ([state[@"state"] isEqual:@"ready"]) return;
            if (closed || (!state && NSProcessInfo.processInfo.systemUptime - began > 60)) {
                stopGame(game);
                showError(@"The save check connection was lost. Please launch the game again.");
                return;
            }
            NSUInteger number = [state[@"id"] unsignedIntegerValue];
            if ([state[@"state"] isEqual:@"prompt"] && number != shown) {
                shown = number;
                BOOL canCreate = [state[@"canCreate"] boolValue];
                [NSApplication sharedApplication];
                [NSApp activateIgnoringOtherApps:YES];
                NSAlert *alert = [NSAlert new];
                alert.messageText = canCreate ? @"No iCloud saves were returned" : @"Your iCloud saves are not ready";
                alert.informativeText = canCreate
                    ? @"If you have played before, choose Retry to wait for your saves. Choose Start New Profile only if you are playing for the first time. The game is paused at the save check."
                    : @"The game has not finished reading your existing saves. Choose Retry to check again, or Quit and try later. Profile changes are blocked until your saves are ready.";
                [alert addButtonWithTitle:@"Retry"];
                [alert addButtonWithTitle:@"Quit"];
                if (canCreate) [alert addButtonWithTitle:@"Start New Profile"];
                NSModalResponse response = [alert runModal];
                if (response == NSAlertSecondButtonReturn) { stopGame(game); return; }
                NSString *action = response == NSAlertThirdButtonReturn ? @"new" : @"retry";
                NSData *command = DSGuardEncode(@{@"id": @(number), @"action": action}, nil);
                if (![commands writeData:command error:nil]) {
                    stopGame(game);
                    showError(@"Could not complete the save check. Please launch the game again.");
                    return;
                }
                activateGame(game.processIdentifier);
            }
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.2]];
        }
    }
    if (game.terminationStatus == 78) {
        showError(@"The save protection could not initialize. The game was closed before startup.");
    }
}

static void keepDisplayAwake(pid_t pid) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/caffeinate"];
    task.arguments = @[@"-d", @"-w", [NSString stringWithFormat:@"%d", pid]];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        showError([NSString stringWithFormat:@"The game started, but the display could not be kept awake: %@", error.localizedDescription]);
    }
}

static void recordLaunch(NSString *version, NSString *fingerprint, NSDictionary *settings, NSString *issue) {
    NSURL *logs = [[NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject
        URLByAppendingPathComponent:@"Logs/Death Stranding Rumble" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:logs withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [[logs URLByAppendingPathComponent:@"Launcher.log"] path];
    if ([NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileSize > 256 * 1024) {
        [NSFileManager.defaultManager removeItemAtPath:[path stringByAppendingString:@".previous"] error:nil];
        [NSFileManager.defaultManager moveItemAtPath:path toPath:[path stringByAppendingString:@".previous"] error:nil];
    }
    FILE *file = fopen(path.fileSystemRepresentation, "a");
    if (file) {
        fprintf(file, "%s game=%s SHA256=%s settings=%s%s%s\n", NSDate.date.description.UTF8String,
            version.UTF8String, fingerprint.UTF8String, settings.description.UTF8String,
            issue ? " settings warning=" : "", issue.UTF8String ?: "");
        fclose(file);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        NSFileManager *files = NSFileManager.defaultManager;
        [NSApplication sharedApplication];
        // Capture Option before file hashing or game discovery can delay startup.
        BOOL settingsRequested = (NSEvent.modifierFlags & NSEventModifierFlagOption) != 0;
        for (int i = 1; i < argc; i++) if (strcmp(argv[i], "--settings") == 0) settingsRequested = YES;
        NSURL *support = [[files URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
            URLByAppendingPathComponent:@"Death Stranding Rumble" isDirectory:YES];
        NSURL *settingsURL = [support URLByAppendingPathComponent:@"Settings.plist"];
        NSString *settingsIssue = nil;
        NSData *template = [NSData dataWithContentsOfURL:[bundle URLForResource:@"Settings" withExtension:@"plist"]];
        NSDictionary *settings = DSLoadSettings(settingsURL, template, &settingsIssue);
        if (settingsRequested) {
            for (;;) {
                NSDictionary *edited = DSShowSettings(settings);
                if (!edited) return 0;
                NSError *writeError = nil;
                if (DSWriteSettings(settingsURL, edited, template, &writeError)) {
                    settings = edited;
                    settingsIssue = nil;
                    break;
                }
                showError([NSString stringWithFormat:@"Could not save settings: %@", writeError.localizedDescription]);
                settings = edited;
            }
        }
        NSString *sibling = [bundle.bundlePath.stringByDeletingLastPathComponent
            stringByAppendingPathComponent:@"DeathStranding.app"];
        NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"GamePath"];
        NSString *app = [files fileExistsAtPath:sibling] ? sibling : saved;
        if (!app || ![files fileExistsAtPath:app]) app = chooseGame();
        if (!app) return 0;
        NSString *exe = [app stringByAppendingPathComponent:@"Contents/MacOS/DeathStranding"];
        if (![files isExecutableFileAtPath:exe]) {
            showError(@"The selected app does not contain the expected Death Stranding executable.");
            return 1;
        }
        for (NSRunningApplication *running in NSWorkspace.sharedWorkspace.runningApplications) {
            if ([running.bundleIdentifier isEqualToString:@"com.505games.deathstranding"]) {
                activateGame(running.processIdentifier);
                showError(@"Death Stranding is already running. Quit it, then use this launcher to enable patched rumble.");
                return 0;
            }
        }
        // Keep the build fingerprint for feedback; it never blocks launch.
        NSString *fingerprint = fileHash(exe) ?: @"unavailable";
        NSString *version = [NSBundle bundleWithPath:app].infoDictionary[@"CFBundleShortVersionString"] ?: @"unknown";
        recordLaunch(version, fingerprint, settings, settingsIssue);
        NSString *frameworks = [bundle.bundlePath stringByAppendingPathComponent:@"Contents/Frameworks"];
        NSString *rumble = [frameworks stringByAppendingPathComponent:@"libRumbleHook.dylib"];
        NSString *guard = [frameworks stringByAppendingPathComponent:@"libSaveGuard.dylib"];
        if (![files fileExistsAtPath:rumble] || ![files fileExistsAtPath:guard]) {
            showError(@"A required library is missing. Keep the launcher app intact.");
            return 1;
        }
        NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
        NSString *previous = environment[@"DYLD_INSERT_LIBRARIES"];
        NSString *libraries = [NSString stringWithFormat:@"%@:%@", guard, rumble];
        environment[@"DYLD_INSERT_LIBRARIES"] = previous.length
            ? [NSString stringWithFormat:@"%@:%@", libraries, previous] : libraries;
        environment[@"DS_SAVE_GUARD_IPC"] = @"1";
        environment[@"DS_RUMBLE_STRENGTH"] = [settings[@"RumbleStrength"] stringValue];
        environment[@"DS_RUMBLE_FORCE_GENERIC"] = [settings[@"Experimental"][@"ForceGenericRumble"] boolValue] ? @"1" : @"0";
        environment[@"DS_RUMBLE_HOOK_LOG"] = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Containers/com.505games.deathstranding/Data/Library/Caches/DeathStrandingRumble.log"];
        NSTask *game = [NSTask new];
        game.executableURL = [NSURL fileURLWithPath:exe];
        game.currentDirectoryURL = [NSURL fileURLWithPath:exe.stringByDeletingLastPathComponent];
        game.environment = environment;
        NSPipe *commands = [NSPipe pipe];
        NSPipe *reports = [NSPipe pipe];
        NSMutableDictionary *statusBox = [NSMutableDictionary dictionary];
        startReports(reports.fileHandleForReading, statusBox);
        game.standardInput = commands;
        game.standardOutput = reports;
        game.standardError = [NSFileHandle fileHandleWithNullDevice];
        NSError *error = nil;
        if (![game launchAndReturnError:&error]) {
            reports.fileHandleForReading.readabilityHandler = nil;
            showError([NSString stringWithFormat:@"Could not start Death Stranding: %@", error.localizedDescription]);
            return 1;
        }
        fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1);
        NSDictionary *config = @{@"skipIntros": settings[@"SkipIntros"], @"gameVersion": version, @"gameSHA256": fingerprint, @"cloudPath": [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Mobile Documents/iCloud~com~505games~deathstranding"]};
        if (![commands.fileHandleForWriting writeData:DSGuardEncode(config, nil) error:&error]) {
            stopGame(game);
            reports.fileHandleForReading.readabilityHandler = nil;
            showError(@"Could not connect to the save protection. Please launch the game again.");
            return 1;
        }
        if ([settings[@"KeepDisplayAwake"] boolValue]) keepDisplayAwake(game.processIdentifier);
        [NSUserDefaults.standardUserDefaults setObject:app forKey:@"GamePath"];
        waitForSaveGuard(game, statusBox, commands.fileHandleForWriting);
        reports.fileHandleForReading.readabilityHandler = nil;
        return 0;
    }
}
