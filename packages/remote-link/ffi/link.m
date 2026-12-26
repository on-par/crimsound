// A remote control's end of the connection: finds Macs with Bonjour, shows one the pairing code or the key from
// pairing, and passes messages on. What they say is none of its business. The TLS settings and labels are those of
// apps/mac/ffi/remote.m.
//
// No call waits, but for crl_wait. Connections and browsers live on `queue`; what the calls read is behind `news`.
// Neither keys nor codes are logged.
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <Security/Security.h>
#include <dns_sd.h>
#include <string.h>
#include "link.h"

enum { NONE = 0, CONNECTING = 1, READY = 2, REFUSED = -2, NO_KEY = -3, CLOSED = -4, FAILED = -5, UNREACHABLE = -6 };
enum { USE_KEY, USE_CODE, USE_WRONG_KEY, USE_NO_TLS, USE_WEAK_SUITE };
enum { CONTROL = 1, PAIRING = 2 };
enum {
    HANDSHAKE_SECONDS = 8,
    MOST_WAITING = 64, // messages that nobody has read; until someone does, no more are received
};
#define SUITE ((tls_ciphersuite_t)TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)

@interface CrlLink : NSObject {
@public
    nw_connection_t conn;
    uint64_t run;
    DNSServiceRef resolver;        // until the Mac's address is known,
    void (^begin)(nw_endpoint_t); // and then this connects to it
    bool paused; // because of MOST_WAITING
}
@end
@implementation CrlLink
@end

static dispatch_queue_t queue;
static uint32_t longest;
static NSString *store;

// On `queue`.
static CrlLink *current;
static nw_browser_t browsers[2];

// Behind `news`.
static NSCondition *news;
static NSMutableArray<NSData *> *inbox;
static NSMutableDictionary<NSString *, NSNumber *> *macs; // a name, and which services it offers
static NSArray<NSString *> *paired;                        // names, the one paired last first
static int32_t state, look_error;
static uint64_t run; // counts connections: what an earlier one still has to say does not count
static uint64_t changes, seen;
static bool looking;
static NSString *asked;             // the Mac of this connection
static NSData *new_ident, *new_key; // worked out when it was ready
static void (*tell)(void);

static dispatch_data_t data_of(NSData *d) { return dispatch_data_create(d.bytes, d.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT); }
static NSData *text_data(const char *t) { return [NSData dataWithBytes:t length:strlen(t)]; }
static NSString *string_of(const uint8_t *t, size_t n) { return [[NSString alloc] initWithBytes:t length:n encoding:NSUTF8StringEncoding] ?: @""; }

static void changed(void (^change)(void)) {
    [news lock];
    change();
    changes++;
    void (*to)(void) = tell;
    [news broadcast];
    [news unlock];
    if (to) to();
}

// The keychain. One key for each Mac, under the id from pairing and with the Mac's name beside it.

static NSMutableDictionary *item(NSString *ident) {
    NSMutableDictionary *q = [@{
        (id)kSecClass : (id)kSecClassGenericPassword,
        (id)kSecAttrService : store,
        (id)kSecAttrSynchronizable : @NO, // this device's alone
    } mutableCopy];
    if (ident) q[(id)kSecAttrAccount] = ident;
    return q;
}

static NSString *mac_of(NSDictionary *kept) {
    NSData *name = kept[(id)kSecAttrGeneric];
    return ([name isKindOfClass:NSData.class] ? [[NSString alloc] initWithData:name encoding:NSUTF8StringEncoding] : nil) ?: @"";
}

static NSArray<NSDictionary *> *all_kept(OSStatus *status) {
    NSMutableDictionary *q = item(nil);
    q[(id)kSecMatchLimit] = (id)kSecMatchLimitAll;
    q[(id)kSecReturnAttributes] = @YES;
    CFTypeRef found = NULL;
    *status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &found);
    if (*status == errSecItemNotFound) *status = 0;
    if (!found) return @[];
    return [(NSArray *)CFBridgingRelease(found) sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[(id)kSecAttrCreationDate] compare:a[(id)kSecAttrCreationDate]];
    }];
}

static OSStatus list_paired(void) {
    OSStatus status = 0;
    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *d in all_kept(&status)) if (![names containsObject:mac_of(d)]) [names addObject:mac_of(d)];
    changed(^{ paired = names; });
    return status;
}

