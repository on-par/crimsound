// Remote control over the local network: a service found with Bonjour, encrypted and authenticated by TLS from
// Network.framework, and the keys of paired devices in the keychain. What the messages say is none of its business.
//
// Both kinds of connection use TLS with a key that both ends already have, and a fresh key exchange on top of it, so
// what was sent stays secret even if a key gets out later. Someone without a key gets no further than the handshake.
//
// - Pairing has a listener of its own, which only exists while a code is on the screen. The code is the key. After
//   the handshake both ends derive the device's id and its lasting key from the connection (RFC 5705), so neither is
//   ever sent.
// - Control has a listener whose keys are those of the paired devices. Without any there is no listener.
//
// Connections live on `net`, the keychain on `safe`, because it may ask the user something and wait. What the UI
// reads is behind `gate`. Nothing here is called on the audio thread. Neither keys nor codes nor names are logged.
#include "internal.h"
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <Security/Security.h>
#include <os/lock.h>
#include <string.h>

void app_wake_ui(void); // window.m

#define CONTROL_TYPE "_crimsound._tcp"
#define PAIRING_TYPE "_crimsound-pair._tcp"
#define PAIRING_ID "crimsound-pairing"
#define SUITE ((tls_ciphersuite_t)TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)
#define KEYCHAIN_SERVICE @"dev.blood.daw.remote"
// What the lasting id and key are derived for. A remote control has to use the same.
#define ID_LABEL "EXPORTER-crimsound-remote-id"
#define KEY_LABEL "EXPORTER-crimsound-remote-key"
enum {
    ID_BYTES = 16,
    KEY_BYTES = 32,
    PAIR_SECONDS = 120,
    PAIR_TRIES = 5,
    HANDSHAKE_SECONDS = 10,
    MOST_DEVICES = 16,
    MOST_CLIENTS = 8,
    MOST_KNOCKING = 8, // connections that have not shown a key yet
    MOST_WAITING = 16, // messages of a connection that the UI has not read; until it does, no more are received
    MOST_ANSWERS = 64, // answers a connection has not taken; one that does not listen is closed
};

@interface RemoteLink : NSObject {
@public
    nw_connection_t conn;
    uint32_t number;
    bool pairing, ready, asked, closing;
    uint32_t waiting;
    bool paused; // because of `waiting`
    bool sending;
    NSMutableArray<NSData *> *answers;
    NSData *state, *meters;
}
@end
@implementation RemoteLink
@end

@interface RemoteNote : NSObject {
@public
    RemoteLink *link;
    NSData *text;
}
@end
@implementation RemoteNote
@end

@interface RemoteDevice : NSObject {
@public
    NSString *ident, *name;
    NSData *key;
}
@end
@implementation RemoteDevice
@end

static dispatch_queue_t net, safe;

// On `net`.
static nw_listener_t control, pairing;
static NSMutableArray<RemoteLink *> *links;
static NSMutableArray<RemoteDevice *> *devices;
static uint32_t last_link;
static uint64_t run;      // counts starts and stops: what a listener or the keychain says of an earlier one is late
static uint64_t code_run; // the same for codes
static bool wanted;
static uint32_t longest;

// Behind `gate`.
static os_unfair_lock gate = OS_UNFAIR_LOCK_INIT;
static DawRemoteStatus told;
static uint64_t code_ends; // in ns of the clock that goes on during sleep
static NSMutableArray<RemoteNote *> *inbox;
static NSArray<RemoteDevice *> *listed;

// Wakes the UI only for news, or anyone on the network could keep it busy by knocking.
static void tell(void (^change)(DawRemoteStatus *)) {
    os_unfair_lock_lock(&gate);
    DawRemoteStatus before = told;
    change(&told);
    bool same = memcmp(&before, &told, sizeof told) == 0;
    os_unfair_lock_unlock(&gate);
    if (!same) app_wake_ui();
}

static dispatch_data_t data_of(NSData *bytes) { return dispatch_data_create(bytes.bytes, bytes.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT); }
static NSData *text_data(const char *text) { return [NSData dataWithBytes:text length:strlen(text)]; }

