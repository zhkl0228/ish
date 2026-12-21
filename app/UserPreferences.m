//
//  UserPreferences.m
//  iSH
//
//  Created by Charlie Melbye on 11/12/18.
//

#import "UserPreferences.h"
#import "fs/proc/ish.h"

// IMPORTANT: If you add a constant here and expose it via UserPreferences,
// consider if it also needs to be exposed as a friendly preference and included
// in the KVO list below. (In most circumstances, the answer is "yes".)
static NSString *const kPreferenceCapsLockMappingKey = @"Caps Lock Mapping";
static NSString *const kPreferenceOptionMappingKey = @"Option Mapping";
static NSString *const kPreferenceBacktickEscapeKey = @"Backtick Mapping Escape";
static NSString *const kPreferenceHideExtraKeysWithExternalKeyboardKey = @"Hide Extra Keys With External Keyboard";
static NSString *const kPreferenceOverrideControlSpaceKey = @"Override Control Space";
static NSString *const kPreferenceFontFamilyKey = @"Font Family";
static NSString *const kPreferenceFontSizeKey = @"Font Size";
static NSString *const kPreferenceThemeKey = @"ModernTheme";
static NSString *const kPreferenceCheckForUpdatesOnLoginKey = @"Check for Updates on Login";
static NSString *const kPreferenceDisableDimmingKey = @"Disable Dimming";
NSString *const kPreferenceLaunchCommandKey = @"Init Command";
NSString *const kPreferenceBootCommandKey = @"Boot Command";
static NSString *const kPreferenceCursorStyleKey = @"Cursor Style";
static NSString *const kPreferenceBlinkCursorKey = @"Blink Cursor";
NSString *const kPreferenceHideStatusBarKey = @"Status Bar";
static NSString *const kPreferenceShowMetersKey = @"Show Meters";
static NSString *const kPreferenceColumnKeysFollowProgramKey = @"Column Keys Follow Program";
NSString *const kMetersColumnLayoutKey = @"Meters Column Layout";
static NSString *const kPreferenceColorSchemeKey = @"Color Scheme";
// This key has a different naming scheme because it's used in UI tests as a
// CLI argument.
NSString *const kHostnameOverrideKey = @"hostnameOverride";
static NSString *const kPreferenceClaudeProxyKey = @"Claude HTTPS Proxy";
static NSString *const kPreferenceClaudeProxyRegionKey = @"Claude Proxy Region";
static NSString *const kPreferenceClaudeNoProxyKey = @"Claude No Proxy";
static NSString *const kPreferenceCodexProxyKey = @"Codex HTTPS Proxy";
static NSString *const kPreferenceCodexProxyRegionKey = @"Codex Proxy Region";
static NSString *const kPreferenceCodexNoProxyKey = @"Codex No Proxy";
static NSString *const kPreferenceAgyProxyKey = @"Agy HTTPS Proxy";
static NSString *const kPreferenceAgyProxyRegionKey = @"Agy Proxy Region";
static NSString *const kPreferenceAgyNoProxyKey = @"Agy No Proxy";
static NSString *const kPreferenceClaudeUsesCodexProxyKey = @"Claude Uses Codex Proxy";
static NSString *const kPreferenceCodexUsesClaudeProxyKey = @"Codex Uses Claude Proxy";
static NSString *const kPreferenceAgyUsesClaudeProxyKey = @"Agy Uses Claude Proxy";
static NSString *const kPreferenceClaudeMemoryKey = @"Claude Global Memory";
static NSString *const kPreferenceCodexMemoryKey = @"Codex Global Memory";
static NSString *const kPreferenceAgyMemoryKey = @"Agy Global Memory";
static NSString *const kPreferenceClaudeUsesCodexMemoryKey = @"Claude Uses Codex Memory";
static NSString *const kPreferenceCodexUsesClaudeMemoryKey = @"Codex Uses Claude Memory";
static NSString *const kPreferenceAgyUsesClaudeMemoryKey = @"Agy Uses Claude Memory";

NSDictionary<NSString *, NSString *> *friendlyPreferenceMapping;
NSDictionary<NSString *, NSString *> *friendlyPreferenceReverseMapping;
NSDictionary<NSString *, NSString *> *kvoProperties;

static NSString *const kSystemMonospacedFontName = @"ui-monospace";

const int kDefaultFontSize = 12;

@interface UserPreferences () {
    BOOL _hostnameIsOverridden;
}
- (void)updateTheme;
@end

char **get_all_defaults_keys_impl(void) {
    NSArray<NSString *> *preferenceKeys = NSUserDefaults.standardUserDefaults.dictionaryRepresentation.allKeys;
    char **entries = malloc((preferenceKeys.count + 1) * sizeof(*entries));
    for (NSUInteger i = 0; i < preferenceKeys.count; ++i)
        entries[i] = strdup(preferenceKeys[i].UTF8String);
    entries[preferenceKeys.count] = NULL;
    return entries;
}