static bool load_key(NSString *mac, NSData **ident, NSData **key) {
    OSStatus status = 0;
    for (NSDictionary *d in all_kept(&status)) {
        if (![mac_of(d) isEqualToString:mac]) continue;
        NSMutableDictionary *q = item(d[(id)kSecAttrAccount]);
        q[(id)kSecReturnData] = @YES;
        CFTypeRef found = NULL;
        if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &found) != 0) return false;
        *ident = [d[(id)kSecAttrAccount] dataUsingEncoding:NSUTF8StringEncoding];
        *key = CFBridgingRelease(found);
        return true;
    }
    return false;
}

static OSStatus forget(NSString *mac) {
    OSStatus status = 0;
    for (NSDictionary *d in all_kept(&status)) {
        if (![mac_of(d) isEqualToString:mac]) continue;
        OSStatus one = SecItemDelete((__bridge CFDictionaryRef)item(d[(id)kSecAttrAccount]));
        if (one != 0) status = one;
    }
    return status;
}

int32_t crl_forget(const uint8_t *mac, size_t mac_len) {
    @autoreleasepool {
        OSStatus status = forget(string_of(mac, mac_len));
        OSStatus listed = list_paired();
        return status ? status : listed;
    }
}

// Keeps what the connection made for the two of them, once the Mac has said that it did too.
int32_t crl_keep(void) {
    @autoreleasepool {
        [news lock];
        NSData *ident = new_ident, *key = new_key;
        NSString *mac = asked;
        new_ident = new_key = nil;
        [news unlock];
        if (!ident || !key) return FAILED;
        NSMutableString *hex = [NSMutableString string];
        for (size_t i = 0; i < ident.length; i++) [hex appendFormat:@"%02x", ((const uint8_t *)ident.bytes)[i]];
        forget(mac);
        NSMutableDictionary *q = item(hex);
        q[(id)kSecAttrLabel] = @"CrimSound remote control";
        q[(id)kSecAttrGeneric] = [mac dataUsingEncoding:NSUTF8StringEncoding];
        q[(id)kSecValueData] = key;
#if TARGET_OS_IPHONE
        q[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly; // not in backups for another
#endif
        OSStatus status = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
        OSStatus listed = list_paired();
        return status ? status : listed;
    }
}

// Browsers, on `queue`

static void browse(int ix) {
    const int32_t kind = ix ? PAIRING : CONTROL;
    nw_parameters_t p = nw_parameters_create();
    nw_browser_t b = nw_browser_create(nw_browse_descriptor_create_bonjour_service(ix ? "_crimsound-pair._tcp" : "_crimsound._tcp", "local"), p);
    browsers[ix] = b;
    nw_browser_set_queue(b, queue);
    nw_browser_set_browse_results_changed_handler(b, ^(nw_browse_result_t before, nw_browse_result_t now, bool all) {
        (void)all;
        nw_endpoint_t at = nw_browse_result_copy_endpoint(now ?: before);
        const char *utf8 = at ? nw_endpoint_get_bonjour_service_name(at) : NULL;
        NSString *name = utf8 ? @(utf8) : nil;
        if (!name || browsers[ix] != b) return;
        changed(^{
            int32_t offers = macs[name].intValue;
            offers = now ? offers | kind : offers & ~kind;
            macs[name] = offers ? @(offers) : nil;
        });
    });
    nw_browser_set_state_changed_handler(b, ^(nw_browser_state_t to, nw_error_t error) {
        if (browsers[ix] != b || to == nw_browser_state_cancelled) return;
        int32_t code = error ? nw_error_get_error_code(error) : 0;
        changed(^{ look_error = to == nw_browser_state_ready ? 0 : code; });
        if (to != nw_browser_state_failed) return;
        nw_browser_cancel(b);
        browsers[ix] = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * (int64_t)NSEC_PER_SEC), queue, ^{
            [news lock];
            bool still = looking;
            [news unlock];
            if (still && !browsers[ix]) browse(ix);
        });
    });
    nw_browser_start(b);
}

