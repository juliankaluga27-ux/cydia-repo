// Strażnik – kontrola rodzicielska dla iOS 9 (SpringBoard).
// Blokada aplikacji kodem z 3 poziomami, limity czasu, godziny, przedłużanie czasu w granicach ustalonych przez admina.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <Security/Security.h>
#import "SZShared.h"
#import "SZAnchors.h"

@interface SBApplication : NSObject
- (NSString *)bundleIdentifier;
- (NSArray *)tags;
- (NSString *)displayName;
@end

@interface SpringBoard : UIApplication
- (SBApplication *)_accessibilityFrontMostApplication;
- (void)_simulateHomeButtonPress;
@end

@interface SBLockScreenManager : NSObject
+ (id)sharedInstance;
- (BOOL)isUILocked;
@end

@interface SBUIController : NSObject
+ (id)sharedInstance;
- (BOOL)clickedMenuButton;
- (BOOL)handleMenuButtonTap;
@end

@interface SBApplicationController : NSObject
+ (id)sharedInstance;
- (NSArray *)allApplications;
- (SBApplication *)applicationWithBundleIdentifier:(NSString *)bid;
@end

@interface SBIcon : NSObject
- (NSString *)applicationBundleID;
- (NSString *)displayName;
@end
@interface SBApplicationIcon : SBIcon
- (void)launchFromLocation:(int)location context:(id)context;
- (void)launchFromLocation:(int)location;
@end

typedef NS_ENUM(NSInteger, SZBlock) {
    SZBlockNone = 0,
    SZBlockAppLimit,
    SZBlockLevelLimit,
    SZBlockAppHours,
    SZBlockLevelHours,
};

typedef NS_ENUM(NSInteger, SZState) {
    SZStatePin = 0,
    SZStateBlocked,
    SZStateMinutes,
};

typedef NS_ENUM(NSInteger, SZPinPurpose) {
    SZPurposeUnlock = 0,
    SZPurposeExtend,
};

static NSDictionary *gConfig;
static NSMutableDictionary *gUsage;
static NSMutableDictionary *gSessions;   // bid → @{ @"level": n, @"last": t }
static CFAbsoluteTime gLastTick;
static CFAbsoluteTime gLastSave;
static BOOL gUsageDirty;
static BOOL gBypassLaunch;
static NSInteger gFailures;
static CFAbsoluteTime gLockoutUntil;

#pragma mark - Konfiguracja i użycie

static void SZLoadConfig(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:SZ_CONFIG_PATH];
    gConfig = d ?: @{};
}

static BOOL SZEnabled(void) {
    NSString *admin = gConfig[@"pins"][@"3"];
    return SZBool(gConfig[@"enabled"], YES) && [admin isKindOfClass:[NSString class]] && admin.length > 0;
}

static NSString *SZKey(NSInteger level) { return [NSString stringWithFormat:@"%ld", (long)level]; }

static NSDictionary *SZLevelCfg(NSInteger level) {
    NSDictionary *d = gConfig[@"levels"][SZKey(level)];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

static NSDictionary *SZAppRule(NSString *bid) {
    NSDictionary *d = bid ? gConfig[@"apps"][bid] : nil;
    return [d isKindOfClass:[NSDictionary class]] ? d : nil;
}

static NSInteger SZRequiredLevel(NSString *bid) {
    if (!bid || [bid isEqualToString:@"com.apple.springboard"]) return 0;
    NSInteger def = MAX(0, MIN(3, SZInt(gConfig[@"defaultLevel"], 0)));
    NSDictionary *rule = SZAppRule(bid);
    NSInteger l = rule ? SZInt(rule[@"level"], -1) : -1;
    if (l < 0) return def;
    return MIN(3, l);
}

static NSMutableDictionary *SZSub(NSString *key) {
    NSMutableDictionary *d = gUsage[key];
    if (![d isKindOfClass:[NSMutableDictionary class]]) {
        d = [d isKindOfClass:[NSDictionary class]] ? [d mutableCopy] : [NSMutableDictionary dictionary];
        gUsage[key] = d;
    }
    return d;
}

static void SZSaveUsage(void) {
    [gUsage writeToFile:SZ_USAGE_PATH atomically:YES];
    gUsageDirty = NO;
    gLastSave = CFAbsoluteTimeGetCurrent();
}

static void SZEnsureDay(void) {
    NSString *today = SZToday();
    if (!gUsage) {
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:SZ_USAGE_PATH];
        gUsage = [NSMutableDictionary dictionary];
        if ([saved[@"day"] isEqual:today]) {
            for (NSString *k in saved) {
                id v = saved[k];
                gUsage[k] = [v isKindOfClass:[NSDictionary class]] ? [v mutableCopy] : v;
            }
        }
    }
    if (![gUsage[@"day"] isEqual:today]) {
        [gUsage removeAllObjects];
        gUsage[@"day"] = today;
        gUsageDirty = YES;
    }
}