char *get_friendly_name_impl(const char *name) {
    const char *friendly_name = friendlyPreferenceReverseMapping[[NSString stringWithUTF8String:name]].UTF8String;
    if (friendly_name == NULL)
        return NULL;
    return strdup(friendly_name);
}

char *get_underlying_name_impl(const char *name) {
    return strdup(friendlyPreferenceMapping[[NSString stringWithUTF8String:name]].UTF8String);
}

bool get_user_default_impl(const char *name, char **buffer, size_t *size) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:[NSString stringWithUTF8String:name]];
    // Since we are writing with fragments, wrap the object in an array to have
    // a top-level object to check.
    if (!value || ![NSJSONSerialization isValidJSONObject:@[value]]) {
        return false;
    }
    NSError *error;
    NSJSONWritingOptions options = NSJSONWritingFragmentsAllowed | NSJSONWritingSortedKeys | NSJSONWritingPrettyPrinted |
        NSJSONWritingWithoutEscapingSlashes;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:options error:&error];
    if (error) {
        return false;
    }
    *buffer = malloc(data.length + 1);
    memcpy(*buffer, data.bytes, data.length);
    (*buffer)[data.length] = '\n';
    *size = data.length + 1;
    return true;
}

bool set_user_default_impl(const char *name, char *buffer, size_t size) {
    NSString *key = [NSString stringWithUTF8String:name];
    NSData *data = [NSData dataWithBytesNoCopy:buffer length:size freeWhenDone:NO];
    NSError *error;
    id value = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:&error];
    if (error) {
        return false;
    }
    NSString *property = kvoProperties[key];
    if (property) {
        if ([UserPreferences.shared validateValue:&value forKey:property error:nil]) {
            [UserPreferences.shared setValue:value forKey:property];
        } else {
            return false;
        }
    } else {
        [NSUserDefaults.standardUserDefaults setValue:value forKey:key];
    }
    return true;
}

bool remove_user_default_impl(const char *name) {
    NSString *key = [NSString stringWithUTF8String:name];
    NSString *property = kvoProperties[key];
    if (property) {
        [UserPreferences.shared willChangeValueForKey:property];
    }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    if (property) {
        [UserPreferences.shared didChangeValueForKey:property];
    }
    
    // This particular property needs special handling to stay up-to-date
    if ([property isEqualToString:@"userTheme"]) {
        [UserPreferences.shared updateTheme];
    }
    return true;
}

// TODO: Move these to Linux

@implementation UserPreferences {
    NSUserDefaults *_defaults;
}

