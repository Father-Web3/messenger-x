// FLSettings: switches shared by the app and its extensions, and a settings screen.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#import "FLSettings.h"
#import "FLLog.h"
#import "FLSideload.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <sys/utsname.h>

#pragma mark - Values

// Switches are read often (the feed checks them for every post), so the file is kept in memory
// and read again at most every two seconds. That's also how soon a change made in the app
// reaches an extension.
static os_unfair_lock gSettingsLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary *gSettingsCache;
static CFAbsoluteTime gSettingsReadAt;

static NSURL *FLSettingsFile(void) {
    NSURL *shared = FLSharedDirectory();
    return shared ? [shared URLByAppendingPathComponent:@"settings.plist"] : nil;
}

static NSDictionary *FLSettingsSnapshot(NSURL *file) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_lock(&gSettingsLock);
    NSDictionary *cached = gSettingsCache;
    BOOL fresh = cached && now - gSettingsReadAt < 2.0;
    os_unfair_lock_unlock(&gSettingsLock);
    if (fresh) return cached;
    NSDictionary *read = [NSDictionary dictionaryWithContentsOfURL:file] ?: @{};
    os_unfair_lock_lock(&gSettingsLock);
    gSettingsCache = read;
    gSettingsReadAt = now;
    os_unfair_lock_unlock(&gSettingsLock);
    return read;
}

static NSString *FLDefaultsKey(NSString *key) {
    return [@"FatherLab." stringByAppendingString:key];
}

BOOL FLSettingBool(NSString *key, BOOL fallback) {
    NSURL *file = FLSettingsFile();
    id value = file ? FLSettingsSnapshot(file)[key]
                    : [NSUserDefaults.standardUserDefaults objectForKey:FLDefaultsKey(key)];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : fallback;
}

void FLSetSettingBool(NSString *key, BOOL value) {
    NSURL *file = FLSettingsFile();
    if (file) {
        NSMutableDictionary *settings = [[NSDictionary dictionaryWithContentsOfURL:file] mutableCopy] ?: [NSMutableDictionary dictionary];
        settings[key] = @(value);
        [settings writeToURL:file atomically:YES];
        os_unfair_lock_lock(&gSettingsLock);
        gSettingsCache = [settings copy];
        gSettingsReadAt = CFAbsoluteTimeGetCurrent();
        os_unfair_lock_unlock(&gSettingsLock);
    } else {
        [NSUserDefaults.standardUserDefaults setBool:value forKey:FLDefaultsKey(key)];
    }
    FLLog(@"setting %@ turned %@", key, value ? @"on" : @"off");
}

#pragma mark - Rows and sections

typedef NS_ENUM(NSInteger, FLRowKind) { FLRowKindSwitch, FLRowKindInfo, FLRowKindAction };

@interface FLSettingsRow ()
@property (nonatomic) FLRowKind kind;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *key;
@property (nonatomic) BOOL fallback;
@property (nonatomic, copy) NSString *(^value)(void);
@property (nonatomic, copy) void (^action)(UIViewController *, UIView *);
@property (nonatomic, copy) NSString *symbol;      // SF Symbol shown before the title
@property (nonatomic, strong) UIColor *symbolColor;
@end

@implementation FLSettingsRow
+ (instancetype)switchRow:(NSString *)title key:(NSString *)key fallback:(BOOL)fallback {
    FLSettingsRow *row = [self new];
    row.kind = FLRowKindSwitch;
    row.title = title;
    row.key = key;
    row.fallback = fallback;
    return row;
}
+ (instancetype)infoRow:(NSString *)title value:(NSString *(^)(void))value {
    FLSettingsRow *row = [self new];
    row.kind = FLRowKindInfo;
    row.title = title;
    row.value = value;
    return row;
}
+ (instancetype)actionRow:(NSString *)title action:(void (^)(UIViewController *, UIView *))action {
    FLSettingsRow *row = [self new];
    row.kind = FLRowKindAction;
    row.title = title;
    row.action = action;
    return row;
}
@end

