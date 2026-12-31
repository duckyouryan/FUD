#import "FileLogger.h"
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define RING_SIZE (32 * 1024)

static char ring[RING_SIZE];
static uint64_t ringHead, ringFlushed;
static char ringPath[1024];
static pthread_mutex_t ringLock = PTHREAD_MUTEX_INITIALIZER;

static void ringAppend(const char *bytes, size_t length) {
  if (length > 8192)
    length = 8192;
  while (length) {
    size_t offset = (size_t)(ringHead % RING_SIZE);
    size_t chunk = MIN(length, RING_SIZE - offset);
    memcpy(ring + offset, bytes, chunk);
    ringHead += chunk;
    bytes += chunk;
    length -= chunk;
  }
}

// Only async-signal-safe calls: this also runs inside the crash handler.
static void ringDump(const char *reason) {
  uint64_t end = ringHead, start = ringFlushed;
  if (start == end)
    return;
  if (end - start > RING_SIZE)
    start = end - RING_SIZE;
  int fd = open(ringPath, O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd < 0)
    return;
  write(fd, "--- flush: ", 11);
  write(fd, reason, strlen(reason));
  write(fd, " ---\n", 5);
  while (start < end) {
    size_t offset = (size_t)(start % RING_SIZE);
    size_t chunk = (size_t)MIN(end - start, (uint64_t)(RING_SIZE - offset));
    write(fd, ring + offset, chunk);
    start += chunk;
  }
  ringFlushed = end;
  close(fd);
}

void FLOGFlush(const char *reason) {
  pthread_mutex_lock(&ringLock);
  ringDump(reason);
  pthread_mutex_unlock(&ringLock);
}

static void crashHandler(int sig) {
  ringDump("crash");
}

static void exceptionHandler(NSException *exception) {
  FLOG(@"Uncaught exception: %@ %@", exception.name, exception.reason);
  FLOGFlush("exception");
}

// HTTP log forwarding is opt-in via FLOGSetServer(); a hardcoded default
// IP here meant every log line was POSTed into whatever network the
// device happened to be on.
static NSString *serverIP = nil;

static NSString *logFilePath(void) {
  static NSString *path = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                         NSUserDomainMask, YES);
    NSString *documentsDirectory = [paths objectAtIndex:0];
    path = [documentsDirectory stringByAppendingPathComponent:@"fud_debug.log"];

    // Jailbreak apps run as mobile with /Applications as the bundle root; if
    // Documents turned out root-owned, writing there silently fails.
    if (![[NSFileManager defaultManager] isWritableFileAtPath:
             documentsDirectory]) {
      path = @"/var/mobile/fud_debug.log";
    }
  });
  return path;
}

// HTTP log forwarding errors are noisy when the collector is simply not
// running: log the first failure per server and stay quiet after that.
static BOOL httpErrorLogged = NO;

void FLOGSetServer(NSString *ip) {
  serverIP = [ip copy];
  httpErrorLogged = NO;
  NSLog(@"[FLOG] Server configured: http://%@:30000", serverIP);
}