+ (instancetype)shared {
    static UserPreferences *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[self alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    self->_hostnameIsOverridden = !![NSUserDefaults.standardUserDefaults stringForKey:kHostnameOverrideKey];
    if (self) {
        _defaults = [NSUserDefaults standardUserDefaults];
        [_defaults registerDefaults:@{
            kPreferenceFontSizeKey: @(kDefaultFontSize),
            kPreferenceCapsLockMappingKey: @(CapsLockMapControl),
            kPreferenceOptionMappingKey: @(OptionMapNone),
            kPreferenceBacktickEscapeKey: @(NO),
            kPreferenceHideExtraKeysWithExternalKeyboardKey: @(YES),
            kPreferenceOverrideControlSpaceKey: @(NO),
            // A terminal is watched while something runs in it, as a game
            // is played: the screen stays on (Keep Screen Turned On)
            kPreferenceDisableDimmingKey: @(YES),
            kPreferenceCheckForUpdatesOnLoginKey: @(NO),
            kPreferenceLaunchCommandKey: @[@"/bin/login", @"-f", @"root"],
            kPreferenceBootCommandKey: @[@"/sbin/init"],
            kPreferenceBlinkCursorKey: @(NO),
            kPreferenceCursorStyleKey: @(CursorStyleBlock),
            kPreferenceHideStatusBarKey: @(NO),
            kPreferenceShowMetersKey: @(YES),
            kPreferenceColumnKeysFollowProgramKey: @(YES),
            kPreferenceColorSchemeKey: @(ColorSchemeMatchSystem),
            kPreferenceThemeKey: @"1337",
            kHostnameOverrideKey: UIDevice.currentDevice.name,
            kPreferenceFontFamilyKey: kSystemMonospacedFontName,
        }];
        get_all_defaults_keys = get_all_defaults_keys_impl;
        get_friendly_name = get_friendly_name_impl;
        get_underlying_name = get_underlying_name_impl;
        get_user_default = get_user_default_impl;
        set_user_default = set_user_default_impl;
        remove_user_default = remove_user_default_impl;
        friendlyPreferenceMapping = @{
            @"caps_lock_mapping": kPreferenceCapsLockMappingKey,
            @"option_mapping": kPreferenceOptionMappingKey,
            @"backtick_mapping_escape": kPreferenceBacktickEscapeKey,
            @"hide_extra_keys_with_external_keyboard": kPreferenceHideExtraKeysWithExternalKeyboardKey,
            @"override_control_space": kPreferenceOverrideControlSpaceKey,
            @"font_family": kPreferenceFontFamilyKey,
            @"font_size": kPreferenceFontSizeKey,
            @"check_for_updates_on_login": kPreferenceCheckForUpdatesOnLoginKey,
            @"disable_dimming": kPreferenceDisableDimmingKey,
            @"launch_command": kPreferenceLaunchCommandKey,
            @"boot_command": kPreferenceBootCommandKey,
            @"cursor_style": kPreferenceCursorStyleKey,
            @"blink_cursor": kPreferenceBlinkCursorKey,
            @"hide_status_bar": kPreferenceHideStatusBarKey,
            @"show_meters": kPreferenceShowMetersKey,
            @"column_keys_follow_program": kPreferenceColumnKeysFollowProgramKey,
            @"meters_column": kMetersColumnLayoutKey,
            @"color_scheme": kPreferenceColorSchemeKey,
            @"theme": kPreferenceThemeKey,
            @"hostname_override": kHostnameOverrideKey,
            @"claude_proxy": kPreferenceClaudeProxyKey,
            @"claude_proxy_region": kPreferenceClaudeProxyRegionKey,
            @"claude_no_proxy": kPreferenceClaudeNoProxyKey,
            @"codex_proxy": kPreferenceCodexProxyKey,
            @"codex_proxy_region": kPreferenceCodexProxyRegionKey,
            @"codex_no_proxy": kPreferenceCodexNoProxyKey,
            @"agy_proxy": kPreferenceAgyProxyKey,
            @"agy_proxy_region": kPreferenceAgyProxyRegionKey,
            @"agy_no_proxy": kPreferenceAgyNoProxyKey,
            @"claude_use_codex_proxy": kPreferenceClaudeUsesCodexProxyKey,
            @"codex_use_claude_proxy": kPreferenceCodexUsesClaudeProxyKey,
            @"agy_use_claude_proxy": kPreferenceAgyUsesClaudeProxyKey,
            @"claude_memory": kPreferenceClaudeMemoryKey,
            @"codex_memory": kPreferenceCodexMemoryKey,
            @"agy_memory": kPreferenceAgyMemoryKey,
            @"claude_use_codex_memory": kPreferenceClaudeUsesCodexMemoryKey,
            @"codex_use_claude_memory": kPreferenceCodexUsesClaudeMemoryKey,
            @"agy_use_claude_memory": kPreferenceAgyUsesClaudeMemoryKey,
        };
        NSMutableDictionary <NSString *, NSString *> *reverseMapping = [NSMutableDictionary new];
        for (NSString *key in friendlyPreferenceMapping) {
            reverseMapping[friendlyPreferenceMapping[key]] = key;
        }
        friendlyPreferenceReverseMapping = reverseMapping;
        // Helps a bit with compile-time safety and autocompletion
#define property(x) NSStringFromSelector(@selector(x))
        kvoProperties = @{
            kPreferenceCapsLockMappingKey: property(capsLockMapping),
            kPreferenceOptionMappingKey: property(optionMapping),
            kPreferenceBacktickEscapeKey: property(backtickMapEscape),
            kPreferenceHideExtraKeysWithExternalKeyboardKey: property(hideExtraKeysWithExternalKeyboard),
            kPreferenceOverrideControlSpaceKey: property(overrideControlSpace),
            kPreferenceFontFamilyKey: property(fontFamily),
            kPreferenceFontSizeKey: property(fontSize),
            kPreferenceCheckForUpdatesOnLoginKey: property(checkForUpdatesOnLogin),
            kPreferenceDisableDimmingKey: property(shouldDisableDimming),
            kPreferenceLaunchCommandKey: property(launchCommand),
            kPreferenceBootCommandKey: property(bootCommand),
            kPreferenceCursorStyleKey: property(cursorStyle),
            kPreferenceBlinkCursorKey: property(blinkCursor),
            kPreferenceHideStatusBarKey: property(hideStatusBar),
            kPreferenceShowMetersKey: property(showMeters),
            kPreferenceColumnKeysFollowProgramKey: property(columnKeysFollowProgram),
            kPreferenceColorSchemeKey: property(colorScheme),
            kPreferenceClaudeProxyKey: property(claudeProxy),
            kPreferenceClaudeProxyRegionKey: property(claudeProxyRegion),
            kPreferenceClaudeNoProxyKey: property(claudeNoProxy),
            kPreferenceCodexProxyKey: property(codexProxy),
            kPreferenceCodexProxyRegionKey: property(codexProxyRegion),
            kPreferenceCodexNoProxyKey: property(codexNoProxy),
            kPreferenceAgyProxyKey: property(agyProxy),
            kPreferenceAgyProxyRegionKey: property(agyProxyRegion),
            kPreferenceAgyNoProxyKey: property(agyNoProxy),
            kPreferenceClaudeUsesCodexProxyKey: property(claudeUsesCodexProxy),
            kPreferenceCodexUsesClaudeProxyKey: property(codexUsesClaudeProxy),
            kPreferenceAgyUsesClaudeProxyKey: property(agyUsesClaudeProxy),
            kPreferenceClaudeMemoryKey: property(claudeMemory),
            kPreferenceCodexMemoryKey: property(codexMemory),
            kPreferenceAgyMemoryKey: property(agyMemory),
            kPreferenceClaudeUsesCodexMemoryKey: property(claudeUsesCodexMemory),
            kPreferenceCodexUsesClaudeMemoryKey: property(codexUsesClaudeMemory),
            kPreferenceAgyUsesClaudeMemoryKey: property(agyUsesClaudeMemory),
            // This one is a little bit special, so it needs extra handling.
            // The backing property for this is intentionally underscored.
            kPreferenceThemeKey: @"userTheme",
        };
#undef property
        
        [self updateTheme];
        
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateTheme:) name:ThemesUpdatedNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateTheme:) name:ThemeUpdatedNotification object:nil];
    }
    return self;
}