// For tests: nobody but this Mac can connect, or hears of the service.
static bool only_here(void) { return getenv("CRIMSOUND_REMOTE_LOCAL") != NULL; }

// The keychain, on `safe`

static NSMutableDictionary *item_query(NSString *ident) {
    NSMutableDictionary *q = [@{
        (id)kSecClass : (id)kSecClassGenericPassword,
        (id)kSecAttrService : KEYCHAIN_SERVICE,
        (id)kSecAttrSynchronizable : @NO, // this Mac's alone
    } mutableCopy];
    if (ident) q[(id)kSecAttrAccount] = ident;
    return q;
}

static OSStatus keep_key(RemoteDevice *d) {
    NSMutableDictionary *q = item_query(d->ident);
    q[(id)kSecAttrLabel] = @"CrimSound remote control";
    q[(id)kSecAttrGeneric] = [d->name dataUsingEncoding:NSUTF8StringEncoding];
    q[(id)kSecValueData] = d->key;
    return SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}

static NSMutableArray<RemoteDevice *> *load_keys(OSStatus *status) {
    NSMutableArray *all = [NSMutableArray array];
    NSMutableDictionary *q = item_query(nil);
    q[(id)kSecMatchLimit] = (id)kSecMatchLimitAll;
    q[(id)kSecReturnAttributes] = @YES;
    CFTypeRef found = NULL;
    *status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &found);
    if (*status == errSecItemNotFound) *status = 0;
    if (*status != 0 || !found) return all;
    NSArray<NSDictionary *> *items = CFBridgingRelease(found);
    for (NSDictionary *item in items) {
        NSString *ident = item[(id)kSecAttrAccount];
        if (![ident isKindOfClass:NSString.class] || all.count == MOST_DEVICES) continue;
        q = item_query(ident);
        q[(id)kSecReturnData] = @YES;
        CFTypeRef key = NULL;
        OSStatus one = SecItemCopyMatching((__bridge CFDictionaryRef)q, &key);
        NSData *bytes = one == 0 ? CFBridgingRelease(key) : nil;
        if (bytes.length != KEY_BYTES) {
            daw_log("warn", "remote.key", one, "a paired device's key cannot be read: it cannot connect");
            if (one != 0) *status = one;
            continue;
        }
        RemoteDevice *d = [RemoteDevice new];
        d->ident = ident;
        NSData *name = item[(id)kSecAttrGeneric];
        d->name = [name isKindOfClass:NSData.class] ? [[NSString alloc] initWithData:name encoding:NSUTF8StringEncoding] ?: @"" : @"";
        d->key = bytes;
        [all addObject:d];
    }
    return all;
}

// Connections, on `net`

static nw_parameters_t parameters(NSArray<NSData *> *idents, NSArray<NSData *> *keys) {
    nw_parameters_t p = nw_parameters_create_secure_tcp(^(nw_protocol_options_t options) {
        sec_protocol_options_t tls = nw_tls_copy_sec_protocol_options(options);
        for (NSUInteger i = 0; i < keys.count; i++) sec_protocol_options_add_pre_shared_key(tls, data_of(keys[i]), data_of(idents[i]));
        // The one suite with a key both ends have, a fresh exchange and authenticated encryption. It is only added to
        // the system's own, which lack the fresh exchange, so `strong` looks at what was agreed on. TLS 1.3 takes no
        // such keys from Network.framework.
        sec_protocol_options_set_min_tls_protocol_version(tls, tls_protocol_version_TLSv12);
        sec_protocol_options_set_max_tls_protocol_version(tls, tls_protocol_version_TLSv12);
        sec_protocol_options_append_tls_ciphersuite(tls, SUITE);
        // Resuming would let a device back in that has been forgotten since.
        sec_protocol_options_set_tls_resumption_enabled(tls, false);
        sec_protocol_options_set_tls_tickets_enabled(tls, false);
    }, ^(nw_protocol_options_t tcp) {
        nw_tcp_options_set_no_delay(tcp, true);
        // Finds out within half a minute that a device has left the network.
        nw_tcp_options_set_enable_keepalive(tcp, true);
        nw_tcp_options_set_keepalive_idle_time(tcp, 10);
        nw_tcp_options_set_keepalive_interval(tcp, 5);
        nw_tcp_options_set_keepalive_count(tcp, 4);
    });
    nw_parameters_set_local_only(p, true); // nobody from beyond this network
    if (only_here()) nw_parameters_set_required_interface_type(p, nw_interface_type_loopback);
    return p;
}