static void look(bool on) {
    changed(^{
        looking = on;
        look_error = 0;
        [macs removeAllObjects];
    });
    dispatch_async(queue, ^{
        for (int i = 0; i < 2; i++) {
            if (browsers[i]) nw_browser_cancel(browsers[i]);
            browsers[i] = nil;
            if (on) browse(i);
        }
    });
}

void crl_look(uint32_t on) { look(on != 0); }

int32_t crl_look_error(void) {
    [news lock];
    int32_t e = look_error;
    [news unlock];
    return e;
}

static int64_t copy_name(NSString *name, uint8_t *out, size_t cap) {
    NSData *text = [name dataUsingEncoding:NSUTF8StringEncoding];
    if (text.length > cap) return 0;
    memcpy(out, text.bytes, text.length);
    return (int64_t)text.length;
}

// The name of a Mac that was found and what it offers. -1 when there are no more.
int64_t crl_mac(uint32_t ix, uint32_t *offers, uint8_t *out, size_t cap) {
    @autoreleasepool {
        [news lock];
        NSArray<NSString *> *names = [macs.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        NSString *name = ix < names.count ? names[ix] : nil;
        *offers = name ? macs[name].unsignedIntValue : 0;
        [news unlock];
        return name ? copy_name(name, out, cap) : -1;
    }
}

// The name of a Mac there is a key for. -1 when there are no more.
int64_t crl_paired(uint32_t ix, uint8_t *out, size_t cap) {
    @autoreleasepool {
        [news lock];
        NSString *name = ix < paired.count ? paired[ix] : nil;
        [news unlock];
        return name ? copy_name(name, out, cap) : -1;
    }
}

// The connection, on `queue`

static void became(CrlLink *l, int32_t to) {
    changed(^{ if (l->run == run && state > 0) state = to; });
    if (to > 0 || !l->conn) return;
    nw_connection_cancel(l->conn);
    l->conn = nil;
}

static void receive(CrlLink *l) {
    if (!l->conn) return;
    nw_connection_receive(l->conn, 4, 4, ^(dispatch_data_t head, nw_content_context_t c, bool done, nw_error_t e) {
        (void)c, (void)done, (void)e;
        uint32_t size = 0;
        if (!l->conn) return;
        if (!head || dispatch_data_get_size(head) != 4) return became(l, CLOSED);
        [(NSData *)head getBytes:&size length:4];
        size = CFSwapInt32BigToHost(size);
        if (size == 0 || size > longest) return became(l, CLOSED);
        nw_connection_receive(l->conn, size, size, ^(dispatch_data_t body, nw_content_context_t c2, bool done2, nw_error_t e2) {
            (void)c2, (void)done2, (void)e2;
            if (!l->conn) return;
            if (!body || dispatch_data_get_size(body) != size) return became(l, CLOSED);
            NSData *text = [NSData dataWithData:(NSData *)body];
            __block bool full = false;
            changed(^{
                if (l->run != run) return;
                [inbox addObject:text];
                full = inbox.count >= MOST_WAITING;
            });
            l->paused = full;
            if (!full) receive(l);
        });
    });
}

static NSData *derived(sec_protocol_metadata_t tls, const char *label, size_t size) {
    dispatch_data_t d = sec_protocol_metadata_create_secret(tls, strlen(label), label, size);
    return d && dispatch_data_get_size(d) == size ? [NSData dataWithData:(NSData *)d] : nil;
}

static nw_parameters_t parameters(NSData *ident, NSData *key, uint32_t use) {
    nw_parameters_configure_protocol_block_t tls = ^(nw_protocol_options_t options) {
        sec_protocol_options_t o = nw_tls_copy_sec_protocol_options(options);
        sec_protocol_options_add_pre_shared_key(o, data_of(key), data_of(ident));
        sec_protocol_options_set_min_tls_protocol_version(o, tls_protocol_version_TLSv12);
        sec_protocol_options_set_max_tls_protocol_version(o, tls_protocol_version_TLSv12);
        sec_protocol_options_append_tls_ciphersuite(o, use == USE_WEAK_SUITE ? (tls_ciphersuite_t)TLS_PSK_WITH_AES_128_GCM_SHA256 : SUITE);
        sec_protocol_options_set_tls_resumption_enabled(o, false);
        sec_protocol_options_set_tls_tickets_enabled(o, false);
    };
    nw_parameters_t p = nw_parameters_create_secure_tcp(use == USE_NO_TLS ? NW_PARAMETERS_DISABLE_PROTOCOL : tls, ^(nw_protocol_options_t tcp) {
        nw_tcp_options_set_no_delay(tcp, true);
        nw_tcp_options_set_enable_keepalive(tcp, true);
        nw_tcp_options_set_keepalive_idle_time(tcp, 10);
        nw_tcp_options_set_keepalive_interval(tcp, 5);
        nw_tcp_options_set_keepalive_count(tcp, 4);
    });
    nw_parameters_set_local_only(p, true); // nobody beyond this network
    return p;
}

static void start(CrlLink *l, nw_endpoint_t mac, nw_parameters_t p, bool pairing, bool must_be_strong) {
    l->conn = nw_connection_create(mac, p);
    nw_connection_set_queue(l->conn, queue);
    nw_connection_set_state_changed_handler(l->conn, ^(nw_connection_state_t to, nw_error_t error) {
        if (!l->conn) return;
        if (to == nw_connection_state_ready) {
            nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(l->conn, nw_protocol_copy_tls_definition());
            sec_protocol_metadata_t tls = meta ? nw_tls_copy_sec_protocol_metadata(meta) : nil;
            // The system's own suites have no fresh key exchange, and stay on offer.
            if (must_be_strong && (!tls || sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls) != SUITE)) return became(l, REFUSED);
            if (pairing && tls) {
                // Now: the Mac hangs up after its reply, and then there is no connection to ask.
                NSData *ident = derived(tls, "EXPORTER-crimsound-remote-id", 16), *key = derived(tls, "EXPORTER-crimsound-remote-key", 32);
                changed(^{ if (l->run == run) { new_ident = ident; new_key = key; } });
            }
            became(l, READY);
            receive(l);
        } else if (to == nw_connection_state_failed || to == nw_connection_state_cancelled || (to == nw_connection_state_waiting && error)) {
            // What TLS says against it is about the key. Anything else may be better the next time.
            became(l, error && nw_error_get_error_domain(error) == nw_error_domain_tls ? REFUSED : UNREACHABLE);
        }
    });
    nw_connection_start(l->conn);
}

