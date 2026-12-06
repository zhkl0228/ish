//
//  AboutViewController.m
//  iSH
//
//  Created by Theodore Dubois on 9/23/18.
//

#import "AboutViewController.h"
#import "AppDelegate.h"
#import "BuiltinJIT.h"
#import "BuiltinJITViewController.h"
#import "CurrentRoot.h"
#import "TimeZoneViewController.h"
#import "AppGroup.h"
#import "Roots.h"
#import "UserPreferences.h"
#import "iOSFS.h"
#import "UIApplication+OpenURL.h"
#import "NSObject+SaneKVO.h"
#include "kernel/calls.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

typedef NS_ENUM(NSInteger, AgentMemoryKind) {
    AgentMemoryKindClaude,
    AgentMemoryKindCodex,
    AgentMemoryKindAgy,
};

@interface AboutViewController () <UIDocumentPickerDelegate>
@property (weak, nonatomic) IBOutlet UITableViewCell *capsLockMappingCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *themeCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *timeZoneCell;
@property (weak, nonatomic) IBOutlet UISwitch *disableDimmingSwitch;
@property (weak, nonatomic) IBOutlet UILabel *updateCheckLabel;
@property (weak, nonatomic) IBOutlet UISwitch *updateCheckSwitch;
@property (weak, nonatomic) IBOutlet UITextField *launchCommandField;
@property (weak, nonatomic) IBOutlet UITextField *bootCommandField;
@property (weak, nonatomic) IBOutlet UISegmentedControl *claudeProxyModeControl;
@property (weak, nonatomic) IBOutlet UITableViewCell *claudeProxyCell;
@property (weak, nonatomic) IBOutlet UITextField *claudeProxyField;
@property (weak, nonatomic) IBOutlet UITableViewCell *claudeProxyRegionCell;
@property (weak, nonatomic) IBOutlet UITextField *claudeProxyRegionField;
@property (weak, nonatomic) IBOutlet UISegmentedControl *codexProxyModeControl;
@property (weak, nonatomic) IBOutlet UITableViewCell *codexProxyCell;
@property (weak, nonatomic) IBOutlet UITextField *codexProxyField;
@property (weak, nonatomic) IBOutlet UITableViewCell *codexProxyRegionCell;
@property (weak, nonatomic) IBOutlet UITextField *codexProxyRegionField;
@property (weak, nonatomic) IBOutlet UISegmentedControl *agyProxyModeControl;
@property (weak, nonatomic) IBOutlet UITableViewCell *agyProxyCell;
@property (weak, nonatomic) IBOutlet UITextField *agyProxyField;
@property (weak, nonatomic) IBOutlet UITableViewCell *agyProxyRegionCell;
@property (weak, nonatomic) IBOutlet UITextField *agyProxyRegionField;
@property (weak, nonatomic) IBOutlet UISwitch *claudeUsesCodexProxySwitch;
@property (weak, nonatomic) IBOutlet UISwitch *codexUsesClaudeProxySwitch;
@property (weak, nonatomic) IBOutlet UISwitch *agyUsesClaudeProxySwitch;
@property (weak, nonatomic) IBOutlet UISwitch *claudeUsesCodexMemorySwitch;
@property (weak, nonatomic) IBOutlet UISwitch *codexUsesClaudeMemorySwitch;
@property (weak, nonatomic) IBOutlet UISwitch *agyUsesClaudeMemorySwitch;
@property (weak, nonatomic) IBOutlet UITableViewCell *claudeMemoryCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *removeClaudeMemoryCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *codexMemoryCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *removeCodexMemoryCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *agyMemoryCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *removeAgyMemoryCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *jitCell;

@property (weak, nonatomic) IBOutlet UITableViewCell *sendFeedback;
@property (weak, nonatomic) IBOutlet UITableViewCell *openGithub;
@property (weak, nonatomic) IBOutlet UITableViewCell *openFediverse;
@property (weak, nonatomic) IBOutlet UITableViewCell *openDiscord;

