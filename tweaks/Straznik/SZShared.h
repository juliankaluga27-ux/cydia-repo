// Strażnik – wspólne definicje dla tweaka (SpringBoard) i panelu w Ustawieniach.
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>

#define SZ_CONFIG_PATH @"/var/mobile/Library/Preferences/pl.juliankaluga.straznik.plist"
#define SZ_USAGE_PATH  @"/var/mobile/Library/Preferences/pl.juliankaluga.straznik.usage.plist"
#define SZ_NOTIFY      "pl.juliankaluga.straznik/reload"

#define SZ_MIN_PIN 4
#define SZ_MAX_PIN 8

// Liczba całkowita z NSNumber lub NSString. Pusty/niepoprawny → def.
static inline NSInteger SZInt(id v, NSInteger def) {
    if ([v isKindOfClass:[NSNumber class]]) return [v integerValue];
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (s.length == 0) return def;
        NSScanner *sc = [NSScanner scannerWithString:s];
        NSInteger r = 0;
        if ([sc scanInteger:&r]) return r;
    }
    return def;
}

static inline BOOL SZBool(id v, BOOL def) {
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue];
    return def;
}

static inline NSString *SZHashPIN(NSString *pin) {
    if (pin.length == 0) return nil;
    NSString *salted = [@"straznik-v1:" stringByAppendingString:pin];
    NSData *d = [salted dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char out[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, out);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", out[i]];
    return hex;
}

static inline BOOL SZValidPIN(NSString *pin) {
    if (pin.length < SZ_MIN_PIN || pin.length > SZ_MAX_PIN) return NO;
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    return [pin rangeOfCharacterFromSet:nonDigits].location == NSNotFound;
}

static inline NSString *SZToday(void) {
    NSDateComponents *c = [[NSCalendar currentCalendar] components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:[NSDate date]];
    return [NSString stringWithFormat:@"%04ld-%02ld-%02ld", (long)c.year, (long)c.month, (long)c.day];
}

// 1 = poniedziałek … 7 = niedziela
static inline NSInteger SZWeekday(void) {
    NSInteger w = [[NSCalendar currentCalendar] component:NSCalendarUnitWeekday fromDate:[NSDate date]]; // 1 = niedziela
    return ((w + 5) % 7) + 1;
}

static inline NSInteger SZMinutesNow(void) {
    NSDateComponents *c = [[NSCalendar currentCalendar] components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:[NSDate date]];
    return c.hour * 60 + c.minute;
}

// "7:30" / "07:30" / "7" → minuty od północy, -1 jeśli puste lub błędne.
static inline NSInteger SZParseHHMM(id v) {
    if (![v isKindOfClass:[NSString class]]) return -1;
    NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (s.length == 0) return -1;
    s = [s stringByReplacingOccurrencesOfString:@"." withString:@":"];
    NSArray *p = [s componentsSeparatedByString:@":"];
    NSInteger h = SZInt(p[0], -1);
    NSInteger m = p.count > 1 ? SZInt(p[1], -1) : 0;
    if (h < 0 || h > 24 || m < 0 || m > 59) return -1;
    if (h == 24) { h = 23; m = 59; }
    return h * 60 + m;
}

// Czy teraz mieści się w godzinach od–do. Brak godzin = zawsze.
static inline BOOL SZInHours(NSDictionary *rule) {
    NSInteger from = SZParseHHMM(rule[@"from"]);
    NSInteger to = SZParseHHMM(rule[@"to"]);
    if (from < 0 || to < 0 || from == to) return YES;
    NSInteger now = SZMinutesNow();
    if (from < to) return now >= from && now < to;
    return now >= from || now < to; // przez północ, np. 20:00–06:00
}

// Limit (minuty) na dziś: najpierw dzień tygodnia (limit1…limit7), potem domyślny. 0 = brak limitu.
static inline NSInteger SZLimitToday(NSDictionary *rule) {
    if (![rule isKindOfClass:[NSDictionary class]]) return 0;
    NSInteger day = SZInt(rule[[NSString stringWithFormat:@"limit%ld", (long)SZWeekday()]], -1);
    if (day >= 0) return day == 0 ? -1 : day; // 0 w dniu tygodnia = aplikacja zablokowana tego dnia
    NSInteger def = SZInt(rule[@"limit"], 0);
    return def > 0 ? def : 0;
}

static inline NSString *SZDefaultLevelName(NSInteger level) {
    switch (level) {
        case 1: return @"Dziecko";
        case 2: return @"Opiekun";
        case 3: return @"Admin";
        default: return @"Bez kodu";
    }
}

static inline NSString *SZLevelName(NSDictionary *cfg, NSInteger level) {
    if (level == 3) return @"Admin";
    NSString *n = cfg[@"levels"][[NSString stringWithFormat:@"%ld", (long)level]][@"name"];
    if ([n isKindOfClass:[NSString class]] && n.length) return n;
    return SZDefaultLevelName(level);
}

static inline NSString *SZFormatMinutes(NSInteger min) {
    if (min < 60) return [NSString stringWithFormat:@"%ld min", (long)min];
    if (min % 60 == 0) return [NSString stringWithFormat:@"%ld h", (long)(min / 60)];
    return [NSString stringWithFormat:@"%ld h %ld min", (long)(min / 60), (long)(min % 60)];
}

#pragma mark - Zdalny panel

#define SZ_VERSION            @"1.1.0"
#define SZ_REMOTE_PATH        @"/var/mobile/Library/Preferences/pl.juliankaluga.straznik.remote.plist"
#define SZ_REMOTE_STATUS_PATH @"/var/mobile/Library/Preferences/pl.juliankaluga.straznik.remote-status.plist"
#define SZ_DEFAULT_SERVER     @"https://multiplicatingkid.pl/guarder"

// Serwer PHP zwraca puste słowniki jako []. Ustawienia to wyłącznie słowniki, więc tablice zamieniamy na słowniki.
static inline id SZNormalize(id v) {
    if ([v isKindOfClass:[NSArray class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [(NSArray *)v enumerateObjectsUsingBlock:^(id obj, NSUInteger i, BOOL *stop) {
            d[[NSString stringWithFormat:@"%lu", (unsigned long)i]] = SZNormalize(obj);
        }];
        return d;
    }
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        for (id k in (NSDictionary *)v) {
            id val = SZNormalize(((NSDictionary *)v)[k]);
            if (val && val != [NSNull null]) d[[k description]] = val;
        }
        return d;
    }
    return v;
}

static inline NSString *SZFormatDeviceCode(NSString *code) {
    if (code.length != 8) return code ?: @"";
    return [NSString stringWithFormat:@"%@-%@", [code substringToIndex:4], [code substringFromIndex:4]];
}
