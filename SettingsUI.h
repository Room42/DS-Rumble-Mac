#import <AppKit/AppKit.h>
#import "Settings.h"

@interface DSSettingsControls : NSObject
@property(strong) NSSlider *strength;
@property(strong) NSTextField *strengthLabel;
@property(strong) NSButton *skipIntros;
@property(strong) NSButton *keepAwake;
@property(strong) NSView *view;
@property(strong) NSButton *forceGeneric;
- (instancetype)initWithSettings:(NSDictionary *)settings;
- (NSDictionary *)settings;
@end

@implementation DSSettingsControls
- (instancetype)initWithSettings:(NSDictionary *)settings {
    if (!(self = [super init])) return nil;
    _view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 410, 260)];
    NSTextField *title = [NSTextField labelWithString:@"Rumble strength"];
    title.frame = NSMakeRect(0, 232, 140, 20);
    [_view addSubview:title];
    _strengthLabel = [NSTextField labelWithString:@""];
    _strengthLabel.frame = NSMakeRect(345, 232, 65, 20);
    _strengthLabel.alignment = NSTextAlignmentRight;
    [_view addSubview:_strengthLabel];
    _strength = [NSSlider sliderWithValue:[settings[@"RumbleStrength"] doubleValue] * 100
        minValue:0 maxValue:200 target:self action:@selector(updateStrength:)];
    _strength.frame = NSMakeRect(0, 203, 410, 24);
    _strength.accessibilityLabel = @"Rumble strength";
    _strength.continuous = YES;
    [_view addSubview:_strength];
    NSTextField *hint = [NSTextField labelWithString:@"100% is the default response. 0% disables rumble."];
    hint.frame = NSMakeRect(0, 180, 410, 18);
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = NSColor.secondaryLabelColor;
    [_view addSubview:hint];
    _skipIntros = [NSButton checkboxWithTitle:@"Skip startup logos straight to the menu" target:nil action:NULL];
    _skipIntros.frame = NSMakeRect(0, 142, 410, 24);
    _skipIntros.state = [settings[@"SkipIntros"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    [_view addSubview:_skipIntros];
    _keepAwake = [NSButton checkboxWithTitle:@"Keep the display awake while playing" target:nil action:NULL];
    _keepAwake.frame = NSMakeRect(0, 110, 410, 24);
    _keepAwake.state = [settings[@"KeepDisplayAwake"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    [_view addSubview:_keepAwake];
    NSTextField *experimental = [NSTextField labelWithString:@"Experimental"];
    experimental.font = [NSFont boldSystemFontOfSize:12];
    experimental.frame = NSMakeRect(0, 75, 410, 18);
    [_view addSubview:experimental];
    _forceGeneric = [NSButton checkboxWithTitle:@"Allow generic rumble patch on unverified builds" target:nil action:NULL];
    _forceGeneric.frame = NSMakeRect(0, 45, 410, 24);
    _forceGeneric.state = [settings[@"Experimental"][@"ForceGenericRumble"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    [_view addSubview:_forceGeneric];
    NSTextField *warning = [NSTextField wrappingLabelWithString:@"Applies rumble changes without game-specific checks. May produce unintended vibration."];
    warning.frame = NSMakeRect(0, 0, 410, 39);
    warning.font = [NSFont systemFontOfSize:11];
    warning.textColor = NSColor.secondaryLabelColor;
    [_view addSubview:warning];
    [self updateStrength:nil];
    return self;
}
- (void)updateStrength:(id)sender {
    self.strengthLabel.stringValue = [NSString stringWithFormat:@"%.0f%%", self.strength.doubleValue];
}
- (NSDictionary *)settings {
    return @{@"RumbleStrength": @(round(self.strength.doubleValue) / 100),
             @"SkipIntros": @(self.skipIntros.state == NSControlStateValueOn),
             @"KeepDisplayAwake": @(self.keepAwake.state == NSControlStateValueOn),
             @"Experimental": @{@"ForceGenericRumble": @(self.forceGeneric.state == NSControlStateValueOn)}};
}
@end

static NSDictionary *DSShowSettings(NSDictionary *settings) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSApp activateIgnoringOtherApps:YES];
    DSSettingsControls *controls = [[DSSettingsControls alloc] initWithSettings:settings];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Death Stranding Rumble Settings";
    alert.informativeText = @"Settings are saved for future launches.";
    alert.accessoryView = controls.view;
    [alert addButtonWithTitle:@"Save & Launch"];
    [alert addButtonWithTitle:@"Cancel"];
    NSDictionary *result = [alert runModal] == NSAlertFirstButtonReturn ? controls.settings : nil;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    return result;
}