static double SZUsed(NSString *group, NSString *key) { return [SZSub(group)[key] doubleValue]; }
static void SZAdd(NSString *group, NSString *key, double v) {
    NSMutableDictionary *d = SZSub(group);
    d[key] = @([d[key] doubleValue] + v);
    gUsageDirty = YES;
}

// Czas dodany dziś w Ustawieniach przez admina.
static NSInteger SZConfigBonus(NSString *group, NSString *key) {
    NSDictionary *b = gConfig[@"bonus"];
    if (![b isKindOfClass:[NSDictionary class]] || ![b[@"day"] isEqual:SZToday()]) return 0;
    return SZInt(b[group][key], 0);
}

#pragma mark - Sesje i blokady

static NSInteger SZSessionLevel(NSString *bid, NSString *frontBid) {
    NSDictionary *s = gSessions[bid];
    if (!s) return -1;
    // "last" odświeża się co 0,5 s, gdy aplikacja jest na wierzchu; 5 s zapasu na animację otwierania.
    double grace = MAX(5.0, SZInt(gConfig[@"grace"], 1) * 60.0);
    if (CFAbsoluteTimeGetCurrent() - [s[@"last"] doubleValue] <= grace)
        return [s[@"level"] integerValue];
    [gSessions removeObjectForKey:bid];
    return -1;
}

static void SZSetSession(NSString *bid, NSInteger level) {
    if (!bid) return;
    gSessions[bid] = @{ @"level": @(level), @"last": @(CFAbsoluteTimeGetCurrent()) };
}

static SZBlock SZCheckBlock(NSString *bid, NSInteger sess) {
    if (sess >= 3) return SZBlockNone;
    double now = CFAbsoluteTimeGetCurrent();
    NSDictionary *rule = SZAppRule(bid);
    if (rule) {
        if (!SZInHours(rule) && [SZSub(@"hoursUntil")[bid] doubleValue] < now) return SZBlockAppHours;
        NSInteger limit = SZLimitToday(rule);
        if (limit != 0) {
            double allowed = (MAX(0, limit) + SZInt(SZSub(@"appBonus")[bid], 0) + SZConfigBonus(@"apps", bid)) * 60.0;
            if (SZUsed(@"apps", bid) >= allowed) return SZBlockAppLimit;
        }
    }
    if (sess == 1 || sess == 2) {
        NSString *lk = SZKey(sess);
        NSDictionary *lv = SZLevelCfg(sess);
        if (!SZInHours(lv) && [SZSub(@"hoursUntil")[[@"L" stringByAppendingString:lk]] doubleValue] < now) return SZBlockLevelHours;
        NSInteger limit = SZLimitToday(lv);
        if (limit != 0) {
            double allowed = (MAX(0, limit) + SZInt(SZSub(@"levelBonus")[lk], 0) + SZConfigBonus(@"levels", lk)) * 60.0;
            if (SZUsed(@"levels", lk) >= allowed) return SZBlockLevelLimit;
        }
    }
    return SZBlockNone;
}

static NSInteger SZLevelForPIN(NSString *pin) {
    NSString *h = SZHashPIN(pin);
    NSDictionary *pins = gConfig[@"pins"];
    for (NSInteger l = 3; l >= 1; l--) {
        NSString *stored = pins[SZKey(l)];
        if ([stored isKindOfClass:[NSString class]] && [stored isEqualToString:h]) return l;
    }
    return 0;
}

static NSString *SZAppName(NSString *bid) {
    SBApplication *app = [[%c(SBApplicationController) sharedInstance] applicationWithBundleIdentifier:bid];
    NSString *n = [app respondsToSelector:@selector(displayName)] ? [app displayName] : nil;
    return n.length ? n : bid;
}

static void SZGoHome(void) {
    UIApplication *a = [UIApplication sharedApplication];
    if ([a respondsToSelector:@selector(_simulateHomeButtonPress)]) {
        [(SpringBoard *)a _simulateHomeButtonPress];
        return;
    }
    id ui = [%c(SBUIController) sharedInstance];
    if ([ui respondsToSelector:@selector(clickedMenuButton)]) [ui clickedMenuButton];
    else if ([ui respondsToSelector:@selector(handleMenuButtonTap)]) [ui handleMenuButtonTap];
}

#pragma mark - Nakładka z klawiaturą kodu

@interface SZPadController : UIViewController
@property (nonatomic, copy) NSString *bid;
@property (nonatomic) BOOL launchMode;              // pokazana przy stuknięciu ikony (aplikacja jeszcze nie działa)
@property (nonatomic, copy) void (^onSuccess)(void);
- (void)showUnlockFor:(NSString *)bid level:(NSInteger)req launch:(BOOL)launch success:(void (^)(void))success;
- (void)showBlocked:(SZBlock)block bid:(NSString *)bid session:(NSInteger)sess launch:(BOOL)launch success:(void (^)(void))success;
@end

@interface SZOverlayWindow : UIWindow
@end
@implementation SZOverlayWindow
@end

static SZOverlayWindow *gWindow;
static SZPadController *gPad;
static __weak UIWindow *gPrevKey;