@property (weak, nonatomic) IBOutlet UITableViewCell *upgradeApkCell;
@property (weak, nonatomic) IBOutlet UILabel *upgradeApkLabel;
@property (weak, nonatomic) IBOutlet UIView *upgradeApkBadge;
@property (weak, nonatomic) IBOutlet UITableViewCell *exportContainerCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *resetMountsCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *resetRootfsCell;

@property (weak, nonatomic) IBOutlet UILabel *versionLabel;

@property (weak, nonatomic) IBOutlet NSLayoutConstraint *saddamHussein;

// What keyboardMoved: added to the table's bottom inset
@property CGFloat keyboardInset;
@property AgentMemoryKind importingMemory;

@end

// The segments of an agent's Proxy, as About.storyboard orders them
static const NSInteger kAgentProxyNone = 0;
static const NSInteger kAgentProxyHTTPS = 1;

// An agent's Proxy as chosen, or no segment; a URL without a choice is HTTPS
static NSInteger AgentProxyMode(NSNumber *noProxy, NSString *proxy) {
    if (noProxy == nil)
        return proxy != nil ? kAgentProxyHTTPS : UISegmentedControlNoSegment;
    return noProxy.boolValue ? kAgentProxyNone : kAgentProxyHTTPS;
}

static BOOL AgentProxyConfigured(NSNumber *noProxy, NSString *proxy) {
    if (noProxy != nil)
        return noProxy.boolValue || proxy != nil;
    return proxy != nil;
}

static BOOL HasCodexProxyConfiguration(void) {
    return AgentProxyConfigured(UserPreferences.shared.codexNoProxy, UserPreferences.shared.codexProxy);
}

static BOOL HasClaudeProxyConfiguration(void) {
    return AgentProxyConfigured(UserPreferences.shared.claudeNoProxy, UserPreferences.shared.claudeProxy);
}

static BOOL ClaudeUsesCodexProxy(void) {
    return UserPreferences.shared.claudeUsesCodexProxy && HasCodexProxyConfiguration();
}

static BOOL CodexUsesClaudeProxy(void) {
    return !UserPreferences.shared.claudeUsesCodexProxy &&
        UserPreferences.shared.codexUsesClaudeProxy && HasClaudeProxyConfiguration();
}

static BOOL AgyUsesClaudeProxy(void) {
    return UserPreferences.shared.agyUsesClaudeProxy && (ClaudeUsesCodexProxy() || HasClaudeProxyConfiguration());
}

static NSInteger ClaudeProxyMode(void) {
    if (ClaudeUsesCodexProxy())
        return AgentProxyMode(UserPreferences.shared.codexNoProxy, UserPreferences.shared.codexProxy);
    return AgentProxyMode(UserPreferences.shared.claudeNoProxy, UserPreferences.shared.claudeProxy);
}

static NSInteger CodexProxyMode(void) {
    if (CodexUsesClaudeProxy())
        return AgentProxyMode(UserPreferences.shared.claudeNoProxy, UserPreferences.shared.claudeProxy);
    return AgentProxyMode(UserPreferences.shared.codexNoProxy, UserPreferences.shared.codexProxy);
}

static NSInteger AgyProxyMode(void) {
    if (AgyUsesClaudeProxy())
        return ClaudeProxyMode();
    return AgentProxyMode(UserPreferences.shared.agyNoProxy, UserPreferences.shared.agyProxy);
}

static BOOL CodexUsesClaudeMemory(void) {
    return !UserPreferences.shared.claudeUsesCodexMemory && UserPreferences.shared.codexUsesClaudeMemory;
}