static void stop_resolving(CrlLink *l) {
    if (l->resolver) DNSServiceRefDeallocate(l->resolver);
    l->resolver = NULL;
    l->begin = nil;
}

// Whatever it waits for, it does not wait longer than this.
static void late(CrlLink *l) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, HANDSHAKE_SECONDS * (int64_t)NSEC_PER_SEC), queue, ^{
        [news lock];
        bool waits = l->run == run && state == CONNECTING;
        [news unlock];
        if (!waits) return;
        stop_resolving(l);
        became(l, UNREACHABLE);
    });
}

static void resolved(DNSServiceRef ref, DNSServiceFlags flags, uint32_t interface, DNSServiceErrorType err, const char *full, const char *host, uint16_t port, uint16_t text_len, const unsigned char *text, void *link) {
    (void)ref, (void)flags, (void)interface, (void)full, (void)text_len, (void)text;
    CrlLink *l = (__bridge CrlLink *)link;
    void (^begin)(nw_endpoint_t) = l->begin;
    stop_resolving(l);
    if (err) return became(l, UNREACHABLE);
    char digits[8];
    snprintf(digits, sizeof digits, "%u", CFSwapInt16BigToHost(port));
    begin(nw_endpoint_create_host(host, digits));
}

// A connection to the Bonjour name itself goes on looking for the Mac when TLS has failed, and never says that it has.
// One to the address says so at once.
static void resolve(CrlLink *l, NSString *mac, const char *type) {
    if (DNSServiceResolve(&l->resolver, 0, kDNSServiceInterfaceIndexAny, mac.UTF8String, type, "local.", resolved, (__bridge void *)l)) return became(l, UNREACHABLE);
    DNSServiceSetDispatchQueue(l->resolver, queue);
}