static bool strong(nw_connection_t conn) {
    nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(conn, nw_protocol_copy_tls_definition());
    return meta && sec_protocol_metadata_get_negotiated_tls_ciphersuite(nw_tls_copy_sec_protocol_metadata(meta)) == SUITE;
}

static void count_clients(void) {
    uint32_t n = 0;
    for (RemoteLink *l in links) if (l->ready && !l->pairing) n++;
    tell(^(DawRemoteStatus *s) { s->clients = n; });
}

static void hang_up(RemoteLink *l) {
    if (!l->conn) return;
    nw_connection_t c = l->conn;
    l->conn = nil;
    [links removeObjectIdenticalTo:l];
    if (l->ready && !l->pairing) daw_log("info", "remote.leave", 0, "a paired device is no longer connected");
    nw_connection_force_cancel(c);
    os_unfair_lock_lock(&gate);
    [inbox filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(RemoteNote *n, NSDictionary *b) { (void)b; return n->link != l; }]];
    os_unfair_lock_unlock(&gate);
    count_clients();
}

static void send_next(RemoteLink *l) {
    if (!l->conn || !l->ready || l->sending) return;
    NSData *text = nil;
    if (l->answers.count > 0) {
        text = l->answers[0];
        [l->answers removeObjectAtIndex:0];
    } else if (l->state) {
        text = l->state;
        l->state = nil;
    } else if (l->meters) {
        text = l->meters;
        l->meters = nil;
    } else {
        // Not at once: the last answer may still be on its way.
        if (l->closing) nw_connection_cancel(l->conn);
        return;
    }
    uint32_t size = CFSwapInt32HostToBig((uint32_t)text.length);
    NSMutableData *frame = [NSMutableData dataWithBytes:&size length:4];
    [frame appendData:text];
    l->sending = true;
    nw_connection_send(l->conn, data_of(frame), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
        l->sending = false;
        if (error) hang_up(l);
        else send_next(l);
    });
}

static void receive(RemoteLink *l);

static void received(RemoteLink *l, NSData *text) {
    // One request is all that can be said while pairing.
    if (l->pairing && l->asked) {
        hang_up(l);
        return;
    }
    l->asked = true;
    RemoteNote *note = [RemoteNote new];
    note->link = l;
    note->text = text;
    l->waiting++;
    os_unfair_lock_lock(&gate);
    [inbox addObject:note];
    os_unfair_lock_unlock(&gate);
    app_wake_ui();
    if (l->waiting < MOST_WAITING) receive(l);
    else l->paused = true;
}

// A message is its length in four bytes, the highest first, and then that many bytes.
static void receive(RemoteLink *l) {
    if (!l->conn) return;
    nw_connection_receive(l->conn, 4, 4, ^(dispatch_data_t head, nw_content_context_t c, bool done, nw_error_t error) {
        (void)c, (void)done, (void)error;
        if (!l->conn) return;
        uint32_t size = 0;
        if (!head || dispatch_data_get_size(head) != 4) {
            hang_up(l);
            return;
        }
        [(NSData *)head getBytes:&size length:4];
        size = CFSwapInt32BigToHost(size);
        // Nothing is received or stored of one that is too long, and what follows it cannot be told from it.
        if (size == 0 || size > longest) {
            daw_log("warn", "remote.message", DAW_ERR_LIMIT, "a message was empty or too long: the connection is closed");
            hang_up(l);
            return;
        }
        nw_connection_receive(l->conn, size, size, ^(dispatch_data_t body, nw_content_context_t c2, bool done2, nw_error_t error2) {
            (void)c2, (void)done2, (void)error2;
            if (!l->conn) return;
            if (!body || dispatch_data_get_size(body) != size) hang_up(l);
            else received(l, [NSData dataWithData:(NSData *)body]);
        });
    });
}

