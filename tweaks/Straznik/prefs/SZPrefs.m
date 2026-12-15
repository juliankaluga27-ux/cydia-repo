// Strażnik – panel w Ustawieniach. Cały panel chroniony kodem admina.
#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <Security/Security.h>
#import "../SZShared.h"

@interface NSObject (SZLaunchServices)
+ (id)defaultWorkspace;
- (NSArray *)allApplications;
- (NSArray *)allInstalledApplications;
+ (id)applicationProxyForIdentifier:(NSString *)bid;
- (NSString *)applicationIdentifier;
- (NSString *)localizedName;
- (NSString *)localizedShortName;
- (NSArray *)appTags;
@end

@interface PSSpecifier (SZPrivate)
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
@end

@interface UIImage (SZPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bid format:(int)format scale:(CGFloat)scale;
@end

static NSMutableDictionary *gCfg;
static BOOL gAuthed;

#pragma mark - Zapis konfiguracji

static NSDate *gCfgDate;

static NSDate *SZCfgFileDate(void) {
    return [[NSFileManager defaultManager] attributesOfItemAtPath:SZ_CONFIG_PATH error:NULL][NSFileModificationDate];
}

// Wczytuje ustawienia ponownie, gdy plik zmienił się na dysku (np. po synchronizacji z panelem w sieci).
static NSMutableDictionary *SZCfg(void) {
    NSDate *fileDate = SZCfgFileDate();
    if (gCfg && (fileDate == gCfgDate || [fileDate isEqualToDate:gCfgDate])) return gCfg;
    NSData *data = [NSData dataWithContentsOfFile:SZ_CONFIG_PATH];
    id obj = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:NULL error:NULL] : nil;
    gCfg = [obj isKindOfClass:[NSMutableDictionary class]] ? obj : [NSMutableDictionary dictionary];
    gCfgDate = fileDate;
    return gCfg;
}

static void SZCfgReload(void) { gCfg = nil; SZCfg(); }

static void SZCfgSave(void) {
    NSMutableDictionary *c = SZCfg();
    c[@"rev"] = @(SZInt(c[@"rev"], 0) + 1); // nowsza wersja wygrywa przy synchronizacji z panelem
    [c writeToFile:SZ_CONFIG_PATH atomically:YES];
    gCfgDate = SZCfgFileDate();
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR(SZ_NOTIFY), NULL, NULL, YES);
}

#pragma mark - Zdalny panel (plik z kodem urządzenia)

static NSMutableDictionary *SZRemote(void) {
    NSMutableDictionary *r = [[NSDictionary dictionaryWithContentsOfFile:SZ_REMOTE_PATH] mutableCopy];
    return r ?: [NSMutableDictionary dictionary];
}

static void SZRemoteSave(NSDictionary *r) {
    [r writeToFile:SZ_REMOTE_PATH atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR(SZ_NOTIFY), NULL, NULL, YES);
}

static NSString *SZRandomString(NSString *alphabet, NSUInteger length) {
    uint8_t bytes[64];
    if (SecRandomCopyBytes(kSecRandomDefault, length, bytes) != 0) arc4random_buf(bytes, length);
    NSMutableString *s = [NSMutableString stringWithCapacity:length];
    // Alfabety mają 16 lub 32 znaki, więc maska bitowa daje równy rozkład (i nie wymaga dzielenia na ARMv7).
    NSUInteger mask = alphabet.length - 1;
    for (NSUInteger i = 0; i < length; i++)
        [s appendString:[alphabet substringWithRange:NSMakeRange(bytes[i] & mask, 1)]];
    return s;
}

// Nowy kod urządzenia (8 znaków, bez mylących I, O, 0, 1) i tajny token iPada.
static void SZRemoteNewIdentity(NSMutableDictionary *r) {
    r[@"device"] = SZRandomString(@"ABCDEFGHJKLMNPQRSTUVWXYZ23456789", 8);
    r[@"token"] = SZRandomString(@"0123456789abcdef", 64);
}

static NSMutableDictionary *SZDictAt(NSArray *path, BOOL create) {
    NSMutableDictionary *d = SZCfg();
    for (NSString *k in path) {
        id next = d[k];
        if (![next isKindOfClass:[NSMutableDictionary class]]) {
            if (!create) return nil;
            next = [next isKindOfClass:[NSDictionary class]] ? [next mutableCopy] : [NSMutableDictionary dictionary];
            d[k] = next;
        }
        d = next;
    }
    return d;
}

static id SZValueAt(NSArray *path) {
    NSMutableDictionary *d = SZDictAt([path subarrayWithRange:NSMakeRange(0, path.count - 1)], NO);
    return d[path.lastObject];
}