// MARK: - Preference properties

// MARK: capsLockMapping
- (CapsLockMapping)capsLockMapping {
    return [_defaults integerForKey:kPreferenceCapsLockMappingKey];
}

- (void)setCapsLockMapping:(CapsLockMapping)capsLockMapping {
    [_defaults setInteger:capsLockMapping forKey:kPreferenceCapsLockMappingKey];
}

- (BOOL)validateCapsLockMapping:(id *)value error:(NSError **)error {
    if (![*value isKindOfClass:NSNumber.class]) {
        return NO;
    }
    int _value = [(NSNumber *)(*value) intValue];
    return _value >= __CapsLockMapFirst && _value < __CapsLockMapLast;
}

// MARK: optionMapping
- (OptionMapping)optionMapping {
    return [_defaults integerForKey:kPreferenceOptionMappingKey];
}

- (void)setOptionMapping:(OptionMapping)optionMapping {
    [_defaults setInteger:optionMapping forKey:kPreferenceOptionMappingKey];
}

- (BOOL)validateOptionMapping:(id *)value error:(NSError **)error {
    if (![*value isKindOfClass:NSNumber.class]) {
        return NO;
    }
    int _value = [(NSNumber *)(*value) intValue];
    return _value >= __OptionMapFirst && _value < __OptionMapLast;
}

// MARK: backtickMapEscape
- (BOOL)backtickMapEscape {
    return [_defaults boolForKey:kPreferenceBacktickEscapeKey];
}

- (void)setBacktickMapEscape:(BOOL)backtickMapEscape {
    [_defaults setBool:backtickMapEscape forKey:kPreferenceBacktickEscapeKey];
}

- (BOOL)validateBacktickMapEscape:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: hideExtraKeysWithExternalKeyboard
- (BOOL)hideExtraKeysWithExternalKeyboard {
    return [_defaults boolForKey:kPreferenceHideExtraKeysWithExternalKeyboardKey];
}

- (void)setHideExtraKeysWithExternalKeyboard:(BOOL)hideExtraKeysWithExternalKeyboard {
    [_defaults setBool:hideExtraKeysWithExternalKeyboard forKey:kPreferenceHideExtraKeysWithExternalKeyboardKey];
}

- (BOOL)validateHideExtraKeysWithExternalKeyboard:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: overrideControlSpace
- (BOOL)overrideControlSpace {
    return [_defaults boolForKey:kPreferenceOverrideControlSpaceKey];
}

- (void)setOverrideControlSpace:(BOOL)overrideControlSpace {
    [_defaults setBool:overrideControlSpace forKey:kPreferenceOverrideControlSpaceKey];
}

- (BOOL)validateOverrideControlSpace:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: fontSize
- (NSNumber *)fontSize {
    return [_defaults objectForKey:kPreferenceFontSizeKey];
}

- (void)setFontSize:(NSNumber *)fontSize {
    [_defaults setObject:fontSize forKey:kPreferenceFontSizeKey];
}

- (BOOL)validateFontSize:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: fontFamily
- (NSString *)fontFamily {
    return [_defaults objectForKey:kPreferenceFontFamilyKey];
}