static void end_pairing(void) {
    code_run++;
    if (pairing) nw_listener_cancel(pairing);
    pairing = nil;
    os_unfair_lock_lock(&gate);
    code_ends = 0;
    os_unfair_lock_unlock(&gate);
    tell(^(DawRemoteStatus *s) { s->pairing = s->tries = 0; });
}

static void accept_link(nw_connection_t conn, bool to_pair) {
    uint32_t knocking = 0, clients = 0;
    for (RemoteLink *l in links) {
        if (!l->ready) knocking++;
        else if (!l->pairing) clients++;
    }
    __block uint32_t tries = 0;
    if (to_pair) {
        tell(^(DawRemoteStatus *s) { tries = s->tries; if (s->tries > 0) s->tries--; });
        if (tries == 0) {
            nw_connection_force_cancel(conn);
            return;
        }
    }
    if (knocking >= MOST_KNOCKING || (!to_pair && clients >= MOST_CLIENTS)) {
        daw_log("warn", "remote.accept", DAW_ERR_LIMIT, "too many connections: one was closed");
        nw_connection_force_cancel(conn);
        return;
    }
    RemoteLink *l = [RemoteLink new];
    l->conn = conn;
    l->number = ++last_link ? last_link : ++last_link;
    l->pairing = to_pair;
    l->answers = [NSMutableArray array];
    [links addObject:l];
    uint64_t code = code_run;
    nw_connection_set_queue(conn, net);
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        if (!l->conn) return;
        if (state == nw_connection_state_ready) {
            // The code may have ended while they shook hands, and others may have been quicker.
            uint32_t others = 0;
            for (RemoteLink *o in links) if (o->ready && !o->pairing) others++;
            if ((to_pair && code != code_run) || (!to_pair && others >= MOST_CLIENTS)) {
                hang_up(l);
                return;
            }
            if (!strong(l->conn)) {
                daw_log("warn", "remote.refuse", DAW_ERR_STATE, "a device without a fresh key exchange was turned away");
                hang_up(l);
                return;
            }
            l->ready = true;
            if (!to_pair) tell(^(DawRemoteStatus *s) { s->joined++; });
            count_clients();
            daw_log("info", to_pair ? "remote.pairing" : "remote.connect", 0, to_pair ? "a device knows the code" : "a paired device is connected");
            receive(l);
        } else if (state == nw_connection_state_waiting || state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            if (!l->ready) daw_log("warn", "remote.refuse", error ? nw_error_get_error_code(error) : 0, to_pair ? "a device without the code was turned away" : "a device that is not paired was turned away");
            hang_up(l);
            // With the last try the code is worth nothing any more.
            __block uint32_t left = 0;
            os_unfair_lock_lock(&gate);
            left = told.tries;
            os_unfair_lock_unlock(&gate);
            if (to_pair && code == code_run && left == 0) end_pairing();
        }
    });
    nw_connection_start(conn);
    // Neither may someone keep a place by saying nothing.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, HANDSHAKE_SECONDS * (int64_t)NSEC_PER_SEC), net, ^{
        if (l->conn && (!l->ready || (l->pairing && !l->asked))) nw_connection_cancel(l->conn);
    });
}

static nw_listener_t listen_for(const char *type, nw_parameters_t p, bool to_pair, void (^changed)(nw_listener_state_t, int32_t)) {
    nw_listener_t listener = nw_listener_create(p);
    if (!listener) return nil;
    nw_listener_set_queue(listener, net);
    // The Mac's own name, as everything it offers has. Not in tests, which others may see.
    nw_listener_set_advertise_descriptor(listener, nw_advertise_descriptor_create_bonjour_service(only_here() ? "CrimSound Test" : NULL, type, "local"));
    nw_listener_set_new_connection_handler(listener, ^(nw_connection_t conn) { accept_link(conn, to_pair); });
    nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) { changed(state, error ? nw_error_get_error_code(error) : 0); });
    nw_listener_start(listener);
    return listener;
}

// Lets the devices in `devices` connect, and nobody else.
static void open_control(int32_t status) {
    if (control) nw_listener_cancel(control);
    control = nil;
    uint64_t mine = ++run;
    os_unfair_lock_lock(&gate);
    listed = [devices copy];
    os_unfair_lock_unlock(&gate);
    NSMutableArray *idents = [NSMutableArray array], *keys = [NSMutableArray array];
    for (RemoteDevice *d in devices) {
        [idents addObject:[d->ident dataUsingEncoding:NSUTF8StringEncoding]];
        [keys addObject:d->key];
    }
    uint32_t count = (uint32_t)devices.count;
    tell(^(DawRemoteStatus *s) {
        s->devices = count;
        s->changes++;
        s->status = status;
        s->state = count ? DAW_REMOTE_STARTING : DAW_REMOTE_UNPAIRED;
    });
    if (count == 0) return;
    control = listen_for(CONTROL_TYPE, parameters(idents, keys), false, ^(nw_listener_state_t state, int32_t code) {
        if (mine != run) return;
        if (state == nw_listener_state_ready) tell(^(DawRemoteStatus *s) { s->state = DAW_REMOTE_READY; });
        else if (state == nw_listener_state_failed || (state == nw_listener_state_waiting && code)) {
            daw_log("warn", "remote.listen", code, "devices cannot connect");
            tell(^(DawRemoteStatus *s) { s->state = DAW_REMOTE_FAILED; s->status = code; });
        }
    });
    if (!control) tell(^(DawRemoteStatus *s) { s->state = DAW_REMOTE_FAILED; s->status = DAW_ERR_LIMIT; });
}

static void load_devices(void) {
    uint64_t mine = ++run;
    dispatch_async(safe, ^{
        OSStatus status = 0;
        NSMutableArray *found = load_keys(&status);
        dispatch_async(net, ^{
            if (mine != run) return;
            devices = found;
            if (status != 0) daw_log("warn", "remote.keys", status, "the keychain did not give all keys");
            open_control(status);
        });
    });
}

// The calls, on the UI thread

static void set_up(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Below the UI, and far below audio.
        dispatch_queue_attr_t quiet = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL, QOS_CLASS_UTILITY, 0);
        net = dispatch_queue_create("crimsound.remote", quiet);
        safe = dispatch_queue_create("crimsound.remote.keys", quiet);
        links = [NSMutableArray array];
        devices = [NSMutableArray array];
        inbox = [NSMutableArray array];
    });
}

void daw_remote_start(uint32_t most) {
    set_up();
    tell(^(DawRemoteStatus *s) { s->state = DAW_REMOTE_STARTING; s->status = 0; });
    dispatch_async(net, ^{
        if (wanted) return;
        wanted = true;
        longest = most;
        load_devices();
    });
}

void daw_remote_stop(void) {
    if (!net) return;
    // At once, whatever `net` is doing.
    tell(^(DawRemoteStatus *s) { s->state = DAW_REMOTE_OFF; s->pairing = s->tries = 0; });
    dispatch_async(net, ^{
        wanted = false;
        run++;
        end_pairing();
        if (control) nw_listener_cancel(control);
        control = nil;
        for (RemoteLink *l in [links copy]) hang_up(l);
        devices = [NSMutableArray array];
        os_unfair_lock_lock(&gate);
        listed = nil;
        [inbox removeAllObjects];
        os_unfair_lock_unlock(&gate);
        tell(^(DawRemoteStatus *s) { s->state = DAW_REMOTE_OFF; s->devices = 0; s->changes++; });
    });
}

void daw_remote_status(DawRemoteStatus *out) {
    os_unfair_lock_lock(&gate);
    *out = told;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    out->left_ms = code_ends > now ? (uint32_t)((code_ends - now) / 1000000) : 0;
    os_unfair_lock_unlock(&gate);
}

int32_t daw_remote_pair(const uint8_t *letters, size_t letters_len, uint8_t *out, size_t cap) {
    if (!net || letters_len != 32) return DAW_ERR_LIMIT;
    int32_t status = SecRandomCopyBytes(kSecRandomDefault, cap, out);
    if (status != errSecSuccess) return status;
    for (size_t i = 0; i < cap; i++) out[i] = letters[out[i] & 31];
    NSData *code = [NSData dataWithBytes:out length:cap];
    tell(^(DawRemoteStatus *s) { s->status = 0; }); // what went wrong before says nothing about this one
    dispatch_async(net, ^{
        if (!wanted) return;
        end_pairing();
        for (RemoteLink *l in [links copy]) if (l->pairing) hang_up(l);
        if (devices.count >= MOST_DEVICES) {
            tell(^(DawRemoteStatus *s) { s->status = DAW_ERR_LIMIT; });
            return;
        }
        uint64_t mine = code_run;
        pairing = listen_for(PAIRING_TYPE, parameters(@[text_data(PAIRING_ID)], @[code]), true, ^(nw_listener_state_t state, int32_t error) {
            if (mine != code_run || (state != nw_listener_state_failed && !(state == nw_listener_state_waiting && error))) return;
            daw_log("warn", "remote.pair", error, "no device can be paired");
            tell(^(DawRemoteStatus *s) { s->status = error; });
            end_pairing();
        });
        os_unfair_lock_lock(&gate);
        code_ends = clock_gettime_nsec_np(CLOCK_MONOTONIC) + PAIR_SECONDS * NSEC_PER_SEC;
        os_unfair_lock_unlock(&gate);
        tell(^(DawRemoteStatus *s) { s->pairing = 1; s->tries = PAIR_TRIES; });
        // By the wall clock, which goes on while the Mac sleeps.
        dispatch_after(dispatch_walltime(NULL, PAIR_SECONDS * (int64_t)NSEC_PER_SEC), net, ^{
            if (mine == code_run) end_pairing();
        });
    });
    return 0;
}

void daw_remote_pair_cancel(void) {
    if (!net) return;
    dispatch_async(net, ^{
        end_pairing();
        for (RemoteLink *l in [links copy]) if (l->pairing) hang_up(l);
    });
}

static RemoteLink *link_numbered(uint32_t number) {
    for (RemoteLink *l in links) if (l->number == number) return l;
    return nil;
}

// The same on both ends of a connection, and known to nobody else.
static NSData *derived(nw_connection_t conn, const char *label, size_t size) {
    nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(conn, nw_protocol_copy_tls_definition());
    if (!meta) return nil;
    dispatch_data_t secret = sec_protocol_metadata_create_secret(nw_tls_copy_sec_protocol_metadata(meta), strlen(label), label, size);
    return secret && dispatch_data_get_size(secret) == size ? [NSData dataWithData:(NSData *)secret] : nil;
}

void daw_remote_admit(uint32_t link, const uint8_t *name, size_t name_len, const uint8_t *reply, size_t reply_len) {
    if (!net) return;
    NSString *called = [[NSString alloc] initWithBytes:name length:name_len encoding:NSUTF8StringEncoding] ?: @"";
    NSData *answer = [NSData dataWithBytes:reply length:reply_len];
    dispatch_async(net, ^{
        RemoteLink *l = link_numbered(link);
        if (!l || !l->pairing || !l->ready || !pairing || devices.count >= MOST_DEVICES) {
            if (l && l->pairing) hang_up(l);
            return;
        }
        NSData *ident = derived(l->conn, ID_LABEL, ID_BYTES), *key = derived(l->conn, KEY_LABEL, KEY_BYTES);
        // One code, one device.
        end_pairing();
        if (!ident || !key) {
            daw_log("error", "remote.pair", DAW_ERR_STATE, "no key could be derived");
            hang_up(l);
            return;
        }
        RemoteDevice *d = [RemoteDevice new];
        NSMutableString *hex = [NSMutableString string];
        for (size_t i = 0; i < ident.length; i++) [hex appendFormat:@"%02x", ((const uint8_t *)ident.bytes)[i]];
        d->ident = hex;
        d->name = called;
        d->key = key;
        uint64_t mine = run;
        dispatch_async(safe, ^{
            OSStatus status = keep_key(d);
            dispatch_async(net, ^{
                if (status != 0) {
                    daw_log("error", "remote.pair", status, "the keychain did not take the device's key: it is not paired");
                    tell(^(DawRemoteStatus *s) { s->status = status; });
                    hang_up(l);
                    return;
                }
                daw_log("info", "remote.pair", 0, "a device was paired");
                if (!wanted) return; // the next start finds its key
                if (mine == run) {
                    [devices addObject:d];
                    open_control(0);
                } else load_devices(); // something else happened to the devices meanwhile
                [l->answers addObject:answer];
                l->closing = true;
                send_next(l);
            });
        });
    });
}

int64_t daw_remote_device(uint32_t ix, uint32_t field, uint8_t *out, size_t cap) {
    os_unfair_lock_lock(&gate);
    RemoteDevice *d = ix < listed.count ? listed[ix] : nil;
    os_unfair_lock_unlock(&gate);
    if (!d) return 0;
    NSData *text = [field ? d->name : d->ident dataUsingEncoding:NSUTF8StringEncoding];
    if (text.length > cap) return 0;
    memcpy(out, text.bytes, text.length);
    return (int64_t)text.length;
}

void daw_remote_forget(const uint8_t *id, size_t id_len) {
    if (!net) return;
    NSString *ident = [[NSString alloc] initWithBytes:id length:id_len encoding:NSUTF8StringEncoding];
    if (ident.length == 0) return;
    dispatch_async(net, ^{
        [devices filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(RemoteDevice *d, NSDictionary *b) { (void)b; return ![d->ident isEqualToString:ident]; }]];
        for (RemoteLink *l in [links copy]) if (!l->pairing) hang_up(l);
        if (wanted) open_control(0);
        dispatch_async(safe, ^{
            OSStatus status = SecItemDelete((__bridge CFDictionaryRef)item_query(ident));
            if (status == 0 || status == errSecItemNotFound) {
                daw_log("info", "remote.forget", 0, "a device was forgotten");
                return;
            }
            daw_log("error", "remote.forget", status, "the keychain kept the key of a forgotten device");
            tell(^(DawRemoteStatus *s) { s->status = status; });
        });
    });
}

int64_t daw_remote_next(uint32_t *link, uint32_t *is_pairing, uint8_t *out, size_t cap) {
    os_unfair_lock_lock(&gate);
    RemoteNote *note = inbox.firstObject;
    if (note) [inbox removeObjectAtIndex:0];
    os_unfair_lock_unlock(&gate);
    if (!note) return 0;
    RemoteLink *l = note->link;
    *link = l->number;
    *is_pairing = l->pairing;
    dispatch_async(net, ^{
        l->waiting--;
        if (!l->paused) return;
        l->paused = false;
        receive(l);
    });
    if (note->text.length > cap) return 0; // `most` was more than there is room for
    memcpy(out, note->text.bytes, note->text.length);
    return (int64_t)note->text.length;
}

void daw_remote_send(uint32_t link, uint32_t kind, const uint8_t *text, size_t text_len) {
    if (!net) return;
    NSData *bytes = [NSData dataWithBytes:text length:text_len];
    dispatch_async(net, ^{
        for (RemoteLink *l in [links copy]) {
            // What the session is like is for paired devices only.
            if (link == DAW_REMOTE_ALL ? l->pairing || !l->ready : l->number != link) continue;
            if (kind == DAW_REMOTE_STATE && !l->pairing) l->state = bytes;
            else if (kind == DAW_REMOTE_METERS && !l->pairing) l->meters = bytes;
            else if (kind == DAW_REMOTE_ANSWER) [l->answers addObject:bytes];
            // It asked for something else than to be paired, and that was the answer.
            if (l->pairing) l->closing = true;
            if (l->answers.count > MOST_ANSWERS) {
                daw_log("warn", "remote.send", DAW_ERR_LIMIT, "a device does not read its answers: the connection is closed");
                hang_up(l);
            } else send_next(l);
        }
    });
}