static BOOL SZOverlayVisible(void) { return gWindow && !gWindow.hidden; }

static void SZHideOverlay(void) {
    if (!gWindow) return;
    gWindow.hidden = YES;
    gPad.onSuccess = nil;
    UIWindow *prev = gPrevKey;
    if (prev && prev != gWindow && !prev.hidden) [prev makeKeyWindow];
}

@implementation SZPadController {
    UIView *_box;
    UILabel *_title;
    UILabel *_message;
    UILabel *_dots;
    UIView *_keypad;
    UIView *_actions;
    NSMutableString *_entry;
    SZState _state;
    SZPinPurpose _purpose;
    NSInteger _required;
    NSInteger _session;
    SZBlock _block;
    NSInteger _extendLevel;
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }

- (void)loadView {
    UIView *v = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    v.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.96];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = v;
    _entry = [NSMutableString string];

    CGFloat w = 300, h = 520;
    _box = [[UIView alloc] initWithFrame:CGRectMake((v.bounds.size.width - w) / 2, (v.bounds.size.height - h) / 2, w, h)];
    _box.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [v addSubview:_box];

    _title = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, 30)];
    _title.textColor = [UIColor whiteColor];
    _title.font = [UIFont boldSystemFontOfSize:22];
    _title.textAlignment = NSTextAlignmentCenter;
    _title.adjustsFontSizeToFitWidth = YES;
    [_box addSubview:_title];

    _message = [[UILabel alloc] initWithFrame:CGRectMake(0, 34, w, 62)];
    _message.textColor = [UIColor colorWithWhite:0.8 alpha:1];
    _message.font = [UIFont systemFontOfSize:15];
    _message.textAlignment = NSTextAlignmentCenter;
    _message.numberOfLines = 3;
    _message.adjustsFontSizeToFitWidth = YES;
    [_box addSubview:_message];

    _dots = [[UILabel alloc] initWithFrame:CGRectMake(0, 100, w, 30)];
    _dots.textColor = [UIColor whiteColor];
    _dots.font = [UIFont systemFontOfSize:26];
    _dots.textAlignment = NSTextAlignmentCenter;
    [_box addSubview:_dots];

    _keypad = [[UIView alloc] initWithFrame:CGRectMake(0, 138, w, 300)];
    [_box addSubview:_keypad];
    NSArray *keys = @[@"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"⌫", @"0", @"OK"];
    CGFloat bw = 80, bh = 66, gapX = (w - 3 * bw) / 2;
    for (NSUInteger i = 0; i < keys.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake((i % 3) * (bw + gapX), (i / 3) * (bh + 9), bw, bh);
        [b setTitle:keys[i] forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:30];
        b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
        b.layer.cornerRadius = 14;
        b.tag = i;
        [b addTarget:self action:@selector(keyTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_keypad addSubview:b];
    }

    _actions = [[UIView alloc] initWithFrame:CGRectMake(0, 446, w, 74)];
    [_box addSubview:_actions];
}

#pragma mark Wejścia

- (void)resetCommon:(NSString *)bid launch:(BOOL)launch success:(void (^)(void))success {
    [self view];
    self.bid = bid;
    self.launchMode = launch;
    self.onSuccess = success;
    [_entry setString:@""];
}

- (void)showUnlockFor:(NSString *)bid level:(NSInteger)req launch:(BOOL)launch success:(void (^)(void))success {
    [self resetCommon:bid launch:launch success:success];
    _required = req;
    _purpose = SZPurposeUnlock;
    _state = SZStatePin;
    [self render];
}

- (void)showBlocked:(SZBlock)block bid:(NSString *)bid session:(NSInteger)sess launch:(BOOL)launch success:(void (^)(void))success {
    [self resetCommon:bid launch:launch success:success];
    _block = block;
    _session = sess;
    _state = SZStateBlocked;
    [self render];
}

#pragma mark Rysowanie

- (UIButton *)actionButton:(NSString *)title frame:(CGRect)f sel:(SEL)sel tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = f;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:18];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    b.layer.cornerRadius = 12;
    b.tag = tag;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    [_actions addSubview:b];
    return b;
}

- (NSString *)blockText {
    NSString *app = SZAppName(self.bid);
    NSString *lvl = SZLevelName(gConfig, _session);
    switch (_block) {
        case SZBlockAppLimit:   return [NSString stringWithFormat:@"Dzisiejszy czas dla „%@” się skończył.", app];
        case SZBlockLevelLimit: return [NSString stringWithFormat:@"Poziom „%@” wykorzystał dzisiejszy czas.", lvl];
        case SZBlockAppHours:   return [NSString stringWithFormat:@"„%@” jest teraz poza dozwolonymi godzinami.", app];
        case SZBlockLevelHours: return [NSString stringWithFormat:@"Poziom „%@” jest teraz poza dozwolonymi godzinami.", lvl];
        default: return @"";
    }
}

- (void)updateDots {
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = 0; i < _entry.length; i++) [s appendString:i ? @" ●" : @"●"];
    _dots.text = s.length ? s : @" ";
}