- (void)setFontFamily:(NSString *)fontFamily {
    if (fontFamily) {
        [_defaults setObject:fontFamily forKey:kPreferenceFontFamilyKey];
    } else {
        [_defaults removeObjectForKey:kPreferenceFontFamilyKey];
    }
}

- (BOOL)validateFontFamily:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

- (NSString *)fontFamilyUserFacingName {
    return [self.fontFamily isEqualToString:kSystemMonospacedFontName] ? @"System" : self.fontFamily;
}

- (UIFont *)approximateFont {
    if ([self.fontFamily isEqualToString:kSystemMonospacedFontName]) {
        return [UIFont monospacedSystemFontOfSize:self.fontSize.doubleValue weight:UIFontWeightRegular];
    }
    UIFont *font = [UIFont fontWithName:self.fontFamily size:self.fontSize.doubleValue];
    return font ? font : [UIFont fontWithName:@"Menlo" size:self.fontSize.doubleValue];
}

// MARK: theme
- (void)setTheme:(Theme *)theme {
    _theme = theme;
    [_defaults setObject:theme.name forKey:kPreferenceThemeKey];
}

// These are provided because user theme validation is done with strings
- (NSString *)_userTheme {
    return self.theme.name;
}

- (void)_setUserTheme:(NSString *)userTheme {
    Theme *theme;
    if ((theme = [Theme themeForName:userTheme includingDefaultThemes:YES])) {
        self.theme = theme;
    } else {
        self.theme = Theme.defaultThemes.lastObject;
    }
}

- (BOOL)validateUserTheme:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

- (void)updateTheme:(NSNotification *)notification {
    if (notification.object) {
        [_defaults setValue:notification.object forKey:kPreferenceThemeKey];
    }
    [self updateTheme];
}

- (void)updateTheme {
    [self _setUserTheme:[_defaults valueForKey:kPreferenceThemeKey]];
}

// The terminal, keyboard and controls must agree about manual overrides
// even when the system has the opposite appearance.
- (BOOL)usesDarkPalette {
    return self.colorScheme == ColorSchemeMatchSystem ? self.class.systemThemeIsDark : self.colorScheme == ColorSchemeAlwaysDark;
}

- (Palette *)palette {
    return self.usesDarkPalette ? self.theme.darkPalette : self.theme.lightPalette;
}

- (NSDictionary<NSString *, id> *)terminalStyleWithPalette:(Palette *)palette {
    NSMutableDictionary<NSString *, id> *style = [@{
        @"fontFamily": self.fontFamily,
        @"fontSize": self.fontSize,
        @"foregroundColor": palette.foregroundColor,
        @"backgroundColor": palette.backgroundColor,
        @"blinkCursor": @(self.blinkCursor),
        @"minimumContrastRatio": @(UIAccessibilityDarkerSystemColorsEnabled() ? 4.5 : 1),
        @"cursorShape": self.cursorShapeName,
    } mutableCopy];
    if (palette.cursorColor)
        style[@"cursorColor"] = palette.cursorColor;
    if (palette.colorPaletteOverrides) {
        style[@"colorPaletteOverrides"] = palette.colorPaletteOverrides;
    }
    return style;
}

// MARK: shouldDisableDimming
- (BOOL)shouldDisableDimming {
    return [_defaults boolForKey:kPreferenceDisableDimmingKey];
}

- (void)setShouldDisableDimming:(BOOL)dim {
    [_defaults setBool:dim forKey:kPreferenceDisableDimmingKey];
}

- (BOOL)validateShouldDisableDimming:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: checkForUpdatesOnLogin
- (BOOL)checkForUpdatesOnLogin {
    return [_defaults boolForKey:kPreferenceCheckForUpdatesOnLoginKey];
}

- (void)setCheckForUpdatesOnLogin:(BOOL)enabled {
    [_defaults setBool:enabled forKey:kPreferenceCheckForUpdatesOnLoginKey];
}

- (BOOL)validateCheckForUpdatesOnLogin:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: launchCommand
- (NSArray<NSString *> *)launchCommand {
    return [_defaults stringArrayForKey:kPreferenceLaunchCommandKey];
}

- (void)setLaunchCommand:(NSArray<NSString *> *)launchCommand {
    [_defaults setObject:launchCommand forKey:kPreferenceLaunchCommandKey];
}

- (BOOL)validateLaunchCommand:(id *)value error:(NSError **)error {
    if (![*value isKindOfClass:NSArray.class]) {
        return NO;
    }
    for (id element in (NSArray *)(*value)) {
        if (![element isKindOfClass:NSString.class]) {
            return NO;
        }
    }
    return YES;
}