@implementation AboutViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.updateCheckLabel.text = NSLocalizedString(@"Check for Updates on Login", @"Switch for iSH release checks when a shell logs in");
    self.updateCheckSwitch.accessibilityLabel = self.updateCheckLabel.text;
    [self _updateUI];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(keyboardMoved:) name:UIKeyboardDidShowNotification object:nil];
    [center addObserver:self selector:@selector(keyboardMoved:) name:UIKeyboardDidChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(keyboardHidden:) name:UIKeyboardWillHideNotification object:nil];
    if (self.recoveryMode) {
        self.includeDebugPanel = YES;
        self.navigationItem.title = @"Recovery Mode";
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Exit"
                                                                                  style:UIBarButtonItemStyleDone
                                                                                 target:self
                                                                                 action:@selector(exitRecovery:)];
        self.navigationItem.leftBarButtonItem = nil;
    }
    // and when it was built: the same build installed again, an ipa made off
    // CI of changes not committed, is told apart by it (/proc/ish/version
    // says its commit too)
    char built[40];
    ish_build_time_text(built, sizeof(built));
    _versionLabel.text = [NSString stringWithFormat:@"iSH %@ (Build %@), built %s",
                          [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
                          [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"], built];

    [UserPreferences.shared observe:@[@"checkForUpdatesOnLogin", @"capsLockMapping", @"fontSize", @"launchCommand", @"bootCommand", @"claudeProxy", @"claudeProxyRegion", @"claudeNoProxy", @"codexProxy", @"codexProxyRegion", @"codexNoProxy", @"agyProxy", @"agyProxyRegion", @"agyNoProxy", @"claudeUsesCodexProxy", @"codexUsesClaudeProxy", @"agyUsesClaudeProxy", @"claudeMemory", @"codexMemory", @"agyMemory", @"claudeUsesCodexMemory", @"codexUsesClaudeMemory", @"agyUsesClaudeMemory"]
                            options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _updateUI];
        });
    }];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(_updateUI:) name:FsUpdatedNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(_updateUI:) name:BuiltinJITChangedNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.timeZoneCell.textLabel.text = NSLocalizedString(@"Time Zone", @"Guest time zone setting");
    self.timeZoneCell.detailTextLabel.text = FsTimeZoneName();
    self.timeZoneCell.userInteractionEnabled = !self.recoveryMode && AppDelegate.bootError == 0;
    self.timeZoneCell.textLabel.enabled = self.timeZoneCell.userInteractionEnabled;
    [self _updateUI];
}

- (void)updateViewConstraints {
    self.saddamHussein.constant = UIEdgeInsetsInsetRect(self.tableView.frame, self.tableView.adjustedContentInset).size.height;
    [super updateViewConstraints];
}

- (IBAction)dismiss:(id)sender {
    [self dismissViewControllerAnimated:self completion:nil];
}

- (void)exitRecovery:(id)sender {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"recovery"];
    exit(0);
}

- (void)_updateUI:(NSNotification *)notification {
    [self _updateUI];
}