- (void)render {
    for (UIView *v in [_actions.subviews copy]) [v removeFromSuperview];
    CGFloat w = _actions.bounds.size.width;
    _keypad.hidden = (_state != SZStatePin);
    _dots.hidden = (_state != SZStatePin);
    [self updateDots];

    if (_state == SZStatePin) {
        if (_purpose == SZPurposeUnlock) {
            _title.text = SZAppName(self.bid);
            _message.text = [NSString stringWithFormat:@"Wpisz kod poziomu „%@” lub wyższego.", SZLevelName(gConfig, _required)];
        } else {
            _title.text = @"Dodaj czas";
            _message.text = @"Wpisz kod osoby, która może dodać czas.";
        }
        [self actionButton:@"Anuluj" frame:CGRectMake(0, 10, w, 54) sel:@selector(cancelTapped:) tag:0];
    } else if (_state == SZStateBlocked) {
        _title.text = @"Zablokowane";
        _message.text = [self blockText];
        CGFloat half = (w - 10) / 2;
        [self actionButton:@"Wyjdź" frame:CGRectMake(0, 10, half, 54) sel:@selector(cancelTapped:) tag:0];
        [self actionButton:@"Dodaj czas" frame:CGRectMake(half + 10, 10, half, 54) sel:@selector(extendTapped:) tag:0];
    } else {
        [self renderMinutes];
    }
}

- (NSInteger)extendQuota {
    if (_extendLevel >= 3) return 240;
    NSDictionary *lv = SZLevelCfg(_extendLevel);
    NSInteger max = MAX(0, SZInt(lv[@"maxExtend"], 0));
    NSInteger used = SZInt(SZSub(@"extended")[SZKey(_extendLevel)], 0);
    return MAX(0, max - used);
}

- (void)renderMinutes {
    _title.text = @"Ile czasu dodać?";
    NSInteger quota = [self extendQuota];
    if (_extendLevel >= 3) {
        _message.text = @"Admin: wybierz czas albo otwórz bez limitu.";
    } else {
        _message.text = [NSString stringWithFormat:@"„%@” może dziś dodać jeszcze %@.", SZLevelName(gConfig, _extendLevel), SZFormatMinutes(quota)];
    }
    // Przyciski z minutami na miejscu klawiatury.
    _keypad.hidden = NO;
    for (UIView *v in [_keypad.subviews copy]) v.hidden = YES;
    NSMutableArray *opts = [NSMutableArray array];
    for (NSNumber *n in @[@5, @10, @15, @30, @60, @120]) if (n.integerValue <= quota) [opts addObject:n];
    if (quota > 0 && quota < 120 && ![opts containsObject:@(quota)]) [opts addObject:@(quota)];
    NSInteger i = 0;
    for (NSNumber *n in opts) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake((i % 2) * 155, (i / 2) * 70, 145, 60);
        [b setTitle:[@"+ " stringByAppendingString:SZFormatMinutes(n.integerValue)] forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:22];
        b.backgroundColor = [UIColor colorWithRed:0.15 green:0.45 blue:0.3 alpha:0.9];
        b.layer.cornerRadius = 12;
        b.tag = n.integerValue;
        [b addTarget:self action:@selector(minutesTapped:) forControlEvents:UIControlEventTouchUpInside];
        [b setAccessibilityIdentifier:@"szMinutes"];
        [_keypad addSubview:b];
        i++;
    }
    CGFloat w = _actions.bounds.size.width;
    if (_extendLevel >= 3) {
        CGFloat half = (w - 10) / 2;
        [self actionButton:@"Anuluj" frame:CGRectMake(0, 10, half, 54) sel:@selector(cancelTapped:) tag:0];
        [self actionButton:@"Bez limitu" frame:CGRectMake(half + 10, 10, half, 54) sel:@selector(adminOpenTapped:) tag:0];
    } else {
        [self actionButton:@"Anuluj" frame:CGRectMake(0, 10, w, 54) sel:@selector(cancelTapped:) tag:0];
    }
}

- (void)restoreKeypad {
    for (UIView *v in [_keypad.subviews copy]) {
        if ([v.accessibilityIdentifier isEqualToString:@"szMinutes"]) [v removeFromSuperview];
        else v.hidden = NO;
    }
}

- (void)flash:(NSString *)text {
    _message.text = text;
    _message.textColor = [UIColor colorWithRed:1 green:0.45 blue:0.4 alpha:1];
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    a.fromValue = @(-12); a.toValue = @(12); a.duration = 0.06; a.autoreverses = YES; a.repeatCount = 3;
    [_dots.layer addAnimation:a forKey:@"shake"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        _message.textColor = [UIColor colorWithWhite:0.8 alpha:1];
    });
}

#pragma mark Akcje

- (void)keyTapped:(UIButton *)b {
    if (_state != SZStatePin) return;
    NSInteger t = b.tag;
    if (t == 9) { if (_entry.length) [_entry deleteCharactersInRange:NSMakeRange(_entry.length - 1, 1)]; }
    else if (t == 11) { [self submit]; return; }
    else if (_entry.length < SZ_MAX_PIN) [_entry appendString:(t == 10 ? @"0" : [NSString stringWithFormat:@"%ld", (long)t + 1])];
    [self updateDots];
}