// Ends the connection there is, and with `next` makes that one the connection.
static void replace(CrlLink *next, int32_t to, NSString *mac, void (^begin)(void)) {
    changed(^{
        run++;
        next->run = run;
        state = to;
        asked = mac;
        new_ident = new_key = nil;
        [inbox removeAllObjects];
    });
    dispatch_async(queue, ^{
        if (current) stop_resolving(current);
        if (current && current->conn) {
            nw_connection_cancel(current->conn);
            current->conn = nil;
        }
        current = next;
        if (begin) begin();
    });
}

void crl_close(void) { replace([CrlLink new], NONE, nil, nil); }

void crl_open(uint32_t pairing, uint32_t use, const uint8_t *mac, size_t mac_len, const uint8_t *code, size_t code_len) {
    @autoreleasepool {
        NSString *name = string_of(mac, mac_len);
        NSData *ident = text_data("crimsound-pairing"), *key = [NSData dataWithBytes:code length:code_len];
        CrlLink *l = [CrlLink new];
#if TARGET_OS_IPHONE
        if (use != USE_CODE) use = USE_KEY; // the others are for tests of the Mac
#endif
        if (use == USE_WRONG_KEY) {
            NSMutableData *any = [NSMutableData dataWithLength:32];
            if (SecRandomCopyBytes(kSecRandomDefault, 32, any.mutableBytes) != 0) return replace(l, FAILED, name, nil);
            ident = text_data("0123456789abcdef0123456789abcdef");
            key = any;
        } else if ((use == USE_KEY || use == USE_WEAK_SUITE) && !load_key(name, &ident, &key)) return replace(l, NO_KEY, name, nil);
        nw_parameters_t p = parameters(ident, key, use);
        replace(l, CONNECTING, name, ^{
            l->begin = ^(nw_endpoint_t at) { start(l, at, p, pairing != 0, use == USE_KEY || use == USE_CODE); };
            resolve(l, name, pairing ? "_crimsound-pair._tcp" : "_crimsound._tcp");
            late(l);
        });
    }
}

int32_t crl_state(void) {
    [news lock];
    int32_t s = state;
    [news unlock];
    return s;
}

// Sends a message, or with `claim` only says that one of so many bytes follows.
int32_t crl_send(const uint8_t *text, size_t text_len, uint32_t claim) {
    @autoreleasepool {
        if (crl_state() != READY) return CLOSED;
        uint32_t size = CFSwapInt32HostToBig(claim ? claim : (uint32_t)text_len);
        NSMutableData *frame = [NSMutableData dataWithBytes:&size length:4];
        [frame appendBytes:text length:text_len];
        dispatch_async(queue, ^{
            CrlLink *l = current;
            if (!l || !l->conn) return;
            nw_connection_send(l->conn, data_of(frame), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
                if (error) became(l, CLOSED);
            });
        });
        return 0;
    }
}

// The next message, or 0 if there is none. Those that came before the end of a connection are still there after it.
int64_t crl_next(uint8_t *out, size_t cap) {
    @autoreleasepool {
        [news lock];
        NSData *text = inbox.firstObject;
        if (text) [inbox removeObjectAtIndex:0];
        [news unlock];
        if (!text) return 0;
        dispatch_async(queue, ^{
            if (!current || !current->paused) return;
            current->paused = false;
            receive(current);
        });
        if (text.length > cap) return 0; // `most` was more than there is room for
        memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}

int32_t crl_set_up(const uint8_t *name, size_t name_len, uint32_t most) {
    @autoreleasepool {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            queue = dispatch_queue_create("crimsound.remote-link", DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL);
            news = [NSCondition new];
            inbox = [NSMutableArray array];
            macs = [NSMutableDictionary dictionary];
        });
        longest = most;
        store = string_of(name, name_len);
        return list_paired();
    }
}

void crl_on_news(void (*to)(void)) {
    [news lock]; // nil before crl_set_up: then nobody else is here either
    tell = to;
    [news unlock];
}

void crl_rest(uint32_t on) {
    if (!queue) return;
    static bool was;
    if (on) {
        [news lock];
        was = looking;
        [news unlock];
        crl_close();
        look(false);
    } else if (was) {
        was = false;
        look(true);
    }
}

// Waits until something is new since the last call, or for so long.
void crl_wait(uint32_t ms) {
    @autoreleasepool {
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        [news lock];
        while (changes == seen && [news waitUntilDate:until]) {}
        seen = changes;
        [news unlock];
    }
}

uint64_t crl_now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }
