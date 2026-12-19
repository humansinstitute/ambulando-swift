#pragma once
#include <stdlib.h>
#include <string.h>
#include <curl/curl.h>
#include <zlib.h>
#include <arpa/inet.h>
#include <stdatomic.h>
#include <time.h>

// Check the actual socket destination, including after DNS changes. IPv4 only
// until we can enforce equivalent rules for NAT64 and tunnel addresses.
static inline int site_public(uint32_t ip) {
    unsigned a = ip >> 24, b = (ip >> 16) & 255;
    return a && a < 224 && a != 10 && a != 127 &&
        !(a == 100 && b >= 64 && b <= 127) &&
        !(a == 169 && b == 254) && !(a == 172 && b >= 16 && b <= 31) &&
        !(a == 192 && (b == 168 || (ip >> 8) == 0xc00000 || (ip >> 8) == 0xc00002 || (ip >> 8) == 0xc05863)) &&
        !(a == 198 && (b == 18 || b == 19 || (ip >> 8) == 0xc63364)) &&
        (ip >> 8) != 0xcb0071;
}
static curl_socket_t site_open(void *ctx, curlsocktype purpose, struct curl_sockaddr *addr) {
    if (addr->family != AF_INET || !site_public(ntohl(((struct sockaddr_in *)&addr->addr)->sin_addr.s_addr)))
        return CURL_SOCKET_BAD;
    return socket(addr->family, addr->socktype, addr->protocol);
}
typedef struct { atomic_bool stopped; double deadline; } SiteGate;
static inline SiteGate *site_gate(void) { return calloc(1, sizeof(SiteGate)); }
static inline void site_stop(SiteGate *gate) { atomic_store(&gate->stopped, 1); }
static int site_progress(void *p, curl_off_t a, curl_off_t b, curl_off_t c, curl_off_t d) {
    SiteGate *gate = p;
    return atomic_load(&gate->stopped) || (gate->deadline && (double)clock_gettime_nsec_np(CLOCK_REALTIME) / 1e9 >= gate->deadline);
}
typedef struct { char *bytes; size_t size, limit; } SiteBuffer;
static size_t site_write(char *bytes, size_t width, size_t count, void *ctx) {
    SiteBuffer *b = ctx;
    size_t n = width * count;
    if (n > (b->limit ? b->limit : 8388608) - b->size) return 0;
    char *next = realloc(b->bytes, b->size + n);
    if (!next) return 0;
    memcpy(next + b->size, bytes, n);
    b->bytes = next;
    b->size += n;
    return n;
}
// Fresh handle per request. No shared state, redirects, proxy or cookie engine.
static inline long site_request(SiteGate *gate, const char *url, const char *method,
                                struct curl_slist *headers, const void *body, size_t length,
                                SiteBuffer *out, SiteBuffer *fields) {
    CURL *c = curl_easy_init();
    long status = 0;
    if (!c || site_progress(gate, 0, 0, 0, 0)) goto done;
#define SITE_SET(key, value) if (curl_easy_setopt(c, CURLOPT_##key, value) != CURLE_OK) goto done
    SITE_SET(URL, url);
    SITE_SET(PROXY, "");
    SITE_SET(IPRESOLVE, CURL_IPRESOLVE_V4);
    SITE_SET(OPENSOCKETFUNCTION, site_open);
    SITE_SET(NOSIGNAL, 1L);
    SITE_SET(TIMEOUT, 35L);
    SITE_SET(XFERINFOFUNCTION, site_progress);
    SITE_SET(XFERINFODATA, gate);
    SITE_SET(NOPROGRESS, 0L);
    SITE_SET(HTTPHEADER, headers);
    SITE_SET(WRITEFUNCTION, site_write);
    SITE_SET(WRITEDATA, out);
    SITE_SET(HEADERFUNCTION, site_write);
    SITE_SET(HEADERDATA, fields);
    if (length) {
        SITE_SET(POSTFIELDSIZE, (long)length);
        SITE_SET(POSTFIELDS, body);
    }
    if (!strcmp(method,"HEAD")) { SITE_SET(NOBODY, 1L); }
    SITE_SET(CUSTOMREQUEST, method);
    if (curl_easy_perform(c) == CURLE_OK) curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &status);
#undef SITE_SET
done:
    if (c) curl_easy_cleanup(c);
    return status;
}
static inline int site_inflate(void *dest, unsigned size, const void *src, unsigned length) {
    z_stream stream = {0};
    stream.next_in = (Bytef *)src;
    stream.avail_in = length;
    stream.next_out = dest;
    stream.avail_out = size;
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return 0;
    int ok = inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.total_out == size && stream.total_in == length;
    inflateEnd(&stream);
    return ok;
}