static void SZSetValueAt(NSArray *path, id value) {
    NSMutableDictionary *d = SZDictAt([path subarrayWithRange:NSMakeRange(0, path.count - 1)], YES);
    if (value == nil || ([value isKindOfClass:[NSString class]] && [value length] == 0)) [d removeObjectForKey:path.lastObject];
    else d[path.lastObject] = value;
    SZCfgSave();
}

static NSString *SZLevelTitle(NSInteger l) { return SZLevelName(SZCfg(), l); }

static NSArray *SZLevelValues(void) { return @[@0, @1, @2, @3]; }
static NSArray *SZLevelTitles(void) {
    return @[@"Bez kodu",
             [NSString stringWithFormat:@"1 · %@", SZLevelTitle(1)],
             [NSString stringWithFormat:@"2 · %@", SZLevelTitle(2)],
             @"3 · Admin"];
}

static NSString *SZAppDisplayName(NSString *bid) {
    Class P = NSClassFromString(@"LSApplicationProxy");
    id p = [P respondsToSelector:@selector(applicationProxyForIdentifier:)] ? [P applicationProxyForIdentifier:bid] : nil;
    NSString *n = [p respondsToSelector:@selector(localizedName)] ? [p localizedName] : nil;
    return n.length ? n : bid;
}

static UIImage *SZAppIcon(NSString *bid) {
    if (![UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) return nil;
    return [UIImage _applicationIconImageForBundleIdentifier:bid format:0 scale:[UIScreen mainScreen].scale];
}

#pragma mark - Okienka z kodem

static void SZAskPIN(UIViewController *vc, NSString *title, NSString *message, void (^done)(NSString *pin)) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.secureTextEntry = YES;
        f.keyboardType = UIKeyboardTypeNumberPad;
        f.placeholder = @"4–8 cyfr";
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"Anuluj" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { done(nil); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        done(a.textFields.firstObject.text ?: @"");
    }]];
    [vc presentViewController:a animated:YES completion:nil];
}

static void SZInfo(UIViewController *vc, NSString *title, NSString *message, void (^done)(void)) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { if (done) done(); }]];
    [vc presentViewController:a animated:YES completion:nil];
}

// Nowy kod podany dwa razy; nie może powtarzać kodu innego poziomu.
static void SZNewPIN(UIViewController *vc, NSInteger level, void (^done)(NSString *hash)) {
    NSString *name = SZLevelTitle(level);
    SZAskPIN(vc, [NSString stringWithFormat:@"Nowy kod: %@", name], @"Wpisz 4–8 cyfr.", ^(NSString *pin) {
        if (!pin) { done(nil); return; }
        if (!SZValidPIN(pin)) { SZInfo(vc, @"Błędny kod", @"Kod musi mieć od 4 do 8 cyfr.", ^{ done(nil); }); return; }
        NSString *h = SZHashPIN(pin);
        for (NSInteger l = 1; l <= 3; l++) {
            if (l != level && [SZCfg()[@"pins"][[NSString stringWithFormat:@"%ld", (long)l]] isEqual:h]) {
                SZInfo(vc, @"Kod zajęty", @"Każdy poziom musi mieć inny kod.", ^{ done(nil); });
                return;
            }
        }
        SZAskPIN(vc, @"Powtórz kod", name, ^(NSString *again) {
            if (!again) { done(nil); return; }
            if (![again isEqualToString:pin]) { SZInfo(vc, @"Kody się różnią", @"Spróbuj jeszcze raz.", ^{ done(nil); }); return; }
            done(h);
        });
    });
}

#pragma mark - Wspólna klasa list

@interface SZBase : PSListController
@end

@implementation SZBase

- (id)szGet:(PSSpecifier *)s {
    NSArray *path = [s propertyForKey:@"szPath"];
    id v = path ? SZValueAt(path) : nil;
    if (v == nil) v = [s propertyForKey:@"default"];
    if ([s propertyForKey:@"szText"] && [v isKindOfClass:[NSNumber class]]) v = [v stringValue];
    return v;
}

- (void)szSet:(id)value specifier:(PSSpecifier *)s {
    NSArray *path = [s propertyForKey:@"szPath"];
    if (!path) return;
    if ([s propertyForKey:@"szText"] && [value isKindOfClass:[NSString class]])
        value = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    SZSetValueAt(path, value);
}

- (PSSpecifier *)group:(NSString *)name footer:(NSString *)footer {
    PSSpecifier *g = name ? [PSSpecifier groupSpecifierWithName:name] : [PSSpecifier emptyGroupSpecifier];
    if (footer) [g setProperty:footer forKey:@"footerText"];
    return g;
}

