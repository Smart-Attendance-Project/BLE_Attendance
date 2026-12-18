#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);

typedef void *xpc_object_t;
typedef void *xpc_connection_t;
typedef void *dispatch_queue_t;
typedef void *dispatch_source_t;
typedef const void *dispatch_source_type_t;

static xpc_connection_t (*p_xpc_create_mach)(const char *, dispatch_queue_t, uint64_t);
static void (*p_xpc_set_handler)(xpc_connection_t, void (^)(xpc_object_t));
static void (*p_xpc_activate)(xpc_connection_t);
static void (*p_xpc_send)(xpc_connection_t, xpc_object_t);
static void *(*p_xpc_get_type)(xpc_object_t);
static xpc_object_t (*p_xpc_dict_create)(const char *const *, const xpc_object_t *, size_t);
static void (*p_xpc_dict_set_int64)(xpc_object_t, const char *, int64_t);
static void (*p_xpc_dict_set_value)(xpc_object_t, const char *, xpc_object_t);
static void (*p_xpc_dict_set_string)(xpc_object_t, const char *, const char *);
static void (*p_xpc_dict_set_bool)(xpc_object_t, const char *, _Bool);
static int64_t (*p_xpc_dict_get_int64)(xpc_object_t, const char *);
static const char *(*p_xpc_dict_get_string)(xpc_object_t, const char *);
static xpc_object_t (*p_xpc_dict_get_value)(xpc_object_t, const char *);
static const uint8_t *(*p_xpc_uuid_get_bytes)(xpc_object_t);
static xpc_object_t (*p_xpc_uuid_create)(const uint8_t *);
static xpc_object_t (*p_xpc_array_create)(const xpc_object_t *, size_t);
static void (*p_xpc_array_append)(xpc_object_t, xpc_object_t);
static size_t (*p_xpc_array_get_count)(xpc_object_t);
static xpc_object_t (*p_xpc_array_get_value)(xpc_object_t, size_t);
static xpc_object_t (*p_xpc_data_create)(const void *, size_t);
static const void *(*p_xpc_data_get_bytes_ptr)(xpc_object_t);
static size_t (*p_xpc_data_get_length)(xpc_object_t);
static dispatch_queue_t (*p_dispatch_queue_create)(const char *, void *);
static dispatch_source_t (*p_dispatch_source_create)(dispatch_source_type_t, uintptr_t, uintptr_t, dispatch_queue_t);
static void (*p_dispatch_source_set_timer)(dispatch_source_t, uint64_t, uint64_t, uint64_t);
static void (*p_dispatch_source_set_event_handler)(dispatch_source_t, void (^)(void));
static void (*p_dispatch_resume)(void *);
static uint64_t (*p_dispatch_time)(uint64_t, int64_t);
static void (*p_dispatch_main)(void);

static xpc_object_t XPC_DICT_TYPE;
static xpc_object_t XPC_ARRAY_TYPE;
static xpc_object_t XPC_DATA_TYPE;

// Student GATT service: 1F1C03A9-03DF-4899-BEE8-B5B18F75916F
static const uint8_t STU_SVC[16] = {
    0x1F, 0x1C, 0x03, 0xA9, 0x03, 0xDF, 0x48, 0x99,
    0xBE, 0xE8, 0xB5, 0xB1, 0x8F, 0x75, 0x91, 0x6F
};
static const char *STU_UUID_STR = "1f1c03a9-03df-4899-bee8-b5b18f75916f";

// Teacher GATT service: A76B0031-BCC3-4B0C-8A75-475CF5CD874E
static const uint8_t TCH_SVC[16] = {
    0xA7, 0x6B, 0x00, 0x31, 0xBC, 0xC3, 0x4B, 0x0C,
    0x8A, 0x75, 0x47, 0x5C, 0xF5, 0xCD, 0x87, 0x4E
};
static const char *TCH_UUID_STR = "a76b0031-bcc3-4b0c-8a75-475cf5cd874e";

// Payload characteristic: 1ECB90AA-5DB8-45E8-B5FE-45E7819CDC42
static const uint8_t PAY_CHR[16] = {
    0x1E, 0xCB, 0x90, 0xAA, 0x5D, 0xB8, 0x45, 0xE8,
    0xB5, 0xFE, 0x45, 0xE7, 0x81, 0x9C, 0xDC, 0x42
};

enum {
    ST_IDLE = 0,
    ST_CONNECTING = 1,
    ST_DISCOVERING_SVC = 2,
    ST_DISCOVERING_CHR = 3,
    ST_READY = 4,
};

static dispatch_queue_t g_q;
static xpc_connection_t g_conn;
static int g_state = ST_IDLE;
static uint8_t g_dev[16];
static uint8_t g_active_svc[16];
static const char *g_active_svc_str = "";
static int64_t g_char_handle = 0;
static int g_read_inflight = 0;
static char g_last_line[1200] = "";
static const char *g_heartbeat_file = NULL;
static long g_last_hb = -1;
static int g_stale_ticks = 0;

static void publish_line(const char *line) {
    if (strcmp(line, g_last_line) == 0) return;
    snprintf(g_last_line, sizeof(g_last_line), "%s", line);
    printf("%s\n", line);
    fflush(stdout);
}

static xpc_object_t mk_msg(int64_t id, xpc_object_t args) {
    xpc_object_t m = p_xpc_dict_create(NULL, NULL, 0);
    p_xpc_dict_set_int64(m, "kCBMsgId", id);
    p_xpc_dict_set_value(m, "kCBMsgArgs", args ? args : p_xpc_dict_create(NULL, NULL, 0));
    return m;
}

static xpc_object_t uuid_arr(const uint8_t *u16) {
    xpc_object_t a = p_xpc_array_create(NULL, 0);
    p_xpc_array_append(a, p_xpc_data_create(u16, 16));
    return a;
}

static void start_scan(void) {
    xpc_object_t sa = p_xpc_dict_create(NULL, NULL, 0);
    xpc_object_t uu = p_xpc_array_create(NULL, 0);
    p_xpc_array_append(uu, p_xpc_data_create(STU_SVC, 16));
    p_xpc_array_append(uu, p_xpc_data_create(TCH_SVC, 16));
    p_xpc_dict_set_value(sa, "kCBMsgArgUUIDs", uu);
    xpc_object_t opts = p_xpc_dict_create(NULL, NULL, 0);
    p_xpc_dict_set_bool(opts, "kCBScanOptionAllowDuplicates", 1);
    p_xpc_dict_set_value(sa, "kCBMsgArgOptions", opts);
    p_xpc_send(g_conn, mk_msg(77, sa));
}

static void disconnect_current(void) {
    if (g_state != ST_IDLE) {
        xpc_object_t da = p_xpc_dict_create(NULL, NULL, 0);
        p_xpc_dict_set_value(da, "kCBMsgArgDeviceUUID", p_xpc_uuid_create(g_dev));
        p_xpc_send(g_conn, mk_msg(81, da));
    }
    g_state = ST_IDLE;
    g_char_handle = 0;
    g_read_inflight = 0;
    publish_line("DOWN");
}

static void check_heartbeat(void) {
    if (!g_heartbeat_file) return;
    FILE *f = fopen(g_heartbeat_file, "r");
    if (!f) {
        disconnect_current();
        exit(0);
    }
    char buf[64] = "";
    if (!fgets(buf, sizeof(buf), f)) {
        fclose(f);
        if (++g_stale_ticks >= 20) {
            disconnect_current();
            exit(0);
        }
        return;
    }
    fclose(f);
    long hb = atol(buf);
    if (hb == g_last_hb) {
        if (++g_stale_ticks >= 20) {
            disconnect_current();
            exit(0);
        }
    } else {
        g_last_hb = hb;
        g_stale_ticks = 0;
    }
}

static void trigger_read(void) {
    check_heartbeat();
    if (g_state != ST_READY || g_char_handle == 0 || g_read_inflight) return;
    g_read_inflight = 1;
    xpc_object_t ra = p_xpc_dict_create(NULL, NULL, 0);
    p_xpc_dict_set_value(ra, "kCBMsgArgDeviceUUID", p_xpc_uuid_create(g_dev));
    p_xpc_dict_set_int64(ra, "kCBMsgArgCharacteristicHandle", g_char_handle);
    p_xpc_send(g_conn, mk_msg(211, ra));
}

static void on_xpc_event(xpc_object_t e) {
    if (p_xpc_get_type(e) != XPC_DICT_TYPE) {
        publish_line("DOWN");
        exit(1);
    }
    int64_t mid = p_xpc_dict_get_int64(e, "kCBMsgId");
    xpc_object_t args = p_xpc_dict_get_value(e, "kCBMsgArgs");

    if (mid == 3) { // ReadyForTCC
        p_xpc_send(g_conn, mk_msg(4, NULL));
    } else if (mid == 6) { // StateUpdated
        int64_t st = args ? p_xpc_dict_get_int64(args, "kCBMsgArgState") : 0;
        if (st == 5) {
            start_scan();
        }
    } else if (mid == 92) { // Discovered
        if (!args) return;
        const char *name = p_xpc_dict_get_string(args, "kCBMsgArgName");
        if (!name || strcmp(name, "com.example.bleAttendanceMobile") != 0) return;

        xpc_object_t ad = p_xpc_dict_get_value(args, "kCBMsgArgAdvertisementData");
        xpc_object_t svcs = ad ? p_xpc_dict_get_value(ad, "kCBAdvDataServiceUUIDs") : NULL;
        const uint8_t *matched_svc = NULL;
        const char *matched_str = "";
        if (svcs && p_xpc_get_type(svcs) == XPC_ARRAY_TYPE) {
            size_t cnt = p_xpc_array_get_count(svcs);
            for (size_t i = 0; i < cnt; i++) {
                xpc_object_t u = p_xpc_array_get_value(svcs, i);
                if (u && p_xpc_get_type(u) == XPC_DATA_TYPE && p_xpc_data_get_length(u) == 16) {
                    const uint8_t *b = p_xpc_data_get_bytes_ptr(u);
                    if (memcmp(b, STU_SVC, 16) == 0) {
                        matched_svc = STU_SVC;
                        matched_str = STU_UUID_STR;
                        break;
                    }
                    if (memcmp(b, TCH_SVC, 16) == 0) {
                        matched_svc = TCH_SVC;
                        matched_str = TCH_UUID_STR;
                        break;
                    }
                }
            }
        }
        if (!matched_svc) return;

        if (g_state != ST_IDLE) {
            if (memcmp(g_active_svc, matched_svc, 16) != 0) {
                disconnect_current();
            } else {
                return;
            }
        }

        xpc_object_t du = p_xpc_dict_get_value(args, "kCBMsgArgDeviceUUID");
        if (!du) return;
        memcpy(g_dev, p_xpc_uuid_get_bytes(du), 16);
        memcpy(g_active_svc, matched_svc, 16);
        g_active_svc_str = matched_str;
        g_state = ST_CONNECTING;

        xpc_object_t ca = p_xpc_dict_create(NULL, NULL, 0);
        p_xpc_dict_set_value(ca, "kCBMsgArgDeviceUUID", p_xpc_uuid_create(g_dev));
        p_xpc_send(g_conn, mk_msg(80, ca));
    } else if (mid == 93) { // Connected
        if (g_state != ST_CONNECTING) return;
        g_state = ST_DISCOVERING_SVC;
        xpc_object_t da = p_xpc_dict_create(NULL, NULL, 0);
        p_xpc_dict_set_value(da, "kCBMsgArgDeviceUUID", p_xpc_uuid_create(g_dev));
        p_xpc_dict_set_value(da, "kCBMsgArgUUIDs", uuid_arr(g_active_svc));
        p_xpc_send(g_conn, mk_msg(193, da));
    } else if (mid == 95) { // Disconnected
        g_state = ST_IDLE;
        g_char_handle = 0;
        g_read_inflight = 0;
        publish_line("DOWN");
    } else if (mid == 198) { // ServicesDiscovered
        if (g_state != ST_DISCOVERING_SVC || !args) return;
        xpc_object_t ss = p_xpc_dict_get_value(args, "kCBMsgArgServices");
        if (!ss || p_xpc_array_get_count(ss) == 0) {
            disconnect_current();
            return;
        }
        xpc_object_t s0 = p_xpc_array_get_value(ss, 0);
        int64_t sh = p_xpc_dict_get_int64(s0, "kCBMsgArgServiceStartHandle");
        g_state = ST_DISCOVERING_CHR;
        xpc_object_t ca = p_xpc_dict_create(NULL, NULL, 0);
        p_xpc_dict_set_value(ca, "kCBMsgArgDeviceUUID", p_xpc_uuid_create(g_dev));
        p_xpc_dict_set_int64(ca, "kCBMsgArgServiceStartHandle", sh);
        p_xpc_dict_set_value(ca, "kCBMsgArgUUIDs", uuid_arr(PAY_CHR));
        p_xpc_send(g_conn, mk_msg(208, ca));
    } else if (mid == 210) { // CharacteristicsDiscovered
        if (g_state != ST_DISCOVERING_CHR || !args) return;
        xpc_object_t cs = p_xpc_dict_get_value(args, "kCBMsgArgCharacteristics");
        if (!cs || p_xpc_array_get_count(cs) == 0) {
            disconnect_current();
            return;
        }
        xpc_object_t c0 = p_xpc_array_get_value(cs, 0);
        g_char_handle = p_xpc_dict_get_int64(c0, "kCBMsgArgCharacteristicHandle");
        g_state = ST_READY;
        trigger_read();
    } else if (mid == 216) { // ValueUpdated
        g_read_inflight = 0;
        int64_t res = args ? p_xpc_dict_get_int64(args, "kCBMsgArgResult") : -1;
        if (res != 0) {
            disconnect_current();
            return;
        }
        xpc_object_t d = args ? p_xpc_dict_get_value(args, "kCBMsgArgData") : NULL;
        size_t n = d ? p_xpc_data_get_length(d) : 0;
        const uint8_t *p = d ? p_xpc_data_get_bytes_ptr(d) : NULL;
        char line[1200];
        int pos = snprintf(line, sizeof(line), "VALUE %s ", g_active_svc_str);
        for (size_t i = 0; i < n && pos + 3 < (int)sizeof(line); i++) {
            pos += snprintf(line + pos, sizeof(line) - pos, "%02x", p[i]);
        }
        publish_line(line);
    }
}

int main(int argc, char **argv) {
    if (argc > 1 && argv[1][0] != '\0') {
        g_heartbeat_file = argv[1];
    }

    void *lib = dlopen("/usr/lib/libSystem.B.dylib", 2);
    p_xpc_create_mach = dlsym(lib, "xpc_connection_create_mach_service");
    p_xpc_set_handler = dlsym(lib, "xpc_connection_set_event_handler");
    p_xpc_activate = dlsym(lib, "xpc_connection_activate");
    p_xpc_send = dlsym(lib, "xpc_connection_send_message");
    p_xpc_get_type = dlsym(lib, "xpc_get_type");
    p_xpc_dict_create = dlsym(lib, "xpc_dictionary_create");
    p_xpc_dict_set_int64 = dlsym(lib, "xpc_dictionary_set_int64");
    p_xpc_dict_set_value = dlsym(lib, "xpc_dictionary_set_value");
    p_xpc_dict_set_string = dlsym(lib, "xpc_dictionary_set_string");
    p_xpc_dict_set_bool = dlsym(lib, "xpc_dictionary_set_bool");
    p_xpc_dict_get_int64 = dlsym(lib, "xpc_dictionary_get_int64");
    p_xpc_dict_get_string = dlsym(lib, "xpc_dictionary_get_string");
    p_xpc_dict_get_value = dlsym(lib, "xpc_dictionary_get_value");
    p_xpc_uuid_get_bytes = dlsym(lib, "xpc_uuid_get_bytes");
    p_xpc_uuid_create = dlsym(lib, "xpc_uuid_create");
    p_xpc_array_create = dlsym(lib, "xpc_array_create");
    p_xpc_array_append = dlsym(lib, "xpc_array_append_value");
    p_xpc_array_get_count = dlsym(lib, "xpc_array_get_count");
    p_xpc_array_get_value = dlsym(lib, "xpc_array_get_value");
    p_xpc_data_create = dlsym(lib, "xpc_data_create");
    p_xpc_data_get_bytes_ptr = dlsym(lib, "xpc_data_get_bytes_ptr");
    p_xpc_data_get_length = dlsym(lib, "xpc_data_get_length");
    p_dispatch_queue_create = dlsym(lib, "dispatch_queue_create");
    p_dispatch_source_create = dlsym(lib, "dispatch_source_create");
    p_dispatch_source_set_timer = dlsym(lib, "dispatch_source_set_timer");
    p_dispatch_source_set_event_handler = dlsym(lib, "dispatch_source_set_event_handler");
    p_dispatch_resume = dlsym(lib, "dispatch_resume");
    p_dispatch_time = dlsym(lib, "dispatch_time");
    p_dispatch_main = dlsym(lib, "dispatch_main");
    XPC_DICT_TYPE = dlsym(lib, "_xpc_type_dictionary");
    XPC_ARRAY_TYPE = dlsym(lib, "_xpc_type_array");
    XPC_DATA_TYPE = dlsym(lib, "_xpc_type_data");
    dispatch_source_type_t timer_type = (dispatch_source_type_t)dlsym(lib, "_dispatch_source_type_timer");

    g_q = p_dispatch_queue_create("btreader", NULL);
    g_conn = p_xpc_create_mach("com.apple.server.bluetooth.le.att.xpc", g_q, 0);
    p_xpc_set_handler(g_conn, ^(xpc_object_t e) { on_xpc_event(e); });
    p_xpc_activate(g_conn);

    xpc_object_t ci = p_xpc_dict_create(NULL, NULL, 0);
    p_xpc_dict_set_string(ci, "kCBMsgArgName", "bluez-bridge-reader");
    p_xpc_dict_set_int64(ci, "kCBMsgArgType", 0);
    p_xpc_send(g_conn, mk_msg(1, ci));

    dispatch_source_t timer = p_dispatch_source_create(timer_type, 0, 0, g_q);
    p_dispatch_source_set_timer(timer, p_dispatch_time(0, 500000000LL), 500000000ULL, 50000000ULL);
    p_dispatch_source_set_event_handler(timer, ^{ trigger_read(); });
    p_dispatch_resume(timer);

    p_dispatch_main();
    return 0;
}