- (BOOL)hasChangedLaunchCommand {
    NSArray *defaultLaunchCommand = [[[NSUserDefaults alloc] initWithSuiteName:NSRegistrationDomain] stringArrayForKey:kPreferenceLaunchCommandKey];
    return ![self.launchCommand isEqual:defaultLaunchCommand];
}

// MARK: bootCommand
- (NSArray<NSString *> *)bootCommand {
    return [_defaults stringArrayForKey:kPreferenceBootCommandKey];
}

- (void)setBootCommand:(NSArray<NSString *> *)bootCommand {
    [_defaults setObject:bootCommand forKey:kPreferenceBootCommandKey];
}

- (BOOL)validateBootCommand:(id *)value error:(NSError **)error {
    if (![*value isKindOfClass:NSArray.class]) {
        return NO;
    }
    for (id element in (NSArray *)(*value)) {
        if (![element isKindOfClass:NSString.class]) {
            return NO;
        }
    }
    return YES;
}

// MARK: cursorStyle

- (CursorStyle)cursorStyle {
    return [_defaults integerForKey:kPreferenceCursorStyleKey];
}

- (void)setCursorStyle:(CursorStyle)cursorStyle {
    [_defaults setInteger:cursorStyle forKey:kPreferenceCursorStyleKey];
}

- (BOOL)validateCursorStyle:(id *)value error:(NSError **)error {
    if (![*value isKindOfClass:NSNumber.class]) {
        return NO;
    }
    int _value = [(NSNumber *)(*value) intValue];
    return _value >= __CursorStyleFirst && _value < __CursorStyleLast;
}

- (NSString *)cursorShapeName {
    switch (self.cursorStyle) {
        case CursorStyleBlock:
            return @"BLOCK";
        case CursorStyleBeam:
            return @"BEAM";
        case CursorStyleUnderline:
            return @"UNDERLINE";
        default:
            NSAssert(NO, @"Invalid cursor style");
            return nil;
    }
}

// MARK: blinkCursor

- (BOOL)blinkCursor {
    return [_defaults boolForKey:kPreferenceBlinkCursorKey];
}

- (void)setBlinkCursor:(BOOL)blinkCursor {
    [_defaults setBool:blinkCursor forKey:kPreferenceBlinkCursorKey];
}

- (BOOL)validateBlinkCursor:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: hideStatusBar
- (void)useFoldableStatusBarDefault {
    // Registration never replaces a choice made in Settings or the View menu.
    [_defaults registerDefaults:@{kPreferenceHideStatusBarKey: @YES}];
}

- (BOOL)hideStatusBar {
    return [_defaults boolForKey:kPreferenceHideStatusBarKey];
}

- (void)setHideStatusBar:(BOOL)showStatusBar {
    [_defaults setBool:showStatusBar forKey:kPreferenceHideStatusBarKey];
}

- (BOOL)validateHideStatusBar:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: showMeters
- (BOOL)showMeters {
    return [_defaults boolForKey:kPreferenceShowMetersKey];
}

- (void)setShowMeters:(BOOL)showMeters {
    [_defaults setBool:showMeters forKey:kPreferenceShowMetersKey];
}

- (BOOL)validateShowMeters:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: columnKeysFollowProgram
- (BOOL)columnKeysFollowProgram {
    return [_defaults boolForKey:kPreferenceColumnKeysFollowProgramKey];
}

- (void)setColumnKeysFollowProgram:(BOOL)columnKeysFollowProgram {
    [_defaults setBool:columnKeysFollowProgram forKey:kPreferenceColumnKeysFollowProgramKey];
}

- (BOOL)validateColumnKeysFollowProgram:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSNumber.class];
}

// MARK: colorScheme
- (ColorScheme)colorScheme {
    return [_defaults integerForKey:kPreferenceColorSchemeKey];
}

- (void)setColorScheme:(ColorScheme)colorScheme {
    [_defaults setInteger:colorScheme forKey:kPreferenceColorSchemeKey];
}

- (BOOL)validateColorScheme:(id *)value error:(NSError **)error {
    if (![*value isKindOfClass:NSNumber.class]) {
        return NO;
    }
    int _value = [(NSNumber *)(*value) intValue];
    return _value >= __ColorSchemeFirst && _value < __ColorSchemeLast;
}

// MARK: claudeProxy
- (NSString *)claudeProxy {
    return [_defaults stringForKey:kPreferenceClaudeProxyKey];
}

- (void)setClaudeProxy:(NSString *)claudeProxy {
    if (claudeProxy.length == 0) {
        [_defaults removeObjectForKey:kPreferenceClaudeProxyKey];
    } else {
        [_defaults setObject:claudeProxy forKey:kPreferenceClaudeProxyKey];
    }
}

- (BOOL)validateClaudeProxy:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

