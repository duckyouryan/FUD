#import <Foundation/Foundation.h>

// Process telemetry for the debug log: CPU as a fraction of ALL cores (100%
// = one core fully busy; the iPad 2 has two), resident memory in bytes.
// GPU utilization has no API on any iOS this app runs on.
// Busy threads with their call stacks, plus heap usage.
NSString *FUDThreadReport(void);

void FUDSysStatsSample(double *cpuFraction, uint64_t *residentBytes);