- (void)finishSuccess {
    void (^cb)(void) = self.onSuccess;
    SZHideOverlay();
    if (cb) cb();
}

- (void)cancelTapped:(id)sender {
    BOOL launch = self.launchMode;
    if (_state == SZStateMinutes || (_state == SZStatePin && _purpose == SZPurposeExtend)) {
        [self restoreKeypad];
        _state = SZStateBlocked;
        [_entry setString:@""];
        [self render];
        return;
    }
    SZHideOverlay();
    if (!launch) SZGoHome();
}

- (void)extendTapped:(id)sender {
    [self restoreKeypad];
    _purpose = SZPurposeExtend;
    _state = SZStatePin;
    [_entry setString:@""];
    [self render];
}

- (void)submit {
    double now = CFAbsoluteTimeGetCurrent();
    if (now < gLockoutUntil) {
        [self flash:[NSString stringWithFormat:@"Za dużo prób. Spróbuj za %d s.", (int)(gLockoutUntil - now) + 1]];
        [_entry setString:@""]; [self updateDots];
        return;
    }
    if (_entry.length < SZ_MIN_PIN) { [self flash:@"Kod ma co najmniej 4 cyfry."]; return; }
    NSInteger lvl = SZLevelForPIN(_entry);
    [_entry setString:@""];
    [self updateDots];
    if (lvl == 0) {
        gFailures++;
        if (gFailures >= 5) { gLockoutUntil = now + 60; gFailures = 0; [self flash:@"Za dużo prób. Poczekaj minutę."]; }
        else [self flash:@"Błędny kod."];
        return;
    }
    gFailures = 0;

    if (_purpose == SZPurposeUnlock) {
        if (lvl < _required) { [self flash:@"Ten kod ma za niski poziom."]; return; }
        SZSetSession(self.bid, lvl);
        SZBlock block = SZCheckBlock(self.bid, lvl);
        if (block != SZBlockNone) {
            _block = block; _session = lvl; _state = SZStateBlocked;
            [self render];
            return;
        }
        [self finishSuccess];
        return;
    }

    // Dodawanie czasu
    if (![self level:lvl mayExtend:_block]) return;
    _extendLevel = lvl;
    if (lvl < 3 && [self extendQuota] <= 0) { [self flash:@"Ten poziom wykorzystał dziś limit dodawania czasu."]; return; }
    _state = SZStateMinutes;
    [self render];
}

- (BOOL)level:(NSInteger)lvl mayExtend:(SZBlock)block {
    if (lvl >= 3) return YES;
    NSDictionary *lv = SZLevelCfg(lvl);
    NSDictionary *rule = SZAppRule(self.bid);
    switch (block) {
        case SZBlockAppLimit: {
            NSInteger need = MAX(1, SZInt(rule[@"extendLevel"], 1));
            if (lvl < need) { [self flash:[NSString stringWithFormat:@"Czas tej aplikacji może dodać poziom „%@” lub wyższy.", SZLevelName(gConfig, need)]]; return NO; }
            if (!SZBool(lv[@"canExtend"], NO)) { [self flash:@"Ten poziom nie może dodawać czasu."]; return NO; }
            return YES;
        }
        case SZBlockLevelLimit:
            if (lvl < _session) { [self flash:@"Potrzebny kod co najmniej tego samego poziomu."]; return NO; }
            if (!SZBool(lv[@"canExtend"], NO)) { [self flash:@"Ten poziom nie może dodawać czasu."]; return NO; }
            return YES;
        case SZBlockAppHours:
        case SZBlockLevelHours:
            if (block == SZBlockLevelHours && lvl < _session) { [self flash:@"Potrzebny kod co najmniej tego samego poziomu."]; return NO; }
            if (!SZBool(lv[@"canHours"], NO)) { [self flash:@"Ten poziom nie może odblokować poza godzinami."]; return NO; }
            return YES;
        default:
            return NO;
    }
}

