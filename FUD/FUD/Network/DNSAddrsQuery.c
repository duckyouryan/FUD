#include "DNSAddrsQuery.h"

#include <arpa/inet.h>
#include <dns_sd.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/select.h>

// --- step 1: Resolve service instance -> target hostname ---

typedef struct {
  char host[256];
  bool got;
} resolve_out_t;

static void resolve_cb(DNSServiceRef sdRef, DNSServiceFlags flags,
                       uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                       const char *fullname, const char *hosttarget,
                       uint16_t port, uint16_t txtLen, const unsigned char *txt,
                       void *context) {
  (void)sdRef; (void)flags; (void)interfaceIndex; (void)fullname;
  (void)port; (void)txtLen; (void)txt;
  if (errorCode != kDNSServiceErr_NoError || !hosttarget) return;
  resolve_out_t *o = context;
  snprintf(o->host, sizeof(o->host), "%s", hosttarget);
  o->got = true;
}

// --- step 2: GetAddrInfo on hostname -> all IPv4 addresses ---

typedef struct {
  char *buf;
  size_t cap;
  size_t len;
  int count;
} addrs_out_t;

static void add_addr(addrs_out_t *o, const char *ip) {
  size_t n = strlen(ip);
  // need "\n" separator + NUL
  size_t need = n + (o->len > 0 ? 1 : 0) + 1;
  if (o->len + need > o->cap) return;
  if (o->len > 0) o->buf[o->len++] = '\n';
  memcpy(o->buf + o->len, ip, n);
  o->len += n;
  o->buf[o->len] = 0;
  o->count++;
}

static void addr_cb(DNSServiceRef sdRef, DNSServiceFlags flags,
                    uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                    const char *hostname, const struct sockaddr *address,
                    uint32_t ttl, void *context) {
  (void)sdRef; (void)flags; (void)interfaceIndex; (void)hostname; (void)ttl;
  if (errorCode != kDNSServiceErr_NoError || !address) return;
  if (address->sa_family != AF_INET) return;
  const struct sockaddr_in *in = (const struct sockaddr_in *)address;
  char ip[INET_ADDRSTRLEN] = {0};
  if (!inet_ntop(AF_INET, &in->sin_addr, ip, sizeof(ip))) return;
  add_addr(context, ip);
}

static bool pump(DNSServiceRef ref, int maxIters, bool *done) {
  int fd = DNSServiceRefSockFD(ref);
  for (int i = 0; i < maxIters && !*done; i++) {
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(fd, &fds);
    struct timeval tv = {0, 50000};
    if (select(fd + 1, &fds, NULL, NULL, &tv) > 0 && FD_ISSET(fd, &fds)) {
      if (DNSServiceProcessResult(ref) != kDNSServiceErr_NoError) break;
    }
  }
  return *done;
}

bool DNSAddrsForService(const char *name, const char *regtype,
                        const char *domain, char *out, size_t outlen) {
  if (!name || !regtype || !domain || outlen == 0) return false;
  out[0] = 0;

  // 1. instance -> hostname
  resolve_out_t res = {0};
  DNSServiceRef rref = NULL;
  if (DNSServiceResolve(&rref, 0, 0, name, regtype, domain,
                        resolve_cb, &res) != kDNSServiceErr_NoError ||
      !rref)
    return false;
  pump(rref, 40, &res.got);  // ~2s budget, same as TXT query
  DNSServiceRefDeallocate(rref);
  if (!res.got || res.host[0] == 0) return false;

  // 2. hostname -> all A records (one callback per address/interface:
  // Wi-Fi + USB link-local each arrive separately)
  addrs_out_t addrs = {out, outlen, 0, 0};
  DNSServiceRef aref = NULL;
  if (DNSServiceGetAddrInfo(&aref, 0, 0, kDNSServiceProtocol_IPv4, res.host,
                            addr_cb, &addrs) != kDNSServiceErr_NoError ||
      !aref)
    return false;
  // Collect: the first answer usually arrives in milliseconds, and answers
  // trickle in per interface (Wi-Fi + USB link-local separately), with no
  // end-of-list signal (MoreComing means "batch", not "done"). Once we have
  // at least one address, give stragglers a short settle window instead of
  // always burning the full budget - the connect button's responsiveness is
  // this function's caller.
  int fd = DNSServiceRefSockFD(aref);
  int settleLeft = -1;  // iterations left after the first answer
  for (int i = 0; i < 30 && settleLeft != 0; i++) {
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(fd, &fds);
    struct timeval tv = {0, 50000};
    if (select(fd + 1, &fds, NULL, NULL, &tv) > 0 && FD_ISSET(fd, &fds)) {
      if (DNSServiceProcessResult(aref) != kDNSServiceErr_NoError) break;
    }
    if (addrs.count > 0) {
      if (settleLeft < 0) settleLeft = 6;  // ~300ms for other interfaces
      settleLeft--;
    }
  }
  DNSServiceRefDeallocate(aref);
  return addrs.count > 0;
}
