#import "AppDelegate.h"
#import "FileLogger.h"
#import "../AirPlay/AirPlayViewController.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)options {
  // No baked log server (the old deploy.sh sed-patched one in): the FUD
  // side calls FLOGSetServer when a server connects.
  FLOGStart();
  FLOGClearRemote();
  
  FLOG(@"========================================");
  FLOG(@"AirPlay Screen Started");
  FLOG(@"Build: %s %s", __DATE__, __TIME__);
  FLOG(@"========================================");

  self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
  self.window.rootViewController = [[AirPlayViewController alloc] init];
  [self.window makeKeyAndVisible];
  return YES;
}

@end