- (void)_updateUI {
    NSAssert(NSThread.isMainThread, @"This method needs to be called on the main thread");
    self.updateCheckSwitch.on = UserPreferences.shared.checkForUpdatesOnLogin;
    self.disableDimmingSwitch.on = UserPreferences.shared.shouldDisableDimming;
    self.launchCommandField.text = [UserPreferences.shared.launchCommand componentsJoinedByString:@" "];
    self.bootCommandField.text = [UserPreferences.shared.bootCommand componentsJoinedByString:@" "];
    BOOL claudeUsesCodexProxy = ClaudeUsesCodexProxy();
    BOOL codexUsesClaudeProxy = CodexUsesClaudeProxy();
    BOOL agyUsesClaudeProxy = AgyUsesClaudeProxy();
    self.claudeUsesCodexProxySwitch.on = claudeUsesCodexProxy;
    self.codexUsesClaudeProxySwitch.on = codexUsesClaudeProxy;
    self.agyUsesClaudeProxySwitch.on = agyUsesClaudeProxy;
    self.claudeUsesCodexProxySwitch.enabled = HasCodexProxyConfiguration();
    self.codexUsesClaudeProxySwitch.enabled = HasClaudeProxyConfiguration();
    self.agyUsesClaudeProxySwitch.enabled = claudeUsesCodexProxy || HasClaudeProxyConfiguration();
    self.claudeProxyModeControl.enabled = !claudeUsesCodexProxy;
    self.claudeProxyField.enabled = !claudeUsesCodexProxy;
    self.claudeProxyRegionField.enabled = !claudeUsesCodexProxy;
    self.codexProxyModeControl.enabled = !codexUsesClaudeProxy;
    self.codexProxyField.enabled = !codexUsesClaudeProxy;
    self.codexProxyRegionField.enabled = !codexUsesClaudeProxy;
    self.agyProxyModeControl.enabled = !agyUsesClaudeProxy;
    self.agyProxyField.enabled = !agyUsesClaudeProxy;
    self.agyProxyRegionField.enabled = !agyUsesClaudeProxy;
    NSInteger claudeProxyMode = ClaudeProxyMode();
    self.claudeProxyModeControl.selectedSegmentIndex = claudeProxyMode;
    self.claudeProxyCell.hidden = claudeProxyMode != kAgentProxyHTTPS;
    self.claudeProxyRegionCell.hidden = self.claudeProxyCell.hidden;
    if (!self.claudeProxyRegionField.isFirstResponder)
        self.claudeProxyRegionField.text = claudeUsesCodexProxy ? UserPreferences.shared.codexProxyRegion : UserPreferences.shared.claudeProxyRegion;
    self.claudeProxyField.text = claudeUsesCodexProxy ? UserPreferences.shared.codexProxy : UserPreferences.shared.claudeProxy;
    NSInteger codexProxyMode = CodexProxyMode();
    self.codexProxyModeControl.selectedSegmentIndex = codexProxyMode;
    self.codexProxyCell.hidden = codexProxyMode != kAgentProxyHTTPS;
    self.codexProxyRegionCell.hidden = self.codexProxyCell.hidden;
    if (!self.codexProxyRegionField.isFirstResponder)
        self.codexProxyRegionField.text = codexUsesClaudeProxy ? UserPreferences.shared.claudeProxyRegion : UserPreferences.shared.codexProxyRegion;
    self.codexProxyField.text = codexUsesClaudeProxy ? UserPreferences.shared.claudeProxy : UserPreferences.shared.codexProxy;
    NSInteger agyProxyMode = AgyProxyMode();
    self.agyProxyModeControl.selectedSegmentIndex = agyProxyMode;
    self.agyProxyCell.hidden = agyProxyMode != kAgentProxyHTTPS;
    self.agyProxyRegionCell.hidden = self.agyProxyCell.hidden;
    if (!self.agyProxyRegionField.isFirstResponder)
        self.agyProxyRegionField.text = agyUsesClaudeProxy ? (claudeUsesCodexProxy ? UserPreferences.shared.codexProxyRegion : UserPreferences.shared.claudeProxyRegion) : UserPreferences.shared.agyProxyRegion;
    self.agyProxyField.text = agyUsesClaudeProxy ? (claudeUsesCodexProxy ? UserPreferences.shared.codexProxy : UserPreferences.shared.claudeProxy) : UserPreferences.shared.agyProxy;
    BOOL claudeUsesCodexMemory = UserPreferences.shared.claudeUsesCodexMemory;
    BOOL codexUsesClaudeMemory = CodexUsesClaudeMemory();
    BOOL agyUsesClaudeMemory = UserPreferences.shared.agyUsesClaudeMemory;
    self.claudeUsesCodexMemorySwitch.on = claudeUsesCodexMemory;
    self.codexUsesClaudeMemorySwitch.on = codexUsesClaudeMemory;
    self.agyUsesClaudeMemorySwitch.on = agyUsesClaudeMemory;
    self.claudeMemoryCell.hidden = claudeUsesCodexMemory;
    self.codexMemoryCell.hidden = codexUsesClaudeMemory;
    self.agyMemoryCell.hidden = agyUsesClaudeMemory;
    self.claudeMemoryCell.detailTextLabel.text = UserPreferences.shared.claudeMemory[@"name"] ?: @"Not imported";
    self.codexMemoryCell.detailTextLabel.text = UserPreferences.shared.codexMemory[@"name"] ?: @"Not imported";
    self.agyMemoryCell.detailTextLabel.text = UserPreferences.shared.agyMemory[@"name"] ?: @"Not imported";
    self.removeClaudeMemoryCell.hidden = claudeUsesCodexMemory || UserPreferences.shared.claudeMemory == nil;
    self.removeCodexMemoryCell.hidden = codexUsesClaudeMemory || UserPreferences.shared.codexMemory == nil;
    self.removeAgyMemoryCell.hidden = agyUsesClaudeMemory || UserPreferences.shared.agyMemory == nil;
    self.jitCell.detailTextLabel.text = BuiltinJIT.shared.translating ? @"Translating" : BuiltinJIT.shared.status;

    self.upgradeApkCell.userInteractionEnabled = FsNeedsRepositoryUpdate();
    self.upgradeApkLabel.enabled = FsNeedsRepositoryUpdate();
    self.upgradeApkBadge.hidden = !FsNeedsRepositoryUpdate();
    self.upgradeApkCell.hidden = !FsIsManaged();
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    if (cell == self.sendFeedback) {
        [UIApplication openURL:@"mailto:tblodt@icloud.com?subject=Feedback%20for%20iSH"];
    } else if (cell == self.openGithub) {
        [UIApplication openURL:@"https://github.com/zhkl0228/ish"];
    } else if (cell == self.openFediverse) {
        [UIApplication openURL:@"https://publ.ish.app/ish"];
    } else if (cell == self.openDiscord) {
        [UIApplication openURL:@"https://discord.gg/HFAXj44"];
    } else if (cell == self.claudeMemoryCell) {
        [self importClaudeMemory];
    } else if (cell == self.removeClaudeMemoryCell) {
        [self confirmRemoveClaudeMemory];
    } else if (cell == self.codexMemoryCell) {
        [self importCodexMemory];
    } else if (cell == self.removeCodexMemoryCell) {
        [self confirmRemoveCodexMemory];
    } else if (cell == self.agyMemoryCell) {
        [self importAgyMemory];
    } else if (cell == self.removeAgyMemoryCell) {
        [self confirmRemoveAgyMemory];
    } else if (cell == self.timeZoneCell) {
        [self.navigationController pushViewController:[TimeZoneViewController new] animated:YES];
    } else if (cell == self.jitCell) {
        [self.navigationController pushViewController:[BuiltinJITViewController new] animated:YES];
    } else if (cell == self.exportContainerCell) {
        // copy the files to the app container so they can be extracted from iTunes file sharing
        NSURL *container = ContainerURL();
        NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask][0];
        [NSFileManager.defaultManager removeItemAtURL:[documents URLByAppendingPathComponent:@"roots copy"] error:nil];
        [NSFileManager.defaultManager copyItemAtURL:[container URLByAppendingPathComponent:@"roots"]
                                              toURL:[documents URLByAppendingPathComponent:@"roots copy"]
                                              error:nil];
    } else if (cell == self.resetMountsCell) {
        iosfs_clear_all_bookmarks();
    } else if (cell == self.resetRootfsCell) {
        [self confirmResetRootfs];
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
}