- (PSSpecifier *)toggle:(NSString *)name path:(NSArray *)path def:(BOOL)def {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:@selector(szSet:specifier:) get:@selector(szGet:) detail:nil cell:PSSwitchCell edit:nil];
    [s setProperty:path forKey:@"szPath"];
    [s setProperty:@(def) forKey:@"default"];
    return s;
}

- (PSSpecifier *)text:(NSString *)name path:(NSArray *)path placeholder:(NSString *)ph numeric:(BOOL)numeric {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:@selector(szSet:specifier:) get:@selector(szGet:) detail:nil cell:PSEditTextCell edit:nil];
    [s setProperty:path forKey:@"szPath"];
    [s setProperty:@YES forKey:@"szText"];
    if (ph) [s setProperty:ph forKey:@"placeholder"];
    if (numeric) { [s setProperty:@YES forKey:@"isNumeric"]; [s setProperty:@"numbers" forKey:@"keyboard"]; }
    [s setProperty:@YES forKey:@"noAutoCorrect"];
    return s;
}

- (PSSpecifier *)choice:(NSString *)name path:(NSArray *)path values:(NSArray *)values titles:(NSArray *)titles def:(id)def {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:@selector(szSet:specifier:) get:@selector(szGet:) detail:NSClassFromString(@"PSListItemsController") cell:PSLinkListCell edit:nil];
    [s setProperty:path forKey:@"szPath"];
    [s setProperty:def forKey:@"default"];
    [s setProperty:values forKey:@"validValues"];
    [s setProperty:titles forKey:@"validTitles"];
    if ([s respondsToSelector:@selector(setValues:titles:)]) [s setValues:values titles:titles];
    return s;
}

- (PSSpecifier *)link:(NSString *)name to:(Class)cls props:(NSDictionary *)props {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:nil get:nil detail:cls cell:PSLinkCell edit:nil];
    for (NSString *k in props) [s setProperty:props[k] forKey:k];
    return s;
}

- (PSSpecifier *)button:(NSString *)name action:(SEL)sel props:(NSDictionary *)props {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    s->action = sel;
    if ([s respondsToSelector:@selector(setButtonAction:)]) [s setButtonAction:sel];
    for (NSString *k in props) [s setProperty:props[k] forKey:k];
    return s;
}

- (NSArray *)weekdayLimits:(NSArray *)base {
    NSArray *days = @[@"Poniedziałek", @"Wtorek", @"Środa", @"Czwartek", @"Piątek", @"Sobota", @"Niedziela"];
    NSMutableArray *out = [NSMutableArray array];
    [out addObject:[self text:@"Każdego dnia" path:[base arrayByAddingObject:@"limit"] placeholder:@"bez limitu" numeric:YES]];
    for (NSUInteger i = 0; i < days.count; i++) {
        NSString *key = [NSString stringWithFormat:@"limit%lu", (unsigned long)i + 1];
        [out addObject:[self text:days[i] path:[base arrayByAddingObject:key] placeholder:@"jak wyżej" numeric:YES]];
    }
    return out;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!gAuthed && ![self isKindOfClass:NSClassFromString(@"SZRootListController")]) {
        [self.navigationController popToRootViewControllerAnimated:NO];
    }
}

@end

#pragma mark - Kody

@interface SZPinsController : SZBase
@end

@implementation SZPinsController

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *a = [NSMutableArray array];
        [a addObject:[self group:@"Kody dostępu" footer:@"Kod wyższego poziomu otwiera też aplikacje niższych poziomów. Każdy poziom musi mieć inny kod. Poziom bez kodu nie może niczego odblokować."]];
        for (NSInteger l = 1; l <= 3; l++) {
            BOOL set = [SZCfg()[@"pins"][[NSString stringWithFormat:@"%ld", (long)l]] length] > 0;
            NSString *title = [NSString stringWithFormat:@"%ld · %@ — %@", (long)l, SZLevelTitle(l), set ? @"zmień" : @"ustaw"];
            [a addObject:[self button:title action:@selector(changePin:) props:@{@"szLevel": @(l)}]];
        }
        [a addObject:[self group:nil footer:nil]];
        for (NSInteger l = 1; l <= 2; l++) {
            if ([SZCfg()[@"pins"][[NSString stringWithFormat:@"%ld", (long)l]] length] == 0) continue;
            [a addObject:[self button:[NSString stringWithFormat:@"Usuń kod: %@", SZLevelTitle(l)] action:@selector(removePin:) props:@{@"szLevel": @(l)}]];
        }
        _specifiers = a;
    }
    return _specifiers;
}

