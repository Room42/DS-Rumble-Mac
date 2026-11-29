#import <Foundation/Foundation.h>
#import <GameKit/GameKit.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import "GuardProtocol.h"

#if defined(DS_GUARD_FILE_TRANSPORT) && !defined(DS_GUARD_TESTING)
#error File transport is only available in isolated tests.
#endif

// All startup state belongs to this serial queue. Callbacks into the game are
// always dispatched elsewhere. Empty results require explicit new-player approval.
#ifdef DS_GUARD_TESTING
static const double retryDelay = .01, recoveryWindow = .15, newPlayerGrace = .04;
#else
static const double retryDelay = 1, recoveryWindow = 45, newPlayerGrace = 10;
#endif

static void (*fetchOriginal)(id, SEL, void (^)(NSArray *, NSError *));
static void (*loadOriginal)(id, SEL, void (^)(NSData *, NSError *));
static void (*saveOriginal)(id, SEL, NSData *, NSString *, void (^)(GKSavedGame *, NSError *));
static void (*deleteOriginal)(id, SEL, NSString *, void (^)(NSError *));
static void (*resolveOriginal)(id, SEL, NSArray *, NSData *, void (^)(NSArray *, NSError *));

#ifdef DS_GUARD_FILE_TRANSPORT
static NSString *sessionPath;
#else
static int commandFD = -1, statusFD = -1;
static NSMutableData *commandBuffer;
#endif
static NSDictionary *configuration;
static dispatch_queue_t stateQueue;
static NSMutableArray *waiting;
static NSSet *expectedNames;
static NSMapTable *cachedData;
static id player;
static BOOL knownPlayer, lastFetchWasEmpty, started, writable, ready, prompting;
static NSUInteger successfulEmpties, generation, promptID;
static double cycleStart;
static NSString *lastProblem;

static void logState(NSString *message) {
    @autoreleasepool {
#ifdef DS_GUARD_TESTING
        fprintf(stderr, "%s\n", message.UTF8String);
#else
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Caches/DeathStrandingSaveGuard.log"];
        FILE *file = fopen(path.fileSystemRepresentation, "a");
        if (file) {
            fprintf(file, "%.3f pid=%d %s\n", NSProcessInfo.processInfo.systemUptime,
                    getpid(), message.UTF8String);
            fclose(file);
        }
#endif
    }
}
#import "StartupSkip.h"

// Transport: the production launcher has no direct access to protected saves.
static void status(NSString *state, BOOL canCreate) {
    NSDictionary *value = @{@"state": state, @"id": @(promptID),
        @"canCreate": @(canCreate), @"detail": lastProblem ?: @""};
#ifdef DS_GUARD_FILE_TRANSPORT
    NSData *data = DSGuardEncode(value, nil);
    if (![data writeToFile:[sessionPath stringByAppendingPathComponent:@"status.json"]
                  options:NSDataWritingAtomic error:nil]) {
        logState(@"FATAL cannot report startup status");
        _exit(78);
    }
#else
    NSData *frame = DSGuardEncode(value, DSGuardReportPrefix);
    const char *bytes = frame.bytes;
    NSUInteger offset = 0;
    while (offset < frame.length) {
        ssize_t count = write(statusFD, bytes + offset, frame.length - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { logState(@"FATAL launcher connection lost"); _exit(78); }
        offset += (NSUInteger)count;
    }
#endif
}

static NSDictionary *readCommand(void) {
#ifdef DS_GUARD_FILE_TRANSPORT
    return DSGuardDecode([NSData dataWithContentsOfFile:
        [sessionPath stringByAppendingPathComponent:@"command.json"]]);
#else
    char bytes[1024];
    ssize_t count;
    do {
        count = read(commandFD, bytes, sizeof(bytes));
        if (count > 0) [commandBuffer appendBytes:bytes length:(NSUInteger)count];
    } while (count > 0 || (count < 0 && errno == EINTR));
    if (count == 0) { logState(@"FATAL launcher closed during startup"); _exit(78); }
    if (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK) _exit(78);
    if (commandBuffer.length > DSGuardFrameLimit) _exit(78);
    return DSGuardDecode(DSGuardTakeLine(commandBuffer));
#endif
}

static void fetchAgain(void);
static void beginCycle(void);
static void pollCommand(void);

// Startup recovery: withhold the game's fetch callback until the full inventory
// and every returned payload have been validated, or a new player opts in.
static void showChoice(void) {
    if (ready || prompting) return;
    prompting = YES;
    generation++;
    promptID++;
    BOOL canCreate = !knownPlayer && lastFetchWasEmpty && successfulEmpties >= 2;
    logState([NSString stringWithFormat:@"WAITING_FOR_USER canCreate=%d reason=%@", canCreate, lastProblem]);
    status(@"prompt", canCreate);
    pollCommand();
}

static void deliver(NSArray *games) {
    ready = YES;
    writable = YES;
    prompting = NO;
    generation++;
    startupSkipValidated(games);
    logState([NSString stringWithFormat:@"READY count=%lu newProfile=%d", (unsigned long)games.count, games.count == 0]);
    status(@"ready", NO);
#ifndef DS_GUARD_FILE_TRANSPORT
    close(statusFD); statusFD = -1;
    close(commandFD); commandFD = -1;
#endif
    NSArray *callbacks = [waiting copy];
    [waiting removeAllObjects];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        for (void (^callback)(NSArray *, NSError *) in callbacks) callback(games, nil);
    });
    // This is a short startup cache, never a second persistent save store.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), stateQueue, ^{
        [cachedData removeAllObjects];
    });
}