@interface FLSettingsSection ()
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *footer;
@property (nonatomic, copy) NSArray<FLSettingsRow *> *rows;
@end

@implementation FLSettingsSection
+ (instancetype)sectionWithTitle:(NSString *)title footer:(NSString *)footer rows:(NSArray<FLSettingsRow *> *)rows {
    FLSettingsSection *section = [self new];
    section.title = title;
    section.footer = footer;
    section.rows = rows;
    return section;
}
@end

#pragma mark - Screen

#pragma mark - Support

static NSString *const FLDonatePage = @"https://fatherlab.dev/donate";

FLSettingsSection *FLSupportSection(NSString *appName) {
    FLSettingsRow *donate = [FLSettingsRow actionRow:@"Support Father Lab" action:^(UIViewController *controller, UIView *sourceView) {
        NSURL *url = [NSURL URLWithString:FLDonatePage];
        if (!url) return;
        FLLog(@"opening the donate page");
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    }];
    donate.symbol = @"heart.fill";
    donate.symbolColor = UIColor.systemPinkColor;
    NSString *footer = [NSString stringWithFormat:@"%@ is free and stays free. Donations are optional, help keep it updated "
                                                  @"and don't unlock anything.", appName];
    return [FLSettingsSection sectionWithTitle:@"Support" footer:footer rows:@[ donate ]];
}

@interface FLSettingsViewController ()
@property (nonatomic, copy) NSArray<FLSettingsSection *> *sections;
@end

@implementation FLSettingsViewController

- (instancetype)initWithTitle:(NSString *)title sections:(NSArray<FLSettingsSection *> *)sections {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = title;
        _sections = [sections copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(done)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)done {
    [self dismissViewControllerAnimated:YES completion:^{
        FLCloseSettings();
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.sections[(NSUInteger)section].rows.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.sections[(NSUInteger)section].title;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.sections[(NSUInteger)section].footer;
}

- (FLSettingsRow *)rowAt:(NSIndexPath *)indexPath {
    return self.sections[(NSUInteger)indexPath.section].rows[(NSUInteger)indexPath.row];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    FLSettingsRow *row = [self rowAt:indexPath];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.textLabel.text = row.title;
    cell.textLabel.numberOfLines = 0;
    switch (row.kind) {
        case FLRowKindSwitch: {
            UISwitch *toggle = [UISwitch new];
            toggle.on = FLSettingBool(row.key, row.fallback);
            objc_setAssociatedObject(toggle, @selector(rowAt:), row.key, OBJC_ASSOCIATION_COPY_NONATOMIC);
            [toggle addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            break;
        }
        case FLRowKindInfo:
            cell.detailTextLabel.text = row.value ? row.value() : nil;
            cell.detailTextLabel.numberOfLines = 0;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            break;
        case FLRowKindAction:
            cell.textLabel.textColor = self.view.tintColor;
            if (row.symbol) {
                cell.imageView.image = [UIImage systemImageNamed:row.symbol];
                cell.imageView.tintColor = row.symbolColor ?: self.view.tintColor;
            }
            break;
    }
    return cell;
}

- (void)toggled:(UISwitch *)toggle {
    NSString *key = objc_getAssociatedObject(toggle, @selector(rowAt:));
    if (key) FLSetSettingBool(key, toggle.on);
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    FLSettingsRow *row = [self rowAt:indexPath];
    if (row.kind == FLRowKindAction && row.action) {
        row.action(self, [tableView cellForRowAtIndexPath:indexPath] ?: self.view);
    }
}

@end

#pragma mark - Two-finger press

// The settings screen opens in a window of its own above the app, so it shows up whatever the
// app's own screens are doing (loading, an error page, a sheet in the middle of animating).
static UIWindow *gSettingsWindow;

void FLCloseSettings(void) {
    UIWindow *window = gSettingsWindow;
    gSettingsWindow = nil;
    window.hidden = YES;
}

static UIWindowScene *FLSceneFor(UIWindow *window) {
    if (window.windowScene) return window.windowScene;
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)scene;
        if (!fallback) fallback = (UIWindowScene *)scene;
    }
    return fallback;
}

static void FLOpenSettings(UIViewController *(^make)(void), UIWindow *from) {
    if (gSettingsWindow || !make) return;
    UIWindowScene *scene = FLSceneFor(from);
    UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.windowLevel = UIWindowLevelAlert + 1;
    window.backgroundColor = UIColor.clearColor;
    UIViewController *host = [UIViewController new];
    host.view.backgroundColor = UIColor.clearColor;
    window.rootViewController = host;
    gSettingsWindow = window;
    [window makeKeyAndVisible];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:make()];
    navigation.modalPresentationStyle = UIModalPresentationFullScreen;
    [host presentViewController:navigation animated:YES completion:nil];
}

#pragma mark - Holding the Menu tab

// The app's bottom tab bar, if the touch is on it: a UITabBar, Messenger's MDSModernTabBar or
// one of Facebook's (FBTabBar, FBFloatingTabBar, FBNativeTabBar). It has to sit near the bottom of
// the window and span a good part of its width. Starts at `view` and walks up.
static UIView *FLBottomTabBar(UIView *view, UIWindow *window) {
    for (; view && view != window; view = view.superview) {
        if (![view isKindOfClass:UITabBar.class] && ![NSStringFromClass(view.class) hasSuffix:@"TabBar"]) continue;
        CGRect frame = [view convertRect:view.bounds toView:window];
        if (CGRectGetMaxY(frame) < CGRectGetHeight(window.bounds) - 200 || CGRectGetWidth(frame) < CGRectGetWidth(window.bounds) * 0.4) {
            continue;
        }
        return view;
    }
    return nil;
}

// Breadth-first through the bar's subviews: the outermost views `match` accepts.
static NSArray<UIView *> *FLFindViews(UIView *bar, BOOL (^match)(UIView *view)) {
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithArray:bar.subviews];
    NSUInteger visited = 0;
    while (queue.count && visited < 400) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        if (match(view)) {
            [found addObject:view];
        } else {
            [queue addObjectsFromArray:view.subviews];
        }
    }
    return found;
}

