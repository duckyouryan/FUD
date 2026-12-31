#import <dispatch/dispatch.h>

// GCD objects are Objective-C objects (ARC-managed) only when the deployment
// target is iOS 6.0+. The .deb build compiles with min 5.1, where
// dispatch_source_cancel does NOT free the source and dispatch_release is
// available; the .ipa build compiles with a modern target, where
// dispatch_release does not compile at all. Cancel sites call this right
// after dispatch_source_cancel so both builds are correct.
#if !OS_OBJECT_USE_OBJC
#define FUDDispatchRelease(obj)                                                \
  do {                                                                         \
    if (obj)                                                                   \
      dispatch_release(obj);                                                   \
  } while (0)
#else
#define FUDDispatchRelease(obj)                                                \
  do {                                                                         \
  } while (0)
#endif