- (void)minutesTapped:(UIButton *)b {
    NSInteger m = b.tag;
    if (_extendLevel < 3) {
        m = MIN(m, [self extendQuota]);
        if (m <= 0) return;
        SZAdd(@"extended", SZKey(_extendLevel), m);
    }
    switch (_block) {
        case SZBlockAppLimit: {
            // Dzień zablokowany limitem 0 lub wyczerpany: dodaj tyle, by było m minut od teraz.
            NSDictionary *rule = SZAppRule(self.bid);
            NSInteger limit = MAX(0, SZLimitToday(rule));
            double used = SZUsed(@"apps", self.bid) / 60.0;
            NSInteger bonus = SZInt(SZSub(@"appBonus")[self.bid], 0) + SZConfigBonus(@"apps", self.bid);
            NSInteger missing = MAX(0, (NSInteger)ceil(used) - limit - bonus);
            SZAdd(@"appBonus", self.bid, missing + m);
            break;
        }
        case SZBlockLevelLimit: {
            NSString *lk = SZKey(_session);
            NSInteger limit = MAX(0, SZLimitToday(SZLevelCfg(_session)));
            double used = SZUsed(@"levels", lk) / 60.0;
            NSInteger bonus = SZInt(SZSub(@"levelBonus")[lk], 0) + SZConfigBonus(@"levels", lk);
            NSInteger missing = MAX(0, (NSInteger)ceil(used) - limit - bonus);
            SZAdd(@"levelBonus", lk, missing + m);
            break;
        }
        case SZBlockAppHours:
            SZSub(@"hoursUntil")[self.bid] = @(CFAbsoluteTimeGetCurrent() + m * 60.0);
            break;
        case SZBlockLevelHours:
            SZSub(@"hoursUntil")[[@"L" stringByAppendingString:SZKey(_session)]] = @(CFAbsoluteTimeGetCurrent() + m * 60.0);
            break;
        default: break;
    }
    gUsageDirty = YES;
    SZSaveUsage();
    [self restoreKeypad];
    SZBlock next = SZCheckBlock(self.bid, _session);
    if (next != SZBlockNone) { _block = next; _state = SZStateBlocked; [self render]; return; }
    [self finishSuccess];
}

- (void)adminOpenTapped:(id)sender {
    [self restoreKeypad];
    SZSetSession(self.bid, 3);
    [self finishSuccess];
}

@end

static void SZPresent(void (^configure)(SZPadController *pad)) {
    if (!gWindow) {
        gWindow = [[SZOverlayWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        gWindow.windowLevel = UIWindowLevelStatusBar + 100;
        gWindow.backgroundColor = [UIColor clearColor];
        gPad = [SZPadController new];
        gWindow.rootViewController = gPad;
    }
    configure(gPad);
    if (gWindow.hidden || !gPrevKey) {
        UIWindow *key = [UIApplication sharedApplication].keyWindow;
        if (key != gWindow) gPrevKey = key;
    }
    gWindow.hidden = NO;
    [gWindow makeKeyAndVisible];
}

#pragma mark - Synchronizacja ze zdalnym panelem

static NSURLSession *gURLSession;
static BOOL gSyncing;
static CFAbsoluteTime gLastSync;
static NSArray *gAppsCache;
static CFAbsoluteTime gAppsCacheTime;

@interface SZSyncDelegate : NSObject <NSURLSessionDelegate>
@end

@implementation SZSyncDelegate

static BOOL SZTrustOK(SecTrustRef trust) {
    SecTrustResultType res = kSecTrustResultInvalid;
    if (SecTrustEvaluate(trust, &res) != errSecSuccess) return NO;
    return res == kSecTrustResultProceed || res == kSecTrustResultUnspecified;
}

- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))done {
    if (![challenge.protectionSpace.authenticationMethod isEqualToString:@"NSURLAuthenticationMethodServerTrust"]) {
        done(NSURLSessionAuthChallengePerformDefaultHandling, nil);
        return;
    }
    SecTrustRef trust = challenge.protectionSpace.serverTrust;
    if (!SZTrustOK(trust)) {
        // iOS 9 nie zna nowych certyfikatów głównych Let's Encrypt – dodajemy je obok systemowych.
        NSMutableArray *anchors = [NSMutableArray array];
        for (NSData *der in SZAnchorData()) {
            SecCertificateRef c = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
            if (c) { [anchors addObject:(__bridge_transfer id)c]; }
        }
        SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)anchors);
        SecTrustSetAnchorCertificatesOnly(trust, false);
        if (!SZTrustOK(trust)) { done(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil); return; }
    }
    done(NSURLSessionAuthChallengeUseCredential, [NSClassFromString(@"NSURLCredential") credentialForTrust:trust]);
}

@end

static NSArray *SZInstalledApps(void) {
    double now = CFAbsoluteTimeGetCurrent();
    if (gAppsCache && now - gAppsCacheTime < 1800) return gAppsCache;
    id ctl = [%c(SBApplicationController) sharedInstance];
    NSArray *all = [ctl respondsToSelector:@selector(allApplications)] ? [ctl allApplications] : nil;
    NSMutableArray *out = [NSMutableArray array];
    for (SBApplication *app in all) {
        NSString *bid = [app bundleIdentifier];
        if (!bid.length) continue;
        if ([app respondsToSelector:@selector(tags)] && [[app tags] containsObject:@"hidden"]) continue;
        NSString *name = [app respondsToSelector:@selector(displayName)] ? [app displayName] : nil;
        [out addObject:@{ @"bid": bid, @"name": name.length ? name : bid }];
    }
    gAppsCache = out;
    gAppsCacheTime = now;
    return out;
}

static void SZWriteStatus(NSString *error) {
    NSMutableDictionary *st = [[NSDictionary dictionaryWithContentsOfFile:SZ_REMOTE_STATUS_PATH] mutableCopy] ?: [NSMutableDictionary dictionary];
    st[@"attempt"] = [NSDate date];
    if (error) st[@"error"] = error;
    else { [st removeObjectForKey:@"error"]; st[@"ok"] = [NSDate date]; }
    [st writeToFile:SZ_REMOTE_STATUS_PATH atomically:YES];
}

static void SZSync(void) {
    if (gSyncing) return;
    NSDictionary *remote = [NSDictionary dictionaryWithContentsOfFile:SZ_REMOTE_PATH];
    if (!SZBool(remote[@"enabled"], NO)) return;
    NSString *device = remote[@"device"], *token = remote[@"token"];
    if (![device isKindOfClass:[NSString class]] || ![token isKindOfClass:[NSString class]] || device.length != 8 || token.length != 64) return;
    NSString *server = [remote[@"server"] isKindOfClass:[NSString class]] && [remote[@"server"] length] ? remote[@"server"] : SZ_DEFAULT_SERVER;
    while ([server hasSuffix:@"/"]) server = [server substringToIndex:server.length - 1];
    NSURL *url = [NSURL URLWithString:[server stringByAppendingString:@"/api.php"]];
    if (!url || ![url.scheme isEqualToString:@"https"]) { SZWriteStatus(@"Adres serwera musi zaczynać się od https://"); return; }

    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    body[@"action"] = @"sync";
    body[@"device"] = device;
    body[@"token"] = token;
    body[@"version"] = SZ_VERSION;
    NSInteger rev = SZInt(gConfig[@"rev"], 0);
    body[@"rev"] = @(rev);
    NSString *admin = gConfig[@"pins"][@"3"];
    if ([admin isKindOfClass:[NSString class]] && admin.length) body[@"config"] = gConfig;
    if (gUsage) body[@"usage"] = [gUsage copy];
    body[@"apps"] = SZInstalledApps();
    NSData *json = [NSJSONSerialization isValidJSONObject:body] ? [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL] : nil;
    if (!json) { SZWriteStatus(@"Nie udało się przygotować danych."); return; }

    if (!gURLSession) {
        // Klasy sieciowe przez NSClassFromString: na iOS 9 leżą w CFNetwork, a SDK 10.3 przypisuje je do Foundation.
        NSURLSessionConfiguration *c = [NSClassFromString(@"NSURLSessionConfiguration") ephemeralSessionConfiguration];
        c.timeoutIntervalForRequest = 20;
        c.timeoutIntervalForResource = 40;
        c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        gURLSession = [NSClassFromString(@"NSURLSession") sessionWithConfiguration:c delegate:[SZSyncDelegate new] delegateQueue:nil];
    }
    NSMutableURLRequest *req = [NSClassFromString(@"NSMutableURLRequest") requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.HTTPBody = json;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[@"Straznik/" stringByAppendingString:SZ_VERSION] forHTTPHeaderField:@"User-Agent"];

    gSyncing = YES;
    gLastSync = CFAbsoluteTimeGetCurrent();
    [[gURLSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSDictionary *r = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            gSyncing = NO;
            if (err || ![r isKindOfClass:[NSDictionary class]]) {
                SZWriteStatus(err ? err.localizedDescription : [NSString stringWithFormat:@"Serwer odpowiedział kodem %ld.", (long)[(NSHTTPURLResponse *)resp statusCode]]);
                return;
            }
            if (!SZBool(r[@"ok"], NO)) {
                SZWriteStatus([r[@"error"] isKindOfClass:[NSString class]] ? r[@"error"] : @"Błąd serwera.");
                return;
            }
            NSDictionary *cfg = SZNormalize(r[@"config"]);
            if ([cfg isKindOfClass:[NSDictionary class]] && [cfg[@"pins"][@"3"] length] > 0) {
                NSMutableDictionary *m = [cfg mutableCopy];
                m[@"rev"] = @(SZInt(r[@"rev"], SZInt(cfg[@"rev"], 0)));
                if ([m writeToFile:SZ_CONFIG_PATH atomically:YES]) gConfig = m;
            }
            SZWriteStatus(nil);
        });
    }] resume];
}

#pragma mark - Zegar