// The view of each tab in the bar.
static NSArray<UIView *> *FLTabViews(UIView *bar) {
    SEL items = @selector(items);
    SEL viewForItem = NSSelectorFromString(@"viewForItem:");      // Messenger's MDSModernTabBar
    SEL viewOfItem = NSSelectorFromString(@"viewOfTabBarItem:");  // Facebook's FBFloatingTabBar and FBNativeTabBar
    SEL itemForView = NSSelectorFromString(@"_itemForItemView:"); // Facebook's older FBTabBar
    SEL itemView = [bar respondsToSelector:viewForItem] ? viewForItem : [bar respondsToSelector:viewOfItem] ? viewOfItem : NULL;
    if (itemView && [bar respondsToSelector:items]) {
        NSMutableArray<UIView *> *views = [NSMutableArray array];
        id list = ((id (*)(id, SEL))objc_msgSend)(bar, items);
        if ([list isKindOfClass:NSArray.class]) {
            for (id item in list) {
                id view = ((id (*)(id, SEL, id))objc_msgSend)(bar, itemView, item);
                if ([view isKindOfClass:UIView.class]) [views addObject:view];
            }
        }
        if (views.count >= 2) return views;
    }
    if ([bar respondsToSelector:itemForView]) {
        NSArray<UIView *> *views = FLFindViews(bar, ^BOOL(UIView *view) {
            return ((id (*)(id, SEL, id))objc_msgSend)(bar, itemForView, view) != nil;
        });
        if (views.count >= 2) return views;
    }
    // Anything else, UIKit's own tab bar included: views that look like tab buttons.
    return FLFindViews(bar, ^BOOL(UIView *view) {
        NSString *name = NSStringFromClass(view.class);
        return [name containsString:@"TabBarButton"] || [name containsString:@"TabButton"] ||
               [name containsString:@"TabBarItemView"];
    });
}

