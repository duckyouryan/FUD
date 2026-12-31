
/*
 * Copyright (c) 2024 F. Duncanh, All Rights Reserved.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 *==================================================================
 */

#ifdef _WIN32
#include <stdlib.h>
#include <string.h>
#include "compat.h"

#define MAX_SOCKET_ERROR_MESSAGE_LENGTH 256

/* Windows (winsock2) socket error message text */
char *wsa_strerror(int errnum) {
    static char message[MAX_SOCKET_ERROR_MESSAGE_LENGTH] = { 0 };
    FormatMessage(FORMAT_MESSAGE_FROM_SYSTEM|FORMAT_MESSAGE_IGNORE_INSERTS,
                  0, errnum, 0, message, sizeof(message), 0);
    char *nl = strchr(message, '\n');
    if (nl) {
        *nl = 0;  /* remove any trailing newline, or truncate to one line */
    }
    return message;
}
#endif

#if defined(__APPLE__) && defined(__arm__)
/* clock_gettime() is only available since iOS 10. Provide a gettimeofday-based
 * replacement so the armv7 slice also runs on iOS 8/9. Our definition wins over
 * the (missing or present) libSystem one at static link time. */
#include <time.h>
#include <sys/time.h>
#include <mach/mach_time.h>

int clock_gettime(clockid_t clk_id, struct timespec *tp) {
    if (!tp) {
        return -1;
    }
    if (clk_id == CLOCK_MONOTONIC) {
        static mach_timebase_info_data_t tb = { 0, 0 };
        if (tb.denom == 0) {
            mach_timebase_info(&tb);
        }
        uint64_t t = mach_absolute_time();
        uint64_t ns = t * tb.numer / tb.denom;
        tp->tv_sec = ns / 1000000000ULL;
        tp->tv_nsec = ns % 1000000000ULL;
        return 0;
    }
    struct timeval tv;
    int ret = gettimeofday(&tv, NULL);
    tp->tv_sec = tv.tv_sec;
    tp->tv_nsec = tv.tv_usec * 1000;
    return ret;
}
#endif
