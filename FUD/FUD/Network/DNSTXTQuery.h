#ifndef DNSTXTQuery_h
#define DNSTXTQuery_h

#include <stdbool.h>
#include <stddef.h>

// Synchronously fetch the TXT record of a full DNS name (e.g.
// "iPad 2._fud._tcp.local.") and parse it into "key=value" entries separated
// by '\n'. Returns false when the record doesn't arrive in time.
//
// Why this exists: NWBrowser reports Bonjour services fine, but its results
// carry metadata=<none> for third-party apps on current macOS, so the TXT
// (which dns-sd -Z reads happily) has to be queried directly.
bool DNSTXTQuery(const char *fullname, char *out, size_t outlen);

#endif
