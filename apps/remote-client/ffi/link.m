// The test client's connection: finds the Mac with Bonjour, shows it the pairing code or the key from pairing, and
// passes messages on. The TLS settings and labels are those of apps/mac/ffi/remote.m.
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <Security/Security.h>
#include <string.h>

enum { FOUND_NOTHING = -1, REFUSED = -2, NO_KEY = -3, CLOSED = -4, FAILED = -5 };
enum { USE_KEY, USE_CODE, USE_WRONG_KEY, USE_NO_TLS, USE_WEAK_SUITE };
#define SUITE ((tls_ciphersuite_t)TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)

static dispatch_queue_t queue;
static nw_connection_t conn;
static NSCondition *news;
static NSMutableArray<NSData *> *inbox;
static bool ready, closed;
static NSData *new_ident, *new_key; // worked out when the connection was ready
static uint32_t longest;

static dispatch_data_t data_of(NSData *d) { return dispatch_data_create(d.bytes, d.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT); }
static NSData *text_data(const char *t) { return [NSData dataWithBytes:t length:strlen(t)]; }

// Beside the Mac app's own keys, so both can be on one Mac. REMOTE_CLIENT=2 is another device, with a key of its own.
static NSMutableDictionary *item(void) {
    NSString *service = [@"dev.blood.crimsound.remote-client" stringByAppendingString:NSProcessInfo.processInfo.environment[@"REMOTE_CLIENT"] ?: @""];
    return [@{(id)kSecClass : (id)kSecClassGenericPassword, (id)kSecAttrService : service, (id)kSecAttrSynchronizable : @NO} mutableCopy];
}

static bool load_key(NSData **ident, NSData **key) {
    NSMutableDictionary *q = item();
    q[(id)kSecReturnAttributes] = q[(id)kSecReturnData] = @YES;
    CFTypeRef found = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &found) != 0) return false;
    NSDictionary *d = CFBridgingRelease(found);
    *ident = [d[(id)kSecAttrAccount] dataUsingEncoding:NSUTF8StringEncoding];
    *key = d[(id)kSecValueData];
    return true;
}

int32_t crc_forget(void) { return SecItemDelete((__bridge CFDictionaryRef)item()); }

static NSData *derived(nw_connection_t c, const char *label, size_t size) {
    nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(c, nw_protocol_copy_tls_definition());
    dispatch_data_t d = meta ? sec_protocol_metadata_create_secret(nw_tls_copy_sec_protocol_metadata(meta), strlen(label), label, size) : NULL;
    return d ? [NSData dataWithData:(NSData *)d] : nil;
}

// Keeps what the connection made for the two of them, once the Mac has said that it did too.
int32_t crc_keep(void) {
    @autoreleasepool {
        NSData *ident = new_ident, *key = new_key;
        new_ident = new_key = nil;
        if (!ident || !key) return FAILED;
        NSMutableString *hex = [NSMutableString string];
        for (size_t i = 0; i < ident.length; i++) [hex appendFormat:@"%02x", ((const uint8_t *)ident.bytes)[i]];
        crc_forget();
        NSMutableDictionary *q = item();
        q[(id)kSecAttrLabel] = @"CrimSound remote test client";
        q[(id)kSecAttrAccount] = hex;
        q[(id)kSecValueData] = key;
        return SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    }
}

// What an earlier connection still has to say does not count.
static void end(nw_connection_t c) {
    if (c != conn) return;
    [news lock];
    closed = true;
    [news broadcast];
    [news unlock];
}

static void receive(nw_connection_t from) {
    nw_connection_receive(from, 4, 4, ^(dispatch_data_t head, nw_content_context_t c, bool done, nw_error_t e) {
        (void)c, (void)done, (void)e;
        uint32_t size = 0;
        if (!head || dispatch_data_get_size(head) != 4) return end(from);
        [(NSData *)head getBytes:&size length:4];
        size = CFSwapInt32BigToHost(size);
        if (size == 0 || size > longest) return end(from);
        nw_connection_receive(from, size, size, ^(dispatch_data_t body, nw_content_context_t c2, bool done2, nw_error_t e2) {
            (void)c2, (void)done2, (void)e2;
            if (!body) return end(from);
            [news lock];
            [inbox addObject:[NSData dataWithData:(NSData *)body]];
            [news broadcast];
            [news unlock];
            receive(from);
        });
    });
}

static nw_endpoint_t find(const char *type, double seconds) {
    dispatch_semaphore_t found = dispatch_semaphore_create(0);
    __block nw_endpoint_t at = nil;
    nw_browser_t browser = nw_browser_create(nw_browse_descriptor_create_bonjour_service(type, "local"), nw_parameters_create());
    nw_browser_set_queue(browser, queue);
    nw_browser_set_browse_results_changed_handler(browser, ^(nw_browse_result_t before, nw_browse_result_t now, bool all) {
        (void)before, (void)all;
        if (!now || at) return;
        at = nw_browse_result_copy_endpoint(now);
        dispatch_semaphore_signal(found);
    });
    nw_browser_start(browser);
    dispatch_semaphore_wait(found, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)));
    nw_browser_cancel(browser);
    return at;
}