static void pollCommand(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(retryDelay * NSEC_PER_SEC)), stateQueue, ^{
        if (!prompting || ready) return;
        NSDictionary *command = readCommand();
        if ([command[@"id"] unsignedIntegerValue] == promptID) {
            if ([command[@"action"] isEqual:@"retry"]) {
                prompting = NO;
                beginCycle();
                return;
            }
            if ([command[@"action"] isEqual:@"new"] && !knownPlayer &&
                lastFetchWasEmpty && successfulEmpties >= 2) {
                logState(@"NEW_PROFILE explicitly approved by player");
                deliver(@[]);
                return;
            }
        }
        pollCommand();
    });
}

static void retry(NSString *reason) {
    lastProblem = reason;
    if (NSProcessInfo.processInfo.systemUptime - cycleStart >= recoveryWindow) {
        showChoice();
        return;
    }
    NSUInteger token = generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(retryDelay * NSEC_PER_SEC)), stateQueue, ^{
        if (token == generation && !ready && !prompting) fetchAgain();
    });
}

static void loadNext(NSArray *games, NSUInteger index, NSMapTable *payloads, NSUInteger token) {
    if (token != generation || ready || prompting) return;
    if (index == games.count) { cachedData = payloads; deliver(games); return; }
    GKSavedGame *game = games[index];
    loadOriginal(game, @selector(loadDataWithCompletionHandler:), ^(NSData *data, NSError *error) {
        dispatch_async(stateQueue, ^{
            if (token != generation || ready || prompting) return;
            if (error || !data.length) {
                retry([NSString stringWithFormat:@"Could not load %@: %@", game.name,
                       error.localizedDescription ?: @"empty data"]);
                return;
            }
            [payloads setObject:data forKey:game];
            loadNext(games, index + 1, payloads, token);
        });
    });
}

static void fetchAgain(void) {
    if (ready || prompting) return;
    NSUInteger token = generation;
    lastFetchWasEmpty = NO;
    logState(@"FETCH requesting saved games");
    fetchOriginal(player, @selector(fetchSavedGamesWithCompletionHandler:), ^(NSArray *games, NSError *error) {
        dispatch_async(stateQueue, ^{
            if (token != generation || ready || prompting) return;
            logState([NSString stringWithFormat:@"FETCH count=%lu error=%@", (unsigned long)games.count, error]);
            if (error) { retry(error.localizedDescription); return; }
            if (!games.count) {
                lastFetchWasEmpty = YES;
                successfulEmpties++;
                lastProblem = @"iCloud returned an empty saved-game list.";
                if (!knownPlayer && successfulEmpties >= 2 &&
                    NSProcessInfo.processInfo.systemUptime - cycleStart >= newPlayerGrace) {
                    showChoice();
                    return;
                }
                retry(lastProblem);
                return;
            }
            knownPlayer = YES;
            NSMutableSet *names = [NSMutableSet set];
            for (GKSavedGame *game in games) if (game.name) [names addObject:game.name];
            if (![expectedNames isSubsetOfSet:names]) {
                retry(@"iCloud has not returned all the saved items already present on this Mac.");
                return;
            }
            // Failed profile downloads must not trigger writes of defaults.
            loadNext(games, 0, [NSMapTable strongToStrongObjectsMapTable], token);
        });
    });
}

