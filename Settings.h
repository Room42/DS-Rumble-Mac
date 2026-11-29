#import <Foundation/Foundation.h>
#import <math.h>

static inline NSDictionary *DSDefaultSettings(void) {
    return @{@"RumbleStrength": @1.0, @"SkipIntros": @YES, @"KeepDisplayAwake": @YES,
             @"Experimental": @{@"ForceGenericRumble": @NO}};
}

static inline NSDictionary *DSNormalizeSettings(id input) {
    NSMutableDictionary *settings = [DSDefaultSettings() mutableCopy];
    if (![input isKindOfClass:NSDictionary.class]) return settings;
    id strength = input[@"RumbleStrength"];
    if ([strength isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)strength) != CFBooleanGetTypeID()) {
        double value = [strength doubleValue];
        if (isfinite(value) && value >= 0 && value <= 2) settings[@"RumbleStrength"] = @(value);
    }
    for (NSString *key in @[@"SkipIntros", @"KeepDisplayAwake"]) {
        id value = input[key];
        if (value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) settings[key] = value;
    }
    id experimental = input[@"Experimental"];
    if ([experimental isKindOfClass:NSDictionary.class]) {
        id force = experimental[@"ForceGenericRumble"];
        if (force && CFGetTypeID((__bridge CFTypeRef)force) == CFBooleanGetTypeID()) {
            settings[@"Experimental"] = @{@"ForceGenericRumble": force};
        }
    }
    return settings;
}

// This is an ordinary, user-editable XML plist, not the cached UserDefaults
// database. Read once per launch and never rewrite existing user comments.
static inline NSDictionary *DSLoadSettings(NSURL *url, NSData *template, NSString **issue) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error = nil;
    if (![files fileExistsAtPath:url.path]) {
        if (![files createDirectoryAtURL:url.URLByDeletingLastPathComponent
              withIntermediateDirectories:YES attributes:nil error:&error] ||
            !template || ![template writeToURL:url options:NSDataWritingWithoutOverwriting error:&error]) {
            if (issue) *issue = error.localizedDescription ?: @"Could not create the settings file.";
            return DSDefaultSettings();
        }
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    id value = data ? [NSPropertyListSerialization propertyListWithData:data
                    options:NSPropertyListImmutable format:nil error:&error] : nil;
    if (![value isKindOfClass:NSDictionary.class]) {
        if (issue) *issue = error.localizedDescription ?: @"Settings must contain a plist dictionary.";
        return DSDefaultSettings();
    }
    return DSNormalizeSettings(value);
}

// GUI saves retain a readable, commented document based on the bundled template.
static inline BOOL DSWriteSettings(NSURL *url, NSDictionary *settings, NSData *template, NSError **error) {
    NSMutableString *document = [[[NSString alloc] initWithData:template encoding:NSUTF8StringEncoding] mutableCopy];
    if (!document) {
        if (error) *error = [NSError errorWithDomain:@"DeathStrandingSettings" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"The settings template is missing."}];
        return NO;
    }
    NSDictionary *values = DSNormalizeSettings(settings);
    NSMutableDictionary *fields = [values mutableCopy];
    [fields removeObjectForKey:@"Experimental"];
    fields[@"ForceGenericRumble"] = values[@"Experimental"][@"ForceGenericRumble"];
    for (NSString *key in fields) {
        NSString *pattern = [NSString stringWithFormat:@"(<key>%@</key>\\s*)(?:<real>[^<]*</real>|<true\\s*/>|<false\\s*/>)", key];
        NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
        NSString *value = [key isEqual:@"RumbleStrength"]
            ? [NSString stringWithFormat:@"<real>%@</real>", fields[key]]
            : ([fields[key] boolValue] ? @"<true/>" : @"<false/>");
        NSString *replacement = [@"$1" stringByAppendingString:value];
        [expression replaceMatchesInString:document options:0 range:NSMakeRange(0, document.length) withTemplate:replacement];
    }
    return [[document dataUsingEncoding:NSUTF8StringEncoding] writeToURL:url options:NSDataWritingAtomic error:error];
}
