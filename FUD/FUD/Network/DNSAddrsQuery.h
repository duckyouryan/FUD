#ifndef DNSAddrsQuery_h
#define DNSAddrsQuery_h

#include <stdbool.h>
#include <stddef.h>

// Resolve a Bonjour service instance to ALL its IPv4 addresses
// (e.g. Wi-Fi + USB link-local 169.254.x.x).
//
// name/regtype/domain are the separate components, e.g.
//   name="iPad mini 2", regtype="_fud._tcp.", domain="local."
// (name is the plain service instance name as reported by NWBrowser,
// NOT the \032-escaped fullname form used for QueryRecord).
//
// out receives newline-separated IPv4 strings ("192.168.1.5\n169.254.9.8").
// Returns false when nothing resolved in time.
//
// Why: NWConnection to a .service endpoint lets the OS pick ONE address
// (in practice Wi-Fi), so the USB path is never even tried. Resolving every
// A record lets the server dial each IP itself - USB first - and hold one
// TCP link per path, which is what the UDP priority/failover logic needs.
bool DNSAddrsForService(const char *name, const char *regtype,
                        const char *domain, char *out, size_t outlen);

#endif