// The bar the touch is on, when the touch is on the bar's last tab (Menu). Nil otherwise.
static UIView *FLMenuTabBarForTouch(UIGestureRecognizer *gesture) {
    UIWindow *window = [gesture.view isKindOfClass:UIWindow.class] ? (UIWindow *)gesture.view : gesture.view.window;
    if (!window) return nil;
    CGPoint point = [gesture locationInView:window];
    for (UIView *bar = FLBottomTabBar([window hitTest:point withEvent:nil], window); bar; bar = FLBottomTabBar(bar.superview, window)) {
        NSArray<UIView *> *tabs = FLTabViews(bar);
        if (tabs.count < 2) continue;
        BOOL rightToLeft = [UIView userInterfaceLayoutDirectionForSemanticContentAttribute:bar.semanticContentAttribute] ==
                           UIUserInterfaceLayoutDirectionRightToLeft;
        UIView *last = nil;
        CGFloat best = rightToLeft ? CGFLOAT_MAX : -CGFLOAT_MAX;
        for (UIView *tab in tabs) {
            if (tab.hidden || tab.alpha < 0.01 || !tab.window) continue;
            CGRect frame = [tab convertRect:tab.bounds toView:window];
            CGFloat edge = rightToLeft ? CGRectGetMinX(frame) : CGRectGetMaxX(frame);
            if (rightToLeft ? edge < best : edge > best) {
                best = edge;
                last = tab;
            }
        }
        if (!last) continue;
        CGRect area = CGRectInset([last convertRect:last.bounds toView:window], -4, -10);
        return CGRectContainsPoint(area, point) ? bar : nil;
    }
    return nil;
}

// For the diagnostics, when a hold near the bottom corner didn't count as the Menu tab: the class
// names of the views under the finger, innermost first, and how many tabs each bar-like view had.
// Class names only, never text. At most three times per launch.
static void FLLogMissedMenuHold(UIGestureRecognizer *gesture) {
    static NSUInteger logged;
    UIWindow *window = [gesture.view isKindOfClass:UIWindow.class] ? (UIWindow *)gesture.view : gesture.view.window;
    if (!window || logged >= 3) return;
    CGPoint point = [gesture locationInView:window];
    CGSize size = window.bounds.size;
    BOOL corner = point.y > size.height - 150 && (point.x > size.width * 0.7 || point.x < size.width * 0.3);
    if (!corner) return;
    logged++;
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    UIView *view = [window hitTest:point withEvent:nil];
    for (NSUInteger depth = 0; view && view != window && depth < 14; view = view.superview, depth++) {
        NSString *name = NSStringFromClass(view.class);
        if ([view isKindOfClass:UITabBar.class] || [name hasSuffix:@"TabBar"]) {
            CGRect frame = [view convertRect:view.bounds toView:window];
            name = [name stringByAppendingFormat:@" [%lu tabs, %.0fx%.0f at y %.0f]", (unsigned long)FLTabViews(view).count,
                    frame.size.width, frame.size.height, frame.origin.y];
        }
        [chain addObject:name];
    }
    FLLog(@"settings: hold near the bottom corner wasn't on a Menu tab; under the finger: %@",
          [chain componentsJoinedByString:@" < "]);
}

// Stops what the tab itself would do with the press (switching tabs, the account switcher):
// turning a gesture recognizer off and on again cancels it.
static void FLCancelTabGestures(UIView *bar, UIGestureRecognizer *except) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:bar];
    NSUInteger visited = 0;
    while (queue.count && visited < 400) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
            if (recognizer == except || !recognizer.enabled) continue;
            recognizer.enabled = NO;
            recognizer.enabled = YES;
        }
        [queue addObjectsFromArray:view.subviews];
    }
}

#pragma mark - Gestures

@interface FLSettingsGestureTarget : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, copy) UIViewController *(^make)(void);
@end

