#import "SysStats.h"
#import <mach/mach.h>
#include <dlfcn.h>
#include <malloc/malloc.h>
#include <pthread.h>

#define MAX_FRAMES 16

// The thread is suspended here: mach calls only, nothing that may lock.
static int captureStack(thread_act_t thread, uintptr_t *pcs) {
  if (thread_suspend(thread) != KERN_SUCCESS)
    return 0;
  int count = 0;
  uintptr_t fp = 0;
#ifdef __arm64__
  arm_thread_state64_t state;
  mach_msg_type_number_t size = ARM_THREAD_STATE64_COUNT;
  if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state,
                       &size) == KERN_SUCCESS) {
    pcs[count++] = (uintptr_t)state.__pc;
    pcs[count++] = (uintptr_t)state.__lr;
    fp = (uintptr_t)state.__fp;
  }
#else
  arm_thread_state_t state;
  mach_msg_type_number_t size = ARM_THREAD_STATE_COUNT;
  if (thread_get_state(thread, ARM_THREAD_STATE, (thread_state_t)&state,
                       &size) == KERN_SUCCESS) {
    pcs[count++] = state.__pc;
    pcs[count++] = state.__lr;
    fp = state.__r[7];
  }
#endif
  while (count && fp && count < MAX_FRAMES) {
    uintptr_t frame[2];
    vm_size_t got = 0;
    if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof(frame),
                          (vm_address_t)frame, &got) != KERN_SUCCESS ||
        !frame[1])
      break;
    pcs[count++] = frame[1];
    if (frame[0] <= fp)
      break;
    fp = frame[0];
  }
  thread_resume(thread);
  return count;
}

NSString *FUDThreadReport(void) {
  NSMutableString *report = [NSMutableString string];
  malloc_statistics_t heap;
  malloc_zone_statistics(NULL, &heap);
  thread_act_array_t threads = NULL;
  mach_msg_type_number_t threadCount = 0;
  if (task_threads(mach_task_self(), &threads, &threadCount) != KERN_SUCCESS)
    return @"[Threads] task_threads failed";
  [report appendFormat:@"[Threads] heap %.1f MB, %u threads",
                       heap.size_in_use / 1048576.0, (unsigned)threadCount];
  thread_act_t self = mach_thread_self();
  for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
    thread_basic_info_data_t info;
    mach_msg_type_number_t size = THREAD_BASIC_INFO_COUNT;
    if (threads[i] != self &&
        thread_info(threads[i], THREAD_BASIC_INFO, (thread_info_t)&info,
                    &size) == KERN_SUCCESS &&
        info.cpu_usage > TH_USAGE_SCALE / 10) {
      uintptr_t pcs[MAX_FRAMES];
      int count = captureStack(threads[i], pcs);
      char name[64] = "";
      pthread_t pthread = pthread_from_mach_thread_np(threads[i]);
      if (pthread)
        pthread_getname_np(pthread, name, sizeof(name));
      [report appendFormat:@"\n thread %u '%s' cpu %d%%", (unsigned)i, name,
                           info.cpu_usage * 100 / TH_USAGE_SCALE];
      for (int f = 0; f < count; f++) {
        uintptr_t pc = pcs[f] & ~(uintptr_t)1;
        Dl_info symbol;
        if (!dladdr((void *)pc, &symbol) || !symbol.dli_fname)
          continue;
        const char *image = strrchr(symbol.dli_fname, '/');
        [report appendFormat:@"\n  %s+0x%lx %s",
                             image ? image + 1 : symbol.dli_fname,
                             (unsigned long)(pc - (uintptr_t)symbol.dli_fbase),
                             symbol.dli_sname ? symbol.dli_sname : ""];
      }
    }
    mach_port_deallocate(mach_task_self(), threads[i]);
  }
  mach_port_deallocate(mach_task_self(), self);
  vm_deallocate(mach_task_self(), (vm_address_t)threads,
                threadCount * sizeof(thread_act_t));
  return report;
}

void FUDSysStatsSample(double *cpuFraction, uint64_t *residentBytes) {
  // CPU: sum of user+system time across live threads, delta over the
  // previous sample. Threads that died between samples are missed - fine
  // for telemetry.
  static CFAbsoluteTime lastTime = 0;
  static uint64_t lastTicks = 0;

  thread_act_array_t threads = NULL;
  mach_msg_type_number_t threadCount = 0;
  uint64_t ticks = 0;
  if (task_threads(mach_task_self(), &threads, &threadCount) == KERN_SUCCESS) {
    for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
      thread_basic_info_data_t info;
      mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
      if (thread_info(threads[i], THREAD_BASIC_INFO,
                      (thread_info_t)&info, &count) == KERN_SUCCESS) {
        ticks += info.user_time.seconds * 1000000ULL + info.user_time.microseconds;
        ticks += info.system_time.seconds * 1000000ULL + info.system_time.microseconds;
      }
      mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads,
                  threadCount * sizeof(thread_act_t));
  }

  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (cpuFraction) {
    *cpuFraction = -1;  // first sample has no delta
    // The sum drops when threads exit: skip that sample, not underflow.
    if (lastTime > 0 && now > lastTime && ticks >= lastTicks) {
      double dtTicks = (double)(ticks - lastTicks) / 1e6;
      *cpuFraction = dtTicks / (now - lastTime);
    }
  }
  lastTime = now;
  lastTicks = ticks;

  if (residentBytes) {
    task_basic_info_64_data_t tinfo;
    mach_msg_type_number_t count = TASK_BASIC_INFO_64_COUNT;
    *residentBytes = 0;
    if (task_info(mach_task_self(), TASK_BASIC_INFO_64,
                  (task_info_t)&tinfo, &count) == KERN_SUCCESS) {
      *residentBytes = tinfo.resident_size;
    }
  }
}