// MARK: claudeProxyRegion
- (NSString *)claudeProxyRegion {
    return [_defaults stringForKey:kPreferenceClaudeProxyRegionKey];
}

- (void)setClaudeProxyRegion:(NSString *)claudeProxyRegion {
    [_defaults setValue:claudeProxyRegion.length ? claudeProxyRegion : nil forKey:kPreferenceClaudeProxyRegionKey];
}

- (BOOL)validateClaudeProxyRegion:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

// MARK: claudeNoProxy
- (NSNumber *)claudeNoProxy {
    return [_defaults objectForKey:kPreferenceClaudeNoProxyKey];
}

- (void)setClaudeNoProxy:(NSNumber *)claudeNoProxy {
    [_defaults setValue:claudeNoProxy forKey:kPreferenceClaudeNoProxyKey];
}

// A JSON true or false, as claude-wrapper reads it
- (BOOL)validateClaudeNoProxy:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: codexProxy
- (NSString *)codexProxy {
    return [_defaults stringForKey:kPreferenceCodexProxyKey];
}

- (void)setCodexProxy:(NSString *)codexProxy {
    if (codexProxy.length == 0) {
        [_defaults removeObjectForKey:kPreferenceCodexProxyKey];
    } else {
        [_defaults setObject:codexProxy forKey:kPreferenceCodexProxyKey];
    }
}

- (BOOL)validateCodexProxy:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

// MARK: codexProxyRegion
- (NSString *)codexProxyRegion {
    return [_defaults stringForKey:kPreferenceCodexProxyRegionKey];
}

- (void)setCodexProxyRegion:(NSString *)codexProxyRegion {
    [_defaults setValue:codexProxyRegion.length ? codexProxyRegion : nil forKey:kPreferenceCodexProxyRegionKey];
}

- (BOOL)validateCodexProxyRegion:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

// MARK: codexNoProxy
- (NSNumber *)codexNoProxy {
    return [_defaults objectForKey:kPreferenceCodexNoProxyKey];
}

- (void)setCodexNoProxy:(NSNumber *)codexNoProxy {
    [_defaults setValue:codexNoProxy forKey:kPreferenceCodexNoProxyKey];
}

// A JSON true or false, as codex-wrapper reads it
- (BOOL)validateCodexNoProxy:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: agyProxy
- (NSString *)agyProxy {
    return [_defaults stringForKey:kPreferenceAgyProxyKey];
}

- (void)setAgyProxy:(NSString *)agyProxy {
    if (agyProxy.length == 0) {
        [_defaults removeObjectForKey:kPreferenceAgyProxyKey];
    } else {
        [_defaults setObject:agyProxy forKey:kPreferenceAgyProxyKey];
    }
}

- (BOOL)validateAgyProxy:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

// MARK: agyProxyRegion
- (NSString *)agyProxyRegion {
    return [_defaults stringForKey:kPreferenceAgyProxyRegionKey];
}

- (void)setAgyProxyRegion:(NSString *)agyProxyRegion {
    [_defaults setValue:agyProxyRegion.length ? agyProxyRegion : nil forKey:kPreferenceAgyProxyRegionKey];
}

- (BOOL)validateAgyProxyRegion:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

// MARK: agyNoProxy
- (NSNumber *)agyNoProxy {
    return [_defaults objectForKey:kPreferenceAgyNoProxyKey];
}

- (void)setAgyNoProxy:(NSNumber *)agyNoProxy {
    [_defaults setValue:agyNoProxy forKey:kPreferenceAgyNoProxyKey];
}

// A JSON true or false, as agy-wrapper reads it
- (BOOL)validateAgyNoProxy:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: claudeUsesCodexProxy
- (BOOL)claudeUsesCodexProxy {
    return [_defaults boolForKey:kPreferenceClaudeUsesCodexProxyKey];
}

- (void)setClaudeUsesCodexProxy:(BOOL)claudeUsesCodexProxy {
    [_defaults setBool:claudeUsesCodexProxy forKey:kPreferenceClaudeUsesCodexProxyKey];
}

- (BOOL)validateClaudeUsesCodexProxy:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: codexUsesClaudeProxy
- (BOOL)codexUsesClaudeProxy {
    return [_defaults boolForKey:kPreferenceCodexUsesClaudeProxyKey];
}

- (void)setCodexUsesClaudeProxy:(BOOL)codexUsesClaudeProxy {
    [_defaults setBool:codexUsesClaudeProxy forKey:kPreferenceCodexUsesClaudeProxyKey];
}

- (BOOL)validateCodexUsesClaudeProxy:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: agyUsesClaudeProxy
- (BOOL)agyUsesClaudeProxy {
    return [_defaults boolForKey:kPreferenceAgyUsesClaudeProxyKey];
}

