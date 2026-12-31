#import <Foundation/Foundation.h>

void FLOGSetServer(NSString *ip);
void FLOG(NSString *format, ...);
void FLOGStart(void);
void FLOGFlush(const char *reason);
void FLOGClearRemote(void);
void CLog(const char *function, const char *format, ...);