@implementation FLSettingsGestureTarget

static UIWindow *FLWindowOf(UIGestureRecognizer *gesture) {
    return [gesture.view isKindOfClass:UIWindow.class] ? (UIWindow *)gesture.view : gesture.view.window;
}

- (void)pressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    FLLog(@"settings: opened with two fingers");
    FLOpenSettings(self.make, FLWindowOf(gesture));
}

- (void)tabHeld:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIView *bar = FLMenuTabBarForTouch(gesture);
    if (!bar) return;
    FLCancelTabGestures(bar, gesture);
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    FLLog(@"settings: opened from the Menu tab (%@)", NSStringFromClass(bar.class));
    FLOpenSettings(self.make, FLWindowOf(gesture));
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gSettingsWindow) return NO;
    if (gesture.numberOfTouches == 1 && [gesture isKindOfClass:UILongPressGestureRecognizer.class] &&
        ((UILongPressGestureRecognizer *)gesture).numberOfTouchesRequired == 1) {
        if (FLMenuTabBarForTouch(gesture)) return YES;
        FLLogMissedMenuHold(gesture);
        return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

@end

void FLInstallSettingsGesture(UIViewController *(^make)(void)) {
    static FLSettingsGestureTarget *target;
    if (target) return;
    target = [FLSettingsGestureTarget new];
    target.make = make;
    // Every window the app shows gets both gestures, not only the main one: apps often put
    // loading and error screens in a window of their own.
    void (^attach)(NSNotification *) = ^(NSNotification *note) {
        UIWindow *window = note.object;
        if (![window isKindOfClass:UIWindow.class] || window == gSettingsWindow || objc_getAssociatedObject(window, &target)) return;
        UILongPressGestureRecognizer *twoFingers = [[UILongPressGestureRecognizer alloc] initWithTarget:target action:@selector(pressed:)];
        twoFingers.numberOfTouchesRequired = 2;
        twoFingers.minimumPressDuration = 0.8;
        twoFingers.allowableMovement = 30;
        twoFingers.cancelsTouchesInView = NO;
        twoFingers.delaysTouchesBegan = NO;
        twoFingers.delaysTouchesEnded = NO;
        twoFingers.delegate = target;
        [window addGestureRecognizer:twoFingers];
        // Holding the Menu tab. It only ever starts on that tab (gestureRecognizerShouldBegin:),
        // and then cancels the touch so the tab doesn't also react to it.
        UILongPressGestureRecognizer *menuTab = [[UILongPressGestureRecognizer alloc] initWithTarget:target action:@selector(tabHeld:)];
        menuTab.numberOfTouchesRequired = 1;
        menuTab.minimumPressDuration = 0.45;
        menuTab.allowableMovement = 12;
        menuTab.cancelsTouchesInView = YES;
        menuTab.delaysTouchesBegan = NO;
        menuTab.delaysTouchesEnded = NO;
        menuTab.delegate = target;
        [window addGestureRecognizer:menuTab];
        objc_setAssociatedObject(window, &target, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    };
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:attach];
    [center addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:attach];
}

#pragma mark - Sharing

void FLShareText(NSString *text, NSString *fileName, UIViewController *from, UIView *sourceView) {
    NSURL *file = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:fileName];
    [text writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[ file ] applicationActivities:nil];
    share.popoverPresentationController.sourceView = sourceView;
    share.popoverPresentationController.sourceRect = sourceView.bounds;
    [from presentViewController:share animated:YES completion:nil];
}

NSString *FLDeviceDescription(void) {
    struct utsname info;
    uname(&info);
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    return [NSString stringWithFormat:@"%s, iOS %ld.%ld.%ld", info.machine, (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
}

NSURL *FLSaveTextToDocuments(NSString *text, NSString *fileName) {
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    if (!documents) return nil;
    [NSFileManager.defaultManager createDirectoryAtURL:documents withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *file = [documents URLByAppendingPathComponent:fileName];
    return [text writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil] ? file : nil;
}
