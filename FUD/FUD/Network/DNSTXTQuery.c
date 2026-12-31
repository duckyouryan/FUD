#include "DNSTXTQuery.h"

#include <dns_sd.h>
#include <stdio.h>
#include <string.h>
#include <sys/select.h>

typedef struct {
  char *buf;
  size_t cap;
  size_t len;
} txt_out_t;

static void txt_cb(DNSServiceRef sdRef, DNSServiceFlags flags,
                   uint32_t interfaceIndex, DNSServiceErrorType errorCode,
                   const char *fullname, uint16_t rrtype, uint16_t rrclass,
                   uint16_t rdlen, const void *rdata, uint32_t ttl,
                   void *context) {
  (void)sdRef; (void)flags; (void)interfaceIndex; (void)fullname;
  (void)rrtype; (void)rrclass; (void)ttl;
  if (errorCode != kDNSServiceErr_NoError || !rdata) return;

  txt_out_t *o = context;
  const uint8_t *p = rdata, *end = p + rdlen;
  while (p < end && o->len + 1 < o->cap) {
    uint8_t n = *p++;
    if (p + n > end) break;
    size_t room = o->cap - o->len - 1;
    size_t cpy = n < room ? n : room;
    memcpy(o->buf + o->len, p, cpy);
    o->len += cpy;
    if (p + n < end && o->len + 1 < o->cap) o->buf[o->len++] = '\n';
    p += n;
  }
  o->buf[o->len] = 0;
}

bool DNSTXTQuery(const char *fullname, char *out, size_t outlen) {
  if (outlen == 0) return false;
  out[0] = 0;
  txt_out_t ctx = {out, outlen, 0};

  DNSServiceRef ref = NULL;
  DNSServiceErrorType err = DNSServiceQueryRecord(
      &ref, 0, 0, fullname, kDNSServiceType_TXT, kDNSServiceClass_IN,
      txt_cb, &ctx);
  if (err != kDNSServiceErr_NoError || !ref) return false;

  int fd = DNSServiceRefSockFD(ref);
  bool got = false;
  for (int i = 0; i < 40 && !got; i++) {  // ~2s budget
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(fd, &fds);
    struct timeval tv = {0, 50000};
    if (select(fd + 1, &fds, NULL, NULL, &tv) > 0 && FD_ISSET(fd, &fds)) {
      if (DNSServiceProcessResult(ref) == kDNSServiceErr_NoError) {
        if (ctx.len > 0) got = true;
      } else {
        break;
      }
    }
  }
  DNSServiceRefDeallocate(ref);
  return got;
}