- (void)changePin:(PSSpecifier *)s {
    NSInteger l = [[s propertyForKey:@"szLevel"] integerValue];
    SZNewPIN(self, l, ^(NSString *hash) {
        if (!hash) return;
        SZSetValueAt(@[@"pins", [NSString stringWithFormat:@"%ld", (long)l]], hash);
        [self reloadSpecifiers];
        SZInfo(self, @"Zapisano", @"Nowy kod działa od razu.", nil);
    });
}

- (void)removePin:(PSSpecifier *)s {
    NSInteger l = [[s propertyForKey:@"szLevel"] integerValue];
    SZSetValueAt(@[@"pins", [NSString stringWithFormat:@"%ld", (long)l]], nil);
    [self reloadSpecifiers];
}

@end

#pragma mark - Poziom uprawnień

@interface SZLevelController : SZBase
@end

@implementation SZLevelController

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSInteger l = [[self.specifier propertyForKey:@"szLevel"] integerValue];
        NSArray *base = @[@"levels", [NSString stringWithFormat:@"%ld", (long)l]];
        NSMutableArray *a = [NSMutableArray array];
        self.title = SZLevelTitle(l);

        [a addObject:[self group:@"Nazwa" footer:@"Kod tego poziomu otwiera aplikacje, które wymagają tego poziomu lub niższego."]];
        [a addObject:[self text:@"Nazwa" path:[base arrayByAddingObject:@"name"] placeholder:SZDefaultLevelName(l) numeric:NO]];

        [a addObject:[self group:@"Łączny limit dzienny (minuty)" footer:@"Liczy się czas we wszystkich aplikacjach otwartych tym kodem. Puste = bez limitu. Wpis dla dnia tygodnia zastępuje „Każdego dnia”; 0 w danym dniu blokuje ten poziom na cały dzień."]];
        [a addObjectsFromArray:[self weekdayLimits:base]];

        [a addObject:[self group:@"Dozwolone godziny" footer:@"Np. od 07:00 do 20:30. Można przez północ (20:00–06:00). Puste = cały dzień."]];
        [a addObject:[self text:@"Od" path:[base arrayByAddingObject:@"from"] placeholder:@"07:00" numeric:NO]];
        [a addObject:[self text:@"Do" path:[base arrayByAddingObject:@"to"] placeholder:@"21:00" numeric:NO]];

        [a addObject:[self group:@"Uprawnienia" footer:@"Gdy skończy się czas, osoba z kodem tego poziomu może dodać czas, ale łącznie najwyżej tyle minut dziennie, ile ustawisz. Dotyczy aplikacji, w których pozwalasz temu poziomowi dodawać czas."]];
        [a addObject:[self toggle:@"Może dodawać czas" path:[base arrayByAddingObject:@"canExtend"] def:NO]];
        [a addObject:[self text:@"Maks. dodanego czasu / dzień (min)" path:[base arrayByAddingObject:@"maxExtend"] placeholder:@"0" numeric:YES]];
        [a addObject:[self toggle:@"Może odblokować poza godzinami" path:[base arrayByAddingObject:@"canHours"] def:NO]];
        _specifiers = a;
    }
    return _specifiers;
}

@end

#pragma mark - Reguła jednej aplikacji

@interface SZAppController : SZBase
@end

@implementation SZAppController

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSString *bid = [self.specifier propertyForKey:@"szBid"];
        NSArray *base = @[@"apps", bid];
        NSMutableArray *a = [NSMutableArray array];
        self.title = SZAppDisplayName(bid);

        NSMutableArray *values = [NSMutableArray arrayWithObject:@-1];
        [values addObjectsFromArray:SZLevelValues()];
        NSMutableArray *titles = [NSMutableArray arrayWithObject:@"Domyślny"];
        [titles addObjectsFromArray:SZLevelTitles()];

        [a addObject:[self group:@"Dostęp" footer:@"„Domyślny” bierze poziom ustawiony na głównej stronie Strażnika."]];
        [a addObject:[self choice:@"Wymagany kod" path:[base arrayByAddingObject:@"level"] values:values titles:titles def:@-1]];
        [a addObject:[self toggle:@"Blokada usuwania" path:[base arrayByAddingObject:@"noDelete"] def:NO]];
        [a addObject:[self toggle:@"Wlicza się do limitu poziomu" path:[base arrayByAddingObject:@"countLevel"] def:YES]];

        [a addObject:[self group:@"Limit dzienny (minuty)" footer:@"Puste = bez limitu. 0 w danym dniu = aplikacja zablokowana tego dnia. Admin nie ma limitów."]];
        [a addObjectsFromArray:[self weekdayLimits:base]];

        [a addObject:[self group:@"Dozwolone godziny" footer:@"Puste = cały dzień."]];
        [a addObject:[self text:@"Od" path:[base arrayByAddingObject:@"from"] placeholder:@"07:00" numeric:NO]];
        [a addObject:[self text:@"Do" path:[base arrayByAddingObject:@"to"] placeholder:@"21:00" numeric:NO]];

        [a addObject:[self group:@"Dodawanie czasu" footer:@"Poziom musi mieć też włączone „Może dodawać czas” i zapas minut na dziś."]];
        [a addObject:[self choice:@"Kto może dodać czas" path:[base arrayByAddingObject:@"extendLevel"]
                           values:@[@1, @2, @3]
                           titles:@[[NSString stringWithFormat:@"%@ i wyżej", SZLevelTitle(1)], [NSString stringWithFormat:@"%@ i wyżej", SZLevelTitle(2)], @"Tylko admin"]
                              def:@1]];

        [a addObject:[self group:nil footer:nil]];
        [a addObject:[self button:@"Usuń regułę tej aplikacji" action:@selector(removeRule:) props:@{}]];
        _specifiers = a;
    }
    return _specifiers;
}

- (void)removeRule:(PSSpecifier *)s {
    NSString *bid = [self.specifier propertyForKey:@"szBid"];
    [SZDictAt(@[@"apps"], YES) removeObjectForKey:bid];
    SZCfgSave();
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - Lista aplikacji

@interface SZAppsController : SZBase
@end

@implementation SZAppsController

static NSString *SZRuleSummary(NSString *bid) {
    NSDictionary *r = SZCfg()[@"apps"][bid];
    if (![r isKindOfClass:[NSDictionary class]]) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    NSInteger l = SZInt(r[@"level"], -1);
    if (l == 0) [parts addObject:@"bez kodu"];
    else if (l > 0) [parts addObject:SZLevelTitle(l)];
    NSInteger lim = SZInt(r[@"limit"], 0);
    if (lim > 0) [parts addObject:SZFormatMinutes(lim)];
    for (int d = 1; d <= 7; d++) if (SZInt(r[[NSString stringWithFormat:@"limit%d", d]], -1) >= 0) { [parts addObject:@"dni"]; break; }
    if (SZParseHHMM(r[@"from"]) >= 0) [parts addObject:@"godziny"];
    if (SZBool(r[@"noDelete"], NO)) [parts addObject:@"bez usuwania"];
    return parts.count ? [parts componentsJoinedByString:@", "] : nil;
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        self.title = @"Aplikacje";
        Class W = NSClassFromString(@"LSApplicationWorkspace");
        id ws = [W defaultWorkspace];
        NSArray *proxies = [ws respondsToSelector:@selector(allApplications)] ? [ws allApplications] : [ws allInstalledApplications];
        NSMutableArray *apps = [NSMutableArray array];
        for (id p in proxies) {
            NSString *bid = [p applicationIdentifier];
            if (!bid.length) continue;
            if ([p respondsToSelector:@selector(appTags)] && [[p appTags] containsObject:@"hidden"]) continue;
            NSString *name = [p respondsToSelector:@selector(localizedName)] ? [p localizedName] : nil;
            [apps addObject:@{@"bid": bid, @"name": name.length ? name : bid}];
        }
        [apps sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];

        NSMutableArray *withRules = [NSMutableArray array], *rest = [NSMutableArray array];
        for (NSDictionary *app in apps) {
            NSString *sum = SZRuleSummary(app[@"bid"]);
            NSString *title = sum ? [NSString stringWithFormat:@"%@ (%@)", app[@"name"], sum] : app[@"name"];
            PSSpecifier *s = [self link:title to:[SZAppController class] props:@{@"szBid": app[@"bid"]}];
            UIImage *icon = SZAppIcon(app[@"bid"]);
            if (icon) [s setProperty:icon forKey:@"iconImage"];
            [(sum ? withRules : rest) addObject:s];
        }
        NSMutableArray *a = [NSMutableArray array];
        if (withRules.count) {
            [a addObject:[self group:@"Z regułami" footer:nil]];
            [a addObjectsFromArray:withRules];
        }
        [a addObject:[self group:@"Pozostałe" footer:@"Aplikacje bez reguły wymagają poziomu domyślnego."]];
        [a addObjectsFromArray:rest];
        _specifiers = a;
    }
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

@end

#pragma mark - Użycie dzisiaj

@interface SZUsageController : SZBase
@end

@implementation SZUsageController

- (NSDictionary *)usage {
    NSDictionary *u = [NSDictionary dictionaryWithContentsOfFile:SZ_USAGE_PATH];
    return [u[@"day"] isEqual:SZToday()] ? u : @{};
}

- (NSInteger)bonusFor:(NSString *)group key:(NSString *)key usage:(NSDictionary *)u {
    NSInteger b = SZInt(u[group == nil ? @"" : ([group isEqualToString:@"apps"] ? @"appBonus" : @"levelBonus")][key], 0);
    NSDictionary *cb = SZCfg()[@"bonus"];
    if ([cb[@"day"] isEqual:SZToday()]) b += SZInt(cb[group][key], 0);
    return b;
}

- (NSString *)line:(NSString *)name usedSec:(double)used limit:(NSInteger)limit bonus:(NSInteger)bonus {
    NSInteger usedMin = (NSInteger)(used / 60.0);
    if (limit == 0 && bonus == 0) return [NSString stringWithFormat:@"%@: %@", name, SZFormatMinutes(usedMin)];
    NSInteger total = MAX(0, limit) + bonus;
    return [NSString stringWithFormat:@"%@: %@ z %@", name, SZFormatMinutes(usedMin), SZFormatMinutes(total)];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        self.title = @"Dzisiaj";
        NSDictionary *u = [self usage];
        NSMutableArray *a = [NSMutableArray array];
        [a addObject:[self group:@"Poziomy" footer:@"Stuknij wiersz, żeby dodać czas na dziś. Czas dodany tutaj nie zużywa limitu dodawania żadnego poziomu."]];
        for (NSInteger l = 1; l <= 2; l++) {
            NSString *k = [NSString stringWithFormat:@"%ld", (long)l];
            NSDictionary *lv = SZCfg()[@"levels"][k];
            NSString *t = [self line:SZLevelTitle(l) usedSec:[u[@"levels"][k] doubleValue] limit:SZLimitToday(lv) bonus:[self bonusFor:@"levels" key:k usage:u]];
            [a addObject:[self button:t action:@selector(addTime:) props:@{@"szGroup": @"levels", @"szKey": k}]];
        }
        NSMutableSet *bids = [NSMutableSet setWithArray:[u[@"apps"] allKeys] ?: @[]];
        NSDictionary *rules = SZCfg()[@"apps"];
        for (NSString *bid in rules) if (SZLimitToday(rules[bid]) != 0) [bids addObject:bid];
        NSArray *sorted = [[bids allObjects] sortedArrayUsingComparator:^NSComparisonResult(NSString *x, NSString *y) {
            return [SZAppDisplayName(x) localizedCaseInsensitiveCompare:SZAppDisplayName(y)];
        }];
        [a addObject:[self group:@"Aplikacje" footer:@"Pokazane są aplikacje używane dziś albo z limitem."]];
        for (NSString *bid in sorted) {
            NSString *t = [self line:SZAppDisplayName(bid) usedSec:[u[@"apps"][bid] doubleValue] limit:SZLimitToday(rules[bid]) bonus:[self bonusFor:@"apps" key:bid usage:u]];
            PSSpecifier *s = [self button:t action:@selector(addTime:) props:@{@"szGroup": @"apps", @"szKey": bid}];
            UIImage *icon = SZAppIcon(bid);
            if (icon) [s setProperty:icon forKey:@"iconImage"];
            [a addObject:s];
        }
        _specifiers = a;
    }
    return _specifiers;
}