static void beginCycle(void) {
    cycleStart = NSProcessInfo.processInfo.systemUptime;
    generation++;
    NSUInteger token = generation;
    logState(@"CHECKING cloud saves; writes blocked");
    status(@"checking", NO);
    fetchAgain();
    // Missing callbacks must also lead to a recoverable choice.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(recoveryWindow * NSEC_PER_SEC)), stateQueue, ^{
        if (!ready && !prompting && token == generation) {
            lastProblem = @"iCloud save loading did not finish in time.";
            showChoice();
        }
    });
}

static void collectInventory(void) {
#ifndef DS_GUARD_TESTING
    NSMutableSet *names = [NSMutableSet set];
    NSString *cloud = configuration[@"cloudPath"];
    if ([cloud isKindOfClass:NSString.class]) {
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:cloud error:nil]) {
            if ([name hasSuffix:@".bundle"] &&
                ([name hasSuffix:@".checkpoint.dat.bundle"] || [name hasPrefix:@"profile."])) {
                [names addObject:name.stringByDeletingPathExtension];
            }
        }
    }
    expectedNames = names;
    NSData *data = [NSData dataWithContentsOfFile:[NSHomeDirectory() stringByAppendingPathComponent:@"cloudsave.dat"]];
    id index = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    knownPlayer = names.count > 0 || ([index isKindOfClass:NSDictionary.class] && [index count] > 0);
    logState([NSString stringWithFormat:@"INVENTORY inside game expected=%lu knownPlayer=%d", (unsigned long)names.count, knownPlayer]);
#endif
}

// GameKit wrappers: once ready, forward normal operations without retry policy.
static void guardedFetch(id self, SEL selector, void (^callback)(NSArray *, NSError *)) {
    if (!callback) { fetchOriginal(self, selector, nil); return; }
    dispatch_async(stateQueue, ^{
        if (ready) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ fetchOriginal(self, selector, callback); });
            return;
        }
        [waiting addObject:[callback copy]];
        if (!started) { started = YES; player = self; collectInventory(); beginCycle(); }
    });
}

static void guardedLoad(id self, SEL selector, void (^callback)(NSData *, NSError *)) {
    __block NSData *data = nil;
    dispatch_sync(stateQueue, ^{ data = [cachedData objectForKey:self]; });
    if (data && callback) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ callback(data, nil); });
        return;
    }
    loadOriginal(self, selector, callback);
}

static BOOL writesAllowed(void) {
    __block BOOL value;
    dispatch_sync(stateQueue, ^{ value = writable; });
    return value;
}

static NSError *blockedError(void) {
    return [NSError errorWithDomain:@"DeathStrandingSaveGuard" code:1 userInfo:@{
        NSLocalizedDescriptionKey: @"iCloud saves have not been validated yet. The launcher is protecting the existing profile."}];
}

static void guardedSave(id self, SEL selector, NSData *data, NSString *name, void (^callback)(GKSavedGame *, NSError *)) {
    if (writesAllowed()) {
        dispatch_sync(stateQueue, ^{
            // Invalidate startup data before a legitimate gameplay save.
            for (GKSavedGame *game in cachedData.keyEnumerator.allObjects) {
                if ([game.name isEqual:name]) [cachedData removeObjectForKey:game];
            }
        });
        saveOriginal(self, selector, data, name, callback);
        return;
    }
    logState([NSString stringWithFormat:@"BLOCKED write %@ before save readiness", name]);
    if (callback) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ callback(nil, blockedError()); });
}

static void guardedDelete(id self, SEL selector, NSString *name, void (^callback)(NSError *)) {
    if (writesAllowed()) {
        dispatch_sync(stateQueue, ^{ [cachedData removeAllObjects]; });
        deleteOriginal(self, selector, name, callback);
        return;
    }
    logState(@"BLOCKED delete before save readiness");
    if (callback) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ callback(blockedError()); });
}

static void guardedResolve(id self, SEL selector, NSArray *games, NSData *data, void (^callback)(NSArray *, NSError *)) {
    if (writesAllowed()) {
        dispatch_sync(stateQueue, ^{ [cachedData removeAllObjects]; });
        resolveOriginal(self, selector, games, data, callback);
        return;
    }
    logState(@"BLOCKED conflict replacement before save readiness");
    if (callback) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ callback(nil, blockedError()); });
}

static void configure(NSString *path) {
    stateQueue = dispatch_queue_create("local.deathstranding.save-guard", DISPATCH_QUEUE_SERIAL);
    waiting = [NSMutableArray array];
    cachedData = [NSMapTable strongToStrongObjectsMapTable];
#ifdef DS_GUARD_FILE_TRANSPORT
    sessionPath = path;
    NSData *data = [NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:@"config.json"]];
#else
    commandFD = dup(STDIN_FILENO);
    statusFD = dup(STDOUT_FILENO);
    int nullFD = open("/dev/null", O_RDWR);
    if (commandFD < 0 || statusFD < 0 || nullFD < 0) _exit(78);
    dup2(nullFD, STDIN_FILENO);
    dup2(nullFD, STDOUT_FILENO);
    close(nullFD);
    fcntl(commandFD, F_SETFD, FD_CLOEXEC);
    fcntl(statusFD, F_SETFD, FD_CLOEXEC);
    fcntl(statusFD, F_SETNOSIGPIPE, 1);
    NSMutableData *data = [NSMutableData data];
    char byte;
    for (;;) {
        ssize_t count = read(commandFD, &byte, 1);
        if (count < 0 && errno == EINTR) continue;
        if (count != 1) { logState(@"FATAL incomplete guard configuration"); _exit(78); }
        if (byte == '\n') break;
        [data appendBytes:&byte length:1];
        if (data.length > DSGuardFrameLimit) _exit(78);
    }
    fcntl(commandFD, F_SETFL, fcntl(commandFD, F_GETFL) | O_NONBLOCK);
    commandBuffer = [NSMutableData data];
#endif
    NSDictionary *config = DSGuardDecode(data);
    startupSkipRequested = config[@"skipIntros"] ? [config[@"skipIntros"] boolValue] : YES;
#ifdef DS_GUARD_FILE_TRANSPORT
    if (![config[@"expectedNames"] isKindOfClass:NSArray.class]) {
        logState(@"FATAL missing guard configuration"); _exit(78);
    }
    expectedNames = [NSSet setWithArray:config[@"expectedNames"]];
    knownPlayer = [config[@"knownPlayer"] boolValue] || expectedNames.count > 0;
#else
    if (![config[@"cloudPath"] isKindOfClass:NSString.class]) {
        logState(@"FATAL missing guard configuration"); _exit(78);
    }
    expectedNames = [NSSet set];
    configuration = config;
#endif
}

#ifndef DS_GUARD_TESTING
__attribute__((constructor)) static void install(void) {
    @autoreleasepool {
        if (![NSBundle.mainBundle.executablePath.lastPathComponent isEqual:@"DeathStranding"]) return;
        if (!getenv("DS_SAVE_GUARD_IPC")) _exit(78);
        configure(nil);
        logState([NSString stringWithFormat:@"BUILD version=%@ SHA256=%@", configuration[@"gameVersion"] ?: @"unknown", configuration[@"gameSHA256"] ?: @"unknown"]);
        Method fetch = class_getInstanceMethod(GKLocalPlayer.class, @selector(fetchSavedGamesWithCompletionHandler:));
        Method load = class_getInstanceMethod(GKSavedGame.class, @selector(loadDataWithCompletionHandler:));
        Method save = class_getInstanceMethod(GKLocalPlayer.class, @selector(saveGameData:withName:completionHandler:));
        Method remove = class_getInstanceMethod(GKLocalPlayer.class, @selector(deleteSavedGamesWithName:completionHandler:));
        Method resolve = class_getInstanceMethod(GKLocalPlayer.class, @selector(resolveConflictingSavedGames:withData:completionHandler:));
        if (!fetch || !load || !save || !remove || !resolve) {
            logState(@"FATAL required GameKit methods missing"); _exit(78);
        }
        fetchOriginal = (void *)method_setImplementation(fetch, (IMP)guardedFetch);
        loadOriginal = (void *)method_setImplementation(load, (IMP)guardedLoad);
        saveOriginal = (void *)method_setImplementation(save, (IMP)guardedSave);
        deleteOriginal = (void *)method_setImplementation(remove, (IMP)guardedDelete);
        resolveOriginal = (void *)method_setImplementation(resolve, (IMP)guardedResolve);
        startupSkipInstall();
        logState(@"INSTALLED save guard; startup inventory pending");
    }
}
#endif