- (void)setAgyUsesClaudeProxy:(BOOL)agyUsesClaudeProxy {
    [_defaults setBool:agyUsesClaudeProxy forKey:kPreferenceAgyUsesClaudeProxyKey];
}

- (BOOL)validateAgyUsesClaudeProxy:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: claudeMemory
- (NSDictionary<NSString *, NSString *> *)claudeMemory {
    return [_defaults dictionaryForKey:kPreferenceClaudeMemoryKey];
}

- (void)setClaudeMemory:(NSDictionary<NSString *, NSString *> *)claudeMemory {
    [_defaults setValue:claudeMemory forKey:kPreferenceClaudeMemoryKey];
}

- (BOOL)validateClaudeMemory:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSDictionary.class];
}

// MARK: codexMemory
- (NSDictionary<NSString *, NSString *> *)codexMemory {
    return [_defaults dictionaryForKey:kPreferenceCodexMemoryKey];
}

- (void)setCodexMemory:(NSDictionary<NSString *, NSString *> *)codexMemory {
    [_defaults setValue:codexMemory forKey:kPreferenceCodexMemoryKey];
}

- (BOOL)validateCodexMemory:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSDictionary.class];
}

// MARK: agyMemory
- (NSDictionary<NSString *, NSString *> *)agyMemory {
    return [_defaults dictionaryForKey:kPreferenceAgyMemoryKey];
}

- (void)setAgyMemory:(NSDictionary<NSString *, NSString *> *)agyMemory {
    [_defaults setValue:agyMemory forKey:kPreferenceAgyMemoryKey];
}

- (BOOL)validateAgyMemory:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSDictionary.class];
}

// MARK: claudeUsesCodexMemory
- (BOOL)claudeUsesCodexMemory {
    return [_defaults boolForKey:kPreferenceClaudeUsesCodexMemoryKey];
}

- (void)setClaudeUsesCodexMemory:(BOOL)claudeUsesCodexMemory {
    [_defaults setBool:claudeUsesCodexMemory forKey:kPreferenceClaudeUsesCodexMemoryKey];
}

- (BOOL)validateClaudeUsesCodexMemory:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: codexUsesClaudeMemory
- (BOOL)codexUsesClaudeMemory {
    NSNumber *value = [_defaults objectForKey:kPreferenceCodexUsesClaudeMemoryKey];
    return value == nil || value.boolValue;
}

- (void)setCodexUsesClaudeMemory:(BOOL)codexUsesClaudeMemory {
    [_defaults setBool:codexUsesClaudeMemory forKey:kPreferenceCodexUsesClaudeMemoryKey];
}

- (BOOL)validateCodexUsesClaudeMemory:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: agyUsesClaudeMemory
- (BOOL)agyUsesClaudeMemory {
    NSNumber *value = [_defaults objectForKey:kPreferenceAgyUsesClaudeMemoryKey];
    return value == nil || value.boolValue;
}

- (void)setAgyUsesClaudeMemory:(BOOL)agyUsesClaudeMemory {
    [_defaults setBool:agyUsesClaudeMemory forKey:kPreferenceAgyUsesClaudeMemoryKey];
}

- (BOOL)validateAgyUsesClaudeMemory:(id *)value error:(NSError **)error {
    return *value == (id)kCFBooleanTrue || *value == (id)kCFBooleanFalse;
}

// MARK: hostnameOverride
- (NSString *)hostnameOverride {
    return [_defaults stringForKey:kHostnameOverrideKey];
}

- (void)setHostnameOverride:(NSString *)hostnameOverride {
    [_defaults setValue:hostnameOverride forKey:kHostnameOverrideKey];
}

- (BOOL)validateHostnameOverride:(id *)value error:(NSError **)error {
    return [*value isKindOfClass:NSString.class];
}

- (NSString *)_hostnameOverride {
    return _hostnameIsOverridden ? self.hostnameOverride : nil;
}

+ (BOOL)systemThemeIsDark {
    switch (UIScreen.mainScreen.traitCollection.userInterfaceStyle) {
        case UIUserInterfaceStyleLight:
            return NO;
        case UIUserInterfaceStyleDark:
            return YES;
        default:
            break;
    }
    return NO;
}

- (BOOL)requestingDarkAppearance {
    return self.usesDarkPalette ? !self.theme.appearance.darkOverride : self.theme.appearance.lightOverride;
}

- (UIUserInterfaceStyle)userInterfaceStyle {
    return self.requestingDarkAppearance ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
}

- (UIKeyboardAppearance)keyboardAppearance {
    return self.requestingDarkAppearance ? UIKeyboardAppearanceDark : UIKeyboardAppearanceLight;
}

- (UIStatusBarStyle)statusBarStyle {
    return self.requestingDarkAppearance ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;
}

@end
