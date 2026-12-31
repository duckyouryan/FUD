
#import <Foundation/Foundation.h>

@interface AuthManager : NSObject

@property (nonatomic, readonly) NSString *deviceUUID;
@property (nonatomic, readonly) NSString *authToken;
@property (nonatomic, readonly) BOOL hasToken;
/// v4: the token THIS device issued to the server (roles reversed).
/// Created on first pairing, persisted, reused across reconnects.
@property (nonatomic, readonly) NSString *issuedToken;
/// v4: the PIN currently on our screen. Generated once per pairing attempt
/// and kept until it is used, so a re-dial does not swap the code under the
/// user who is still typing the previous one.
@property (nonatomic, readonly) NSString *pendingPIN;
/// Master switch for both FUD pairing and the AirPlay password. Persisted,
/// defaults to ON. When OFF, FUD pairing auto-accepts and AirPlay
/// advertises no password.
@property (nonatomic) BOOL requirePIN;
/// The password AirPlay senders must enter (it is on our screen while
/// requirePIN is ON). Stable per install, like issuedToken.
@property (nonatomic, readonly) NSString *airPlayPIN;

+ (instancetype)shared;

- (void)saveToken:(NSString *)token;
- (void)clear;

/// v4: is `token` the one we issued to the server?
- (BOOL)validateIssuedToken:(NSString *)token;

/// v4: the pending PIN, generating it on first use. `clearPendingPIN` after
/// a successful pairing.
- (NSString *)pendingPIN;
- (void)clearPendingPIN;

@end