void FLOG(NSString *format, ...) {
  @autoreleasepool {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSDate *now = [NSDate date];
    static NSDateFormatter *formatter;
    static dispatch_once_t fmtOnce;
    dispatch_once(&fmtOnce, ^{
      formatter = [[NSDateFormatter alloc] init];
      [formatter setDateFormat:@"HH:mm:ss.SSS"];
    });
    NSString *timestamp = [formatter stringFromDate:now];

    NSString *logLine =
        [NSString stringWithFormat:@"[%@] %@\n", timestamp, message];

    // Send to HTTP server if configured
    if (serverIP) {
      NSURL *url = [NSURL
          URLWithString:[NSString stringWithFormat:@"http://%@:30000/log", serverIP]];
      NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
      request.HTTPMethod = @"POST";
      request.HTTPBody = [logLine dataUsingEncoding:NSUTF8StringEncoding];
      [request setTimeoutInterval:1.0];

      // NSURLConnection, not NSURLSession: the build runs on iOS 5.1,
      // where NSURLSession does not exist.
      [NSURLConnection
          sendAsynchronousRequest:request
                            queue:[NSOperationQueue mainQueue]
                completionHandler:^(NSURLResponse *response, NSData *data,
                                    NSError *error) {
                  if (error && !httpErrorLogged) {
                    httpErrorLogged = YES;
                    NSLog(@"[FLOG_HTTP_ERROR] %@ (further errors suppressed)",
                          error.localizedDescription);
                  }
                }];
    }

    const char *line = [logLine UTF8String];
    if (!line)
      return;
    pthread_mutex_lock(&ringLock);
    ringAppend(line, strlen(line));
    if (strcasestr(line, "fail") || strcasestr(line, "error") ||
        strcasestr(line, "wedged") || strcasestr(line, " died")) {
      static CFAbsoluteTime lastErrorFlush;
      CFAbsoluteTime time = CFAbsoluteTimeGetCurrent();
      if (time - lastErrorFlush > 10) {
        lastErrorFlush = time;
        ringDump("error");
      }
    }
    pthread_mutex_unlock(&ringLock);
  }
}

static void startWatchdog(void) {
  static dispatch_source_t timer;
  static volatile int pending;
  static CFAbsoluteTime sent;
  static BOOL reported;
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
      dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0));
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                            NSEC_PER_SEC, NSEC_PER_SEC / 10);
  dispatch_source_set_event_handler(timer, ^{
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // The timer itself was silent: the process was suspended, not hung.
    static CFAbsoluteTime lastTick;
    if (now - lastTick > 2.5)
      sent = now;
    lastTick = now;
    if (!pending) {
      pending = 1;
      sent = now;
      reported = NO;
      dispatch_async(dispatch_get_main_queue(), ^{
        pending = 0;
      });
    } else if (!reported && now - sent > 3) {
      reported = YES;
      FLOGFlush("main thread hang");
    }
  });
  dispatch_resume(timer);
}

void FLOGStart(void) {
  NSString *path = logFilePath();
  NSString *previous = [[path stringByDeletingPathExtension]
      stringByAppendingString:@".prev.log"];
  rename([path fileSystemRepresentation], [previous fileSystemRepresentation]);
  strlcpy(ringPath, [path fileSystemRepresentation], sizeof(ringPath));

  struct sigaction action;
  memset(&action, 0, sizeof(action));
  sigemptyset(&action.sa_mask);
  action.sa_handler = crashHandler;
  action.sa_flags = SA_RESETHAND;
  const int signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP};
  for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++)
    sigaction(signals[i], &action, NULL);
  NSSetUncaughtExceptionHandler(exceptionHandler);

  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  [center addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification *note) {
                    FLOG(@"Memory warning");
                    FLOGFlush("memory warning");
                  }];
  [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification *note) {
                    FLOGFlush("background");
                  }];
  // With UIApplicationExitsOnSuspend, Home may never post "background".
  for (NSString *name in @[ UIApplicationWillResignActiveNotification,
                            UIApplicationWillTerminateNotification ]) {
    [center addObserverForName:name
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                      FLOGFlush("leaving");
                    }];
  }
  startWatchdog();
}

void FLOGClearRemote(void) {
  if (!serverIP)
    return;

  NSURL *url = [NSURL
      URLWithString:[NSString stringWithFormat:@"http://%@:30000/clear", serverIP]];
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
  request.HTTPMethod = @"POST";
  [request setTimeoutInterval:1.0];

  [NSURLConnection
      sendAsynchronousRequest:request
                        queue:[NSOperationQueue mainQueue]
            completionHandler:^(NSURLResponse *response, NSData *data,
                                NSError *error) {
              if (error) {
                NSLog(@"[FLOG_HTTP_ERROR] clear failed: %@",
                      error.localizedDescription);
              }
            }];
}

// C-compatible logging function
void CLog(const char *function, const char *format, ...) {
  va_list args;
  va_start(args, format);
  NSString *message = [[NSString alloc] initWithFormat:[NSString stringWithUTF8String:format] arguments:args];
  va_end(args);
  
  FLOG(@"[%s] %@", function, message);
}