// Upgrade Repositories only applies to upstream's roots, whose repositories
// iSH keeps (/ish/version); for any other filesystem, the built-in arm64 one
// included, the row is hidden rather than left disabled without a reason.
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    if (cell == self.upgradeApkCell && !FsIsManaged())
        return 0;
    if (cell == self.claudeMemoryCell && UserPreferences.shared.claudeUsesCodexMemory)
        return 0;
    if (cell == self.codexMemoryCell && CodexUsesClaudeMemory())
        return 0;
    if (cell == self.agyMemoryCell && UserPreferences.shared.agyUsesClaudeMemory)
        return 0;
    if (cell == self.removeClaudeMemoryCell && (UserPreferences.shared.claudeUsesCodexMemory || UserPreferences.shared.claudeMemory == nil))
        return 0;
    if (cell == self.removeCodexMemoryCell && (CodexUsesClaudeMemory() || UserPreferences.shared.codexMemory == nil))
        return 0;
    if (cell == self.removeAgyMemoryCell && (UserPreferences.shared.agyUsesClaudeMemory || UserPreferences.shared.agyMemory == nil))
        return 0;
    if ((cell == self.claudeProxyCell || cell == self.claudeProxyRegionCell) && ClaudeProxyMode() != kAgentProxyHTTPS)
        return 0;
    if ((cell == self.codexProxyCell || cell == self.codexProxyRegionCell) && CodexProxyMode() != kAgentProxyHTTPS)
        return 0;
    if ((cell == self.agyProxyCell || cell == self.agyProxyRegionCell) && AgyProxyMode() != kAgentProxyHTTPS)
        return 0;
    return [super tableView:tableView heightForRowAtIndexPath:indexPath];
}

// The section of Filesystems, Upgrade Repositories and Reset Rootfs, as
// About.storyboard orders them: after the general one and the JIT's
static const NSInteger kFilesystemsSection = 2;

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == kFilesystemsSection) {
        // Nothing to say about a filesystem whose repositories iSH does not
        // keep: its Upgrade Repositories row is hidden (heightForRow above).
        if (!FsIsManaged()) {
            return nil;
        } else if (!FsNeedsRepositoryUpdate()) {
            return [NSString stringWithFormat:@"The current filesystem is using %s, which is the latest version.", CURRENT_APK_VERSION_STRING];
        } else {
            return [NSString stringWithFormat:@"An upgrade to %s is available.", CURRENT_APK_VERSION_STRING];
        }
    }
    return [super tableView:tableView titleForFooterInSection:section];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    NSInteger sections = [super numberOfSectionsInTableView:tableView];
    if (!self.includeDebugPanel)
        sections--;
    return sections;
}

- (IBAction)updateCheckChanged:(UISwitch *)sender {
    UserPreferences.shared.checkForUpdatesOnLogin = sender.isOn;
}

- (IBAction)disableDimmingChanged:(id)sender {
    UserPreferences.shared.shouldDisableDimming = self.disableDimmingSwitch.on;
}

// UITableViewController keeps the field being edited above the keyboard, but
// not presented as a form sheet on a large screen (an unfolded foldable, an
// iPad): the keyboard covered the rows at the bottom, the agent proxies among
// them. What of the table the keyboard still covers is added to its bottom
// inset, and the field is scrolled into view.
- (void)keyboardMoved:(NSNotification *)notification {
    UIWindow *window = self.view.window;
    if (window == nil)
        return;
    CGRect keyboard = [window convertRect:[notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue]
                      fromCoordinateSpace:window.screen.coordinateSpace];
    CGRect table = [self.tableView convertRect:self.tableView.bounds toView:nil];
    CGFloat covered = CGRectGetHeight(CGRectIntersection(table, keyboard));
    // the bottom inset without this one's: the safe area's, and the table
    // controller's own for the keyboard when it gives one
    CGFloat others = self.tableView.adjustedContentInset.bottom - self.keyboardInset;
    CGFloat inset = MAX(0, covered - others);
    UIEdgeInsets contentInset = self.tableView.contentInset;
    contentInset.bottom += inset - self.keyboardInset;
    self.tableView.contentInset = contentInset;
    self.keyboardInset = inset;
    for (UITextField *field in @[self.claudeProxyField, self.claudeProxyRegionField, self.codexProxyField, self.codexProxyRegionField, self.agyProxyField, self.agyProxyRegionField, self.launchCommandField, self.bootCommandField]) {
        if (field.isFirstResponder)
            [self.tableView scrollRectToVisible:[self.tableView convertRect:field.bounds fromView:field] animated:YES];
    }
}

- (void)keyboardHidden:(NSNotification *)notification {
    UIEdgeInsets contentInset = self.tableView.contentInset;
    contentInset.bottom -= self.keyboardInset;
    self.tableView.contentInset = contentInset;
    self.keyboardInset = 0;
}

- (IBAction)textBoxSubmit:(id)sender {
    [sender resignFirstResponder];
}

- (IBAction)launchCommandChanged:(id)sender {
    UserPreferences.shared.launchCommand = [self.launchCommandField.text componentsSeparatedByString:@" "];
}

- (IBAction)bootCommandChanged:(id)sender {
    UserPreferences.shared.bootCommand = [self.bootCommandField.text componentsSeparatedByString:@" "];
}

- (IBAction)claudeProxyChanged:(id)sender {
    UserPreferences.shared.claudeProxy = self.claudeProxyField.text;
}

- (IBAction)claudeProxyRegionChanged:(UITextField *)sender {
    UserPreferences.shared.claudeProxyRegion = [sender.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// None, or HTTPS through the URL of the row it shows, which is kept when None
// is chosen: an URL being typed is set first. HTTPS without an URL yet is
// given the keyboard to type one.
- (IBAction)claudeProxyModeChanged:(id)sender {
    [self.view endEditing:YES];
    BOOL none = self.claudeProxyModeControl.selectedSegmentIndex == kAgentProxyNone;
    UserPreferences.shared.claudeNoProxy = @(none);
    [self _updateUI];
    if (!none && UserPreferences.shared.claudeProxy == nil)
        [self.claudeProxyField becomeFirstResponder];
}

- (IBAction)codexProxyChanged:(id)sender {
    UserPreferences.shared.codexProxy = self.codexProxyField.text;
}

- (IBAction)codexProxyRegionChanged:(UITextField *)sender {
    UserPreferences.shared.codexProxyRegion = [sender.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (IBAction)codexProxyModeChanged:(id)sender {
    [self.view endEditing:YES];
    BOOL none = self.codexProxyModeControl.selectedSegmentIndex == kAgentProxyNone;
    UserPreferences.shared.codexNoProxy = @(none);
    [self _updateUI];
    if (!none && UserPreferences.shared.codexProxy == nil)
        [self.codexProxyField becomeFirstResponder];
}

- (IBAction)agyProxyChanged:(id)sender {
    UserPreferences.shared.agyProxy = self.agyProxyField.text;
}

- (IBAction)agyProxyRegionChanged:(UITextField *)sender {
    UserPreferences.shared.agyProxyRegion = [sender.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (IBAction)agyProxyModeChanged:(id)sender {
    [self.view endEditing:YES];
    BOOL none = self.agyProxyModeControl.selectedSegmentIndex == kAgentProxyNone;
    UserPreferences.shared.agyNoProxy = @(none);
    [self _updateUI];
    if (!none && UserPreferences.shared.agyProxy == nil)
        [self.agyProxyField becomeFirstResponder];
}

- (IBAction)claudeUsesCodexProxyChanged:(id)sender {
    [self.view endEditing:YES];
    if (self.claudeUsesCodexProxySwitch.on)
        UserPreferences.shared.codexUsesClaudeProxy = NO;
    UserPreferences.shared.claudeUsesCodexProxy = self.claudeUsesCodexProxySwitch.on;
}

- (IBAction)codexUsesClaudeProxyChanged:(id)sender {
    [self.view endEditing:YES];
    if (self.codexUsesClaudeProxySwitch.on)
        UserPreferences.shared.claudeUsesCodexProxy = NO;
    UserPreferences.shared.codexUsesClaudeProxy = self.codexUsesClaudeProxySwitch.on;
}

- (IBAction)agyUsesClaudeProxyChanged:(id)sender {
    [self.view endEditing:YES];
    UserPreferences.shared.agyUsesClaudeProxy = self.agyUsesClaudeProxySwitch.on;
}

- (IBAction)claudeUsesCodexMemoryChanged:(id)sender {
    if (self.claudeUsesCodexMemorySwitch.on)
        UserPreferences.shared.codexUsesClaudeMemory = NO;
    UserPreferences.shared.claudeUsesCodexMemory = self.claudeUsesCodexMemorySwitch.on;
}

- (IBAction)codexUsesClaudeMemoryChanged:(id)sender {
    if (self.codexUsesClaudeMemorySwitch.on)
        UserPreferences.shared.claudeUsesCodexMemory = NO;
    UserPreferences.shared.codexUsesClaudeMemory = self.codexUsesClaudeMemorySwitch.on;
}

- (IBAction)agyUsesClaudeMemoryChanged:(id)sender {
    UserPreferences.shared.agyUsesClaudeMemory = self.agyUsesClaudeMemorySwitch.on;
}

// A global memory is text, of a few KB: the import is stored base64 in the
// defaults, which stop keeping a value past 4 MB
static const long long kAgentMemoryMaxBytes = 1024 * 1024;

- (void)importClaudeMemory {
    self.importingMemory = AgentMemoryKindClaude;
    [self pickGlobalMemory];
}

- (void)importCodexMemory {
    self.importingMemory = AgentMemoryKindCodex;
    [self pickGlobalMemory];
}

- (void)importAgyMemory {
    self.importingMemory = AgentMemoryKindAgy;
    [self pickGlobalMemory];
}

- (void)pickGlobalMemory {
    // a copy, as an import; markdown, which has no constant, by its extension
    // (nil only for an extension that is no valid one)
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeText, [UTType typeWithFilenameExtension:@"md"]] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)showImportFailure:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Import Failed"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    NSNumber *size;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    if (size.longLongValue > kAgentMemoryMaxBytes) {
        [self showImportFailure:[NSString stringWithFormat:@"%@ is %@; a global memory of at most %@ can be imported.",
                                 url.lastPathComponent,
                                 [NSByteCountFormatter stringFromByteCount:size.longLongValue countStyle:NSByteCountFormatterCountStyleFile],
                                 [NSByteCountFormatter stringFromByteCount:kAgentMemoryMaxBytes countStyle:NSByteCountFormatterCountStyleFile]]];
        return;
    }
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (data == nil) {
        [self showImportFailure:@"The selected file could not be read."];
        return;
    }
    NSDictionary<NSString *, NSString *> *memory = @{
        @"name": url.lastPathComponent,
        @"content": [data base64EncodedStringWithOptions:0],
    };
    switch (self.importingMemory) {
        case AgentMemoryKindClaude:
            UserPreferences.shared.claudeMemory = memory;
            break;
        case AgentMemoryKindCodex:
            UserPreferences.shared.codexMemory = memory;
            break;
        case AgentMemoryKindAgy:
            UserPreferences.shared.agyMemory = memory;
            break;
    }
}

- (void)confirmRemoveClaudeMemory {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Remove Claude Global Memory"
                                                                   message:@"The imported file will be removed. An unmodified guest copy will be removed the next time Claude starts."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
        UserPreferences.shared.claudeMemory = nil;
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmRemoveCodexMemory {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Remove Codex Global Memory"
                                                                   message:@"The imported file will be removed. An unmodified guest copy will be removed the next time Codex starts."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
        UserPreferences.shared.codexMemory = nil;
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmRemoveAgyMemory {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Remove Antigravity Global Memory"
                                                                   message:@"The imported file will be removed. An unmodified guest copy will be removed the next time Antigravity CLI starts."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
        UserPreferences.shared.agyMemory = nil;
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmResetRootfs {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset Rootfs"
                                                                   message:@"This will replace the current filesystem with the built-in one. Your files in /root and /home are kept; everything else is lost, including the packages you installed."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *_) {
        [self performResetRootfs];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performResetRootfs {
    [AppDelegate resetDefaultRootAndQuitOnViewController:self];
}

@end