static void SZTick(void) {
    double now = CFAbsoluteTimeGetCurrent();
    double dt = now - gLastTick;
    gLastTick = now;
    if (dt < 0 || dt > 3) dt = 0;

    SZEnsureDay();
    if (now - gLastSync > 60) SZSync();
    if (!SZEnabled()) { SZHideOverlay(); return; }

    id lsm = [%c(SBLockScreenManager) sharedInstance];
    if ([lsm respondsToSelector:@selector(isUILocked)] && [lsm isUILocked]) {
        // Ekran zablokowany: nic nie liczymy, odblokowania wygasają.
        [gSessions removeAllObjects];
        SZHideOverlay();
        if (gUsageDirty) SZSaveUsage();
        return;
    }

    SpringBoard *sb = (SpringBoard *)[UIApplication sharedApplication];
    SBApplication *front = [sb respondsToSelector:@selector(_accessibilityFrontMostApplication)] ? [sb _accessibilityFrontMostApplication] : nil;
    NSString *bid = [front bundleIdentifier];

    if (SZOverlayVisible()) {
        if (gPad.launchMode) {
            if (bid && ![bid isEqualToString:gPad.bid]) SZHideOverlay(); // użytkownik otworzył coś innego
            else return;
        } else if (![bid isEqualToString:gPad.bid]) {
            SZHideOverlay(); // wyszedł z zablokowanej aplikacji
        } else {
            return; // nakładka dalej zakrywa aplikację
        }
    }
    if (!bid) {
        if (gUsageDirty && now - gLastSave > 15) SZSaveUsage();
        return;
    }

    NSInteger req = SZRequiredLevel(bid);
    NSInteger sess = SZSessionLevel(bid, bid);
    if (req > 0 && sess < req) {
        SZPresent(^(SZPadController *pad) { [pad showUnlockFor:bid level:req launch:NO success:nil]; });
        return;
    }
    if (sess < 0) sess = 0;
    SZBlock block = SZCheckBlock(bid, sess);
    if (block != SZBlockNone) {
        SZPresent(^(SZPadController *pad) { [pad showBlocked:block bid:bid session:sess launch:NO success:nil]; });
        return;
    }

    // Liczenie czasu
    if (dt > 0 && sess < 3) {
        SZAdd(@"apps", bid, dt);
        NSDictionary *rule = SZAppRule(bid);
        if ((sess == 1 || sess == 2) && SZBool(rule[@"countLevel"], YES)) SZAdd(@"levels", SZKey(sess), dt);
    }
    if (gSessions[bid]) SZSetSession(bid, [gSessions[bid][@"level"] integerValue]);
    if (gUsageDirty && now - gLastSave > 15) SZSaveUsage();
}

static void SZReload(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, NSDictionary *info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SZLoadConfig();
        gLastSync = CFAbsoluteTimeGetCurrent() - 57; // wyślij zmianę z Ustawień za ok. 3 s
    });
}

#pragma mark - Hooki

// Prośba o kod zaraz po stuknięciu ikony, zanim aplikacja się otworzy.
static BOOL SZInterceptLaunch(SBApplicationIcon *icon, void (^launch)(void)) {
    if (gBypassLaunch || !SZEnabled()) return NO;
    NSString *bid = [icon respondsToSelector:@selector(applicationBundleID)] ? [icon applicationBundleID] : nil;
    if (!bid) return NO;
    SZEnsureDay();
    NSInteger req = SZRequiredLevel(bid);
    NSInteger sess = SZSessionLevel(bid, nil);
    void (^go)(void) = ^{ gBypassLaunch = YES; launch(); gBypassLaunch = NO; };
    if (req > 0 && sess < req) {
        SZPresent(^(SZPadController *pad) { [pad showUnlockFor:bid level:req launch:YES success:go]; });
        return YES;
    }
    SZBlock block = SZCheckBlock(bid, MAX(0, sess));
    if (block != SZBlockNone) {
        SZPresent(^(SZPadController *pad) { [pad showBlocked:block bid:bid session:MAX(0, sess) launch:YES success:go]; });
        return YES;
    }
    return NO;
}

static BOOL SZDeleteBlocked(SBIcon *icon) {
    if (!SZEnabled()) return NO;
    if (SZBool(gConfig[@"blockDelete"], NO)) return YES;
    NSString *bid = [icon respondsToSelector:@selector(applicationBundleID)] ? [icon applicationBundleID] : nil;
    return SZBool(SZAppRule(bid)[@"noDelete"], NO);
}

%hook SBApplicationIcon

- (void)launchFromLocation:(int)location context:(id)context {
    __unsafe_unretained SBApplicationIcon *weakSelf = self;
    if (SZInterceptLaunch(self, ^{ [weakSelf launchFromLocation:location context:context]; })) return;
    %orig;
}

- (void)launchFromLocation:(int)location {
    __unsafe_unretained SBApplicationIcon *weakSelf = self;
    if (SZInterceptLaunch(self, ^{ [weakSelf launchFromLocation:location]; })) return;
    %orig;
}

- (BOOL)allowsUninstall {
    if (SZDeleteBlocked(self)) return NO;
    return %orig;
}

- (BOOL)isUninstallSupported {
    if (SZDeleteBlocked(self)) return NO;
    return %orig;
}

%end

@interface SZTimerTarget : NSObject
@end
@implementation SZTimerTarget
- (void)fire:(NSTimer *)t { SZTick(); }
@end

static SZTimerTarget *gTimerTarget;

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)app {
    %orig;
    gLastTick = CFAbsoluteTimeGetCurrent();
    SZLoadConfig();
    SZEnsureDay();
    if (!gTimerTarget) {
        gTimerTarget = [SZTimerTarget new];
        NSTimer *t = [NSTimer timerWithTimeInterval:0.5 target:gTimerTarget selector:@selector(fire:) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    }
}

%end

%ctor {
    gSessions = [NSMutableDictionary dictionary];
    gConfig = @{};
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        (CFNotificationCallback)SZReload, CFSTR(SZ_NOTIFY), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}