- (void)addTime:(PSSpecifier *)s {
    NSString *group = [s propertyForKey:@"szGroup"], *key = [s propertyForKey:@"szKey"];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Dodaj czas na dziś" message:s.name preferredStyle:UIAlertControllerStyleAlert];
    for (NSNumber *m in @[@5, @15, @30, @60, @120]) {
        [ac addAction:[UIAlertAction actionWithTitle:[@"+ " stringByAppendingString:SZFormatMinutes(m.integerValue)] style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            NSMutableDictionary *b = SZDictAt(@[@"bonus"], YES);
            if (![b[@"day"] isEqual:SZToday()]) { [b removeAllObjects]; b[@"day"] = SZToday(); }
            NSMutableDictionary *g = SZDictAt(@[@"bonus", group], YES);
            g[key] = @(SZInt(g[key], 0) + m.integerValue);
            SZCfgSave();
            [self reloadSpecifiers];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"Anuluj" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

@end

#pragma mark - Strona główna

@interface SZRootListController : SZBase
@end

@implementation SZRootListController {
    BOOL _prompting;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(lockPanel) name:UIApplicationDidEnterBackgroundNotification object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)lockPanel {
    gAuthed = NO;
    if ([self.navigationController.viewControllers containsObject:self])
        [self.navigationController popToViewController:self animated:NO];
    [self reloadSpecifiers];
}

- (BOOL)hasAdmin { return [SZCfg()[@"pins"][@"3"] length] > 0; }

- (NSArray *)specifiers {
    if (!_specifiers) {
        self.title = @"Strażnik";
        NSMutableArray *a = [NSMutableArray array];
        if (!gAuthed) {
            [a addObject:[self group:@"Kontrola rodzicielska" footer:[self hasAdmin] ? @"Ustawienia może zmieniać tylko admin." : @"Najpierw ustaw kod admina. Admin ma wszystkie uprawnienia i jako jedyny zmienia te ustawienia."]];
            [a addObject:[self button:[self hasAdmin] ? @"Wpisz kod admina" : @"Ustaw kod admina" action:@selector(authenticate) props:@{}]];
            _specifiers = a;
            return _specifiers;
        }

        [a addObject:[self group:@"Ogólne" footer:@"„Odblokowanie ważne po wyjściu” to ile minut po wyjściu z aplikacji można do niej wrócić bez ponownego kodu. Zablokowanie ekranu zawsze kasuje odblokowania."]];
        [a addObject:[self toggle:@"Włączony" path:@[@"enabled"] def:YES]];
        [a addObject:[self link:@"Kody dostępu" to:[SZPinsController class] props:@{}]];
        [a addObject:[self choice:@"Domyślny poziom aplikacji" path:@[@"defaultLevel"] values:SZLevelValues() titles:SZLevelTitles() def:@0]];
        [a addObject:[self text:@"Odblokowanie ważne po wyjściu (min)" path:@[@"grace"] placeholder:@"1" numeric:YES]];
        [a addObject:[self toggle:@"Blokuj usuwanie wszystkich aplikacji" path:@[@"blockDelete"] def:NO]];

        [a addObject:[self group:@"Poziomy uprawnień" footer:@"3 · Admin ma zawsze wszystkie uprawnienia, nie ma limitów i może dodać dowolny czas."]];
        for (NSInteger l = 1; l <= 2; l++)
            [a addObject:[self link:[NSString stringWithFormat:@"%ld · %@", (long)l, SZLevelTitle(l)] to:[SZLevelController class] props:@{@"szLevel": @(l)}]];

        [a addObject:[self group:@"Aplikacje" footer:nil]];
        [a addObject:[self link:@"Reguły aplikacji" to:[SZAppsController class] props:@{}]];
        [a addObject:[self link:@"Dzisiaj: użycie i dodawanie czasu" to:[SZUsageController class] props:@{}]];

        NSDictionary *remote = SZRemote();
        NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:SZ_REMOTE_STATUS_PATH];
        NSString *server = [remote[@"server"] length] ? remote[@"server"] : SZ_DEFAULT_SERVER;
        NSMutableString *foot = [NSMutableString stringWithFormat:@"Otwórz %@ w przeglądarce i zaloguj się kodem urządzenia oraz kodem admina. Zmiany z panelu trafiają na iPada w ciągu minuty.", server];
        if (SZBool(remote[@"enabled"], NO)) {
            NSDateFormatter *df = [NSDateFormatter new];
            df.dateStyle = NSDateFormatterShortStyle; df.timeStyle = NSDateFormatterShortStyle;
            if ([st[@"error"] isKindOfClass:[NSString class]]) [foot appendFormat:@"\n\nOstatni błąd: %@", st[@"error"]];
            if ([st[@"ok"] isKindOfClass:[NSDate class]]) [foot appendFormat:@"\n\nOstatnia synchronizacja: %@", [df stringFromDate:st[@"ok"]]];
            else if (!st[@"error"]) [foot appendString:@"\n\nPierwsza synchronizacja w ciągu minuty."];
        }
        [a addObject:[self group:@"Zdalny panel" footer:foot]];
        PSSpecifier *rs = [PSSpecifier preferenceSpecifierNamed:@"Zdalny panel" target:self set:@selector(remoteSet:specifier:) get:@selector(remoteGet:) detail:nil cell:PSSwitchCell edit:nil];
        [rs setProperty:@"enabled" forKey:@"szRemoteKey"];
        [a addObject:rs];
        if (SZBool(remote[@"enabled"], NO)) {
            PSSpecifier *code = [PSSpecifier preferenceSpecifierNamed:@"Kod urządzenia" target:self set:nil get:@selector(remoteCode:) detail:nil cell:PSTitleValueCell edit:nil];
            [a addObject:code];
            PSSpecifier *srv = [PSSpecifier preferenceSpecifierNamed:@"Serwer" target:self set:@selector(remoteSet:specifier:) get:@selector(remoteGet:) detail:nil cell:PSEditTextCell edit:nil];
            [srv setProperty:@"server" forKey:@"szRemoteKey"];
            [srv setProperty:SZ_DEFAULT_SERVER forKey:@"placeholder"];
            [srv setProperty:@YES forKey:@"isURL"];
            [srv setProperty:@YES forKey:@"noAutoCorrect"];
            [a addObject:srv];
            [a addObject:[self button:@"Nowy kod urządzenia" action:@selector(remoteNewCode) props:@{}]];
        }

        [a addObject:[self group:nil footer:@"Gdy zapomnisz kodu admina: uruchom iPada w trybie bezpiecznym Substrate (tweaki wyłączone) i odinstaluj Strażnika w Cydii albo usuń plik /var/mobile/Library/Preferences/pl.juliankaluga.straznik.plist."]];
        [a addObject:[self button:@"Zablokuj panel" action:@selector(lockPanel) props:@{}]];
        _specifiers = a;
    }
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    SZCfgReload();
    [self reloadSpecifiers];
}

- (id)remoteGet:(PSSpecifier *)s {
    NSString *key = [s propertyForKey:@"szRemoteKey"];
    id v = SZRemote()[key];
    if ([key isEqualToString:@"enabled"]) return @(SZBool(v, NO));
    return v;
}

- (void)remoteSet:(id)value specifier:(PSSpecifier *)s {
    NSString *key = [s propertyForKey:@"szRemoteKey"];
    NSMutableDictionary *r = SZRemote();
    if ([value isKindOfClass:[NSString class]]) value = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (value == nil || ([value isKindOfClass:[NSString class]] && [value length] == 0)) [r removeObjectForKey:key];
    else r[key] = value;
    if ([key isEqualToString:@"enabled"] && SZBool(value, NO) && [r[@"device"] length] != 8) SZRemoteNewIdentity(r);
    SZRemoteSave(r);
    if ([key isEqualToString:@"enabled"]) [self reloadSpecifiers];
}

- (id)remoteCode:(PSSpecifier *)s {
    return SZFormatDeviceCode(SZRemote()[@"device"]);
}

- (void)remoteNewCode {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Nowy kod urządzenia?"
        message:@"Stary kod przestanie działać w panelu w sieci. Ustawienia na iPadzie zostaną bez zmian." preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Anuluj" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Zmień kod" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        NSMutableDictionary *r = SZRemote();
        SZRemoteNewIdentity(r);
        SZRemoteSave(r);
        [[NSFileManager defaultManager] removeItemAtPath:SZ_REMOTE_STATUS_PATH error:NULL];
        [self reloadSpecifiers];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!gAuthed && !_prompting) [self authenticate];
}

- (void)applyDefaults {
    NSMutableDictionary *c = SZCfg();
    if (!c[@"enabled"]) c[@"enabled"] = @YES;
    if (!c[@"defaultLevel"]) c[@"defaultLevel"] = @0;
    if (!c[@"grace"]) c[@"grace"] = @1;
    NSMutableDictionary *apps = SZDictAt(@[@"apps"], YES);
    // Bez tego dziecko mogłoby wyłączyć tweak w Ustawieniach albo odinstalować go w Cydii.
    for (NSString *bid in @[@"com.apple.Preferences", @"com.saurik.Cydia"]) {
        if (!apps[bid]) apps[bid] = [@{@"level": @3, @"noDelete": @YES} mutableCopy];
    }
    for (NSString *l in @[@"1", @"2"]) {
        NSMutableDictionary *lv = SZDictAt(@[@"levels", l], YES);
        if (!lv[@"name"]) lv[@"name"] = SZDefaultLevelName(l.integerValue);
    }
    NSMutableDictionary *l2 = SZDictAt(@[@"levels", @"2"], YES);
    if (!l2[@"canExtend"]) { l2[@"canExtend"] = @YES; l2[@"maxExtend"] = @"30"; }
    SZCfgSave();
}

- (void)authenticate {
    if (gAuthed) return;
    _prompting = YES;
    if (![self hasAdmin]) {
        SZNewPIN(self, 3, ^(NSString *hash) {
            _prompting = NO;
            if (!hash) return;
            SZDictAt(@[@"pins"], YES)[@"3"] = hash;
            [self applyDefaults];
            gAuthed = YES;
            [self reloadSpecifiers];
            SZInfo(self, @"Kod admina ustawiony",
                   @"Teraz w „Kody dostępu” ustaw kody poziomów 1 i 2, a w „Reguły aplikacji” wybierz, które aplikacje wymagają kodu. Ustawienia i Cydia wymagają już kodu admina.", nil);
        });
        return;
    }
    SZAskPIN(self, @"Strażnik", @"Wpisz kod admina.", ^(NSString *pin) {
        _prompting = NO;
        if (!pin) { [self.navigationController popViewControllerAnimated:YES]; return; }
        if ([SZHashPIN(pin) isEqualToString:SZCfg()[@"pins"][@"3"]]) {
            gAuthed = YES;
            [self reloadSpecifiers];
        } else {
            SZInfo(self, @"Błędny kod", @"To nie jest kod admina.", nil);
        }
    });
}

@end