int32_t crc_open(uint32_t pairing, uint32_t use, const uint8_t *code, size_t code_len, uint32_t most) {
    @autoreleasepool {
        if (conn) nw_connection_cancel(conn);
        conn = nil;
        ready = closed = false;
        if (!queue) queue = dispatch_queue_create("remote-client", DISPATCH_QUEUE_SERIAL);
        news = [NSCondition new];
        inbox = [NSMutableArray array];
        longest = most;
        NSData *ident = text_data("crimsound-pairing"), *key = [NSData dataWithBytes:code length:code_len];
        if ((use == USE_KEY || use == USE_WEAK_SUITE) && !load_key(&ident, &key)) return NO_KEY;
        if (use == USE_WRONG_KEY) {
            NSMutableData *any = [NSMutableData dataWithLength:32];
            if (SecRandomCopyBytes(kSecRandomDefault, 32, any.mutableBytes) != 0) return FAILED;
            ident = text_data("0123456789abcdef0123456789abcdef");
            key = any;
        }
        nw_endpoint_t mac = find(pairing ? "_crimsound-pair._tcp" : "_crimsound._tcp", 4);
        if (!mac) return FOUND_NOTHING;
        nw_parameters_configure_protocol_block_t tls = ^(nw_protocol_options_t options) {
            sec_protocol_options_t o = nw_tls_copy_sec_protocol_options(options);
            sec_protocol_options_add_pre_shared_key(o, data_of(key), data_of(ident));
            sec_protocol_options_set_min_tls_protocol_version(o, tls_protocol_version_TLSv12);
            sec_protocol_options_set_max_tls_protocol_version(o, tls_protocol_version_TLSv12);
            sec_protocol_options_append_tls_ciphersuite(o, use == USE_WEAK_SUITE ? (tls_ciphersuite_t)TLS_PSK_WITH_AES_128_GCM_SHA256 : SUITE);
        };
        conn = nw_connection_create(mac, nw_parameters_create_secure_tcp(use == USE_NO_TLS ? NW_PARAMETERS_DISABLE_PROTOCOL : tls, ^(nw_protocol_options_t tcp) { nw_tcp_options_set_no_delay(tcp, true); }));
        __unsafe_unretained nw_connection_t mine = conn;
        nw_connection_set_queue(conn, queue);
        nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
            if (state == nw_connection_state_ready) {
                // The system's own suites have no fresh key exchange, and stay on offer.
                nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(mine, nw_protocol_copy_tls_definition());
                if ((use == USE_KEY || use == USE_CODE) && (!meta || sec_protocol_metadata_get_negotiated_tls_ciphersuite(nw_tls_copy_sec_protocol_metadata(meta)) != SUITE)) return end(mine);
                if (pairing) {
                    // Now: the Mac hangs up after its reply, and then there is no connection to ask.
                    new_ident = derived(mine, "EXPORTER-crimsound-remote-id", 16);
                    new_key = derived(mine, "EXPORTER-crimsound-remote-key", 32);
                }
                [news lock];
                ready = true;
                [news broadcast];
                [news unlock];
                receive(mine);
            } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled || (state == nw_connection_state_waiting && error)) end(mine);
        });
        nw_connection_start(conn);
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:6];
        [news lock];
        while (!ready && !closed && [news waitUntilDate:until]) {}
        bool in = ready;
        [news unlock];
        return in ? 0 : REFUSED;
    }
}

// Sends a message, or with `claim` only says that one of so many bytes follows.
int32_t crc_send(const uint8_t *text, size_t text_len, uint32_t claim) {
    @autoreleasepool {
        uint32_t size = CFSwapInt32HostToBig(claim ? claim : (uint32_t)text_len);
        NSMutableData *frame = [NSMutableData dataWithBytes:&size length:4];
        [frame appendBytes:text length:text_len];
        dispatch_semaphore_t sent = dispatch_semaphore_create(0);
        __block bool ok = false;
        nw_connection_send(conn, data_of(frame), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
            ok = !error;
            dispatch_semaphore_signal(sent);
        });
        dispatch_semaphore_wait(sent, dispatch_time(DISPATCH_TIME_NOW, 3 * (int64_t)NSEC_PER_SEC));
        return ok ? 0 : CLOSED;
    }
}

// The next message, 0 if none came in time, or CLOSED.
int64_t crc_next(uint32_t ms, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        [news lock];
        while (inbox.count == 0 && !closed && [news waitUntilDate:until]) {}
        NSData *text = inbox.firstObject;
        if (text) [inbox removeObjectAtIndex:0];
        bool over = closed;
        [news unlock];
        if (!text) return over ? CLOSED : 0;
        if (text.length > cap) return FAILED;
        memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}

uint64_t crc_now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }
