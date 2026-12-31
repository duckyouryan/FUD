
#import "Auth/AuthManager.h"

@implementation AuthManager

@synthesize pendingPIN = _pendingPIN;

+ (instancetype)shared {
    static AuthManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[AuthManager alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) [self _load];
    return self;
}

- (BOOL)hasToken { return _authToken.length > 0; }

- (void)saveToken:(NSString *)token {
    _authToken = [token copy];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:token forKey:@"ss_authToken"];
    [d synchronize];
}

- (void)clear {
    _authToken = nil;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ss_authToken"];
}

- (void)_load {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];

    _deviceUUID = [d stringForKey:@"ss_deviceUUID"];
    if (!_deviceUUID) {
        // NSUUID is iOS 6+ (weak-linked, so the class is nil below that);
        // CFUUID does the same job since iOS 2.
        if ([NSUUID class]) {
            _deviceUUID = [[NSUUID UUID] UUIDString];
        } else {
            CFUUIDRef cf = CFUUIDCreate(NULL);
            _deviceUUID = CFBridgingRelease(CFUUIDCreateString(NULL, cf));
            CFRelease(cf);
        }
        [d setObject:_deviceUUID forKey:@"ss_deviceUUID"];
        [d synchronize];
    }

    _authToken = [d stringForKey:@"ss_authToken"];

    _issuedToken = [d stringForKey:@"ss_issuedToken"];
    if (!_issuedToken) {
        CFUUIDRef cf = CFUUIDCreate(NULL);
        NSString *u = CFBridgingRelease(CFUUIDCreateString(NULL, cf));
        CFRelease(cf);
        _issuedToken = [u stringByReplacingOccurrencesOfString:@"-"
                                                    withString:@""];
        [d setObject:_issuedToken forKey:@"ss_issuedToken"];
        [d synchronize];
    }

    _airPlayPIN = [d stringForKey:@"fud_airPlayPIN"];
    if (!_airPlayPIN) {
        _airPlayPIN = [NSString stringWithFormat:@"%04d", arc4random_uniform(10000)];
        [d setObject:_airPlayPIN forKey:@"fud_airPlayPIN"];
        [d synchronize];
    }
}

- (BOOL)requirePIN {
    // Absent key means the user never touched the switch: secure default ON.
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:@"fud_requirePIN"];
    return v ? [v boolValue] : YES;
}

- (void)setRequirePIN:(BOOL)requirePIN {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:requirePIN forKey:@"fud_requirePIN"];
    [d synchronize];
}

- (BOOL)validateIssuedToken:(NSString *)token {
    return token.length > 0 && [token isEqualToString:_issuedToken];
}

- (NSString *)pendingPIN {
    if (!_pendingPIN) {
        _pendingPIN = [NSString stringWithFormat:@"%04d", arc4random_uniform(10000)];
    }
    return _pendingPIN;
}

- (void)clearPendingPIN {
    _pendingPIN = nil;
}

@end
