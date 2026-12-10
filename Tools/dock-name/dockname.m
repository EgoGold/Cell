/*
 * Cell's helper inside every Wine process (DYLD_INSERT_LIBRARIES). It also makes see-through game windows (desktop
 * pets, idle games in a strip of the screen) see-through on the Mac too (apply_overlays). Before Wine starts, it gives the program the
 * settings Cell chose for it (its graphics engine and variables, see apply_program_settings) — also when Steam or a
 * launcher started it. Once Cocoa starts it does two more things:
 *
 * 1. Gives each Windows program its own name in the Dock and the app switcher (below).
 * 2. Fullscreen games: while a window covering its whole screen is in front, the Dock and the menu bar are hidden
 *    (the pointer reaching the screen's edge used to bring them up over the game and take the clicks), and the
 *    keyboard uses a Roman layout (a Chinese or Japanese input method swallowed the game's keys). Both come back
 *    as soon as the game isn't in front or isn't fullscreen.
 *
 * Gives each Windows program its own name in the Dock and the app switcher.
 *
 * Every Wine process is the same Mac program ("wine"), so macOS shows "wine" for all of them. Cell loads this
 * library into its Wine processes (DYLD_INSERT_LIBRARIES). When the Mac driver starts Cocoa in a process, the
 * library looks up the Windows program the process runs (the first argument ending in .exe) in the name list
 * Cell writes (CELL_DOCK_NAMES: a file of "program.exe<TAB>Name" lines) and tells LaunchServices that name.
 * Programs that aren't listed get their file name without ".exe" and Unreal's "-Win64-Shipping".
 *
 * CoreFoundation, CoreGraphics and the Objective-C runtime are linked (AppKit is reached through the runtime once the Mac
 * driver has loaded it). Per-program settings are applied before Cocoa starts.
 * Build: Tools/dock-name/build.sh (universal: Wine runs as x86_64 under Rosetta).
 */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGGeometry.h>
#include <CoreGraphics/CGWindow.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <crt_externs.h>
#include <math.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <spawn.h>
#include <signal.h>
#include <netdb.h>
#include <pthread.h>
#include <stddef.h>
#include <time.h>
#include <libproc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <dispatch/dispatch.h>
#include <Block.h>
#include <sys/wait.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>

extern CGError CGAssociateMouseAndMouseCursorPosition(boolean_t connected);
extern void CGGetLastMouseDelta(int32_t *deltaX, int32_t *deltaY);
extern CGError CGWarpMouseCursorPosition(CGPoint newCursorPosition);
extern boolean_t CGCursorIsVisible(void);
extern CGError CGDisplayHideCursor(CGDirectDisplayID display);
extern CGError CGDisplayShowCursor(CGDirectDisplayID display);
typedef struct __CGEvent *CGEventRef;
typedef uint32_t CGEventField;
extern int64_t CGEventGetIntegerValueField(CGEventRef event, CGEventField field);
extern double CGEventGetDoubleValueField(CGEventRef event, CGEventField field);
extern void CGEventSetDoubleValueField(CGEventRef event, CGEventField field, double value);
extern void CGEventSetIntegerValueField(CGEventRef event, CGEventField field, int64_t value);

static char program[256];
static const char *program_path;
static char wine_ntdll[PATH_MAX];
static char d3dmetal_shared[PATH_MAX];
static char moltenvk_override[PATH_MAX];
#define INPUT_TRACE(...) do { if (getenv("CELL_INPUT_TRACE")) fprintf(stderr, __VA_ARGS__); } while (0)
#define NETWORK_TRACE(...) do { if (getenv("CELL_STEAM_NETWORK_TRACE")) fprintf(stderr, __VA_ARGS__); } while (0)

static int is_vulkan_loader_path(const char *path) {
    if (!path || !*path) return 0;
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    return !strcmp(base, "libMoltenVK.dylib") ||
           !strcmp(base, "libvulkan.1.dylib") ||
           !strcmp(base, "libvulkan.dylib");
}

/* Wine searches its own builtin directory before WINEDLLPATH. Load ntdll from the chosen
 * flavor of the same Wine build so that directory contains the game's graphics DLLs.
 * Keep the Wine loader, its PID and its inherited wineserver connection. */
static void *cell_dlopen(const char *path, int mode) {
    const char *name = path ? strrchr(path, '/') : NULL;
    if (wine_ntdll[0] && path && !strcmp(name ? name + 1 : path, "ntdll.so")) {
        if (d3dmetal_shared[0] && !dlopen(d3dmetal_shared, RTLD_LAZY | RTLD_GLOBAL)) {
            fprintf(stderr, "Cell: could not load the D3DMetal library: %s\n", dlerror());
        }
        return dlopen(wine_ntdll, mode);
    }
    if (moltenvk_override[0] && is_vulkan_loader_path(path)) {
        return dlopen(moltenvk_override, mode);
    }
    void *handle = dlopen(path, mode);
    if (!handle && is_vulkan_loader_path(path)) {
        const char *fallback = getenv("CELL_MOLTENVK_PATH");
        if (fallback && *fallback && strcmp(fallback, path) != 0) {
            handle = dlopen(fallback, mode);
            if (handle) {
                fprintf(stderr, "Cell: redirected Vulkan loader %s -> %s\n", path, fallback);
            }
        }
    }
    return handle;
}

static const char *host_rewrites_path(char fallback[PATH_MAX]) {
    const char *path = getenv("CELL_HOST_REWRITES");
    if (path && *path) return path;
    const char *prefix = getenv("WINEPREFIX");
    size_t len = prefix ? strlen(prefix) : 0;
    if (len < 7 || strcmp(prefix + len - 7, "/prefix") ||
        snprintf(fallback, PATH_MAX, "%.*s/host-rewrites.tsv", (int)(len - 7), prefix) >= PATH_MAX) return NULL;
    return fallback;
}

static int is_steam_program(void) {
    return !strcmp(program, "steam.exe") || !strncmp(program, "steamwebhelper", 14);
}

static int is_wineserver_process(void) {
    static int cached = -1;
    if (cached < 0) {
        char path[PATH_MAX];
        uint32_t size = sizeof(path);
        if (_NSGetExecutablePath(path, &size) == 0) {
            const char *base = strrchr(path, '/');
            base = base ? base + 1 : path;
            cached = !strcmp(base, "wineserver") ? 1 : 0;
        } else {
            cached = 0;
        }
    }
    return cached;
}

static int is_steam_or_wineserver(void) {
    return is_steam_program() || is_wineserver_process();
}

static int is_steam_webhelper(void) {
    return !strncmp(program, "steamwebhelper", 14);
}

static int is_steam_managed_suffix(const char *name) {
    if (!name || !*name) return 0;
    size_t len = strlen(name);
    while (len > 0 && name[len - 1] == '.') len--;
    if (len == 0) return 0;
    static const char *const suffixes[] = {
        "steampowered.com",
        "steamstatic.com",
        "steamcommunity.com",
        "steamcontent.com",
        "steamusercontent.com",
        "steamgames.com",
        "steam-chat.com",
        "valvesoftware.com",
        "queniuqe.com",
        "eccdnx.com",
        "clngaa.com",
        "pphimalayanrt.com",
        "sycontroller.com",
        "bscstorage.net",
        "pinyuncloud.com",
        NULL
    };
    for (int i = 0; suffixes[i]; i++) {
        const char *s = suffixes[i];
        size_t slen = strlen(s);
        if (len == slen && !strncasecmp(name, s, len)) return 1;
        if (len > slen && name[len - slen - 1] == '.' && !strncasecmp(name + len - slen, s, slen)) return 1;
    }
    return 0;
}

static int is_fake_ipv4(uint32_t ipv4_net_order) {
    uint32_t h = ntohl(ipv4_net_order);
    uint32_t o1 = (h >> 24) & 0xFF;
    uint32_t o2 = (h >> 16) & 0xFF;
    return o1 == 198 && (o2 == 18 || o2 == 19);
}

static int result_is_all_fake_ip(const struct addrinfo *res) {
    int has_addr = 0;
    for (const struct addrinfo *p = res; p; p = p->ai_next) {
        if (!p->ai_addr) continue;
        if (p->ai_family == AF_INET && p->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in)) {
            uint32_t v4 = ((const struct sockaddr_in *)p->ai_addr)->sin_addr.s_addr;
            has_addr = 1;
            if (!is_fake_ipv4(v4)) return 0;
        } else if (p->ai_family == AF_INET6 && p->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in6)) {
            const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)p->ai_addr;
            if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
                uint32_t v4 = 0;
                memcpy(&v4, &sin6->sin6_addr.s6_addr[12], sizeof(v4));
                has_addr = 1;
                if (!is_fake_ipv4(v4)) return 0;
            } else {
                return 0;
            }
        }
    }
    return has_addr;
}

static void record_steam_host_error(const char *host, const char *ip, int err);

/* Winsock uses the host's system resolver. Read the layer's current map at lookup time so
 * changes affect subsequent requests without touching macOS or another Wine prefix. */
static int host_rewrite(const char *name, char target[512], int *retry, int *prefer_ipv4, int *block_back) {
    if (!name || !*name) return 0;
    char fallback[PATH_MAX];
    const char *path = host_rewrites_path(fallback);
    if (!path) return 0;
    FILE *file = fopen(path, "r");
    if (!file) return 0;
    size_t length = strlen(name);
    if (name[length - 1] == '.') length--;
    int found = 0;
    char line[1024];
    while (fgets(line, sizeof(line), file)) {
        char *value = strchr(line, '\t');
        if (!value) continue;
        *value++ = 0;
        value[strcspn(value, "\r\n")] = 0;
        char *extra = strchr(value, '\t');
        if (extra) *extra = 0;
        if (!strcmp(line, "#retry-original")) { *retry = !strcmp(value, "1"); continue; }
        if (!strcmp(line, "#prefer-ipv4")) { *prefer_ipv4 = !strcmp(value, "1"); continue; }
        if (!strcmp(line, "#block-route-back")) { *block_back = !strcmp(value, "1"); continue; }
        if (line[0] == '#') continue;
        if (strlen(line) == length && !strncasecmp(line, name, length) && *value && strlen(value) < 512) {
            strcpy(target, value);
            found = 1;
            break;
        }
    }
    fclose(file);
    if (*block_back) *retry = 0;
    return found;
}

static int resolve_address(const char *name, const char *service, const struct addrinfo *hints,
                           struct addrinfo **result, int prefer_ipv4) {
    if (prefer_ipv4 && (!hints || hints->ai_family == AF_UNSPEC)) {
        struct addrinfo ipv4 = {0};
        if (hints) ipv4 = *hints;
        ipv4.ai_family = AF_INET;
        if (!getaddrinfo(name, service, &ipv4, result)) return 0;
    }
    return getaddrinfo(name, service, hints, result);
}

static int is_numeric_ip(const char *value) {
    struct in_addr v4;
    struct in6_addr v6;
    return value && (inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1);
}

static int is_numeric_ip_list(const char *value) {
    if (!value || !*value) return 0;
    char copy[512];
    if (strlen(value) >= sizeof(copy)) return 0;
    strcpy(copy, value);
    int count = 0;
    char *saveptr = NULL;
    for (char *tok = strtok_r(copy, ",", &saveptr); tok; tok = strtok_r(NULL, ",", &saveptr)) {
        if (!is_numeric_ip(tok)) return 0;
        count++;
    }
    return count > 0;
}

static void refresh_block_route_back_flag(int *block_back_out) {
    char fallback[PATH_MAX];
    const char *path = host_rewrites_path(fallback);
    if (!path) return;
    FILE *file = fopen(path, "r");
    if (!file) return;
    char line[1024];
    while (fgets(line, sizeof(line), file)) {
        char *tab = strchr(line, '\t');
        if (!tab) continue;
        *tab++ = 0;
        tab[strcspn(tab, "\r\n")] = 0;
        char *extra = strchr(tab, '\t');
        if (extra) *extra = 0;
        if (!strcmp(line, "#block-route-back")) {
            *block_back_out = !strcmp(tab, "1");
            break;
        }
        if (line[0] != '#') break;
    }
    fclose(file);
}

static pthread_mutex_t passthrough_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t passthrough_ips[64];
static size_t passthrough_ip_count = 0;
static size_t passthrough_ip_cursor = 0;

static void record_passthrough_ip(uint32_t ipv4) {
    if (ipv4 == 0) return;
    pthread_mutex_lock(&passthrough_lock);
    for (size_t i = 0; i < passthrough_ip_count; i++) {
        if (passthrough_ips[i] == ipv4) {
            pthread_mutex_unlock(&passthrough_lock);
            return;
        }
    }
    if (passthrough_ip_count < 64) {
        passthrough_ips[passthrough_ip_count++] = ipv4;
    } else {
        passthrough_ips[passthrough_ip_cursor] = ipv4;
        passthrough_ip_cursor = (passthrough_ip_cursor + 1) % 64;
    }
    pthread_mutex_unlock(&passthrough_lock);
}

static int is_passthrough_ip(uint32_t ipv4) {
    if (ipv4 == 0) return 0;
    int found = 0;
    pthread_mutex_lock(&passthrough_lock);
    for (size_t i = 0; i < passthrough_ip_count; i++) {
        if (passthrough_ips[i] == ipv4) {
            found = 1;
            break;
        }
    }
    pthread_mutex_unlock(&passthrough_lock);
    return found;
}

static void clear_passthrough_ips(void) {
    pthread_mutex_lock(&passthrough_lock);
    passthrough_ip_count = 0;
    passthrough_ip_cursor = 0;
    pthread_mutex_unlock(&passthrough_lock);
}

static int cell_getaddrinfo(const char *name, const char *service, const struct addrinfo *hints, struct addrinfo **result) {
    char target[512];
    int retry = 0, prefer_ipv4 = 0, block_back = 0;
    if ((!hints || !(hints->ai_flags & AI_NUMERICHOST)) && host_rewrite(name, target, &retry, &prefer_ipv4, &block_back)) {
        if (!strcmp(target, "0.0.0.0")) {
            record_steam_host_error(name, "0.0.0.0", EHOSTUNREACH);
            NETWORK_TRACE("Cell: %s[%d] blocked route-back for %s (0.0.0.0 -> EAI_NONAME)\n", getprogname(), getpid(), name);
            return EAI_NONAME;
        }
        if (!strcasecmp(target, "passthrough")) {
            int err = resolve_address(name, service, hints, result, prefer_ipv4);
            if (err == 0 && result && *result) {
                for (const struct addrinfo *p = *result; p; p = p->ai_next) {
                    if (!p->ai_addr) continue;
                    if (p->ai_family == AF_INET && p->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in)) {
                        record_passthrough_ip(((const struct sockaddr_in *)p->ai_addr)->sin_addr.s_addr);
                    } else if (p->ai_family == AF_INET6 && p->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in6)) {
                        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)p->ai_addr;
                        if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
                            uint32_t v4 = 0;
                            memcpy(&v4, &sin6->sin6_addr.s6_addr[12], sizeof(v4));
                            record_passthrough_ip(v4);
                        }
                    }
                }
            }
            NETWORK_TRACE("Cell: %s[%d] passthrough resolved %s (%d)\n", getprogname(), getpid(), name, err);
            return err;
        }
        if (is_numeric_ip_list(target)) {
            char copy[512];
            strcpy(copy, target);
            struct addrinfo *head = NULL, *tail = NULL;
            int last_error = EAI_NONAME;
            char *saveptr = NULL;
            for (char *ip = strtok_r(copy, ",", &saveptr); ip; ip = strtok_r(NULL, ",", &saveptr)) {
                struct in_addr v4;
                int is_v4 = inet_pton(AF_INET, ip, &v4) == 1;
                if (is_v4 && hints && hints->ai_family == AF_INET6 && !(hints->ai_flags & AI_V4MAPPED)) {
                    continue;
                }
                struct addrinfo numeric = {0};
                if (hints) numeric = *hints;
                numeric.ai_flags |= AI_NUMERICHOST;
                numeric.ai_flags &= ~AI_ADDRCONFIG;
                struct addrinfo *node = NULL;
                int err = getaddrinfo(ip, service, &numeric, &node);
                if (!err && node) {
                    if (!head) {
                        head = node;
                        tail = node;
                    } else {
                        tail->ai_next = node;
                    }
                    while (tail->ai_next) tail = tail->ai_next;
                } else {
                    last_error = err;
                }
            }
            if (head) {
                *result = head;
                NETWORK_TRACE("Cell: %s[%d] resolver mapped %s to %s (0)\n", getprogname(), getpid(), name, target);
                return 0;
            }
            NETWORK_TRACE("Cell: %s[%d] resolver mapped %s to %s (%d)\n", getprogname(), getpid(), name, target, last_error);
            // Never fall back to the default DNS route for an explicit numeric IP mapping.
            return last_error;
        }
        int error = resolve_address(target, service, hints, result, prefer_ipv4);
        if (!error || !retry) return error;
    }
    if ((!hints || !(hints->ai_flags & AI_NUMERICHOST)) && is_steam_program() && is_steam_managed_suffix(name)) {
        refresh_block_route_back_flag(&block_back);
        if (block_back) {
            record_steam_host_error(name, "0.0.0.0", EHOSTUNREACH);
            NETWORK_TRACE("Cell: %s[%d] blocked unmanaged managed-host route-back for %s\n", getprogname(), getpid(), name);
            return EAI_NONAME;
        }
    }
    int resolved = resolve_address(name, service, hints, result, prefer_ipv4);
    if (resolved == 0 && *result && block_back && is_steam_program() && is_steam_managed_suffix(name)
        && result_is_all_fake_ip(*result)) {
        freeaddrinfo(*result);
        *result = NULL;
        record_steam_host_error(name, "198.18.0.0", EHOSTUNREACH);
        NETWORK_TRACE("Cell: %s[%d] rejected Fake-IP route-back for %s\n", getprogname(), getpid(), name);
        return EAI_NONAME;
    }
    return resolved;
}

static struct hostent *cell_gethostbyname(const char *name) {
    if (!name || !*name) return gethostbyname(name);
    char target[512];
    int retry = 0, prefer_ipv4 = 0, block_back = 0;
    if (host_rewrite(name, target, &retry, &prefer_ipv4, &block_back)) {
        if (!strcmp(target, "0.0.0.0")) {
            record_steam_host_error(name, "0.0.0.0", EHOSTUNREACH);
            NETWORK_TRACE("Cell: %s[%d] gethostbyname blocked %s (0.0.0.0)\n", getprogname(), getpid(), name);
            h_errno = HOST_NOT_FOUND;
            return NULL;
        }
        if (!strcasecmp(target, "passthrough")) {
            struct hostent *he = gethostbyname(name);
            if (he && he->h_addrtype == AF_INET && he->h_addr_list) {
                for (int i = 0; he->h_addr_list[i]; i++) {
                    uint32_t v4 = 0;
                    memcpy(&v4, he->h_addr_list[i], sizeof(v4));
                    record_passthrough_ip(v4);
                }
            }
            NETWORK_TRACE("Cell: %s[%d] gethostbyname passthrough %s (%s)\n", getprogname(), getpid(), name, he ? "ok" : "null");
            return he;
        }
        if (is_numeric_ip_list(target)) {
            static _Thread_local struct hostent ent;
            static _Thread_local struct in_addr addrs[8];
            static _Thread_local char *addr_list[9];
            static _Thread_local char *aliases[1];
            static _Thread_local char host_buf[256];
            char copy[512];
            strlcpy(copy, target, sizeof(copy));
            size_t count = 0;
            char *saveptr = NULL;
            for (char *tok = strtok_r(copy, ",", &saveptr); tok && count < 8; tok = strtok_r(NULL, ",", &saveptr)) {
                struct in_addr v4;
                if (inet_pton(AF_INET, tok, &v4) == 1) {
                    addrs[count] = v4;
                    addr_list[count] = (char *)&addrs[count];
                    count++;
                }
            }
            if (count > 0) {
                addr_list[count] = NULL;
                aliases[0] = NULL;
                strlcpy(host_buf, name, sizeof(host_buf));
                ent.h_name = host_buf;
                ent.h_aliases = aliases;
                ent.h_addrtype = AF_INET;
                ent.h_length = (int)sizeof(struct in_addr);
                ent.h_addr_list = addr_list;
                NETWORK_TRACE("Cell: %s[%d] gethostbyname mapped %s -> %s (%zu IPv4)\n", getprogname(), getpid(), name, target, count);
                return &ent;
            }
        }
        struct hostent *mapped = gethostbyname(target);
        if (mapped || !retry) return mapped;
    }
    if (is_steam_program() && is_steam_managed_suffix(name)) {
        refresh_block_route_back_flag(&block_back);
        if (block_back) {
            record_steam_host_error(name, "0.0.0.0", EHOSTUNREACH);
            NETWORK_TRACE("Cell: %s[%d] gethostbyname blocked unmanaged %s\n", getprogname(), getpid(), name);
            h_errno = HOST_NOT_FOUND;
            return NULL;
        }
    }
    struct hostent *res = gethostbyname(name);
    if (res && block_back && is_steam_program() && is_steam_managed_suffix(name) && res->h_addrtype == AF_INET && res->h_addr_list) {
        int has_addr = 0, all_fake = 1;
        for (int i = 0; res->h_addr_list[i]; i++) {
            uint32_t v4 = 0;
            memcpy(&v4, res->h_addr_list[i], sizeof(v4));
            has_addr = 1;
            if (!is_fake_ipv4(v4)) { all_fake = 0; break; }
        }
        if (has_addr && all_fake) {
            record_steam_host_error(name, "198.18.0.0", EHOSTUNREACH);
            NETWORK_TRACE("Cell: %s[%d] gethostbyname rejected Fake-IP for %s\n", getprogname(), getpid(), name);
            h_errno = HOST_NOT_FOUND;
            return NULL;
        }
    }
    return res;
}

/* Cached list of verified direct-interface IPv4 targets from host-rewrites.tsv.
 * Binding sockets to `#direct-if` via IP_BOUND_IF forces connections to those IPs
 * straight over the physical interface so VPN/TUN proxies cannot hijack or re-route them. */
static pthread_mutex_t direct_route_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t direct_route_ips[512];
static size_t direct_route_count = 0;
static struct { uint32_t ipv4; char host[128]; } rewritten_ips[512];
static size_t rewritten_ip_count = 0;
static struct {
    char host[128];
    uint32_t primary_ipv4;
    uint32_t active_ipv4s[8];
    size_t active_ipv4_count;
    int is_direct;
    int is_blocked;
} host_route_entries[128];
static size_t host_route_entry_count = 0;
static struct { uint32_t ipv4; char host[128]; } known_ip_to_host[1024];
static size_t known_ip_to_host_count = 0;
static char rewritten_errors_path[PATH_MAX];
static struct { char host[128]; time_t last_at; } last_net_error_at[32];
static size_t last_net_error_cursor = 0;
static char direct_route_ifname[IF_NAMESIZE];
static int direct_steam_http = 0;
static int block_route_back = 0;
static ino_t direct_route_inode;
static dev_t direct_route_device;
static struct timespec direct_route_mtime;
static uint64_t direct_route_checked_ns = 0;

static void record_known_ip_host_locked(uint32_t ipv4, const char *host) {
    if (ipv4 == 0 || !host || !*host || strlen(host) >= 128) return;
    for (size_t i = 0; i < known_ip_to_host_count; i++) {
        if (known_ip_to_host[i].ipv4 == ipv4) {
            strlcpy(known_ip_to_host[i].host, host, sizeof(known_ip_to_host[i].host));
            return;
        }
    }
    if (known_ip_to_host_count < 1024) {
        known_ip_to_host[known_ip_to_host_count].ipv4 = ipv4;
        strlcpy(known_ip_to_host[known_ip_to_host_count].host, host, sizeof(known_ip_to_host[0].host));
        known_ip_to_host_count++;
    }
}

static void refresh_direct_routes_locked(void) {
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (direct_route_checked_ns != 0 && now_ns >= direct_route_checked_ns && (now_ns - direct_route_checked_ns) < 100000000ULL) return;
    direct_route_checked_ns = now_ns;

    char fallback[PATH_MAX];
    const char *path = host_rewrites_path(fallback);
    if (!path) {
        direct_route_count = 0;
        rewritten_ip_count = 0;
        host_route_entry_count = 0;
        rewritten_errors_path[0] = 0;
        direct_route_ifname[0] = 0;
        direct_steam_http = 0;
        block_route_back = 0;
        direct_route_inode = 0;
        return;
    }
    const char *slash = strrchr(path, '/');
    if (slash) {
        snprintf(rewritten_errors_path, sizeof(rewritten_errors_path), "%.*s/steam-net-errors.tsv", (int)(slash - path), path);
    } else {
        strlcpy(rewritten_errors_path, "steam-net-errors.tsv", sizeof(rewritten_errors_path));
    }
    struct stat st;
    if (stat(path, &st) != 0) {
        direct_route_count = 0;
        rewritten_ip_count = 0;
        host_route_entry_count = 0;
        direct_route_ifname[0] = 0;
        direct_steam_http = 0;
        direct_route_inode = 0;
        return;
    }
    if (st.st_ino == direct_route_inode && st.st_dev == direct_route_device &&
        st.st_mtimespec.tv_sec == direct_route_mtime.tv_sec && st.st_mtimespec.tv_nsec == direct_route_mtime.tv_nsec) return;

    FILE *file = fopen(path, "r");
    if (!file) return;
    direct_route_inode = st.st_ino;
    direct_route_device = st.st_dev;
    direct_route_mtime = st.st_mtimespec;
    direct_route_count = 0;
    rewritten_ip_count = 0;
    host_route_entry_count = 0;
    direct_route_ifname[0] = 0;
    direct_steam_http = 0;
    block_route_back = 0;
    int has_passthrough_rule = 0;
    char line[1024];
    while (fgets(line, sizeof(line), file)) {
        char *col2 = strchr(line, '\t');
        if (!col2) continue;
        *col2++ = 0;
        col2[strcspn(col2, "\r\n")] = 0;
        char *col3 = strchr(col2, '\t');
        if (col3) *col3++ = 0;
        if (!strcmp(line, "#direct-if") && *col2 && strlen(col2) < sizeof(direct_route_ifname)) {
            strcpy(direct_route_ifname, col2);
            continue;
        }
        if (!strcmp(line, "#direct-steam-http")) {
            direct_steam_http = !strcmp(col2, "1");
            continue;
        }
        if (!strcmp(line, "#block-route-back")) {
            block_route_back = !strcmp(col2, "1");
            continue;
        }
        if (line[0] == '#') continue;
        if (!strcasecmp(col2, "passthrough")) {
            has_passthrough_rule = 1;
            continue;
        }
        int is_direct = col3 && !strcmp(col3, "direct");
        int is_blocked = !strcmp(col2, "0.0.0.0");
        uint32_t primary_ipv4 = 0;
        uint32_t active_ipv4s[8] = {0};
        size_t active_ipv4_count = 0;
        char *saveptr = NULL;
        for (char *tok = strtok_r(col2, ",", &saveptr); tok; tok = strtok_r(NULL, ",", &saveptr)) {
            struct in_addr v4;
            if (inet_pton(AF_INET, tok, &v4) != 1) continue;
            if (!is_blocked && v4.s_addr != 0) {
                if (primary_ipv4 == 0) primary_ipv4 = v4.s_addr;
                int dup_active = 0;
                for (size_t i = 0; i < active_ipv4_count; i++) {
                    if (active_ipv4s[i] == v4.s_addr) { dup_active = 1; break; }
                }
                if (!dup_active && active_ipv4_count < 8) {
                    active_ipv4s[active_ipv4_count++] = v4.s_addr;
                }
                record_known_ip_host_locked(v4.s_addr, line);
            }
            if (rewritten_ip_count < 512 && strlen(line) < sizeof(rewritten_ips[0].host)) {
                int rseen = 0;
                for (size_t i = 0; i < rewritten_ip_count; i++) {
                    if (rewritten_ips[i].ipv4 == v4.s_addr && !strcasecmp(rewritten_ips[i].host, line)) {
                        rseen = 1;
                        break;
                    }
                }
                if (!rseen) {
                    rewritten_ips[rewritten_ip_count].ipv4 = v4.s_addr;
                    strlcpy(rewritten_ips[rewritten_ip_count].host, line, sizeof(rewritten_ips[0].host));
                    rewritten_ip_count++;
                }
            }
            if (!is_blocked && is_direct && direct_route_count < 512) {
                int seen = 0;
                for (size_t i = 0; i < direct_route_count; i++) {
                    if (direct_route_ips[i] == v4.s_addr) { seen = 1; break; }
                }
                if (!seen) direct_route_ips[direct_route_count++] = v4.s_addr;
            }
        }
        if (host_route_entry_count < 128 && strlen(line) < sizeof(host_route_entries[0].host)) {
            strlcpy(host_route_entries[host_route_entry_count].host, line, sizeof(host_route_entries[0].host));
            host_route_entries[host_route_entry_count].primary_ipv4 = primary_ipv4;
            memcpy(host_route_entries[host_route_entry_count].active_ipv4s, active_ipv4s, sizeof(active_ipv4s));
            host_route_entries[host_route_entry_count].active_ipv4_count = active_ipv4_count;
            host_route_entries[host_route_entry_count].is_direct = is_direct;
            host_route_entries[host_route_entry_count].is_blocked = is_blocked;
            host_route_entry_count++;
        }
    }
    fclose(file);
    if (!has_passthrough_rule) clear_passthrough_ips();
}

static int is_public_non_fake_ipv4(uint32_t ipv4_net_order) {
    uint32_t h = ntohl(ipv4_net_order);
    uint32_t o1 = (h >> 24) & 0xFF;
    uint32_t o2 = (h >> 16) & 0xFF;
    if (o1 == 0 || o1 == 10 || o1 == 127) return 0;
    if (o1 == 100 && o2 >= 64 && o2 <= 127) return 0;
    if (o1 == 169 && o2 == 254) return 0;
    if (o1 == 172 && o2 >= 16 && o2 <= 31) return 0;
    if (o1 == 192 && o2 == 168) return 0;
    if (o1 == 198 && (o2 == 18 || o2 == 19)) return 0;
    if (o1 >= 224) return 0;
    return 1;
}

static int bind_direct_socket(int fd, uint32_t ipv4_net_order, uint16_t port_host_order, int family) {
    char ifname[IF_NAMESIZE] = {0};
    pthread_mutex_lock(&direct_route_lock);
    refresh_direct_routes_locked();
    if (direct_route_ifname[0]) {
        for (size_t i = 0; i < direct_route_count; i++) {
            if (direct_route_ips[i] == ipv4_net_order) {
                strcpy(ifname, direct_route_ifname);
                break;
            }
        }
        if (!ifname[0] && direct_steam_http && port_host_order == 80 &&
            !strcmp(program, "steam.exe") && is_public_non_fake_ipv4(ipv4_net_order)) {
            strcpy(ifname, direct_route_ifname);
        }
    }
    pthread_mutex_unlock(&direct_route_lock);
    if (!ifname[0]) return 0;
    unsigned int ifidx = if_nametoindex(ifname);
    int result = -1;
    if (!ifidx) errno = ENETUNREACH;
    else result = setsockopt(fd, family == AF_INET ? IPPROTO_IP : IPPROTO_IPV6,
                            family == AF_INET ? IP_BOUND_IF : IPV6_BOUND_IF, &ifidx, sizeof(ifidx));
    int error = errno;
#ifdef TCP_CONNECTIONTIMEOUT
    if (result == 0) {
        int sock_type = 0;
        socklen_t sock_type_len = sizeof(sock_type);
        if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &sock_type, &sock_type_len) == 0 && sock_type == SOCK_STREAM) {
            int conn_timeout_sec = 5;
            (void)setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &conn_timeout_sec, sizeof(conn_timeout_sec));
        }
    }
#endif
    char ip[INET_ADDRSTRLEN];
    if (inet_ntop(AF_INET, &ipv4_net_order, ip, sizeof(ip))) {
        NETWORK_TRACE("Cell: %s[%d] connect %s via %s (bind=%d errno=%d)\n",
                      getprogname(), getpid(), ip, ifname, result, result ? error : 0);
    }
    errno = error;
    return result;
}

static void record_steam_host_error(const char *host, const char *ip, int err) {
    if (!host || !*host || !ip || !*ip || !is_steam_or_wineserver()) return;

    char err_path[PATH_MAX] = {0};
    time_t now = time(NULL);

    pthread_mutex_lock(&direct_route_lock);
    refresh_direct_routes_locked();
    if (rewritten_errors_path[0]) {
        int throttled = 0;
        int found_slot = 0;
        for (size_t i = 0; i < 32; i++) {
            if (last_net_error_at[i].host[0] && !strcasecmp(last_net_error_at[i].host, host)) {
                found_slot = 1;
                if (now - last_net_error_at[i].last_at < 2) {
                    throttled = 1;
                } else {
                    last_net_error_at[i].last_at = now;
                }
                break;
            }
        }
        if (!found_slot) {
            strlcpy(last_net_error_at[last_net_error_cursor].host, host, sizeof(last_net_error_at[0].host));
            last_net_error_at[last_net_error_cursor].last_at = now;
            last_net_error_cursor = (last_net_error_cursor + 1) % 32;
        }
        if (!throttled) {
            strlcpy(err_path, rewritten_errors_path, sizeof(err_path));
        }
    }
    pthread_mutex_unlock(&direct_route_lock);

    if (!err_path[0]) return;
    struct stat est;
    int flags = O_WRONLY | O_CREAT | ((stat(err_path, &est) == 0 && est.st_size > 65536) ? O_TRUNC : O_APPEND);
    int efd = open(err_path, flags, 0644);
    if (efd < 0) return;
    char row[256];
    int len = snprintf(row, sizeof(row), "%ld\t%s\t%s\t%d\n", (long)now, host, ip, err);
    if (len > 0 && len < (int)sizeof(row)) {
        (void)write(efd, row, (size_t)len);
    }
    close(efd);
}

static void record_steam_connect_error(uint32_t ipv4_net_order, int err) {
    if (ipv4_net_order == 0 || !is_steam_or_wineserver()) return;

    char hosts[16][128];
    size_t host_count = 0;
    pthread_mutex_lock(&direct_route_lock);
    refresh_direct_routes_locked();
    for (size_t i = 0; i < rewritten_ip_count && host_count < 16; i++) {
        if (rewritten_ips[i].ipv4 == ipv4_net_order) {
            int dup = 0;
            for (size_t k = 0; k < host_count; k++) {
                if (!strcasecmp(hosts[k], rewritten_ips[i].host)) {
                    dup = 1;
                    break;
                }
            }
            if (!dup) {
                strlcpy(hosts[host_count], rewritten_ips[i].host, sizeof(hosts[0]));
                host_count++;
            }
        }
    }
    pthread_mutex_unlock(&direct_route_lock);

    if (host_count == 0) return;
    char ip[INET_ADDRSTRLEN] = {0};
    if (!inet_ntop(AF_INET, &ipv4_net_order, ip, sizeof(ip))) return;
    for (size_t k = 0; k < host_count; k++) {
        record_steam_host_error(hosts[k], ip, err);
    }
}

static struct { uint32_t ipv4; time_t ts; } pending_connect[4096];

static int cell_connect(int fd, const struct sockaddr *addr, socklen_t addrlen) {
    uint32_t target_v4 = 0;
    uint16_t target_port = 0;
    int is_v4 = 0;
    int is_v6_mapped = 0;
    if (addr && addrlen >= (socklen_t)sizeof(struct sockaddr_in) && addr->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
        target_v4 = sin->sin_addr.s_addr;
        target_port = ntohs(sin->sin_port);
        is_v4 = 1;
    } else if (addr && addrlen >= (socklen_t)sizeof(struct sockaddr_in6) && addr->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)addr;
        target_port = ntohs(sin6->sin6_port);
        if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
            memcpy(&target_v4, &sin6->sin6_addr.s6_addr[12], sizeof(target_v4));
            is_v6_mapped = 1;
        }
    }

    const struct sockaddr *actual_addr = addr;
    struct sockaddr_storage rewritten_ss;
    if (block_route_back || is_steam_or_wineserver()) {
        int block_connect = 0;
        char redirect_host[128] = {0};
        uint32_t redirect_ipv4 = 0;

        pthread_mutex_lock(&direct_route_lock);
        refresh_direct_routes_locked();
        if (block_route_back && is_steam_or_wineserver()) {
            if ((is_steam_webhelper() && (target_port == 53 || ((is_v4 || is_v6_mapped) && (target_v4 == 0 || (is_fake_ipv4(target_v4) && !is_passthrough_ip(target_v4))))))
                || (is_steam_program() && ((is_v4 || is_v6_mapped) && target_v4 == 0))
                || (is_wineserver_process() && (target_port == 53 || ((is_v4 || is_v6_mapped) && target_v4 == 0)))) {
                block_connect = 1;
            } else if ((is_v4 || is_v6_mapped) && target_v4 != 0) {
                int target_is_currently_active = 0;
                for (size_t i = 0; i < host_route_entry_count && !target_is_currently_active; i++) {
                    if (host_route_entries[i].is_blocked) continue;
                    for (size_t j = 0; j < host_route_entries[i].active_ipv4_count; j++) {
                        if (host_route_entries[i].active_ipv4s[j] == target_v4) {
                            target_is_currently_active = 1;
                            break;
                        }
                    }
                }
                if (!target_is_currently_active) {
                    const char *known_host = NULL;
                    for (size_t i = 0; i < known_ip_to_host_count; i++) {
                        if (known_ip_to_host[i].ipv4 == target_v4) {
                            known_host = known_ip_to_host[i].host;
                            break;
                        }
                    }
                    if (known_host) {
                        for (size_t i = 0; i < host_route_entry_count; i++) {
                            if (!strcasecmp(host_route_entries[i].host, known_host)) {
                                if (host_route_entries[i].is_blocked) {
                                    block_connect = 1;
                                    strlcpy(redirect_host, known_host, sizeof(redirect_host));
                                } else if (host_route_entries[i].primary_ipv4 != 0 && host_route_entries[i].primary_ipv4 != target_v4) {
                                    redirect_ipv4 = host_route_entries[i].primary_ipv4;
                                    strlcpy(redirect_host, known_host, sizeof(redirect_host));
                                }
                                break;
                            }
                        }
                    }
                }
            }
        }
        pthread_mutex_unlock(&direct_route_lock);

        if (block_connect) {
            if (redirect_host[0]) record_steam_host_error(redirect_host, "0.0.0.0", EHOSTUNREACH);
            NETWORK_TRACE("Cell: %s[%d] blocked route-back connect (port=%u host=%s)\n", getprogname(), getpid(), target_port, redirect_host);
            errno = EHOSTUNREACH;
            return -1;
        }
        if (redirect_ipv4 != 0 && addrlen <= (socklen_t)sizeof(rewritten_ss)) {
            memcpy(&rewritten_ss, addr, addrlen);
            if (is_v4) {
                ((struct sockaddr_in *)&rewritten_ss)->sin_addr.s_addr = redirect_ipv4;
            } else if (is_v6_mapped) {
                memcpy(&((struct sockaddr_in6 *)&rewritten_ss)->sin6_addr.s6_addr[12], &redirect_ipv4, sizeof(redirect_ipv4));
            }
            actual_addr = (const struct sockaddr *)&rewritten_ss;
            target_v4 = redirect_ipv4;
            char nip[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &redirect_ipv4, nip, sizeof(nip))) {
                NETWORK_TRACE("Cell: %s[%d] redirected stale connect for %s -> %s\n", getprogname(), getpid(), redirect_host, nip);
            }
        }
    }

    if (is_v4) {
        if (bind_direct_socket(fd, target_v4, target_port, AF_INET)) return -1;
    } else if (is_v6_mapped) {
        if (bind_direct_socket(fd, target_v4, target_port, AF_INET6)) return -1;
    }

    int rc = connect(fd, actual_addr, addrlen);
    int saved_errno = errno;
    if (target_v4 != 0 && fd >= 0 && fd < 4096 && is_steam_or_wineserver()) {
        pthread_mutex_lock(&direct_route_lock);
        if (rc == 0) {
            pending_connect[fd].ipv4 = 0;
        } else if (saved_errno == EINPROGRESS) {
            pending_connect[fd].ipv4 = target_v4;
            pending_connect[fd].ts = time(NULL);
        }
        pthread_mutex_unlock(&direct_route_lock);
    }
    if (rc != 0) {
        if (target_v4 != 0 && saved_errno != EINPROGRESS && saved_errno != EALREADY
            && saved_errno != EINTR && saved_errno != EISCONN) {
            record_steam_connect_error(target_v4, saved_errno);
        }
    }
    errno = saved_errno;
    return rc;
}

static int is_blocked_webhelper_addr(const struct sockaddr *addr, socklen_t addrlen, uint16_t *port_out) {
    if (!addr) return 0;
    int block_pkt = 0;
    uint16_t port = 0;
    pthread_mutex_lock(&direct_route_lock);
    refresh_direct_routes_locked();
    if (block_route_back) {
        if (addr->sa_family == AF_INET && addrlen >= (socklen_t)sizeof(struct sockaddr_in)) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
            port = ntohs(sin->sin_port);
            uint32_t v4 = sin->sin_addr.s_addr;
            if (port == 53 || v4 == 0 || (is_fake_ipv4(v4) && !is_passthrough_ip(v4))) block_pkt = 1;
        } else if (addr->sa_family == AF_INET6 && addrlen >= (socklen_t)sizeof(struct sockaddr_in6)) {
            const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)addr;
            port = ntohs(sin6->sin6_port);
            if (port == 53) block_pkt = 1;
            else if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
                uint32_t v4 = 0;
                memcpy(&v4, &sin6->sin6_addr.s6_addr[12], sizeof(v4));
                if (v4 == 0 || (is_fake_ipv4(v4) && !is_passthrough_ip(v4))) block_pkt = 1;
            }
        }
    }
    pthread_mutex_unlock(&direct_route_lock);
    if (port_out) *port_out = port;
    return block_pkt;
}

static ssize_t cell_sendto(int fd, const void *buf, size_t len, int flags, const struct sockaddr *addr, socklen_t addrlen) {
    if (addr && is_steam_webhelper()) {
        uint16_t port = 0;
        if (is_blocked_webhelper_addr(addr, addrlen, &port)) {
            NETWORK_TRACE("Cell: %s[%d] blocked sendto route-back (port=%u)\n", getprogname(), getpid(), port);
            errno = EHOSTUNREACH;
            return -1;
        }
    }
    return sendto(fd, buf, len, flags, addr, addrlen);
}

static ssize_t cell_sendmsg(int fd, const struct msghdr *msg, int flags) {
    if (msg && msg->msg_name && msg->msg_namelen > 0 && is_steam_webhelper()) {
        uint16_t port = 0;
        if (is_blocked_webhelper_addr((const struct sockaddr *)msg->msg_name, msg->msg_namelen, &port)) {
            NETWORK_TRACE("Cell: %s[%d] blocked sendmsg route-back (port=%u)\n", getprogname(), getpid(), port);
            errno = EHOSTUNREACH;
            return -1;
        }
    }
    return sendmsg(fd, msg, flags);
}

static int cell_getsockopt(int fd, int level, int optname, void *optval, socklen_t *optlen) {
    int rc = getsockopt(fd, level, optname, optval, optlen);
    int saved_errno = errno;
    if (rc == 0 && level == SOL_SOCKET && optname == SO_ERROR && optval && optlen
        && *optlen >= (socklen_t)sizeof(int) && fd >= 0 && fd < 4096 && is_steam_or_wineserver()) {
        int so_err = *(int *)optval;
        uint32_t v4 = 0;
        time_t ts = 0;
        pthread_mutex_lock(&direct_route_lock);
        v4 = pending_connect[fd].ipv4;
        ts = pending_connect[fd].ts;
        pending_connect[fd].ipv4 = 0;
        pthread_mutex_unlock(&direct_route_lock);
        if (v4 != 0 && so_err != 0 && (time(NULL) - ts) <= 30
            && (so_err == ETIMEDOUT || so_err == ECONNREFUSED || so_err == ECONNRESET
                || so_err == EHOSTUNREACH || so_err == ENETUNREACH)) {
            record_steam_connect_error(v4, so_err);
        }
    }
    errno = saved_errno;
    return rc;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } cell_resolver[] = {
    { (const void *)cell_getaddrinfo, (const void *)getaddrinfo },
    { (const void *)cell_gethostbyname, (const void *)gethostbyname },
    { (const void *)cell_connect, (const void *)connect },
    { (const void *)cell_sendto, (const void *)sendto },
    { (const void *)cell_sendmsg, (const void *)sendmsg },
    { (const void *)cell_getsockopt, (const void *)getsockopt },
    { (const void *)cell_dlopen, (const void *)dlopen },
};

static const char *helpers[] = { "wineboot.exe", "winedevice.exe", "services.exe", "plugplay.exe", "explorer.exe", "rpcss.exe",
                                 "svchost.exe", "conhost.exe", "start.exe", "winemenubuilder.exe", "tabtip.exe", "rundll32.exe", 0 };

static int match_program_arg(const char *arg) {
    size_t length = arg ? strlen(arg) : 0;
    if (length < 5 || length > 1024 || strcasecmp(arg + length - 4, ".exe") != 0) return -1;
    const char *name = arg;
    for (const char *p = arg; *p; p++) if (*p == '\\' || *p == '/') name = p + 1;
    size_t n = strlen(name);
    if (n == 0 || n >= sizeof(program)) return 0;
    program_path = arg;
    for (size_t k = 0; k <= n; k++) program[k] = (char)((name[k] >= 'A' && name[k] <= 'Z') ? name[k] + 32 : name[k]);
    for (int h = 0; helpers[h]; h++) if (strcmp(program, helpers[h]) == 0) return 0;
    return 1;
}

/* The file name of the Windows program, lower case ("steam.exe"), or nothing. */
static int find_program(void) {
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    for (int i = 1; i < argc && i < 8; i++) {
        int matched = match_program_arg(argv[i]);
        if (matched >= 0) return matched;
    }
    if (argc > 0) {
        int matched = match_program_arg(argv[0]);
        if (matched >= 0) return matched;
    }
    return 0;
}

/* Paradox Launcher v2 reads launcher-args.json beside its executable before Electron starts.
 * Install defaults at process startup so the same repair applies to newly installed versions
 * and launchers started by Steam or by a game's bootstrapper. Keep a preexisting vendor config. */
static void prepare_paradox_launcher(void) {
    if (strcmp(program, "paradox launcher.exe") || !program_path) return;
    const char *prefix = getenv("WINEPREFIX");
    if (!prefix || !*prefix) return;

    char path[PATH_MAX], drive[PATH_MAX], executable[PATH_MAX], root[PATH_MAX];
    const char *candidate = program_path;
    if (!strncasecmp(program_path, "C:\\", 3) || !strncasecmp(program_path, "C:/", 3)) {
        if (snprintf(path, sizeof(path), "%s/drive_c/%s", prefix, program_path + 3) >= (int)sizeof(path)) return;
        for (char *p = path + strlen(prefix); *p; p++) if (*p == '\\') *p = '/';
        candidate = path;
    }
    if (snprintf(drive, sizeof(drive), "%s/drive_c", prefix) >= (int)sizeof(drive) ||
        !realpath(candidate, executable) || !realpath(drive, root)) return;
    struct stat info;
    if (stat(executable, &info) || !S_ISREG(info.st_mode)) return;
    size_t root_length = strlen(root);
    if (strncmp(executable, root, root_length) || executable[root_length] != '/') return;
    const char *relative = executable + root_length + 1;
    const char *system = "Program Files/Paradox Interactive/launcher/";
    const char *system_x86 = "Program Files (x86)/Paradox Interactive/launcher/";
    const char *user = "/AppData/Local/Paradox Interactive/launcher-v2/";
    if (strncasecmp(relative, system, strlen(system)) &&
        strncasecmp(relative, system_x86, strlen(system_x86)) &&
        (strncasecmp(relative, "users/", 6) || !strcasestr(relative, user))) return;
    char *filename = strrchr(executable, '/');
    *filename = 0;
    const char *version = strrchr(executable, '/') + 1;
    if (strncasecmp(version, "launcher-v2.", 12)) return;

    char config[PATH_MAX], scratch[PATH_MAX];
    if (snprintf(config, sizeof(config), "%s/launcher-args.json", executable) >= (int)sizeof(config) ||
        snprintf(scratch, sizeof(scratch), "%s/.cell-launcher-args-XXXXXX", executable) >= (int)sizeof(scratch)) return;
    if (!lstat(config, &info)) return;
    int fd = mkstemp(scratch);
    if (fd < 0) return;
    static const char options[] = "{\"pdxlDisableHardwareAcceleration\":true,\"pdxlEnableInProcessGpu\":true}\n";
    ssize_t count = write(fd, options, sizeof(options) - 1);
    int closed = close(fd);
    if (count == sizeof(options) - 1 && !closed && !link(scratch, config))
        fprintf(stderr, "Cell: enabled software rendering for Paradox Launcher v2\n");
    unlink(scratch);
}

/* The Sims 4 can initialize its Retina drawable at desktop size, then switch the
 * Mac to its saved exclusive mode without resizing that drawable. Match the mode
 * to the actual primary display before the launcher hands control to the game. */
static void prepare_sims_fullscreen(void) {
    if (strcmp(program, "ts4_x64.exe") && strcmp(program, "ts4_dx9_x64.exe")) return;
    const char *path = getenv("CELL_SIMS_DISPLAY_OPTIONS");
    if (!path || !*path) return;
    CGDisplayModeRef display = CGDisplayCopyDisplayMode(CGMainDisplayID());
    if (!display) return;
    size_t width = CGDisplayModeGetPixelWidth(display), height = CGDisplayModeGetPixelHeight(display);
    size_t points = CGDisplayModeGetWidth(display);
    CGDisplayModeRelease(display);
    if (width <= points || width < 640 || height < 480) return;

    int input = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (input < 0) return;
    struct stat before, after;
    if (fstat(input, &before) || !S_ISREG(before.st_mode) || before.st_size <= 0 || before.st_size > 131072) {
        close(input);
        return;
    }
    FILE *source = fdopen(input, "r");
    if (!source) { close(input); return; }
    char scratch[PATH_MAX];
    if (snprintf(scratch, sizeof(scratch), "%s.cell-XXXXXX", path) >= (int)sizeof(scratch)) {
        fclose(source);
        return;
    }
    int target = mkstemp(scratch);
    if (target < 0) { fclose(source); return; }
    FILE *output = fdopen(target, "w");
    if (!output) { close(target); fclose(source); unlink(scratch); return; }
    char *line = NULL;
    size_t capacity = 0;
    int fullscreen = 0, windowed = 0, mode_keys = 0, dimensions = 0, changed = 0, okay = 1;
    ssize_t length;
    while (okay && (length = getline(&line, &capacity, source)) >= 0) {
        char key[32], tail;
        unsigned value = 0;
        size_t wanted = 0;
        if (sscanf(line, " %31[a-zA-Z] = %u %c", key, &value, &tail) == 2) {
            if (!strcasecmp(key, "fullscreen") && !(mode_keys & 1)) { fullscreen = value == 1; mode_keys |= 1; }
            else if (!strcasecmp(key, "windowedfullscreen") && !(mode_keys & 2)) { windowed = value != 0; mode_keys |= 2; }
            else if (!strcasecmp(key, "fullscreen") || !strcasecmp(key, "windowedfullscreen")) { okay = 0; break; }
            else if (!strcasecmp(key, "resolutionwidth")) {
                if (dimensions & 1) { okay = 0; break; }
                dimensions |= 1; wanted = width;
            } else if (!strcasecmp(key, "resolutionheight")) {
                if (dimensions & 2) { okay = 0; break; }
                dimensions |= 2; wanted = height;
            }
        }
        if (wanted && value != wanted) {
            const char *ending = length >= 2 && line[length - 2] == '\r' && line[length - 1] == '\n' ? "\r\n"
                : length && line[length - 1] == '\n' ? "\n" : "";
            okay = fprintf(output, "%s = %zu%s", key, wanted, ending) > 0;
            changed = 1;
        } else okay = fwrite(line, 1, (size_t)length, output) == (size_t)length;
    }
    free(line);
    okay = okay && !ferror(source);
    fclose(source);
    if (fchmod(target, before.st_mode & 0777)) okay = 0;
    if (fclose(output)) okay = 0;
    // Do not clobber a settings file changed by another process during startup.
    if (okay && changed && fullscreen && !windowed && mode_keys == 3 && dimensions == 3 && !lstat(path, &after) &&
        before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_size == after.st_size &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        !rename(scratch, path)) {
        fprintf(stderr, "Cell: matched Sims 4 exclusive fullscreen to the Retina display (%zux%zu)\n", width, height);
    }
    unlink(scratch);
}

/* The name from Cell's list, or a tidied file name. Returns a CFString the caller releases. */
static CFStringRef display_name(void) {
    const char *list = getenv("CELL_DOCK_NAMES");
    FILE *file = list ? fopen(list, "r") : NULL;
    if (file) {
        char line[1024];
        while (fgets(line, sizeof(line), file)) {
            char *tab = strchr(line, '\t');
            if (!tab) continue;
            *tab = 0;
            if (strcasecmp(line, program) != 0) continue;
            char *name = tab + 1;
            name[strcspn(name, "\r\n")] = 0;
            fclose(file);
            return *name ? CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8) : NULL;
        }
        fclose(file);
    }
    char name[256];
    strncpy(name, program, sizeof(name) - 1);
    name[sizeof(name) - 1] = 0;
    size_t n = strlen(name);
    if (n > 4) name[n - 4] = 0;
    char *shipping = strstr(name, "-win64-shipping");
    if (!shipping) shipping = strstr(name, "-win32-shipping");
    if (shipping) *shipping = 0;
    /* The list holds the real spelling; without it, take the spelling from the command line. */
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    for (int i = 1; i < argc && i < 8; i++) {
        const char *arg = argv[i], *base = arg;
        if (!arg) continue;
        for (const char *p = arg; *p; p++) if (*p == '\\' || *p == '/') base = p + 1;
        if (strncasecmp(base, name, strlen(name)) == 0) { memcpy(name, base, strlen(name)); break; }
    }
    return *name ? CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8) : NULL;
}


/* ---- Fullscreen games (see the top of the file) ---- */

#define HIDE_DOCK (1UL << 1)
#define AUTOHIDE_DOCK (1UL << 0)
#define HIDE_MENU_BAR (1UL << 3)
#define AUTOHIDE_MENU_BAR (1UL << 2)

static SEL sel(const char *name) { return sel_registerName(name); }
static id sendObject(id target, const char *name) { return target ? ((id (*)(id, SEL))objc_msgSend)(target, sel(name)) : nil; }
static BOOL sendBool(id target, const char *name) { return target ? ((BOOL (*)(id, SEL))objc_msgSend)(target, sel(name)) : NO; }
static CGRect sendRect(id target, const char *name) {
    if (!target) { CGRect none = {{0, 0}, {0, 0}}; return none; }
#if defined(__x86_64__)
    return ((CGRect (*)(id, SEL))objc_msgSend_stret)(target, sel(name));
#else
    return ((CGRect (*)(id, SEL))objc_msgSend)(target, sel(name));
#endif
}
static int responds(id target, const char *name) {
    return target && class_respondsToSelector(object_getClass(target), sel(name));
}

static int covers(CGRect window, CGRect screen) {
    return screen.size.width > 0 && window.origin.x <= screen.origin.x + 1 && window.origin.y <= screen.origin.y + 1
        && window.origin.x + window.size.width >= screen.origin.x + screen.size.width - 1
        && window.origin.y + window.size.height >= screen.origin.y + screen.size.height - 1;
}

static int changed_options;     /* the Dock and menu bar are hidden by this library */
static id roman_context;        /* the input context limited to Roman layouts */

static void set_options(id app, unsigned long options) {
    @try { ((void (*)(id, SEL, unsigned long))objc_msgSend)(app, sel("setPresentationOptions:"), options); }
    @catch (id ignored) { }
}

static void limit_input(id context) {
    if (context == roman_context) return;
    if (roman_context) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(roman_context, sel("setAllowedInputSourceLocales:"), nil); } @catch (id ignored) { }
        CFRelease((CFTypeRef)roman_context);
        roman_context = nil;
    }
    if (!context) return;
    id *roman = (id *)dlsym(RTLD_DEFAULT, "NSAllRomanInputSourcesLocaleIdentifier");
    Class array = objc_getClass("NSArray");
    if (!roman || !*roman || !array) return;
    @try {
        id locales = ((id (*)(id, SEL, id))objc_msgSend)((id)array, sel("arrayWithObject:"), *roman);
        ((void (*)(id, SEL, id))objc_msgSend)(context, sel("setAllowedInputSourceLocales:"), locales);
        roman_context = (id)CFRetain((CFTypeRef)context);
    } @catch (id ignored) { }
}

/* ---- See-through game windows (Cell's Windows helper lists them, see Tools/webview-bridge) ---- */

static char overlay_path[1024];
static char overlay_text[4096];
static struct timespec overlay_stamp;

static void read_overlays(void) {
    if (!overlay_path[0]) {
        const char *prefix = getenv("WINEPREFIX");
        if (!prefix) return;
        snprintf(overlay_path, sizeof(overlay_path), "%s/drive_c/windows/temp/cell-overlays.txt", prefix);
    }
    struct stat info;
    if (stat(overlay_path, &info) != 0) { overlay_text[0] = 0; return; }
    if (info.st_mtimespec.tv_sec == overlay_stamp.tv_sec && info.st_mtimespec.tv_nsec == overlay_stamp.tv_nsec) return;
    overlay_stamp = info.st_mtimespec;
    FILE *file = fopen(overlay_path, "r");
    if (!file) return;
    size_t n = fread(overlay_text, 1, sizeof(overlay_text) - 1, file);
    overlay_text[n] = 0;
    fclose(file);
}

/* -1 = not listed; 0 = see-through; 1 = see-through and clicks pass through. */
static int overlay_state(const char *title) {
    if (!title || !*title) return -1;
    size_t length = strlen(title);
    for (const char *line = overlay_text; *line; ) {
        const char *tab = strchr(line, '\t'), *end = strchr(line, '\n');
        if (!end) end = line + strlen(line);
        if (tab && tab < end && (size_t)(tab - line) == length && strncmp(line, title, length) == 0) return tab[1] == '1';
        line = *end ? end + 1 : end;
    }
    return -1;
}

static void clear_layers(id layer, int depth) {
    if (!layer || depth > 8) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, sel("setOpaque:"), NO);
    ((void (*)(id, SEL, const void *))objc_msgSend)(layer, sel("setBackgroundColor:"), NULL);
    id sublayers = sendObject(layer, "sublayers");
    long count = sublayers ? ((long (*)(id, SEL))objc_msgSend)(sublayers, sel("count")) : 0;
    for (long i = 0; i < count; i++) clear_layers(((id (*)(id, SEL, long))objc_msgSend)(sublayers, sel("objectAtIndex:"), i), depth + 1);
}

static int forced_transparent_program(void) {
    const char *enabled = getenv("CELL_TRANSPARENT_WINDOW");
    const char *owner = getenv("CELL_TRANSPARENT_PROGRAM");
    if (!enabled || strcmp(enabled, "1")) return 0;
    return !owner || !*owner || !strcasecmp(owner, program);
}

static void clear_views_and_layers(id view, int depth) {
    if (!view || depth > 8) return;
    clear_layers(sendObject(view, "layer"), 0);
    id subviews = sendObject(view, "subviews");
    long count = subviews ? ((long (*)(id, SEL))objc_msgSend)(subviews, sel("count")) : 0;
    for (long i = 0; i < count; i++) {
        clear_views_and_layers(((id (*)(id, SEL, long))objc_msgSend)(subviews, sel("objectAtIndex:"), i), depth + 1);
    }
}

static int window_overlay_state(id window) {
    if (!window) return -1;
    id title = sendObject(window, "title");
    const char *name = title ? ((const char *(*)(id, SEL))objc_msgSend)(title, sel("UTF8String")) : NULL;
    int state = overlay_state(name);
    if (state >= 0) return state;
    if (!forced_transparent_program()) return -1;
    Class wine = objc_getClass("WineWindow");
    if (!wine || !((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)) return -1;
    if (!sendBool(window, "isVisible") || sendObject(window, "parentWindow") || sendBool(window, "isSheet")) return -1;
    CGRect frame = sendRect(window, "frame");
    return (frame.size.width >= 200 && frame.size.height >= 200) ? 0 : -1;
}

static void (*original_content_update_layer)(id, SEL);
static BOOL (*original_metal_is_opaque)(id, SEL);
static long (*original_minimum_level)(id, SEL, BOOL);

static int is_gpu_view_or_layer(id view) {
    Class metal_view = objc_getClass("WineMetalView");
    if (metal_view && ((BOOL (*)(id, SEL, Class))objc_msgSend)(view, sel("isKindOfClass:"), metal_view)) return 1;
    id layer = sendObject(view, "layer");
    if (!layer) return 0;
    const char *layer_classes[] = {"CAMetalLayer", "CAOpenGLLayer", "CALayerHost"};
    for (int i = 0; i < 3; i++) {
        Class cls = objc_getClass(layer_classes[i]);
        if (cls && ((BOOL (*)(id, SEL, Class))objc_msgSend)(layer, sel("isKindOfClass:"), cls)) return 1;
    }
    return 0;
}

static int has_gpu_subview(id view, int depth) {
    if (!view || depth > 4) return 0;
    if (depth > 0 && is_gpu_view_or_layer(view)) return 1;
    id subviews = sendObject(view, "subviews");
    long count = subviews ? ((long (*)(id, SEL))objc_msgSend)(subviews, sel("count")) : 0;
    for (long i = 0; i < count; i++) {
        id child = ((id (*)(id, SEL, long))objc_msgSend)(subviews, sel("objectAtIndex:"), i);
        if (is_gpu_view_or_layer(child) || has_gpu_subview(child, depth + 1)) return 1;
    }
    return 0;
}

static void cell_content_update_layer(id view, SEL selector) {
    if (window_overlay_state(sendObject(view, "window")) >= 0 && has_gpu_subview(view, 0)) {
        id layer = sendObject(view, "layer");
        if (layer) {
            ((void (*)(id, SEL, id))objc_msgSend)(layer, sel("setContents:"), nil);
            ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, sel("setOpaque:"), NO);
            ((void (*)(id, SEL, const void *))objc_msgSend)(layer, sel("setBackgroundColor:"), NULL);
        }
        return;
    }
    if (original_content_update_layer) original_content_update_layer(view, selector);
}

static BOOL cell_metal_is_opaque(id view, SEL selector) {
    if (window_overlay_state(sendObject(view, "window")) >= 0) return NO;
    return original_metal_is_opaque ? original_metal_is_opaque(view, selector) : YES;
}

static long cell_minimum_level_for_active(id window, SEL selector, BOOL active) {
    long level = original_minimum_level ? original_minimum_level(window, selector, active) : 0;
    if (window_overlay_state(window) >= 0) {
        long max_level = sendBool(window, "floating") ? 3 : 0;
        if (level > max_level) level = max_level;
    }
    return level;
}

static void install_overlay_hooks(void) {
    if (!original_content_update_layer) {
        Class content = objc_getClass("WineContentView");
        Method m = content ? class_getInstanceMethod(content, sel("updateLayer")) : NULL;
        if (m) {
            original_content_update_layer = (void (*)(id, SEL))method_getImplementation(m);
            method_setImplementation(m, (IMP)cell_content_update_layer);
        }
    }
    if (!original_metal_is_opaque) {
        Class metal = objc_getClass("WineMetalView");
        Method m = metal ? class_getInstanceMethod(metal, sel("isOpaque")) : NULL;
        if (m) {
            original_metal_is_opaque = (BOOL (*)(id, SEL))method_getImplementation(m);
            method_setImplementation(m, (IMP)cell_metal_is_opaque);
        }
    }
    if (!original_minimum_level) {
        Class wine = objc_getClass("WineWindow");
        Method m = wine ? class_getInstanceMethod(wine, sel("minimumLevelForActive:")) : NULL;
        if (m) {
            original_minimum_level = (long (*)(id, SEL, BOOL))method_getImplementation(m);
            method_setImplementation(m, (IMP)cell_minimum_level_for_active);
        }
    }
}

static void apply_overlays(id app) {
    read_overlays();
    int forced = forced_transparent_program();
    if (!overlay_text[0] && !forced) return;
    install_overlay_hooks();
    id windows = sendObject(app, "windows");
    long count = windows ? ((long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
    for (long i = 0; i < count; i++) {
        id window = ((id (*)(id, SEL, long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
        int state = window_overlay_state(window);
        if (state < 0) continue;
        if (responds(window, "setUsePerPixelAlpha:") && !sendBool(window, "usePerPixelAlpha")) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setUsePerPixelAlpha:"), YES);
        }
        if (sendBool(window, "isOpaque")) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setOpaque:"), NO);
            Class color = objc_getClass("NSColor");
            if (color) ((void (*)(id, SEL, id))objc_msgSend)(window, sel("setBackgroundColor:"), sendObject((id)color, "clearColor"));
            ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setHasShadow:"), NO);
            ((void (*)(id, SEL))objc_msgSend)(window, sel("invalidateShadow"));
        }
        id content = sendObject(window, "contentView");
        clear_views_and_layers(content, 0);
        if (content && has_gpu_subview(content, 0)) {
            id layer = sendObject(content, "layer");
            if (layer) {
                ((void (*)(id, SEL, id))objc_msgSend)(layer, sel("setContents:"), nil);
                ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, sel("setOpaque:"), NO);
                ((void (*)(id, SEL, const void *))objc_msgSend)(layer, sel("setBackgroundColor:"), NULL);
            }
            if (responds(content, "setColorImage:")) {
                ((void (*)(id, SEL, const void *))objc_msgSend)(content, sel("setColorImage:"), NULL);
            }
        }
        long level = ((long (*)(id, SEL))objc_msgSend)(window, sel("level"));
        long max_level = sendBool(window, "floating") ? 3 : 0;
        if (level > max_level) {
            ((void (*)(id, SEL, long))objc_msgSend)(window, sel("setLevel:"), max_level);
        }
        BOOL through = state == 1;
        if (sendBool(window, "ignoresMouseEvents") != through)
            ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setIgnoresMouseEvents:"), through);
    }
}

/* A borderless window exactly as big as its screen belongs at the screen's origin. macOS sometimes pushes one down
 * below the menu bar (Little Nightmares: 33 points lower, its bottom cut off, the menu bar showing above it); it is
 * put back, which also lets the fullscreen handling below hide the menu bar. Games with a recorded placement bug
 * can also recover nearly screen-sized windows that started substantially outside the display. */
static void unshift_fullscreen_windows(id app) {
    Class wine = objc_getClass("WineWindow");
    const char *placement = getenv("CELL_REPOSITION_OFFSCREEN");
    int recover_offscreen = placement && !strcmp(placement, program);
    const unsigned long titled_style = 1; /* NSWindowStyleMaskTitled */
    id windows = sendObject(app, "windows");
    long count = windows ? ((long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
    for (long i = 0; i < count; i++) {
        id window = ((id (*)(id, SEL, long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
        if (!wine || !((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)) continue;
        if (!sendBool(window, "isVisible")) continue;
        if (window_overlay_state(window) >= 0) continue;
        unsigned long style = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
        if (style != 0 && (!recover_offscreen || (style & titled_style))) continue;
        id display = sendObject(window, "screen");
        CGRect frame = sendRect(window, "frame"), screen = sendRect(display, "frame");
        if (screen.size.width <= 0) continue;
        double drop = screen.origin.y - frame.origin.y;
        int below_menu = style == 0 && fabs(frame.size.width - screen.size.width) <= 0.5
            && fabs(frame.size.height - screen.size.height) <= 0.5 && fabs(frame.origin.x - screen.origin.x) <= 0.5
            && drop >= 0.5 && drop <= 80;
        if (below_menu) {
            frame.origin = screen.origin;
        } else if (recover_offscreen && fabs(frame.size.width - screen.size.width) <= 1
                   && frame.size.height >= screen.size.height * 0.9 && frame.size.height <= screen.size.height + 1) {
            double visible_width = fmin(frame.origin.x + frame.size.width, screen.origin.x + screen.size.width)
                - fmax(frame.origin.x, screen.origin.x);
            double visible_height = fmin(frame.origin.y + frame.size.height, screen.origin.y + screen.size.height)
                - fmax(frame.origin.y, screen.origin.y);
            if (visible_width > frame.size.width * 2 / 3 && visible_height > frame.size.height * 2 / 3) continue;
            CGRect work_area = sendRect(display, "visibleFrame");
            if (work_area.size.width < frame.size.width || work_area.size.height < frame.size.height) work_area = screen;
            frame.origin = CGPointMake(work_area.origin.x, work_area.origin.y + work_area.size.height - frame.size.height);
        } else continue;
        ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(window, sel("setFrame:display:"), frame, YES);
    }
}

static BOOL focus_active;
static BOOL focus_pending;
static long focus_window;
static long last_focus_window;
static BOOL tried_key_restore;
static CFAbsoluteTime focus_changed_at;
static BOOL saved_clipping_before_switch;
static CGRect saved_clip_rect;
static BOOL has_saved_clip_rect;
static BOOL last_active_clipping;
static CFAbsoluteTime last_active_clipping_at;
static BOOL mission_control_released;
static BOOL workspace_space_observer_installed;
static int cell_cursor_hide_depth;

static void restore_hidden_cursor(void) {
    while (cell_cursor_hide_depth > 0) {
        CGDisplayShowCursor(CGMainDisplayID());
        cell_cursor_hide_depth--;
    }
}

static BOOL wine_wants_cursor_hidden(id controller) {
    if (!controller) return NO;
    if (responds(controller, "clientWantsCursorHidden") && sendBool(controller, "clientWantsCursorHidden")) return YES;
    if (responds(controller, "cursorHidden") && sendBool(controller, "cursorHidden")) return YES;
    return NO;
}

static BOOL is_steam_ui_process(void);
static BOOL is_launcher_ui_process(void);
static BOOL eligible_focus_window(id window);

static void sync_hidden_cursor(id app, BOOL mc) {
    if (!app || is_launcher_ui_process() || mc || !sendBool(app, "isActive")) {
        restore_hidden_cursor();
        return;
    }
    id key = sendObject(app, "keyWindow");
    if (!eligible_focus_window(key) || !sendBool(key, "isKeyWindow")) {
        restore_hidden_cursor();
        return;
    }
    Class cls = objc_getClass("WineApplicationController");
    id controller = cls ? sendObject((id)cls, "sharedController") : nil;
    if (!wine_wants_cursor_hidden(controller)) {
        restore_hidden_cursor();
        return;
    }
    if (CGCursorIsVisible()) {
        if (responds(controller, "hideCursor")) {
            ((void (*)(id, SEL))objc_msgSend)(controller, sel("hideCursor"));
        }
        if (CGCursorIsVisible()) {
            // Wine or macOS can show the pointer repeatedly during capture. Balance
            // our previous hide before renewing it, so focus loss restores the pointer.
            restore_hidden_cursor();
            CGDisplayHideCursor(CGMainDisplayID());
            cell_cursor_hide_depth++;
        }
    }
}

static int steam_game_id(const char *id);

static int focus_recovery_enabled(void) {
    const char *enabled = getenv("CELL_FOCUS_RECOVERY"), *owner = getenv("CELL_FOCUS_RECOVERY_PROGRAM");
    if (enabled && owner && !strcasecmp(owner, program)) return !strcmp(enabled, "1");
    // Steam sets its game ID before launching titles that Cell hasn't discovered yet.
    if (!strcmp(program, "steam.exe") || !strncmp(program, "steamwebhelper", 14) ||
        !strcmp(program, "steamservice.exe") || !strncmp(program, "gameoverlayui", 13) ||
        !strncmp(program, "easteam", 7) || !strcmp(program, "eadesktop.exe") ||
        !strcmp(program, "eabackgroundservice.exe")) return 0;
    return steam_game_id(getenv("SteamAppId")) || steam_game_id(getenv("SteamGameId"));
}

static BOOL eligible_focus_window(id window) {
    Class wine = objc_getClass("WineWindow");
    return wine && window && ((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)
        && sendBool(window, "isVisible") && !sendBool(window, "isMiniaturized") && sendBool(window, "isOnActiveSpace")
        && !sendBool(window, "disabled") && !sendBool(window, "noForeground");
}

static BOOL is_mission_control_active(void) {
    CGRect main_bounds = CGDisplayBounds(CGMainDisplayID());
    if (main_bounds.size.width <= 0.0 || main_bounds.size.height <= 0.0) return NO;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!list) return NO;
    BOOL active = NO;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
        if (!dict || CFGetTypeID(dict) != CFDictionaryGetTypeID()) continue;
        CFStringRef owner = (CFStringRef)CFDictionaryGetValue(dict, kCGWindowOwnerName);
        if (!owner || CFGetTypeID(owner) != CFStringGetTypeID()
            || CFStringCompare(owner, CFSTR("Dock"), 0) != kCFCompareEqualTo) {
            continue;
        }
        CFNumberRef layer_ref = (CFNumberRef)CFDictionaryGetValue(dict, kCGWindowLayer);
        long layer = 0;
        if (layer_ref && CFGetTypeID(layer_ref) == CFNumberGetTypeID()) {
            CFNumberGetValue(layer_ref, kCFNumberLongType, &layer);
        }
        if (layer < 18) continue;
        CFStringRef name = (CFStringRef)CFDictionaryGetValue(dict, kCGWindowName);
        if (name && CFGetTypeID(name) == CFStringGetTypeID()
            && (CFStringCompare(name, CFSTR("Mission Control"), 0) == kCFCompareEqualTo
                || CFStringCompare(name, CFSTR("Expose"), 0) == kCFCompareEqualTo)) {
            active = YES;
            break;
        }
        CFDictionaryRef bounds_dict = (CFDictionaryRef)CFDictionaryGetValue(dict, kCGWindowBounds);
        CGRect bounds = CGRectZero;
        if (bounds_dict && CFGetTypeID(bounds_dict) == CFDictionaryGetTypeID()
            && CGRectMakeWithDictionaryRepresentation(bounds_dict, &bounds)) {
            if (bounds.size.width >= main_bounds.size.width * 0.5
                && bounds.size.height >= main_bounds.size.height * 0.5) {
                active = YES;
                break;
            }
        }
    }
    CFRelease(list);
    return active;
}

static void release_capture_for_switch(void) {
    restore_hidden_cursor();
    Class cls = objc_getClass("WineApplicationController");
    id controller = cls ? sendObject((id)cls, "sharedController") : nil;
    BOOL was_clipping = responds(controller, "clippingCursor") && sendBool(controller, "clippingCursor");
    BOOL recently_clipping = last_active_clipping && (CFAbsoluteTimeGetCurrent() - last_active_clipping_at) < 2.0;
    if (was_clipping && responds(controller, "cursorClipRect")) {
        CGRect cur = sendRect(controller, "cursorClipRect");
        if (cur.size.width > 0.0 && cur.size.height > 0.0) {
            saved_clip_rect = cur;
            has_saved_clip_rect = YES;
        }
    }
    if (was_clipping || recently_clipping) saved_clipping_before_switch = YES;
    last_active_clipping = NO;
    if (responds(controller, "stopClippingCursor") && was_clipping) {
        sendBool(controller, "stopClippingCursor");
        INPUT_TRACE("Cell released cursor clip on deactivation\n");
    }
    if (responds(controller, "releaseMouseCapture") && responds(controller, "mouseCaptureWindow")
        && sendObject(controller, "mouseCaptureWindow")) {
        ((void (*)(id, SEL))objc_msgSend)(controller, sel("releaseMouseCapture"));
        INPUT_TRACE("Cell released mouse capture on deactivation\n");
    }
    CGAssociateMouseAndMouseCursorPosition(true);
}

static id find_focus_candidate(id app) {
    if (last_focus_window) {
        id previous = ((id (*)(id, SEL, long))objc_msgSend)(app, sel("windowWithWindowNumber:"), last_focus_window);
        if (eligible_focus_window(previous) && sendBool(previous, "canBecomeKeyWindow")) return previous;
    }
    id windows = responds(app, "orderedWindows") ? sendObject(app, "orderedWindows") : sendObject(app, "windows");
    if (!windows) windows = sendObject(app, "windows");
    long count = windows ? ((long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
    id fallback = nil;
    for (long i = 0; i < count; i++) {
        id window = ((id (*)(id, SEL, long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
        if (!eligible_focus_window(window) || !sendBool(window, "canBecomeKeyWindow")) continue;
        CGRect frame = sendRect(window, "frame");
        if (frame.size.width >= 100 && frame.size.height >= 100) return window;
        if (!fallback) fallback = window;
    }
    return fallback;
}

static void ensure_content_first_responder(id window) {
    id content = sendObject(window, "contentView");
    if (content && sendBool(content, "acceptsFirstResponder") && sendObject(window, "firstResponder") != content) {
        ((BOOL (*)(id, SEL, id))objc_msgSend)(window, sel("makeFirstResponder:"), content);
    }
}

/* AppKit can return to a Space without another key notification. Track both application
 * activation and the window's arrival in the active Space. Wine owns the new cursor clip. */
static void capture_focus_changed(CFNotificationCenterRef center, void *observer, CFNotificationName notification,
                                  const void *object, CFDictionaryRef info) {
    @autoreleasepool {
        @try {
            if (CFEqual(notification, CFSTR("NSApplicationWillResignActiveNotification"))) {
                focus_active = focus_pending = NO;
                focus_window = 0;
                tried_key_restore = NO;
                release_capture_for_switch();
            } else if (CFEqual(notification, CFSTR("NSApplicationDidResignActiveNotification"))) {
                focus_active = focus_pending = NO;
                focus_window = 0;
                tried_key_restore = NO;
                release_capture_for_switch();
            } else if (CFEqual(notification, CFSTR("NSMenuDidBeginTrackingNotification"))) {
                release_capture_for_switch();
            } else if (CFEqual(notification, CFSTR("NSMenuDidEndTrackingNotification"))) {
                focus_pending = YES;
                tried_key_restore = NO;
                focus_changed_at = CFAbsoluteTimeGetCurrent();
            } else if (!focus_active) {
                focus_active = focus_pending = YES;
                tried_key_restore = NO;
                focus_changed_at = CFAbsoluteTimeGetCurrent();
            }
        } @catch (id ignored) { }
    }
}

static void recover_focus(id app) {
    if (!sendBool(app, "isActive")) {
        if (focus_active) release_capture_for_switch();
        focus_active = focus_pending = NO;
        focus_window = 0;
        tried_key_restore = NO;
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    id key = sendObject(app, "keyWindow");
    long number = eligible_focus_window(key) && sendBool(key, "isKeyWindow")
        ? ((long (*)(id, SEL))objc_msgSend)(key, sel("windowNumber")) : 0;
    if (number) last_focus_window = number;
    if (!focus_active || focus_window != number) {
        focus_active = focus_pending = YES;
        focus_window = number;
        focus_changed_at = now;
    }
    if (!focus_pending || now - focus_changed_at < 0.10) return;
    if (!number) {
        if (tried_key_restore || now - focus_changed_at < 0.20 || sendObject(app, "modalWindow")) return;
        id candidate = find_focus_candidate(app);
        if (!candidate) return;
        tried_key_restore = YES;
        ((void (*)(id, SEL, id))objc_msgSend)(candidate, sel("makeKeyAndOrderFront:"), nil);
        if (sendBool(candidate, "canBecomeMainWindow"))
            ((void (*)(id, SEL))objc_msgSend)(candidate, sel("makeMainWindow"));
        ensure_content_first_responder(candidate);
        INPUT_TRACE("Cell restored Cocoa key window=%ld\n",
                    ((long (*)(id, SEL))objc_msgSend)(candidate, sel("windowNumber")));
        return;
    }
    ensure_content_first_responder(key);
    Class cls = objc_getClass("WineApplicationController");
    id controller = cls ? sendObject((id)cls, "sharedController") : nil;
    BOOL already_clipping = controller && responds(controller, "clippingCursor") && sendBool(controller, "clippingCursor");
    if (!already_clipping && !wine_wants_cursor_hidden(controller)) CGAssociateMouseAndMouseCursorPosition(true);
    if (responds(key, "setAcceptsMouseMovedEvents:"))
        ((void (*)(id, SEL, BOOL))objc_msgSend)(key, sel("setAcceptsMouseMovedEvents:"), YES);
    if (responds(controller, "releaseMouseCapture") && responds(controller, "mouseCaptureWindow")) {
        id capture = sendObject(controller, "mouseCaptureWindow");
        if (capture && capture != key) ((void (*)(id, SEL))objc_msgSend)(controller, sel("releaseMouseCapture"));
    }
    focus_pending = NO;
    last_focus_window = number;
    const char *replay = getenv("CELL_REPLAY_MAC_FOCUS");
    if (replay && !strcmp(replay, "0")) return;  /* Older drivers translate this event into a fake menu click. */
    if (responds(controller, "windowGotFocus:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, sel("windowGotFocus:"), key);
        INPUT_TRACE("Cell posted foreground restore for window=%ld\n", number);
    }
    if (already_clipping) {
        int32_t dx = 0, dy = 0;
        CGGetLastMouseDelta(&dx, &dy);
    }
    if (saved_clipping_before_switch) {
        saved_clipping_before_switch = NO;
        CGRect restore_rect = saved_clip_rect;
        BOOL use_saved_rect = has_saved_clip_rect;
        has_saved_clip_rect = NO;
        if (controller && responds(controller, "updateWindowsForCursorClipping")) {
            ((void (*)(id, SEL))objc_msgSend)(controller, sel("updateWindowsForCursorClipping"));
        }
        if (!already_clipping && controller && responds(controller, "startClippingCursor:")) {
            long target_num = number;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    Class app_cls = objc_getClass("NSApplication");
                    id live_app = app_cls ? sendObject((id)app_cls, "sharedApplication") : nil;
                    Class c_cls = objc_getClass("WineApplicationController");
                    id live_ctrl = c_cls ? sendObject((id)c_cls, "sharedController") : nil;
                    if (!live_app || !live_ctrl || !sendBool(live_app, "isActive")) return;
                    id live_key = sendObject(live_app, "keyWindow");
                    if (!live_key || ((long (*)(id, SEL))objc_msgSend)(live_key, sel("windowNumber")) != target_num) return;
                    if (responds(live_ctrl, "clippingCursor") && sendBool(live_ctrl, "clippingCursor")) return;
                    CGRect rect = sendRect(live_key, "frame");
                    double primary_h = CGDisplayBounds(CGMainDisplayID()).size.height;
                    if (rect.size.width >= 20.0 && rect.size.height >= 20.0 && primary_h > 0.0) {
                        CGPoint center_cg = CGPointMake(rect.origin.x + rect.size.width * 0.5,
                                                        primary_h - (rect.origin.y + rect.size.height * 0.5));
                        CGWarpMouseCursorPosition(center_cg);
                    }
                    CGRect clip_rect = rect;
                    if (use_saved_rect && restore_rect.size.width > 0.0 && restore_rect.size.height > 0.0) {
                        if (restore_rect.size.width <= 2.0 && restore_rect.size.height <= 2.0 && rect.size.width >= 20.0 && rect.size.height >= 20.0) {
                            clip_rect = CGRectMake(floor(rect.origin.x + rect.size.width * 0.5),
                                                   floor(rect.origin.y + rect.size.height * 0.5),
                                                   1.0, 1.0);
                        } else {
                            clip_rect = restore_rect;
                        }
                    } else if (wine_wants_cursor_hidden(live_ctrl) && rect.size.width >= 20.0 && rect.size.height >= 20.0) {
                        clip_rect = CGRectMake(floor(rect.origin.x + rect.size.width * 0.5),
                                               floor(rect.origin.y + rect.size.height * 0.5),
                                               1.0, 1.0);
                    }
                    int32_t dx = 0, dy = 0;
                    CGGetLastMouseDelta(&dx, &dy);
                    Method clip_m = class_getInstanceMethod(object_getClass(live_ctrl), sel("startClippingCursor:"));
                    const char *enc = clip_m ? method_getTypeEncoding(clip_m) : NULL;
                    if (enc && strstr(enc, "CGRect")) {
                        ((BOOL (*)(id, SEL, CGRect))objc_msgSend)(live_ctrl, sel("startClippingCursor:"), clip_rect);
                        INPUT_TRACE("Cell re-clipped cursor rect (%.0fx%.0f) for window=%ld\n",
                                    clip_rect.size.width, clip_rect.size.height, target_num);
                    } else if (enc && strchr(enc, '@')) {
                        ((BOOL (*)(id, SEL, id))objc_msgSend)(live_ctrl, sel("startClippingCursor:"), live_key);
                        INPUT_TRACE("Cell re-clipped cursor window=%ld\n", target_num);
                    }
                    CGGetLastMouseDelta(&dx, &dy);
                }
            });
        }
    }
}

static void start_game_fullscreen(id window) {
    static BOOL complete;
    static long candidate;
    static CFAbsoluteTime candidate_since;
    const char *mode = getenv("CELL_START_FULLSCREEN"), *owner = getenv("CELL_START_FULLSCREEN_PROGRAM");
    if (complete || !mode || strcmp(mode, "1") || !owner || strcasecmp(owner, program) || !eligible_focus_window(window)) return;
    unsigned long style = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
    CGRect frame = sendRect(window, "frame"), screen = sendRect(sendObject(window, "screen"), "frame");
    if ((style & (1UL << 14)) || covers(frame, screen)) { complete = YES; return; }
    unsigned long behavior = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("collectionBehavior"));
    // Wine advertises FullScreenPrimary for resizable, top-level game windows. Leave utility windows,
    // fixed-size splash screens and owned dialogs to the program that created them.
    if (!(behavior & (1UL << 7)) || sendObject(window, "parentWindow") || sendBool(window, "isSheet")
        || frame.size.width < 320 || frame.size.height < 240) return;
    long number = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (number != candidate) { candidate = number; candidate_since = now; return; }
    if (now - candidate_since < 0.75) return;
    complete = YES;
    ((void (*)(id, SEL, id))objc_msgSend)(window, sel("toggleFullScreen:"), nil);
    INPUT_TRACE("Cell requested macOS fullscreen for window=%ld\n", number);
}

static BOOL is_webview_browser(void) {
    return !strcmp(program, "msedgewebview2.exe");
}

static BOOL is_horizon_xbox_browser(void) {
    return is_webview_browser() && program_path
        && (strcasestr(program_path, "\\ForzaHorizon5\\webview2\\")
            || strcasestr(program_path, "/ForzaHorizon5/webview2/"));
}

/* Lifted WebView2 windows run in msedgewebview2.exe (a separate Mac process from the host
 * game or app). Wine's Mac driver elevates fullscreen games and their owned dialogs above
 * normal level (e.g. level 26/27, or 21 when inactive), which buries a normal-level browser
 * window behind the blank host dialog. Keep each active bridged browser window one level
 * above its host window while either process is frontmost, and drop it back to normal level
 * whenever another Mac app is in front. */
static char webviews_path[1024];
static char webviews_text[4096];
static struct timespec webviews_stamp;
static int webviews_loaded;

static char webview_hosts_path[1024];
static char webview_hosts_text[1024];
static struct timespec webview_hosts_stamp;
static int webview_hosts_loaded;
static char webview_hosts_published[1024];
static int webview_hosts_owned;

static char webview_browser_pid_path[1024];
static char webview_focus_path[1024];
static char webview_browser_published[64];
static int webview_browser_pid_owned;

static void init_webview_paths(void) {
    if (webviews_path[0]) return;
    const char *prefix = getenv("WINEPREFIX");
    if (!prefix) return;
    snprintf(webviews_path, sizeof(webviews_path), "%s/drive_c/windows/temp/cell-webviews.txt", prefix);
    snprintf(webview_hosts_path, sizeof(webview_hosts_path), "%s/drive_c/windows/temp/cell-webview-host.txt", prefix);
    snprintf(webview_browser_pid_path, sizeof(webview_browser_pid_path), "%s/drive_c/windows/temp/cell-webview-browser.pid", prefix);
    snprintf(webview_focus_path, sizeof(webview_focus_path), "%s/drive_c/windows/temp/cell-webview-focus.txt", prefix);
}

static void write_atomic_temp(const char *path, const char *data);

static void request_webview_focus(id app, pid_t target_pid) {
    if (target_pid <= 0 || target_pid == getpid()) return;
    init_webview_paths();
    if (!webview_focus_path[0]) return;
    Class cls = objc_getClass("NSRunningApplication");
    id target = cls ? ((id (*)(id, SEL, pid_t))objc_msgSend)((id)cls, sel("runningApplicationWithProcessIdentifier:"), target_pid) : nil;
    if (!target || sendBool(target, "isTerminated")) {
        INPUT_TRACE("Cell webview focus: target %d missing/terminated (from %d)\n", (int)target_pid, (int)getpid());
        return;
    }
    if (responds(app, "yieldActivationToApplication:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(app, sel("yieldActivationToApplication:"), target);
        id current = sendObject((id)cls, "currentApplication");
        if (current && responds(target, "activateFromApplication:options:")) {
            BOOL activated = ((BOOL (*)(id, SEL, id, unsigned long))objc_msgSend)(
                target, sel("activateFromApplication:options:"), current, 0UL);
            INPUT_TRACE("Cell webview focus: %d -> %d activateFromApplication=%d (active=%d)\n",
                        (int)getpid(), (int)target_pid, (int)activated, (int)sendBool(app, "isActive"));
        }
    }
    char buf[48];
    snprintf(buf, sizeof(buf), "%d\t%d\n", (int)target_pid, (int)getpid());
    write_atomic_temp(webview_focus_path, buf);
    if (!responds(app, "yieldActivationToApplication:") && responds(target, "activateWithOptions:"))
        ((BOOL (*)(id, SEL, unsigned long))objc_msgSend)(target, sel("activateWithOptions:"), 2UL);
}

static int consume_webview_focus_grant(id app) {
    init_webview_paths();
    if (!webview_focus_path[0]) return 0;
    FILE *file = fopen(webview_focus_path, "r");
    if (!file) return 0;
    int pid = 0, source_pid = 0;
    int fields = fscanf(file, "%d\t%d", &pid, &source_pid);
    fclose(file);
    if (fields < 1 || (pid_t)pid != getpid()) return 0;
    unlink(webview_focus_path);
    BOOL already_active = sendBool(app, "isActive");
    INPUT_TRACE("Cell webview focus: %d (%s) consuming grant from %d (alreadyActive=%d)\n",
                (int)getpid(), program, source_pid, (int)already_active);
    if (!already_active) {
        Class cls = objc_getClass("NSRunningApplication");
        id current = cls ? sendObject((id)cls, "currentApplication") : nil;
        id source = (cls && source_pid > 0)
            ? ((id (*)(id, SEL, pid_t))objc_msgSend)((id)cls, sel("runningApplicationWithProcessIdentifier:"), (pid_t)source_pid)
            : nil;
        if (current && source && responds(current, "activateFromApplication:options:"))
            ((BOOL (*)(id, SEL, id, unsigned long))objc_msgSend)(current, sel("activateFromApplication:options:"), source, 0UL);
        else if (responds(app, "activate"))
            ((void (*)(id, SEL))objc_msgSend)(app, sel("activate"));
        else if (responds(app, "activateIgnoringOtherApps:"))
            ((void (*)(id, SEL, BOOL))objc_msgSend)(app, sel("activateIgnoringOtherApps:"), YES);
    }
    if (!is_webview_browser() && !sendObject(app, "keyWindow")) {
        Class wine = objc_getClass("WineWindow");
        id windows = sendObject(app, "windows");
        unsigned long count = windows ? ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
        for (unsigned long i = 0; i < count; i++) {
            id w = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
            if (wine && !((BOOL (*)(id, SEL, Class))objc_msgSend)(w, sel("isKindOfClass:"), wine)) continue;
            if (!sendBool(w, "isVisible") || sendBool(w, "isMiniaturized")) continue;
            CGRect f = sendRect(w, "frame");
            if (f.size.width < 20 || f.size.height < 20) continue;
            if (sendBool(w, "canBecomeKeyWindow"))
                ((void (*)(id, SEL, id))objc_msgSend)(w, sel("makeKeyAndOrderFront:"), nil);
            else
                ((void (*)(id, SEL))objc_msgSend)(w, sel("orderFrontRegardless"));
            break;
        }
    }
    return 1;
}

static void read_webviews(void) {
    init_webview_paths();
    if (!webviews_path[0]) return;
    struct stat info;
    if (stat(webviews_path, &info) != 0) { webviews_text[0] = 0; webviews_loaded = 0; return; }
    if (webviews_loaded && info.st_mtimespec.tv_sec == webviews_stamp.tv_sec
        && info.st_mtimespec.tv_nsec == webviews_stamp.tv_nsec) return;
    webviews_stamp = info.st_mtimespec;
    webviews_loaded = 1;
    FILE *file = fopen(webviews_path, "r");
    if (!file) { webviews_text[0] = 0; return; }
    size_t n = fread(webviews_text, 1, sizeof(webviews_text) - 1, file);
    webviews_text[n] = 0;
    fclose(file);
}

static void read_webview_hosts(void) {
    init_webview_paths();
    if (!webview_hosts_path[0]) return;
    struct stat info;
    if (stat(webview_hosts_path, &info) != 0) { webview_hosts_text[0] = 0; webview_hosts_loaded = 0; return; }
    if (webview_hosts_loaded && info.st_mtimespec.tv_sec == webview_hosts_stamp.tv_sec
        && info.st_mtimespec.tv_nsec == webview_hosts_stamp.tv_nsec) return;
    webview_hosts_stamp = info.st_mtimespec;
    webview_hosts_loaded = 1;
    FILE *file = fopen(webview_hosts_path, "r");
    if (!file) { webview_hosts_text[0] = 0; return; }
    size_t n = fread(webview_hosts_text, 1, sizeof(webview_hosts_text) - 1, file);
    webview_hosts_text[n] = 0;
    fclose(file);
}

static void write_atomic_temp(const char *path, const char *data) {
    if (!path || !path[0]) return;
    char tmp[1100];
    snprintf(tmp, sizeof(tmp), "%s.%d", path, getpid());
    FILE *file = fopen(tmp, "w");
    if (!file) return;
    if (data && *data) fputs(data, file);
    fclose(file);
    if (rename(tmp, path) != 0) unlink(tmp);
}

static void publish_webview_hosts(const char *entries) {
    init_webview_paths();
    if (!webview_hosts_path[0]) return;
    if (entries && entries[0]) {
        if (webview_hosts_owned && strcmp(webview_hosts_published, entries) == 0) return;
        strncpy(webview_hosts_published, entries, sizeof(webview_hosts_published) - 1);
        webview_hosts_published[sizeof(webview_hosts_published) - 1] = 0;
        webview_hosts_owned = 1;
        write_atomic_temp(webview_hosts_path, webview_hosts_published);
    } else if (webview_hosts_owned) {
        webview_hosts_owned = 0;
        webview_hosts_published[0] = 0;
        unlink(webview_hosts_path);
    }
}

static void publish_webview_browser_state(int active, pid_t focus_host_pid, long focus_host_win) {
    init_webview_paths();
    if (!webview_browser_pid_path[0]) return;
    if (active) {
        char buf[64];
        snprintf(buf, sizeof(buf), "%d\t%d\t%ld\n", getpid(), (int)focus_host_pid, focus_host_win);
        if (webview_browser_pid_owned && strcmp(webview_browser_published, buf) == 0) return;
        strncpy(webview_browser_published, buf, sizeof(webview_browser_published) - 1);
        webview_browser_published[sizeof(webview_browser_published) - 1] = 0;
        write_atomic_temp(webview_browser_pid_path, webview_browser_published);
        webview_browser_pid_owned = 1;
    } else if (webview_browser_pid_owned) {
        webview_browser_pid_owned = 0;
        webview_browser_published[0] = 0;
        unlink(webview_browser_pid_path);
    }
}

static pid_t read_webview_browser_state(pid_t *focus_host_pid, long *focus_host_win) {
    if (focus_host_pid) *focus_host_pid = 0;
    if (focus_host_win) *focus_host_win = 0;
    init_webview_paths();
    if (!webview_browser_pid_path[0]) return 0;
    FILE *file = fopen(webview_browser_pid_path, "r");
    if (!file) return 0;
    int pid = 0, host_pid = 0;
    long host_win = 0;
    int fields = fscanf(file, "%d\t%d\t%ld", &pid, &host_pid, &host_win);
    fclose(file);
    if (fields < 1 || pid <= 0 || kill((pid_t)pid, 0) != 0) return 0;
    if (fields >= 3) {
        if (focus_host_pid) *focus_host_pid = (pid_t)host_pid;
        if (focus_host_win) *focus_host_win = host_win;
    }
    return (pid_t)pid;
}

static pid_t read_webview_browser_pid(void) {
    return read_webview_browser_state(NULL, NULL);
}

static int matches_webview_host_entry(int32_t owner_pid, long win_num) {
    if (!webview_hosts_text[0] || owner_pid <= 0 || win_num <= 0) return 0;
    for (const char *line = webview_hosts_text; *line; ) {
        const char *end = strchr(line, '\n');
        if (!end) end = line + strlen(line);
        long pid = 0, num = 0;
        if (sscanf(line, "%ld\t%ld", &pid, &num) == 2 && pid == owner_pid && num == win_num) return 1;
        line = *end ? end + 1 : end;
    }
    return 0;
}

static int matches_webview_title(const char *host_title) {
    if (!webviews_text[0] || !host_title || !*host_title) return 0;
    size_t title_len = strlen(host_title);
    for (const char *line = webviews_text; *line; ) {
        const char *end = strchr(line, '\n');
        if (!end) end = line + strlen(line);
        size_t len = (size_t)(end - line);
        if (len > 0 && title_len == len && strncmp(line, host_title, len) == 0) return 1;
        line = *end ? end + 1 : end;
    }
    return 0;
}

static int frontmost_is_webview_browser(void) {
    Class ws_class = objc_getClass("NSWorkspace");
    id ws = ws_class ? sendObject((id)ws_class, "sharedWorkspace") : nil;
    id front = ws ? sendObject(ws, "frontmostApplication") : nil;
    if (!front) return 0;
    pid_t front_pid = ((pid_t (*)(id, SEL))objc_msgSend)(front, sel("processIdentifier"));
    pid_t browser_pid = read_webview_browser_pid();
    if (browser_pid > 0 && front_pid == browser_pid) return 1;
    id name = sendObject(front, "localizedName");
    const char *text = name ? ((const char *(*)(id, SEL))objc_msgSend)(name, sel("UTF8String")) : NULL;
    return text && !strncasecmp(text, "msedgewebview2", 14);
}

/* Publish active bridged host windows (PID + CGWindowNumber, read in-process without needing
 * Screen Recording permission), and drop elevated host dialogs to normal level when the user
 * switches to an unrelated Mac app so nothing floats over other apps. */
static struct { long number; long saved_level; } lowered_host_windows[8];
static int lowered_host_count;
static long last_yielded_host_window;

static void sync_webview_host_windows(id app) {
    if (consume_webview_focus_grant(app)) {
        // Re-evaluate active state on the next runloop turn as macOS finishes activation.
    }
    read_webviews();
    Class wine = objc_getClass("WineWindow");
    id windows = sendObject(app, "windows");
    unsigned long count = windows ? ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
    BOOL app_active = sendBool(app, "isActive");
    BOOL keep_elevated = app_active || frontmost_is_webview_browser();

    char published[1024];
    size_t pub_len = 0;
    published[0] = 0;
    pid_t my_pid = getpid();
    long visible_nums[8];
    int visible_count = 0;

    if (webviews_text[0]) {
        for (unsigned long i = 0; i < count; i++) {
            id window = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
            if (wine && !((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)) continue;
            if (!sendBool(window, "isVisible")) continue;
            id title = sendObject(window, "title");
            const char *name = title ? ((const char *(*)(id, SEL))objc_msgSend)(title, sel("UTF8String")) : NULL;
            if (!matches_webview_title(name)) continue;
            long num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
            if (num > 0 && visible_count < 8) visible_nums[visible_count++] = num;
            if (num > 0 && pub_len + 48 < sizeof(published)) {
                int wrote = snprintf(published + pub_len, sizeof(published) - pub_len, "%d\t%ld\n", my_pid, num);
                if (wrote > 0) pub_len += (size_t)wrote;
            }
            if (!keep_elevated) {
                long level = ((long (*)(id, SEL))objc_msgSend)(window, sel("level"));
                if (level > 0) {
                    int found = 0;
                    for (int k = 0; k < lowered_host_count; k++) {
                        if (lowered_host_windows[k].number == num) { found = 1; break; }
                    }
                    if (!found && lowered_host_count < 8) {
                        lowered_host_windows[lowered_host_count].number = num;
                        lowered_host_windows[lowered_host_count].saved_level = level;
                        lowered_host_count++;
                    }
                    ((void (*)(id, SEL, long))objc_msgSend)(window, sel("setLevel:"), 0);
                }
            }
        }
    }
    publish_webview_hosts(published);

    if (!published[0]) {
        last_yielded_host_window = 0;
    } else if (app_active) {
        pid_t focus_host_pid = 0;
        long focus_host_win = 0;
        pid_t browser_pid = read_webview_browser_state(&focus_host_pid, &focus_host_win);
        if (browser_pid > 0 && focus_host_pid == my_pid && focus_host_win > 0 && focus_host_win != last_yielded_host_window) {
            for (int k = 0; k < visible_count; k++) {
                if (visible_nums[k] == focus_host_win) {
                    last_yielded_host_window = focus_host_win;
                    request_webview_focus(app, browser_pid);
                    break;
                }
            }
        }
    }

    if ((keep_elevated || !webviews_text[0]) && lowered_host_count > 0) {
        for (unsigned long i = 0; i < count; i++) {
            id window = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
            long num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
            for (int k = 0; k < lowered_host_count; k++) {
                if (lowered_host_windows[k].number != num) continue;
                long cur = ((long (*)(id, SEL))objc_msgSend)(window, sel("level"));
                if (cur < lowered_host_windows[k].saved_level)
                    ((void (*)(id, SEL, long))objc_msgSend)(window, sel("setLevel:"), lowered_host_windows[k].saved_level);
            }
        }
        lowered_host_count = 0;
        Class cls = objc_getClass("WineApplicationController");
        id controller = cls ? sendObject((id)cls, "sharedController") : nil;
        if (responds(controller, "adjustWindowLevels"))
            ((void (*)(id, SEL))objc_msgSend)(controller, sel("adjustWindowLevels"));
    }
}

static int matches_bridged_host(int32_t owner_pid, long cg_num, const char *host_title, CGRect h_rect, CGRect w_rect) {
    if (h_rect.origin.x > w_rect.origin.x + 12 || h_rect.origin.y > w_rect.origin.y + 12
        || h_rect.origin.x + h_rect.size.width < w_rect.origin.x + w_rect.size.width - 12
        || h_rect.origin.y + h_rect.size.height < w_rect.origin.y + w_rect.size.height - 12) return 0;
    if (matches_webview_host_entry(owner_pid, cg_num)) return 1;
    int tight = (h_rect.size.width - w_rect.size.width <= 40) && (h_rect.size.height - w_rect.size.height <= 80);
    if (webviews_text[0]) {
        size_t title_len = host_title ? strlen(host_title) : 0;
        /* Without Screen Recording permission, macOS redacts kCGWindowName for other processes.
         * Fall back to tight enclosing geometry while cell-webviews.txt reports an active bridge. */
        if (title_len == 0) return tight;
        for (const char *line = webviews_text; *line; ) {
            const char *end = strchr(line, '\n');
            if (!end) end = line + strlen(line);
            size_t len = (size_t)(end - line);
            if (len > 0 && title_len == len && strncmp(line, host_title, len) == 0) return 1;
            if (len == 0 && tight) return 1;
            line = *end ? end + 1 : end;
        }
        return 0;
    }
    return is_horizon_xbox_browser() && tight;
}

static void (*original_set_window_level)(id, SEL, long);
static void (*original_order_out)(id, SEL, id);
static void (*original_order_window)(id, SEL, long, long);
static struct { long number; long level; } bridged_levels[16];
static int bridged_level_count;
static pid_t last_bridged_host_pid;

static void return_webview_focus_to_host(id app) {
    pid_t target_pid = last_bridged_host_pid;
    last_bridged_host_pid = 0;
    if (target_pid <= 0) return;
    Class ws_class = objc_getClass("NSWorkspace");
    id ws = ws_class ? sendObject((id)ws_class, "sharedWorkspace") : nil;
    id front_app = ws ? sendObject(ws, "frontmostApplication") : nil;
    pid_t front_pid = front_app ? ((pid_t (*)(id, SEL))objc_msgSend)(front_app, sel("processIdentifier")) : 0;
    if (front_pid == getpid() || sendBool(app, "isActive"))
        request_webview_focus(app, target_pid);
}

static long bridged_level_floor(long number) {
    for (int i = 0; i < bridged_level_count; i++)
        if (bridged_levels[i].number == number) return bridged_levels[i].level;
    return 0;
}

static void set_bridged_level_floor(long number, long level) {
    for (int i = 0; i < bridged_level_count; i++) {
        if (bridged_levels[i].number == number) {
            if (level > 0) bridged_levels[i].level = level;
            else bridged_levels[i] = bridged_levels[--bridged_level_count];
            return;
        }
    }
    if (level > 0 && bridged_level_count < 16) {
        bridged_levels[bridged_level_count].number = number;
        bridged_levels[bridged_level_count].level = level;
        bridged_level_count++;
    }
}

/* Yield cooperative activation BEFORE AppKit orders out the browser's last visible window,
 * while msedgewebview2 is still the active application on macOS 14+. */
static void yield_before_hiding_webview(id hiding_window) {
    if (!hiding_window || last_bridged_host_pid <= 0) return;
    Class application = objc_getClass("NSApplication");
    id app = application ? sendObject((id)application, "sharedApplication") : nil;
    if (!app) return;
    Class wine = objc_getClass("WineWindow");
    id windows = sendObject(app, "windows");
    unsigned long count = windows ? ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
    for (unsigned long i = 0; i < count; i++) {
        id w = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
        if (w == hiding_window) continue;
        if (wine && !((BOOL (*)(id, SEL, Class))objc_msgSend)(w, sel("isKindOfClass:"), wine)) continue;
        if (!sendBool(w, "isVisible")) continue;
        CGRect f = sendRect(w, "frame");
        if (f.size.width >= 20 && f.size.height >= 20) return;
    }
    set_bridged_level_floor(((long (*)(id, SEL))objc_msgSend)(hiding_window, sel("windowNumber")), 0);
    publish_webview_browser_state(0, 0, 0);
    return_webview_focus_to_host(app);
}

static void cell_set_window_level(id window, SEL selector, long level) {
    if (window && bridged_level_count > 0) {
        long number = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        long floor = bridged_level_floor(number);
        if (floor > 0 && level < floor) level = floor;
    }
    original_set_window_level(window, selector, level);
}

static void cell_order_out(id window, SEL selector, id sender) {
    yield_before_hiding_webview(window);
    original_order_out(window, selector, sender);
}

static void cell_order_window(id window, SEL selector, long place, long other_win) {
    if (place == 0 /* NSWindowOut */) yield_before_hiding_webview(window);
    original_order_window(window, selector, place, other_win);
}

static void install_webview_level_hook(void) {
    if (original_set_window_level) return;
    Class wine = objc_getClass("WineWindow");
    if (!wine) return;
    Method level_m = class_getInstanceMethod(wine, sel("setLevel:"));
    if (level_m) {
        original_set_window_level = (void (*)(id, SEL, long))method_getImplementation(level_m);
        method_setImplementation(level_m, (IMP)cell_set_window_level);
    }
    Method out_m = class_getInstanceMethod(wine, sel("orderOut:"));
    if (out_m) {
        original_order_out = (void (*)(id, SEL, id))method_getImplementation(out_m);
        method_setImplementation(out_m, (IMP)cell_order_out);
    }
    Method order_m = class_getInstanceMethod(wine, sel("orderWindow:relativeTo:"));
    if (order_m) {
        original_order_window = (void (*)(id, SEL, long, long))method_getImplementation(order_m);
        method_setImplementation(order_m, (IMP)cell_order_window);
    }
}

static void set_window_level_direct(id window, long level) {
    if (original_set_window_level) original_set_window_level(window, sel("setLevel:"), level);
    else ((void (*)(id, SEL, long))objc_msgSend)(window, sel("setLevel:"), level);
}

static void sync_webview_windows(id app) {
    install_webview_level_hook();
    int activated_now = consume_webview_focus_grant(app);
    read_webviews();
    read_webview_hosts();
    Class wine = objc_getClass("WineWindow");
    id windows = sendObject(app, "windows");
    unsigned long count = windows ? ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
    if (!count) {
        publish_webview_browser_state(0, 0, 0);
        return_webview_focus_to_host(app);
        return;
    }

    int any_visible = 0;
    for (unsigned long i = 0; i < count; i++) {
        id window = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
        if (wine && !((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)) continue;
        if (sendBool(window, "isVisible")) { any_visible = 1; break; }
    }
    if (!any_visible) {
        bridged_level_count = 0;
        publish_webview_browser_state(0, 0, 0);
        return_webview_focus_to_host(app);
        return;
    }

    pid_t my_pid = getpid();
    pid_t front_pid = 0;
    Class ws_class = objc_getClass("NSWorkspace");
    id ws = ws_class ? sendObject((id)ws_class, "sharedWorkspace") : nil;
    id front_app = ws ? sendObject(ws, "frontmostApplication") : nil;
    if (front_app) front_pid = ((pid_t (*)(id, SEL))objc_msgSend)(front_app, sel("processIdentifier"));

    double primary_height = CGDisplayBounds(CGMainDisplayID()).size.height;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
                                                 kCGNullWindowID);
    CFIndex list_count = list ? CFArrayGetCount(list) : 0;

    const unsigned long join_all_spaces = 1UL << 0, move_to_active_space = 1UL << 1;
    const unsigned long fullscreen_primary = 1UL << 7, fullscreen_auxiliary = 1UL << 8;
    pid_t focus_host_pid = 0;
    long focus_host_win = 0;

    for (unsigned long i = 0; i < count; i++) {
        id window = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
        if (wine && !((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)) continue;
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        if (!sendBool(window, "isVisible")) {
            set_bridged_level_floor(win_num, 0);
            continue;
        }
        CGRect frame = sendRect(window, "frame");
        if (frame.size.width < 20 || frame.size.height < 20) {
            set_bridged_level_floor(win_num, 0);
            continue;
        }
        CGRect w_rect = CGRectMake(frame.origin.x, primary_height - (frame.origin.y + frame.size.height),
                                   frame.size.width, frame.size.height);

        CFIndex my_index = -1;
        pid_t host_pid = 0;
        long host_win_num = 0;
        long max_layer = 0;
        CGRect matched_host_rect = {{0, 0}, {0, 0}};
        CFIndex min_host_index = list_count;

        for (CFIndex k = 0; k < list_count; k++) {
            CFDictionaryRef info = (CFDictionaryRef)CFArrayGetValueAtIndex(list, k);
            if (!info) continue;
            CFNumberRef num_ref = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowNumber);
            long cg_num = 0;
            if (num_ref && CFNumberGetValue(num_ref, kCFNumberLongType, &cg_num) && cg_num == win_num) {
                my_index = k;
                continue;
            }
            CFNumberRef pid_ref = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowOwnerPID);
            int32_t owner_pid = 0;
            if (!pid_ref || !CFNumberGetValue(pid_ref, kCFNumberSInt32Type, &owner_pid) || owner_pid == my_pid) continue;
            CFNumberRef alpha_ref = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowAlpha);
            double alpha = 1.0;
            if (alpha_ref && CFNumberGetValue(alpha_ref, kCFNumberDoubleType, &alpha) && alpha <= 0.01) continue;
            CFDictionaryRef bounds_dict = (CFDictionaryRef)CFDictionaryGetValue(info, kCGWindowBounds);
            CGRect h_rect;
            if (!bounds_dict || !CGRectMakeWithDictionaryRepresentation(bounds_dict, &h_rect)) continue;
            if (h_rect.size.width < 20 || h_rect.size.height < 20) continue;
            char title_buf[512];
            title_buf[0] = 0;
            CFStringRef name_ref = (CFStringRef)CFDictionaryGetValue(info, kCGWindowName);
            if (name_ref) CFStringGetCString(name_ref, title_buf, sizeof(title_buf), kCFStringEncodingUTF8);
            if (!matches_bridged_host(owner_pid, cg_num, title_buf, h_rect, w_rect)) continue;
            CFNumberRef layer_ref = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowLayer);
            long layer = 0;
            if (layer_ref) CFNumberGetValue(layer_ref, kCFNumberLongType, &layer);
            if (!host_pid || layer > max_layer) {
                host_pid = owner_pid;
                host_win_num = cg_num;
                max_layer = layer;
                matched_host_rect = h_rect;
            }
            if (k < min_host_index) min_host_index = k;
        }

        if (host_pid) {
            last_bridged_host_pid = host_pid;
            for (CFIndex k = 0; k < list_count; k++) {
                CFDictionaryRef info = (CFDictionaryRef)CFArrayGetValueAtIndex(list, k);
                if (!info) continue;
                CFNumberRef pid_ref = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowOwnerPID);
                int32_t owner_pid = 0;
                if (!pid_ref || !CFNumberGetValue(pid_ref, kCFNumberSInt32Type, &owner_pid) || owner_pid != host_pid) continue;
                CFDictionaryRef bounds_dict = (CFDictionaryRef)CFDictionaryGetValue(info, kCGWindowBounds);
                CGRect r;
                if (!bounds_dict || !CGRectMakeWithDictionaryRepresentation(bounds_dict, &r) || !CGRectIntersectsRect(r, w_rect)) continue;
                CFNumberRef layer_ref = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowLayer);
                long layer = 0;
                if (layer_ref) CFNumberGetValue(layer_ref, kCFNumberLongType, &layer);
                if (layer > max_layer) max_layer = layer;
                if (k < min_host_index) min_host_index = k;
            }
        }

        int fills_host = host_pid && matched_host_rect.size.width > 0 && matched_host_rect.size.height > 0
            && w_rect.size.width >= matched_host_rect.size.width * 0.8
            && w_rect.size.height >= matched_host_rect.size.height * 0.8;
        if (fills_host && !focus_host_win) {
            focus_host_pid = host_pid;
            focus_host_win = host_win_num;
        }

        long current_level = ((long (*)(id, SEL))objc_msgSend)(window, sel("level"));
        if (host_pid && (front_pid == my_pid || front_pid == host_pid)) {
            unsigned long behavior = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("collectionBehavior"));
            unsigned long wanted_behavior = (behavior & ~(fullscreen_primary | move_to_active_space))
                | fullscreen_auxiliary | join_all_spaces;
            if (wanted_behavior != behavior)
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(window, sel("setCollectionBehavior:"), wanted_behavior);
            long wanted_level = max_layer + 1;
            set_bridged_level_floor(win_num, wanted_level);
            if (current_level != wanted_level) set_window_level_direct(window, wanted_level);
            if ((front_pid == my_pid || activated_now) && fills_host && !sendBool(window, "isKeyWindow") && sendBool(window, "canBecomeKeyWindow"))
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("makeKeyAndOrderFront:"), nil);
            else if (my_index < 0 || my_index > min_host_index)
                ((void (*)(id, SEL))objc_msgSend)(window, sel("orderFrontRegardless"));
        } else if (host_pid) {
            // In the background: match the host's lowered level so neither floats over other Mac apps,
            // while keeping the browser view ordered directly above its host frame so it never appears blank.
            long wanted_level = max_layer > 0 ? max_layer + 1 : 0;
            set_bridged_level_floor(win_num, wanted_level);
            if (current_level != wanted_level) set_window_level_direct(window, wanted_level);
            if (host_win_num && (my_index < 0 || my_index > min_host_index)) {
                if (original_order_window) original_order_window(window, sel("orderWindow:relativeTo:"), 1, host_win_num);
                else ((void (*)(id, SEL, long, long))objc_msgSend)(window, sel("orderWindow:relativeTo:"), 1 /* NSWindowAbove */, host_win_num);
            }
        } else {
            set_bridged_level_floor(win_num, 0);
            if (current_level != 0) set_window_level_direct(window, 0);
        }
    }

    publish_webview_browser_state(1, focus_host_pid, focus_host_win);
    if (list) CFRelease(list);
}

static void webview_app_changed(CFNotificationCenterRef center, void *observer, CFNotificationName notification,
                                const void *object, CFDictionaryRef info) {
    @autoreleasepool {
        Class application = objc_getClass("NSApplication");
        id app = application ? sendObject((id)application, "sharedApplication") : nil;
        if (!app) return;
        @try {
            if (is_webview_browser()) sync_webview_windows(app);
            else sync_webview_host_windows(app);
        } @catch (id ignored) { }
    }
}

static CFStringRef app_display_name;
static id (*original_bundle_info_key)(id, SEL, id);
static BOOL menu_name_synced;

typedef CFTypeRef (*GetASN)(void);
typedef OSStatus (*SetInformationItem)(int, CFTypeRef, CFStringRef, CFTypeRef, CFDictionaryRef *);

static void apply_ls_display_name(CFStringRef name) {
    if (!name) return;
    CFBundleRef services = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.LaunchServices"));
    if (!services) return;
    GetASN current = (GetASN)CFBundleGetFunctionPointerForName(services, CFSTR("_LSGetCurrentApplicationASN"));
    SetInformationItem set = (SetInformationItem)CFBundleGetFunctionPointerForName(services, CFSTR("_LSSetApplicationInformationItem"));
    CFStringRef *key = (CFStringRef *)CFBundleGetDataPointerForName(services, CFSTR("_kLSDisplayNameKey"));
    if (!current || !set || !key || !*key) return;
    CFTypeRef asn = current();
    if (asn) set(-2, asn, *key, name, NULL);   /* -2: the current session */
}

static id cell_bundle_info_key(id self, SEL selector, id key) {
    if (app_display_name && key && CFGetTypeID((CFTypeRef)key) == CFStringGetTypeID()) {
        Class bundleClass = objc_getClass("NSBundle");
        id mainBundle = bundleClass ? sendObject((id)bundleClass, "mainBundle") : nil;
        if (self == mainBundle
            && (CFEqual((CFTypeRef)key, CFSTR("CFBundleName"))
                || CFEqual((CFTypeRef)key, CFSTR("CFBundleDisplayName")))) {
            return (id)app_display_name;
        }
    }
    return original_bundle_info_key(self, selector, key);
}

static void install_bundle_name_hook(void) {
    if (!app_display_name || original_bundle_info_key) return;
    Class bundleClass = objc_getClass("NSBundle");
    Method method = bundleClass ? class_getInstanceMethod(bundleClass, sel("objectForInfoDictionaryKey:")) : NULL;
    if (!method) return;
    IMP imp = method_getImplementation(method);
    if (imp != (IMP)cell_bundle_info_key) {
        original_bundle_info_key = (id (*)(id, SEL, id))imp;
        method_setImplementation(method, (IMP)cell_bundle_info_key);
    }
}

static void sync_application_menu(id app) {
    if (menu_name_synced || !app_display_name) return;
    long policy = responds(app, "activationPolicy")
        ? ((long (*)(id, SEL))objc_msgSend)(app, sel("activationPolicy")) : 0;
    if (policy != 0) return; /* Wait until Wine transitions to NSApplicationActivationPolicyRegular. */
    id mainMenu = sendObject(app, "mainMenu");
    if (!mainMenu || ((long (*)(id, SEL))objc_msgSend)(mainMenu, sel("numberOfItems")) <= 0) return;
    apply_ls_display_name(app_display_name);
    id appItem = ((id (*)(id, SEL, long))objc_msgSend)(mainMenu, sel("itemAtIndex:"), 0);
    id submenu = sendObject(appItem, "submenu");
    if (appItem) ((void (*)(id, SEL, id))objc_msgSend)(appItem, sel("setTitle:"), (id)app_display_name);
    if (submenu) {
        ((void (*)(id, SEL, id))objc_msgSend)(submenu, sel("setTitle:"), (id)app_display_name);
        id items = sendObject(submenu, "itemArray");
        long count = items ? ((long (*)(id, SEL))objc_msgSend)(items, sel("count")) : 0;
        for (long i = 0; i < count; i++) {
            id item = ((id (*)(id, SEL, long))objc_msgSend)(items, sel("objectAtIndex:"), i);
            id title = sendObject(item, "title");
            if (title && responds(title, "stringByReplacingOccurrencesOfString:withString:")) {
                id updated = ((id (*)(id, SEL, id, id))objc_msgSend)(
                    title, sel("stringByReplacingOccurrencesOfString:withString:"),
                    (id)CFSTR("CrossOver-Hosted Application"), (id)app_display_name);
                if (updated && !CFEqual((CFTypeRef)updated, (CFTypeRef)title)) {
                    ((void (*)(id, SEL, id))objc_msgSend)(item, sel("setTitle:"), updated);
                }
            }
        }
    }
    menu_name_synced = YES;
}

static BOOL steam_brought_to_front;
static CFAbsoluteTime steam_launch_started_at;

static BOOL is_steam_ui_process(void) {
    return !strcmp(program, "steam.exe")
        || !strcmp(program, "steamwebhelper.exe")
        || !strcmp(program, "steamwebhelper_real.exe");
}

static BOOL is_epic_ui_process(void) {
    return !strcmp(program, "epicgameslauncher.exe")
        || !strcmp(program, "epicwebhelper.exe");
}

static BOOL is_launcher_ui_process(void) {
    return is_steam_ui_process() || is_epic_ui_process();
}

enum { cell_activation_policy_regular = 0, cell_activation_policy_accessory = 1 };
static BOOL (*original_set_activation_policy)(id, SEL, long);

static BOOL cell_set_steam_activation_policy(id app, SEL selector, long policy) {
    return original_set_activation_policy(app, selector, policy == cell_activation_policy_regular
                                          ? cell_activation_policy_accessory : policy);
}

static void keep_steam_client_accessory(void) {
    if (strcmp(program, "steam.exe") != 0) return;
    Class application = objc_getClass("NSApplication");
    SEL setter = sel("setActivationPolicy:");
    Method method = application ? class_getInstanceMethod(application, setter) : NULL;
    if (!method) return;
    original_set_activation_policy = (BOOL (*)(id, SEL, long))method_getImplementation(method);
    method_setImplementation(method, (IMP)cell_set_steam_activation_policy);

    id app = sendObject((id)application, "sharedApplication");
    if (app && ((long (*)(id, SEL))objc_msgSend)(app, sel("activationPolicy")) == cell_activation_policy_regular) {
        ((BOOL (*)(id, SEL, long))objc_msgSend)(app, setter, cell_activation_policy_accessory);
    }
}

static void (*original_set_texture_width)(id, SEL, unsigned long);
static void (*original_set_texture_height)(id, SEL, unsigned long);
static BOOL (*original_validate_texture_descriptor)(id, SEL, id);

static void cell_set_metal_texture_width(id descriptor, SEL selector, unsigned long width) {
    original_set_texture_width(descriptor, selector, width ? width : 1);
}

static void cell_set_metal_texture_height(id descriptor, SEL selector, unsigned long height) {
    original_set_texture_height(descriptor, selector, height ? height : 1);
}

static BOOL cell_validate_texture_descriptor(id descriptor, SEL selector, id device) {
    unsigned long w = ((unsigned long (*)(id, SEL))objc_msgSend)(descriptor, sel("width"));
    unsigned long h = ((unsigned long (*)(id, SEL))objc_msgSend)(descriptor, sel("height"));
    if (w == 0) ((void (*)(id, SEL, unsigned long))objc_msgSend)(descriptor, sel("setWidth:"), 1UL);
    if (h == 0) ((void (*)(id, SEL, unsigned long))objc_msgSend)(descriptor, sel("setHeight:"), 1UL);
    return original_validate_texture_descriptor(descriptor, selector, device);
}

static void install_metal_texture_zero_size_guard(void) {
    static BOOL installed;
    if (installed) return;
    Class base = objc_getClass("MTLTextureDescriptor");
    if (!base) {
        if (!dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL)) return;
        base = objc_getClass("MTLTextureDescriptor");
        if (!base) return;
    }
    // MTLTextureDescriptor is a class cluster; hook the concrete runtime class (MTLTextureDescriptorInternal).
    Class concrete = objc_getClass("MTLTextureDescriptorInternal");
    if (!concrete) {
        id probe = sendObject((id)base, "new");
        if (probe) {
            concrete = object_getClass(probe);
            ((void (*)(id, SEL))objc_msgSend)(probe, sel("release"));
        }
    }
    Class target = concrete ? concrete : base;
    Method width = class_getInstanceMethod(target, sel("setWidth:"));
    Method height = class_getInstanceMethod(target, sel("setHeight:"));
    Method validate = class_getInstanceMethod(target, sel("validateWithDevice:"));
    if (width) {
        original_set_texture_width = (void (*)(id, SEL, unsigned long))method_getImplementation(width);
        method_setImplementation(width, (IMP)cell_set_metal_texture_width);
    }
    if (height) {
        original_set_texture_height = (void (*)(id, SEL, unsigned long))method_getImplementation(height);
        method_setImplementation(height, (IMP)cell_set_metal_texture_height);
    }
    if (validate) {
        original_validate_texture_descriptor = (BOOL (*)(id, SEL, id))method_getImplementation(validate);
        method_setImplementation(validate, (IMP)cell_validate_texture_descriptor);
    }
    installed = YES;
}

static BOOL steam_bring_to_front_enabled(void) {
    if (!is_steam_ui_process()) return NO;
    const char *env = getenv("CELL_STEAM_BRING_TO_FRONT");
    return env && !strcmp(env, "1");
}

static void try_bring_steam_to_front(id app, id window) {
    if (!steam_bring_to_front_enabled() || steam_brought_to_front || !app || !window) return;
    if (!steam_launch_started_at) steam_launch_started_at = CFAbsoluteTimeGetCurrent();
    Class wine = objc_getClass("WineWindow");
    if (wine && !((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), wine)) return;
    if (!sendBool(window, "isVisible") || sendBool(window, "isMiniaturized")) return;
    if (sendObject(window, "parentWindow") || sendBool(window, "isSheet")) return;
    if (responds(window, "isFloatingPanel") && sendBool(window, "isFloatingPanel")) return;
    CGRect frame = sendRect(window, "frame");
    if (frame.size.width < 320.0 || frame.size.height < 200.0) return;

    steam_brought_to_front = YES;
    if (responds(app, "activateIgnoringOtherApps:")) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(app, sel("activateIgnoringOtherApps:"), YES);
    }
    Class run_cls = objc_getClass("NSRunningApplication");
    id current = run_cls ? sendObject((id)run_cls, "currentApplication") : nil;
    if (current && responds(current, "activateWithOptions:")) {
        ((BOOL (*)(id, SEL, unsigned long))objc_msgSend)(current, sel("activateWithOptions:"), 3UL);
    }
    if (sendBool(window, "canBecomeKeyWindow")) {
        ((void (*)(id, SEL, id))objc_msgSend)(window, sel("makeKeyAndOrderFront:"), nil);
    } else {
        ((void (*)(id, SEL))objc_msgSend)(window, sel("orderFrontRegardless"));
    }
    if (sendBool(window, "canBecomeMainWindow")) {
        ((void (*)(id, SEL))objc_msgSend)(window, sel("makeMainWindow"));
    }
}

static BOOL native_window_drag_enabled(void) {
    if (!is_steam_ui_process()) return NO;
    const char *env = getenv("CELL_NATIVE_WINDOW_DRAG");
    if (env && *env) return strcmp(env, "0") != 0;
    return YES;
}

static BOOL launcher_gestures_enabled(void) {
    return is_launcher_ui_process();
}

static BOOL window_menu_synced;

static id make_native_menu_item(CFStringRef title, const char *action_name, CFStringRef key, unsigned long mods) {
    Class item_cls = objc_getClass("NSMenuItem");
    if (!item_cls) return nil;
    SEL action = action_name ? sel(action_name) : NULL;
    id item = sendObject((id)item_cls, "alloc");
    item = ((id (*)(id, SEL, id, SEL, id))objc_msgSend)(
        item, sel("initWithTitle:action:keyEquivalent:"),
        (id)(title ? title : CFSTR("")), action, (id)(key ? key : CFSTR("")));
    if (item && mods) {
        ((void (*)(id, SEL, unsigned long))objc_msgSend)(item, sel("setKeyEquivalentModifierMask:"), mods);
    }
    return item;
}

static void ensure_native_window_menu(id app) {
    if (window_menu_synced || !native_window_drag_enabled()) return;
    long policy = responds(app, "activationPolicy")
        ? ((long (*)(id, SEL))objc_msgSend)(app, sel("activationPolicy")) : 0;
    if (policy != 0) return;
    id mainMenu = sendObject(app, "mainMenu");
    if (!mainMenu || ((long (*)(id, SEL))objc_msgSend)(mainMenu, sel("numberOfItems")) <= 0) return;

    if (!sendObject(app, "windowsMenu")) {
        Class menu_cls = objc_getClass("NSMenu");
        Class item_cls = objc_getClass("NSMenuItem");
        if (!menu_cls || !item_cls) return;

        id winMenu = ((id (*)(id, SEL, id))objc_msgSend)(
            sendObject((id)menu_cls, "alloc"), sel("initWithTitle:"), (id)CFSTR("Window"));
        id minimizeItem = make_native_menu_item(CFSTR("Minimize"), "performMiniaturize:", CFSTR("m"), 0UL);
        id zoomItem = make_native_menu_item(CFSTR("Zoom"), "performZoom:", CFSTR(""), 0UL);
        id sepItem = sendObject((id)item_cls, "separatorItem");
        id fsItem = make_native_menu_item(CFSTR("Enter Full Screen"), "toggleFullScreen:", CFSTR("f"),
                                          (1UL << 18) | (1UL << 20));
        id topItem = make_native_menu_item(CFSTR("Window"), NULL, CFSTR(""), 0UL);

        if (winMenu) {
            if (minimizeItem) {
                ((void (*)(id, SEL, id))objc_msgSend)(winMenu, sel("addItem:"), minimizeItem);
                ((void (*)(id, SEL))objc_msgSend)(minimizeItem, sel("release"));
            }
            if (zoomItem) {
                ((void (*)(id, SEL, id))objc_msgSend)(winMenu, sel("addItem:"), zoomItem);
                ((void (*)(id, SEL))objc_msgSend)(zoomItem, sel("release"));
            }
            if (sepItem) {
                ((void (*)(id, SEL, id))objc_msgSend)(winMenu, sel("addItem:"), sepItem);
            }
            if (fsItem) {
                ((void (*)(id, SEL, id))objc_msgSend)(winMenu, sel("addItem:"), fsItem);
                ((void (*)(id, SEL))objc_msgSend)(fsItem, sel("release"));
            }
            if (topItem) {
                ((void (*)(id, SEL, id))objc_msgSend)(topItem, sel("setSubmenu:"), winMenu);
                ((void (*)(id, SEL, id))objc_msgSend)(mainMenu, sel("addItem:"), topItem);
                ((void (*)(id, SEL))objc_msgSend)(topItem, sel("release"));
            }
            ((void (*)(id, SEL, id))objc_msgSend)(app, sel("setWindowsMenu:"), winMenu);
            ((void (*)(id, SEL))objc_msgSend)(winMenu, sel("release"));
        }
    }
    window_menu_synced = YES;
}

static void watch_windows(CFRunLoopTimerRef timer, void *info) {
    @autoreleasepool {
        Class application = objc_getClass("NSApplication");
        id app = application ? sendObject((id)application, "sharedApplication") : nil;
        if (!app) return;
        @try {
            if (is_webview_browser()) {
                sync_webview_windows(app);
                return;
            }
            sync_application_menu(app);
            if (is_launcher_ui_process()) {
                ensure_native_window_menu(app);
                if (steam_bring_to_front_enabled() && !steam_brought_to_front) {
                    if (!steam_launch_started_at) steam_launch_started_at = CFAbsoluteTimeGetCurrent();
                    id windows = sendObject(app, "windows");
                    unsigned long wcount = windows ? ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel("count")) : 0;
                    for (unsigned long i = 0; i < wcount && !steam_brought_to_front; i++) {
                        id w = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
                        try_bring_steam_to_front(app, w);
                    }
                }
                BOOL front_done = !steam_bring_to_front_enabled() || steam_brought_to_front
                    || (steam_launch_started_at > 0 && (CFAbsoluteTimeGetCurrent() - steam_launch_started_at) > 30.0);
                if (timer && (!app_display_name || menu_name_synced)
                    && (!native_window_drag_enabled() || window_menu_synced)
                    && front_done) {
                    CFRunLoopTimerInvalidate(timer);
                }
                return;
            }
            sync_webview_host_windows(app);
            BOOL mc = NO;
            if (focus_recovery_enabled()) {
                if (sendBool(app, "isActive")) {
                    mc = is_mission_control_active();
                    if (!mc) {
                        Class c_cls = objc_getClass("WineApplicationController");
                        id ctrl = c_cls ? sendObject((id)c_cls, "sharedController") : nil;
                        BOOL cur_clip = ctrl && responds(ctrl, "clippingCursor") && sendBool(ctrl, "clippingCursor");
                        if (cur_clip) {
                            last_active_clipping = YES;
                            last_active_clipping_at = CFAbsoluteTimeGetCurrent();
                        } else if (last_active_clipping && (CFAbsoluteTimeGetCurrent() - last_active_clipping_at) > 0.5) {
                            last_active_clipping = NO;
                        }
                    }
                    if (mc && !mission_control_released) {
                        release_capture_for_switch();
                        mission_control_released = YES;
                    } else if (!mc && mission_control_released) {
                        mission_control_released = NO;
                        focus_pending = YES;
                        focus_changed_at = CFAbsoluteTimeGetCurrent();
                    }
                } else {
                    mission_control_released = NO;
                }
                recover_focus(app);
            } else if (sendBool(app, "isActive")) {
                mc = is_mission_control_active();
            }
            sync_hidden_cursor(app, mc);
            if (getenv("CELL_NO_FULLSCREEN_HELP")) return;
            apply_overlays(app);
            unshift_fullscreen_windows(app);
            id key = sendBool(app, "isActive") ? sendObject(app, "keyWindow") : nil;
            if (strcasecmp(program, "transportfever2.exe")) start_game_fullscreen(key);
            unsigned long style = key ? ((unsigned long (*)(id, SEL))objc_msgSend)(key, sel("styleMask")) : 0;
            int key_overlay = key && window_overlay_state(key) >= 0;
            int fullscreen = !key_overlay && key && sendBool(key, "isVisible") && ((style & (1UL << 14))
                || covers(sendRect(key, "frame"), sendRect(sendObject(key, "screen"), "frame")));
            unsigned long options = ((unsigned long (*)(id, SEL))objc_msgSend)(app, sel("presentationOptions"));
            if (fullscreen) {
                unsigned long wanted = (options & ~(HIDE_DOCK | HIDE_MENU_BAR)) | AUTOHIDE_DOCK | AUTOHIDE_MENU_BAR;
                if (wanted != options) { set_options(app, wanted); changed_options = 1; }
                id responder = sendObject(key, "firstResponder");
                limit_input(responds(responder, "inputContext") ? sendObject(responder, "inputContext") : nil);
            } else {
                if (changed_options) {
                    set_options(app, options & ~(HIDE_DOCK | HIDE_MENU_BAR | AUTOHIDE_DOCK | AUTOHIDE_MENU_BAR));
                    changed_options = 0;
                }
                limit_input(nil);
            }
        } @catch (id ignored) { }
    }
}

static void start_watching(void) {
    if (getenv("CELL_NO_FULLSCREEN_HELP") && !focus_recovery_enabled() && !is_webview_browser() && !app_display_name) return;
    double delay = is_webview_browser() ? 0.15 : 1.0;
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + delay, 0.15, 0, 0, watch_windows, NULL);
    if (timer) CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
}

static void rename_application(CFNotificationCenterRef center, void *observer, CFNotificationName notification,
                               const void *object, CFDictionaryRef info) {
    CFNotificationCenterRemoveEveryObserver(center, observer);
    keep_steam_client_accessory();
    if (!app_display_name) app_display_name = display_name();
    install_bundle_name_hook();
    apply_ls_display_name(app_display_name);
    start_watching();
}

/* ---- Per-program settings (Cell's ProgramSettings) ----
 * Runs before Wine itself starts so settings apply from Cell, Steam's window, or a launcher.
 * A program Cell started itself with everything chosen (CELL_PLANNED_PROGRAM) is left as it is. */
static void apply_program_settings(void) {
    const char *table = getenv("CELL_PROGRAM_SETTINGS");
    const char *planned = getenv("CELL_PLANNED_PROGRAM");
    if (planned && strcasecmp(planned, program) == 0) {
        const char *override = getenv("CELL_MOLTENVK_OVERRIDE");
        if (override) strlcpy(moltenvk_override, override, sizeof(moltenvk_override));
        return;
    }
    if (!table) return;
    FILE *file = fopen(table, "r");
    if (!file) return;
    static char line[16384];
    while (fgets(line, sizeof(line), file)) {
        line[strcspn(line, "\r\n")] = 0;
        char *field = strtok(line, "\t");
        if (!field || strcasecmp(field, program) != 0) continue;
        while ((field = strtok(NULL, "\t"))) {
            char *equals = strchr(field, '=');
            if (!equals || equals == field) continue;
            *equals = 0;
            if (!strcmp(field, "CELL_WINE_NTDLL")) strlcpy(wine_ntdll, equals + 1, sizeof(wine_ntdll));
            else if (!strcmp(field, "CELL_D3DMETAL_SHARED")) strlcpy(d3dmetal_shared, equals + 1, sizeof(d3dmetal_shared));
            else if (!strcmp(field, "CELL_MOLTENVK_OVERRIDE")) strlcpy(moltenvk_override, equals + 1, sizeof(moltenvk_override));
            else if (!strcmp(field, "WINEDLLPATH_PREPEND") && !equals[1]) unsetenv(field);
            else setenv(field, equals + 1, 1);
        }
        break;
    }
    fclose(file);
}

/* ---- The Mac's GPU as Windows games know GPUs (Vulkan) ----
 * Windows games know AMD, NVIDIA and Intel graphics cards; an Apple GPU is "unknown" to them: Sky: Children of the
 * Light rates every GPU it doesn't know 0 and stops ("Sky does not support this Apple GPU device"). Apple's own
 * D3DMetal already shows the Mac's GPU to DirectX games as an AMD card ("AMD Compatibility Mode", 1002:66AF); Vulkan
 * games now see the same card: Wine looks up MoltenVK's functions through dlsym in win32u.so, and the device
 * properties functions it gets report AMD's vendor and device ID and an AMD driver version. The name stays the real
 * one. CELL_VULKAN_GPU=vendor:device:driver (hex) chooses other values, CELL_VULKAN_GPU=apple keeps Apple's (DXVK,
 * which has its own vendor handling, gets that). */
static uint32_t gpu_vendor = 0x1002, gpu_device = 0x66AF, gpu_driver = (2u << 22) | 302u;    /* driver 2.0.302 */
static uint64_t vulkan_vram_budget_mb = 0;

typedef void *(*proc_address_function)(void *, const char *);
typedef void (*properties_function)(void *, void *);
static proc_address_function real_instance_proc_address;
static properties_function real_properties, real_properties2, real_properties2_khr;
static properties_function real_mem_props, real_mem_props2, real_mem_props2_khr;

typedef struct { uint32_t propertyFlags, heapIndex; } cell_vk_mem_type;
typedef struct { uint64_t size; uint32_t flags, _pad; } cell_vk_mem_heap;
typedef struct {
    uint32_t memoryTypeCount;
    cell_vk_mem_type memoryTypes[32];
    uint32_t memoryHeapCount;
    cell_vk_mem_heap memoryHeaps[16];
} cell_vk_mem_props;
_Static_assert(sizeof(cell_vk_mem_props) == 520 && offsetof(cell_vk_mem_props, memoryHeaps) == 264,
               "VkPhysicalDeviceMemoryProperties layout");

typedef struct {
    uint32_t sType, _pad;
    void *pNext;
    cell_vk_mem_props memoryProperties;
} cell_vk_mem_props2;
_Static_assert(offsetof(cell_vk_mem_props2, memoryProperties) == 16,
               "VkPhysicalDeviceMemoryProperties2 layout");

typedef struct {
    uint32_t sType, _pad;
    void *pNext;
    uint64_t heapBudget[16];
    uint64_t heapUsage[16];
} cell_vk_mem_budget;
_Static_assert(offsetof(cell_vk_mem_budget, heapBudget) == 16 && offsetof(cell_vk_mem_budget, heapUsage) == 144,
               "VkPhysicalDeviceMemoryBudgetPropertiesEXT layout");

static uint64_t dynamic_local_vram_cap(uint64_t base_cap, uint64_t phys_footprint, uint64_t current_usage, int32_t pressure) {
    static uint64_t total_ram = 0;
    static int queried_ram = 0;
    if (!queried_ram) {
        size_t len = sizeof(total_ram);
        sysctlbyname("hw.memsize", &total_ram, &len, NULL, 0);
        queried_ram = 1;
    }

    uint64_t effective_cap = base_cap;
    if (pressure >= 4) {
        uint64_t crit_cap = (base_cap * 65ULL) / 100ULL;
        if (crit_cap < (2048ULL << 20)) crit_cap = (2048ULL << 20);
        if (crit_cap < effective_cap) effective_cap = crit_cap;
        if (total_ram > 0 && phys_footprint > (total_ram * 80ULL) / 100ULL) {
            uint64_t relief = (current_usage * 85ULL) / 100ULL;
            if (relief < (1536ULL << 20)) relief = (1536ULL << 20);
            if (relief < effective_cap) effective_cap = relief;
        }
    } else if (pressure >= 2) {
        uint64_t warn_cap = (base_cap <= (3072ULL << 20)) ? (base_cap * 90ULL) / 100ULL : (base_cap * 85ULL) / 100ULL;
        if (warn_cap < (2560ULL << 20)) warn_cap = (2560ULL << 20);
        if (warn_cap < effective_cap) effective_cap = warn_cap;
    }
    if (total_ram > 0 && phys_footprint > current_usage) {
        uint64_t allowed_total = (total_ram * 75ULL) / 100ULL;
        if (phys_footprint > allowed_total) {
            uint64_t non_gpu = phys_footprint - current_usage;
            uint64_t floor_cap = (pressure >= 4) ? (1536ULL << 20) : (2560ULL << 20);
            uint64_t headroom = allowed_total > non_gpu ? (allowed_total - non_gpu) : floor_cap;
            headroom = (headroom / (256ULL << 20)) * (256ULL << 20);
            if (headroom < floor_cap) headroom = floor_cap;
            if (headroom < effective_cap) effective_cap = headroom;
        }
    }
    return effective_cap;
}

static uint64_t current_phys_footprint_and_pressure(int32_t *pressure_out) {
    static pthread_mutex_t vmem_sample_lock = PTHREAD_MUTEX_INITIALIZER;
    static uint64_t cached_ns = 0;
    static uint64_t cached_footprint = 0;
    static int32_t cached_pressure = 1;

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    pthread_mutex_lock(&vmem_sample_lock);
    if (cached_ns != 0 && now_ns - cached_ns < 500000000ULL) {
        uint64_t footprint = cached_footprint;
        int32_t pressure = cached_pressure;
        pthread_mutex_unlock(&vmem_sample_lock);
        if (pressure_out) *pressure_out = pressure;
        return footprint;
    }
    pthread_mutex_unlock(&vmem_sample_lock);

    uint64_t phys_footprint = 0;
    struct rusage_info_v4 rusage;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&rusage) == 0) {
        phys_footprint = rusage.ri_phys_footprint;
    }
    int32_t pressure = 1;
    size_t plen = sizeof(pressure);
    sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &plen, NULL, 0);

    pthread_mutex_lock(&vmem_sample_lock);
    cached_ns = now_ns;
    cached_footprint = phys_footprint;
    cached_pressure = pressure;
    pthread_mutex_unlock(&vmem_sample_lock);

    if (pressure_out) *pressure_out = pressure;
    return phys_footprint;
}

static void clamp_vk_memory_properties(cell_vk_mem_props *props, void *pNext) {
    if (!props || !vulkan_vram_budget_mb) return;
    uint64_t cap = vulkan_vram_budget_mb * 1024ULL * 1024ULL;
    uint32_t count = props->memoryHeapCount;
    if (count > 16u) count = 16u;
    for (uint32_t i = 0; i < count; i++) {
        if ((props->memoryHeaps[i].flags & 1u) && props->memoryHeaps[i].size > cap) {
            props->memoryHeaps[i].size = cap;
        }
    }

    struct cell_vk_next_header { uint32_t sType, _pad; void *pNext; };
    void *node = pNext;
    for (unsigned depth = 0; node && depth < 16u; depth++) {
        struct cell_vk_next_header *hdr = (struct cell_vk_next_header *)node;
        if (hdr->sType == 1000237000u) { /* VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT */
            cell_vk_mem_budget *budget = (cell_vk_mem_budget *)node;
            int32_t pressure = 1;
            uint64_t phys_footprint = current_phys_footprint_and_pressure(&pressure);

            for (uint32_t i = 0; i < count; i++) {
                if (!(props->memoryHeaps[i].flags & 1u)) continue;
                uint64_t effective_cap = dynamic_local_vram_cap(cap, phys_footprint, budget->heapUsage[i], pressure);
                uint64_t limit = effective_cap < props->memoryHeaps[i].size ? effective_cap : props->memoryHeaps[i].size;
                if (budget->heapBudget[i] > limit) budget->heapBudget[i] = limit;
            }
        }
        node = hdr->pNext;
    }
}

static void present_gpu(void *properties) {
    uint32_t *p = properties;   /* VkPhysicalDeviceProperties: apiVersion, driverVersion, vendorID, deviceID, … */
    if (p && p[2] == 0x106B) { p[1] = gpu_driver; p[2] = gpu_vendor; p[3] = gpu_device; }
}
/* VkPhysicalDeviceProperties2: sType, pNext, then the properties. */
static void cell_properties(void *device, void *properties) { real_properties(device, properties); present_gpu(properties); }
static void cell_properties2(void *device, void *properties) {
    real_properties2(device, properties);
    if (properties) present_gpu((char *)properties + 16);
}
static void cell_properties2_khr(void *device, void *properties) {
    real_properties2_khr(device, properties);
    if (properties) present_gpu((char *)properties + 16);
}
static void cell_mem_props(void *device, void *properties) {
    real_mem_props(device, properties);
    clamp_vk_memory_properties((cell_vk_mem_props *)properties, NULL);
}
static void cell_mem_props2(void *device, void *properties) {
    real_mem_props2(device, properties);
    if (properties) {
        cell_vk_mem_props2 *p2 = (cell_vk_mem_props2 *)properties;
        clamp_vk_memory_properties(&p2->memoryProperties, p2->pNext);
    }
}
static void cell_mem_props2_khr(void *device, void *properties) {
    real_mem_props2_khr(device, properties);
    if (properties) {
        cell_vk_mem_props2 *p2 = (cell_vk_mem_props2 *)properties;
        clamp_vk_memory_properties(&p2->memoryProperties, p2->pNext);
    }
}
static void *cell_instance_proc_address(void *instance, const char *name);

static void *wrap_vulkan(const char *name, void *function) {
    if (!function || !name) return function;
    if (strcmp(name, "vkGetInstanceProcAddr") == 0) {
        if (function != (void *)cell_instance_proc_address) real_instance_proc_address = function;
        return (void *)cell_instance_proc_address;
    }
    if (gpu_vendor) {
        if (strcmp(name, "vkGetPhysicalDeviceProperties") == 0) {
            if (function != (void *)cell_properties) real_properties = function;
            return (void *)cell_properties;
        }
        if (strcmp(name, "vkGetPhysicalDeviceProperties2") == 0) {
            if (function != (void *)cell_properties2) real_properties2 = function;
            return (void *)cell_properties2;
        }
        if (strcmp(name, "vkGetPhysicalDeviceProperties2KHR") == 0) {
            if (function != (void *)cell_properties2_khr) real_properties2_khr = function;
            return (void *)cell_properties2_khr;
        }
    }
    if (vulkan_vram_budget_mb) {
        if (strcmp(name, "vkGetPhysicalDeviceMemoryProperties") == 0) {
            if (function != (void *)cell_mem_props) real_mem_props = function;
            return (void *)cell_mem_props;
        }
        if (strcmp(name, "vkGetPhysicalDeviceMemoryProperties2") == 0) {
            if (function != (void *)cell_mem_props2) real_mem_props2 = function;
            return (void *)cell_mem_props2;
        }
        if (strcmp(name, "vkGetPhysicalDeviceMemoryProperties2KHR") == 0) {
            if (function != (void *)cell_mem_props2_khr) real_mem_props2_khr = function;
            return (void *)cell_mem_props2_khr;
        }
    }
    return function;
}
static void *cell_instance_proc_address(void *instance, const char *name) {
    return wrap_vulkan(name, real_instance_proc_address(instance, name));
}
static void *cell_dlsym(void *handle, const char *name) {
    void *function = dlsym(handle, name);
    return (name && name[0] == 'v' && name[1] == 'k') ? wrap_vulkan(name, function) : function;
}

static int make_writable(void *address, size_t size) {
    if (!address || size == 0) return 0;
    vm_size_t page = vm_page_size ? vm_page_size : 4096;
    vm_address_t start = (vm_address_t)address & ~(vm_address_t)(page - 1);
    vm_address_t end = ((vm_address_t)address + size + page - 1) & ~(vm_address_t)(page - 1);
    vm_size_t span = end > start ? end - start : page;
    if (vm_protect(mach_task_self(), start, span, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS)
        return 1;
    return vm_protect(mach_task_self(), start, span, 0, VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS;
}

/* Points one library's calls of dlsym at cell_dlsym (its symbol pointers, as fishhook does). */
static void rebind_import(const struct mach_header_64 *header, intptr_t slide, const char *symbol, void *replacement) {
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const struct segment_command_64 *linkedit = NULL;
    const struct load_command *command = (const void *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const void *)((const char *)command + command->cmdsize)) {
        if (command->cmd == LC_SYMTAB) symtab = (const void *)command;
        else if (command->cmd == LC_DYSYMTAB) dysymtab = (const void *)command;
        else if (command->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64 *)command)->segname, SEG_LINKEDIT) == 0)
            linkedit = (const void *)command;
    }
    if (!symtab || !dysymtab || !linkedit) return;
    uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symbols = (const void *)(base + symtab->symoff);
    const char *strings = (const void *)(base + symtab->stroff);
    const uint32_t *indirect = (const void *)(base + dysymtab->indirectsymoff);
    command = (const void *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const void *)((const char *)command + command->cmdsize)) {
        if (command->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const void *)command;
        const struct section_64 *section = (const void *)(segment + 1);
        for (uint32_t s = 0; s < segment->nsects; s++, section++) {
            uint32_t type = section->flags & SECTION_TYPE;
            if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
            void **pointers = (void **)((uintptr_t)slide + section->addr);
            for (uint64_t k = 0; k < section->size / sizeof(void *); k++) {
                uint32_t index = indirect[section->reserved1 + k];
                if (index & (INDIRECT_SYMBOL_ABS | INDIRECT_SYMBOL_LOCAL) || index >= symtab->nsyms) continue;
                if (strcmp(strings + symbols[index].n_un.n_strx, symbol) != 0) continue;
                if (!make_writable(&pointers[k], sizeof(void *))) continue;
                pointers[k] = replacement;
            }
        }
    }
}

static void rebind_dlsym(const struct mach_header_64 *header, intptr_t slide) {
    rebind_import(header, slide, "_dlsym", (void *)cell_dlsym);
}

/* Some interleaved movies fill decodebin's automatic queues before Wine services the other stream.
 * Enable only for a demonstrated affected program. Keep explicit, bounded limits; never drop media.
 * Resolve through winegstreamer's existing dependencies, so programs without GStreamer acquire none. */
static void *(*real_gst_make)(const char *, const char *);
static void (*real_gobject_set)(void *, const char *, ...);
static unsigned media_queue_mb;
static void *cell_gst_make(const char *factory, const char *name) {
    void *element = real_gst_make(factory, name);
    if (element && factory && strcmp(factory, "decodebin") == 0)
        real_gobject_set(element, "max-size-buffers", 512u, "max-size-bytes", media_queue_mb * 1024u * 1024u,
                         "max-size-time", (uint64_t)10000000000ULL, (void *)0);
    return element;
}

static void bridge_media_queues(const struct mach_header_64 *header, intptr_t slide, const char *path) {
    const char *choice = getenv("CELL_MEDIA_QUEUE_MB");
    if (!choice) return;
    char *end = NULL;
    unsigned long mb = strtoul(choice, &end, 10);
    if (!end || *end || mb < 1 || mb > 128) return;
    void *module = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
    if (!module) return;
    real_gst_make = dlsym(module, "gst_element_factory_make");
    real_gobject_set = dlsym(module, "g_object_set");
    if (real_gst_make && real_gobject_set) {
        media_queue_mb = (unsigned)mb;
        rebind_import(header, slide, "_gst_element_factory_make", (void *)cell_gst_make);
    }
    dlclose(module);
}

/* ---- Pointer input (Unity 6 and other programs that call EnableMouseInPointer) ----
 * Windows 8+ can deliver the mouse as "pointer" messages (WM_POINTERDOWN/UP/UPDATE/WHEEL + GetPointerInfo) instead
 * of WM_LBUTTONDOWN and friends; a program asks for that once with EnableMouseInPointer(TRUE). Unity 6 does, and then
 * reads clicks and hover only from pointer messages. Wine has the function only as a stub that fails ("Call not
 * implemented"), so the pointer moved over the game but nothing could be clicked (Draw & Guess, R.E.P.O., Sweet Home).
 * Here the call succeeds, and each mouse message the program takes from its queue is first sent to the window as
 * the matching pointer message, with GetPointerInfo describing it; the mouse message itself still follows, as in
 * Proton. Wine's functions are reached through win32u's system call table (PeekMessage, GetMessage,
 * EnableMouseInPointer, IsMouseInPointerEnabled) and user32's GetPointerInfo stub is pointed at ours.
 * CELL_POINTER_INPUT=off leaves Wine's behaviour. Wine runs as x86_64 (Rosetta), so this part is x86_64 only. */
#if defined(__x86_64__)
typedef struct { uint64_t hwnd; uint32_t message, pad; uint64_t wparam; int64_t lparam; uint32_t time; int32_t x, y; uint32_t extra; } wine_message;
typedef struct {                        /* POINTER_INFO, 96 bytes */
    uint32_t type, id, frame, flags;
    uint64_t device, target;
    int32_t pixel[2], himetric[2], pixel_raw[2], himetric_raw[2];
    uint32_t time, history;
    int32_t data;
    uint32_t keys;
    uint64_t counter;
    uint32_t change, pad;
} pointer_info;
_Static_assert(sizeof(pointer_info) == 96, "POINTER_INFO is 96 bytes");

typedef int (*peek_function)(wine_message *, uint64_t, uint32_t, uint32_t, uint32_t);
typedef int (*get_function)(wine_message *, uint64_t, uint32_t, uint32_t);
typedef int64_t (*message_call_function)(uint64_t, uint32_t, uint64_t, int64_t, void *, uint32_t, int);
typedef int32_t (*protect_function)(void *, void **, size_t *, uint32_t, uint32_t *);
typedef int32_t (*counter_function)(int64_t *, int64_t *);

static peek_function real_peek;
static get_function real_get;
static message_call_function real_message_call;
static int (*real_enable_pointer)(int);
static int (*real_pointer_enabled)(void);
static volatile int pointer_mode = -1;  /* -1: not asked yet, 0: asked off, 1: on */

static uint8_t *thread_block(void) { uint8_t *teb; __asm__ volatile ("movq %%gs:0x30, %0" : "=r" (teb)); return teb; }
static void set_last_error(uint32_t code) { *(uint32_t *)(thread_block() + 0x68) = code; }

/* The last pointer frame of each Windows thread (GetPointerInfo answers from it). */
static struct { volatile uint64_t thread; pointer_info info; } frames[64];
static pointer_info *thread_frame(int create) {
    uint64_t thread = *(uint64_t *)(thread_block() + 0x48);
    for (int i = 0; i < 64; i++) if (frames[i].thread == thread) return &frames[i].info;
    if (!create) return NULL;
    for (int i = 0; i < 64; i++) if (__sync_bool_compare_and_swap(&frames[i].thread, 0, thread)) return &frames[i].info;
    frames[thread % 64].thread = thread;
    return &frames[thread % 64].info;
}

/* Runs as Windows code (user32's GetPointerInfo jumps here): no calls, only memory. */
__attribute__((ms_abi, no_builtin)) static int cell_get_pointer_info(uint32_t id, pointer_info *info) {
    pointer_info *frame = thread_frame(0);
    if (!id || !info || !frame || !frame->frame || frame->id != id) { set_last_error(87); return 0; }
    const uint64_t *from = (const uint64_t *)frame;
    uint64_t *to = (uint64_t *)info;
    for (int i = 0; i < 12; i++) to[i] = from[i];
    return 1;
}

__attribute__((ms_abi, no_builtin)) static int cell_get_pointer_type(uint32_t id, uint32_t *type) {
    pointer_info *frame = thread_frame(0);
    if (!type || !frame || !frame->frame || frame->id != id) { set_last_error(87); return 0; }
    *type = 4; /* PT_MOUSE */
    return 1;
}

__attribute__((ms_abi, no_builtin)) static int cell_get_pointer_frame(uint32_t id, uint32_t *count, pointer_info *info) {
    pointer_info *frame = thread_frame(0);
    if (!count || (!info && *count) || !frame || !frame->frame || frame->id != id) { set_last_error(87); return 0; }
    uint32_t capacity = *count;
    *count = 1;
    if (!capacity) return 1;
    return cell_get_pointer_info(id, info);
}

static uint8_t *loaded_module(const char *wanted);
static uint8_t *pe_export_depth(uint8_t *base, const char *wanted, int depth) {
    if (depth > 8) return NULL;
    if (!base || base[0] != 'M' || base[1] != 'Z') return NULL;
    uint8_t *nt = base + *(int32_t *)(base + 0x3c);
    if (memcmp(nt, "PE\0\0", 4) != 0 || *(uint16_t *)(nt + 24) != 0x20b) return NULL;
    uint32_t rva = *(uint32_t *)(nt + 24 + 112), size = *(uint32_t *)(nt + 24 + 116);
    if (!rva) return NULL;
    uint8_t *directory = base + rva;
    uint32_t count = *(uint32_t *)(directory + 24);
    uint32_t *functions = (uint32_t *)(base + *(uint32_t *)(directory + 28));
    uint32_t *names = (uint32_t *)(base + *(uint32_t *)(directory + 32));
    uint16_t *ordinals = (uint16_t *)(base + *(uint32_t *)(directory + 36));
    for (uint32_t i = 0; i < count; i++) {
        if (strcmp((const char *)base + names[i], wanted) != 0) continue;
        uint32_t function = functions[ordinals[i]];
        if (function >= rva && function < rva + size) {
            const char *forward = (const char *)base + function, *dot = strchr(forward, '.');
            if (!dot || dot - forward > 120 || dot[1] == '#') return NULL;
            char module[128];
            snprintf(module, sizeof(module), "%.*s.dll", (int)(dot-forward), forward);
            return pe_export_depth(loaded_module(module), dot+1, depth+1);
        }
        return base + function;
    }
    return NULL;
}

static uint8_t *pe_export(uint8_t *base, const char *wanted) { return pe_export_depth(base, wanted, 0); }

/* user32.dll from the process's loaded modules (PEB → loader data → in load order). */
static uint8_t *loaded_module(const char *wanted) {
    uint8_t *peb = *(uint8_t **)(thread_block() + 0x60);
    uint8_t *loader = peb ? *(uint8_t **)(peb + 0x18) : NULL;
    if (!loader) return NULL;
    uint8_t *head = loader + 0x10, *entry = *(uint8_t **)head;
    size_t length = strlen(wanted);
    for (int n = 0; entry && entry != head && n < 4096; n++, entry = *(uint8_t **)entry) {
        uint16_t bytes = *(uint16_t *)(entry + 0x58);
        const uint16_t *name = *(const uint16_t **)(entry + 0x60);
        if (!name || bytes != length * 2) continue;
        size_t k = 0;
        while (k < length && (name[k] | 0x20) == (uint16_t)(wanted[k] | 0x20)) k++;
        if (k == length) return *(uint8_t **)(entry + 0x30);
    }
    return NULL;
}

static int patch_pointer_query(const char *name, uint64_t target) {
    protect_function protect = (protect_function)dlsym(RTLD_DEFAULT, "NtProtectVirtualMemory");
    uint8_t *function = pe_export(loaded_module("user32.dll"), name);
    if (!protect || !function) { INPUT_TRACE("Cell missing query %s protect=%p function=%p\n", name, protect, function); return 0; }
    void *address = function;
    size_t size = 12;
    uint32_t old = 0;
    if (protect((void *)-1, &address, &size, 0x40 /* PAGE_EXECUTE_READWRITE */, &old) != 0) return 0;
    uint8_t code[12] = { 0x48, 0xb8 };                          /* movabs rax, target; jmp rax */
    memcpy(code + 2, &target, 8);
    code[10] = 0xff; code[11] = 0xe0;
    memcpy(function, code, sizeof(code));
    address = function; size = 12;
    protect((void *)-1, &address, &size, old, &old);
    return 1;
}

static int answer_pointer_queries(void) {
    // A game may query the type or whole frame before asking for the individual pointer.
    return patch_pointer_query("GetPointerInfo", (uint64_t)cell_get_pointer_info)
        && patch_pointer_query("GetPointerType", (uint64_t)cell_get_pointer_type)
        && (!pe_export(loaded_module("user32.dll"), "GetPointerFrameInfo")
            || patch_pointer_query("GetPointerFrameInfo", (uint64_t)cell_get_pointer_frame));
}

static int cell_enable_mouse_in_pointer(int enable) {
    INPUT_TRACE("Cell pointer enable %d, mode %d\n", enable, pointer_mode);
    if (pointer_mode >= 2) return real_enable_pointer(enable);
    if (pointer_mode >= 0) {
        if (pointer_mode == !!enable) return 1; /* repeated requests for the same state succeed */
        set_last_error(5 /* access denied */); return 0;
    }
    // New Wine versions implement this themselves. Never duplicate their pointer messages.
    if (real_enable_pointer(enable)) { pointer_mode = enable ? 3 : 2; return 1; }
    if (*(uint32_t *)(thread_block() + 0x68) != 120 /* call not implemented */) return 0;
    if (!__sync_bool_compare_and_swap(&pointer_mode, -1, enable ? 1 : 0)) return cell_enable_mouse_in_pointer(enable);
    if (enable && !answer_pointer_queries()) {
        pointer_mode = -1;
        set_last_error(0x78 /* call not implemented, as before */);
        return 0;
    }
    return 1;
}
static int cell_is_mouse_in_pointer_enabled(void) {
    return pointer_mode >= 2 ? real_pointer_enabled() : pointer_mode == 1;
}

enum { MK_L = 0x1, MK_R = 0x2, MK_SHIFT_KEY = 0x4, MK_CONTROL_KEY = 0x8, MK_M = 0x10, MK_X1 = 0x20, MK_X2 = 0x40 };

/* Sends the pointer message that matches a mouse message the program just took from its queue. */
static void send_pointer_message(const wine_message *message) {
    uint32_t keys = (uint32_t)(message->wparam & 0xffff), change = 0, kind = message->message, bit = 0;
    int down = 0, wheel = 0;
    uint16_t x_button = (uint16_t)(message->wparam >> 16);
    switch (kind) {
    case 0x200: break;                                                          /* WM_MOUSEMOVE */
    case 0x201: case 0x203: change = 1; bit = MK_L; down = 1; break;            /* left down / double click */
    case 0x202: change = 2; bit = MK_L; break;
    case 0x204: case 0x206: change = 3; bit = MK_R; down = 1; break;
    case 0x205: change = 4; bit = MK_R; break;
    case 0x207: case 0x209: change = 5; bit = MK_M; down = 1; break;
    case 0x208: change = 6; bit = MK_M; break;
    case 0x20b: case 0x20d: change = x_button == 2 ? 9 : 7; bit = x_button == 2 ? MK_X2 : MK_X1; down = 1; break;
    case 0x20c: change = x_button == 2 ? 10 : 8; bit = x_button == 2 ? MK_X2 : MK_X1; break;
    case 0x20a: wheel = 1; break;                                               /* WM_MOUSEWHEEL */
    case 0x20e: wheel = 2; break;                                               /* WM_MOUSEHWHEEL */
    default: return;
    }
    if (change) keys = down ? (keys | bit) : (keys & ~bit);
    uint32_t buttons = (keys & MK_L ? 0x10 : 0) | (keys & MK_R ? 0x20 : 0) | (keys & MK_M ? 0x40 : 0)
                     | (keys & MK_X1 ? 0x80 : 0) | (keys & MK_X2 ? 0x100 : 0);
    uint32_t flags = 0x2 /* in range */ | 0x2000 /* primary */ | buttons | (buttons ? 0x4 /* in contact */ : 0);
    uint32_t pointer_message = 0x245;                                           /* WM_POINTERUPDATE */
    int16_t delta = 0;
    if (wheel) {
        delta = (int16_t)(message->wparam >> 16);
        pointer_message = wheel == 1 ? 0x24e : 0x24f;                           /* WM_POINTERWHEEL / HWHEEL */
        flags |= wheel == 1 ? 0x80000 : 0x100000;
    } else if (change && down && !(buttons & ~(bit == MK_L ? 0x10u : bit == MK_R ? 0x20u : bit == MK_M ? 0x40u : bit == MK_X1 ? 0x80u : 0x100u))) {
        pointer_message = 0x246;                                                /* WM_POINTERDOWN: the first button */
        flags |= 0x10000;
    } else if (change && !down && !buttons) {
        pointer_message = 0x247;                                                /* WM_POINTERUP: the last button */
        flags |= 0x40000;
    } else flags |= 0x20000;

    static counter_function counter;
    static int looked;
    if (!looked) { counter = (counter_function)dlsym(RTLD_DEFAULT, "NtQueryPerformanceCounter"); looked = 1; }
    int64_t now = 0, frequency = 0;
    if (counter) counter(&now, &frequency);

    pointer_info *frame = thread_frame(1);
    uint32_t number = frame->frame + 1;
    frame->type = 4;                                                            /* PT_MOUSE */
    frame->id = 1;
    frame->frame = number ? number : 1;
    frame->flags = flags;
    frame->device = 0;
    frame->target = message->hwnd;
    frame->pixel[0] = frame->himetric[0] = frame->pixel_raw[0] = frame->himetric_raw[0] = message->x;
    frame->pixel[1] = frame->himetric[1] = frame->pixel_raw[1] = frame->himetric_raw[1] = message->y;
    frame->time = message->time;
    frame->history = 1;
    frame->data = delta;
    frame->keys = (keys & MK_SHIFT_KEY ? 0x4 : 0) | (keys & MK_CONTROL_KEY ? 0x8 : 0);
    frame->counter = (uint64_t)now;
    frame->change = change;
    uint64_t wparam = 1 | ((uint64_t)(wheel ? (uint16_t)delta : (uint16_t)(flags & 0xffff)) << 16);
    int64_t lparam = (int64_t)(uint32_t)(((uint32_t)(uint16_t)message->y << 16) | (uint16_t)message->x);
    real_message_call(message->hwnd, pointer_message, wparam, lparam, NULL, 0x2b1 /* NtUserSendMessage */, 0);
}

static int cell_peek_message(wine_message *message, uint64_t window, uint32_t first, uint32_t last, uint32_t flags) {
    int taken = real_peek(message, window, first, last, flags);
    if (taken && pointer_mode == 1 && (flags & 1 /* PM_REMOVE */) && message->message >= 0x200 && message->message <= 0x20e)
        send_pointer_message(message);
    return taken;
}
static int cell_get_message(wine_message *message, uint64_t window, uint32_t first, uint32_t last) {
    int taken = real_get(message, window, first, last);
    if (taken > 0 && pointer_mode == 1 && message->message >= 0x200 && message->message <= 0x20e) send_pointer_message(message);
    return taken;
}

/* Finds Wine's system call table in win32u.so (the array that points at the NtUser functions) and puts the four
 * wrappers in it. Any surprise leaves everything as it was. */
static void bridge_pointer_input(const struct mach_header_64 *header, intptr_t slide) {
    const char *choice = getenv("CELL_POINTER_INPUT");
    if (choice && strcasecmp(choice, "off") == 0) return;
    const struct symtab_command *symtab = NULL;
    const struct segment_command_64 *linkedit = NULL, *text = NULL;
    const struct load_command *command = (const void *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const void *)((const char *)command + command->cmdsize)) {
        if (command->cmd == LC_SYMTAB) symtab = (const void *)command;
        else if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const void *)command;
            if (strcmp(segment->segname, SEG_LINKEDIT) == 0) linkedit = segment;
            else if (strcmp(segment->segname, SEG_TEXT) == 0) text = segment;
        }
    }
    if (!symtab || !linkedit || !text) return;
    uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symbols = (const void *)(base + symtab->symoff);
    const char *strings = (const char *)(base + symtab->stroff);
    static const char *names[] = { "_NtUserEnableMouseInPointer", "_NtUserIsMouseInPointerEnabled", "_NtUserPeekMessage",
                                   "_NtUserGetMessage", "_NtUserMessageCall" };
    uintptr_t found[5] = { 0 };
    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        if ((symbols[i].n_type & N_TYPE) != N_SECT || !(symbols[i].n_type & N_EXT)) continue;
        const char *name = strings + symbols[i].n_un.n_strx;
        for (int k = 0; k < 5; k++) if (!found[k] && strcmp(name, names[k]) == 0) found[k] = symbols[i].n_value + (uintptr_t)slide;
    }
    for (int k = 0; k < 5; k++) if (!found[k]) { INPUT_TRACE("Cell missing win32u symbol %s\n", names[k]); return; }
    INPUT_TRACE("Cell found pointer symbols\n");
    uintptr_t text_start = (uintptr_t)slide + text->vmaddr, text_end = text_start + text->vmsize;
    void *replacements[4] = { (void *)cell_enable_mouse_in_pointer, (void *)cell_is_mouse_in_pointer_enabled,
                              (void *)cell_peek_message, (void *)cell_get_message };
    command = (const void *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const void *)((const char *)command + command->cmdsize)) {
        if (command->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const void *)command;
        if (strcmp(segment->segname, "__DATA_CONST") != 0 && strcmp(segment->segname, SEG_DATA) != 0) continue;
        const struct section_64 *section = (const void *)(segment + 1);
        for (uint32_t s = 0; s < segment->nsects; s++, section++) {
            if ((section->flags & SECTION_TYPE) == S_ZEROFILL) continue;
            uintptr_t *slots = (uintptr_t *)((uintptr_t)slide + section->addr);
            uint64_t count = section->size / sizeof(uintptr_t);
            for (uint64_t k = 1; k + 1 < count; k++) {
                if (slots[k] != found[0]) continue;
                /* The table: a run of pointers into win32u's code around this slot. */
                uint64_t first = k, last = k;
                while (first > 0 && slots[first - 1] >= text_start && slots[first - 1] < text_end) first--;
                while (last + 1 < count && slots[last + 1] >= text_start && slots[last + 1] < text_end) last++;
                if (last - first < 100) { INPUT_TRACE("Cell short function table %llu\n", (unsigned long long)(last-first)); continue; }
                uintptr_t *where[4] = { 0 };
                for (uint64_t j = first; j <= last; j++)
                    for (int f = 0; f < 4; f++) if (slots[j] == found[f]) where[f] = &slots[j];
                if (!where[0] || !where[1] || !where[2] || !where[3]) return;
                INPUT_TRACE("Cell installing pointer bridge\n");
                real_peek = (peek_function)found[2];
                real_get = (get_function)found[3];
                real_message_call = (message_call_function)found[4];
                real_enable_pointer = (int (*)(int))found[0];
                real_pointer_enabled = (int (*)(void))found[1];
                for (int f = 0; f < 4; f++) {
                    vm_protect(mach_task_self(), (vm_address_t)where[f], sizeof(void *), 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                    *where[f] = (uintptr_t)replacements[f];
                }
                return;
            }
        }
    }
}
#endif

/* ---- Live CoreAudio default output switching inside Wine processes ----
 * Wine's CoreAudio driver binds each output AUHAL unit to whatever AudioDeviceID was default when the
 * stream opened and never registers an AudioObjectAddPropertyListener. When headphones or external
 * speakers are plugged in or unplugged, games stay pinned to the old (or vanished) device. Rebind
 * winecoreaudio.so's AudioUnit / CoreAudio imports to follow macOS default output changes live. */
typedef struct { uint32_t selector, scope, element; } cell_audio_address;
typedef struct { uint32_t type, subtype, manufacturer, flags, flags_mask; } cell_audio_component_desc;
typedef OSStatus (*audio_get_prop_fn)(uint32_t, const cell_audio_address *, uint32_t, const void *, uint32_t *, void *);
typedef OSStatus (*audio_get_size_fn)(uint32_t, const cell_audio_address *, uint32_t, const void *, uint32_t *);
typedef OSStatus (*audio_listener_fn)(uint32_t, const cell_audio_address *, OSStatus (*)(uint32_t, uint32_t, const cell_audio_address *, void *), void *);
typedef OSStatus (*comp_new_fn)(void *, void **);
typedef OSStatus (*comp_dispose_fn)(void *);
typedef OSStatus (*comp_desc_fn)(void *, cell_audio_component_desc *);
typedef OSStatus (*unit_set_prop_fn)(void *, uint32_t, uint32_t, uint32_t, const void *, uint32_t);
typedef OSStatus (*unit_lifecycle_fn)(void *);

static audio_get_prop_fn real_audio_get_prop;
static audio_get_size_fn real_audio_get_size;
static audio_listener_fn real_audio_add_listener;
static comp_new_fn real_comp_new;
static comp_dispose_fn real_comp_dispose;
static comp_desc_fn real_comp_get_desc;
static unit_set_prop_fn real_unit_set_prop;
static unit_lifecycle_fn real_unit_init, real_unit_uninit, real_output_start, real_output_stop;

#define CELL_AUDIO_MAX_UNITS 64
#define CELL_AUDIO_DOWNMIX_FRAMES 4096u

typedef struct {
    double mSampleRate;
    uint32_t mFormatID;
    uint32_t mFormatFlags;
    uint32_t mBytesPerPacket;
    uint32_t mFramesPerPacket;
    uint32_t mBytesPerFrame;
    uint32_t mChannelsPerFrame;
    uint32_t mBitsPerChannel;
    uint32_t mReserved;
} cell_asbd;

typedef struct {
    uint32_t mChannelLayoutTag;
    uint32_t mChannelBitmap;
    uint32_t mNumberChannelDescriptions;
} cell_channel_layout_hdr;

typedef struct {
    uint32_t mNumberChannels;
    uint32_t mDataByteSize;
    void *mData;
} cell_audio_buffer;

typedef struct {
    uint32_t mNumberBuffers;
    cell_audio_buffer mBuffers[1];
} cell_audio_buffer_list;

typedef OSStatus (*cell_au_render_cb)(void *, uint32_t *, const void *, uint32_t, uint32_t, cell_audio_buffer_list *);
typedef struct {
    cell_au_render_cb inputProc;
    void *inputProcRefCon;
} cell_au_render_callback_struct;

typedef struct {
    void *unit;
    uint32_t subtype;
    uint32_t current_device;
    uint32_t buffer_frames;
    uint8_t is_input, tracks_default, initialized, started, disposing;
    uint8_t has_format, has_callback, has_layout, has_buffer_frames;
    uint8_t format[40];
    uint8_t callback[16];
    uint32_t layout_size;
    uint8_t layout[256];

    uint8_t downmix_active, downmix_is_float;
    uint32_t downmix_in_channels, downmix_in_bytes_per_frame, downmix_mask, downmix_max_frames;
    float downmix_l[32], downmix_r[32];
    cell_au_render_cb downmix_orig_cb;
    void *downmix_orig_refcon;
    void *downmix_buf;
    size_t downmix_buf_bytes;
    uint64_t downmix_trace_calls;
    float downmix_trace_front_peak, downmix_trace_surround_peak, downmix_trace_out_peak;
} cell_tracked_audio_unit;

static pthread_mutex_t cell_audio_lock = PTHREAD_MUTEX_INITIALIZER;
static cell_tracked_audio_unit cell_audio_units[CELL_AUDIO_MAX_UNITS];
static uint32_t cell_last_default_output;
static uint32_t cell_migrated_devices[8];
static unsigned cell_migrated_index;
static dispatch_queue_t cell_audio_queue;
static volatile uint32_t cell_audio_switch_gen;
static char cell_audio_off_path[PATH_MAX];
static int cell_audio_listener_installed;

static int cell_audio_downmix_enabled(void) {
    const char *env = getenv("CELL_AUDIO_DOWNMIX");
    if (env && *env) {
        return !strcmp(env, "1") || !strcasecmp(env, "on") || !strcasecmp(env, "true");
    }
    const char *spatial = getenv("HB_SPATIAL");
    return spatial && !strcmp(spatial, "0");
}

static int cell_audio_trace_enabled(void) {
    const char *env = getenv("CELL_AUDIO_TRACE");
    return env && !strcmp(env, "1");
}

static uint32_t device_output_channels(uint32_t dev) {
    if (!dev || !real_audio_get_size || !real_audio_get_prop) return 0;
    cell_audio_address addr = { 0x736c6179u /* 'slay' */, 0x6f757470u /* 'outp' */, 0 };
    uint32_t size = 0;
    if (real_audio_get_size(dev, &addr, 0, NULL, &size) != 0 || size < sizeof(cell_audio_buffer_list)) return 0;
    cell_audio_buffer_list *buffers = (cell_audio_buffer_list *)malloc(size);
    if (!buffers) return 0;
    uint32_t channels = 0;
    if (real_audio_get_prop(dev, &addr, 0, NULL, &size, buffers) == 0 &&
        size >= offsetof(cell_audio_buffer_list, mBuffers)) {
        uint32_t max_bufs = (size - (uint32_t)offsetof(cell_audio_buffer_list, mBuffers)) /
                            (uint32_t)sizeof(cell_audio_buffer);
        uint32_t count = buffers->mNumberBuffers < max_bufs ? buffers->mNumberBuffers : max_bufs;
        for (uint32_t i = 0; i < count; i++) channels += buffers->mBuffers[i].mNumberChannels;
    }
    free(buffers);
    return channels;
}

static uint32_t default_channel_mask(uint32_t nch) {
    switch (nch) {
    case 3: return 0x7u;
    case 4: return 0x33u;
    case 5: return 0x37u;
    case 6: return 0x3Fu;
    case 7: return 0x13Fu;
    case 8: return 0x63Fu;
    case 10: return 0x563Fu;
    case 12: return 0x2D63Fu;
    default: return nch < 32u ? ((1u << nch) - 1u) : 0xFFFFFFFFu;
    }
}

static void compute_downmix_gains(uint32_t nch, uint32_t mask, float gl[32], float gr[32]) {
    if ((uint32_t)__builtin_popcount(mask) != nch) mask = default_channel_mask(nch);
    uint32_t ch = 0;
    for (uint32_t bit = 1u; bit && ch < nch && ch < 32u; bit <<= 1) {
        if (!(mask & bit)) continue;
        float l = 0.5f, r = 0.5f;
        switch (bit) {
        case 0x1u:     l = 1.0f;        r = 0.0f;        break; /* FL */
        case 0x2u:     l = 0.0f;        r = 1.0f;        break; /* FR */
        case 0x4u:     l = 0.70710678f; r = 0.70710678f; break; /* FC (-3 dB) */
        case 0x8u:     l = 0.5f;        r = 0.5f;        break; /* LFE (-6 dB) */
        case 0x10u:    l = 0.70710678f; r = 0.0f;        break; /* BL */
        case 0x20u:    l = 0.0f;        r = 0.70710678f; break; /* BR */
        case 0x40u:    l = 0.85f;       r = 0.35f;       break; /* FLC */
        case 0x80u:    l = 0.35f;       r = 0.85f;       break; /* FRC */
        case 0x100u:   l = 0.5f;        r = 0.5f;        break; /* BC */
        case 0x200u:   l = 0.70710678f; r = 0.0f;        break; /* SL */
        case 0x400u:   l = 0.0f;        r = 0.70710678f; break; /* SR */
        case 0x800u:   l = 0.5f;        r = 0.5f;        break; /* TC */
        case 0x1000u:  l = 0.70710678f; r = 0.0f;        break; /* TFL */
        case 0x2000u:  l = 0.5f;        r = 0.5f;        break; /* TFC */
        case 0x4000u:  l = 0.0f;        r = 0.70710678f; break; /* TFR */
        case 0x8000u:  l = 0.5f;        r = 0.0f;        break; /* TBL */
        case 0x10000u: l = 0.35f;       r = 0.35f;       break; /* TBC */
        case 0x20000u: l = 0.0f;        r = 0.5f;        break; /* TBR */
        default:       l = 0.5f;        r = 0.5f;        break;
        }
        gl[ch] = l;
        gr[ch] = r;
        ch++;
    }
    while (ch < nch && ch < 32u) {
        gl[ch] = 0.5f;
        gr[ch] = 0.5f;
        ch++;
    }
}

static inline float soft_limit_audio(float v) {
    float a = fabsf(v);
    if (a <= 0.90f) return v;
    float s = 0.90f + 0.10f * tanhf((a - 0.90f) * 10.0f);
    if (s > 1.0f) s = 1.0f;
    return v < 0.0f ? -s : s;
}

static void zero_audio_buffer_list(cell_audio_buffer_list *ioData) {
    if (!ioData) return;
    for (uint32_t b = 0; b < ioData->mNumberBuffers; b++) {
        if (ioData->mBuffers[b].mData && ioData->mBuffers[b].mDataByteSize > 0) {
            memset(ioData->mBuffers[b].mData, 0, ioData->mBuffers[b].mDataByteSize);
        }
    }
}

static inline float downmix_read_sample(const void *buf, uint32_t idx, int is_float) {
    if (is_float) return ((const float *)buf)[idx];
    return (float)((const int16_t *)buf)[idx] * (1.0f / 32768.0f);
}

static void downmix_mix_frame(cell_tracked_audio_unit *s, uint32_t frame_idx, uint32_t nch, int is_float,
                              int trace, float *out_l, float *out_r) {
    uint32_t base = frame_idx * nch;
    float l = 0.0f, r = 0.0f;
    for (uint32_t c = 0; c < nch; c++) {
        float sample = downmix_read_sample(s->downmix_buf, base + c, is_float);
        if (trace) {
            float a = fabsf(sample);
            if (c < 2u) {
                if (a > s->downmix_trace_front_peak) s->downmix_trace_front_peak = a;
            } else if (a > s->downmix_trace_surround_peak) {
                s->downmix_trace_surround_peak = a;
            }
        }
        l += sample * s->downmix_l[c];
        r += sample * s->downmix_r[c];
    }
    l = soft_limit_audio(l);
    r = soft_limit_audio(r);
    if (trace) {
        float al = fabsf(l), ar = fabsf(r), m = al > ar ? al : ar;
        if (m > s->downmix_trace_out_peak) s->downmix_trace_out_peak = m;
    }
    *out_l = l;
    *out_r = r;
}

static OSStatus cell_downmix_render_cb(void *inRefCon, uint32_t *ioActionFlags, const void *inTimeStamp,
                                       uint32_t inBusNumber, uint32_t inNumberFrames, cell_audio_buffer_list *ioData) {
    cell_tracked_audio_unit *s = (cell_tracked_audio_unit *)inRefCon;
    if (!s || !ioData || ioData->mNumberBuffers == 0 || s->disposing ||
        !s->downmix_orig_cb || !s->downmix_buf || s->downmix_in_channels < 3u ||
        s->downmix_in_channels > 32u || s->downmix_max_frames == 0) {
        zero_audio_buffer_list(ioData);
        return 0;
    }

    uint32_t nch = s->downmix_in_channels;
    uint32_t bpf = s->downmix_in_bytes_per_frame;
    uint32_t max_chunk = s->downmix_max_frames;
    int is_float = s->downmix_is_float;
    int trace = cell_audio_trace_enabled();
    uint32_t done = 0;

    while (done < inNumberFrames) {
        uint32_t chunk = inNumberFrames - done;
        if (chunk > max_chunk) chunk = max_chunk;

        cell_audio_buffer_list in_list;
        in_list.mNumberBuffers = 1;
        in_list.mBuffers[0].mNumberChannels = nch;
        in_list.mBuffers[0].mDataByteSize = chunk * bpf;
        in_list.mBuffers[0].mData = s->downmix_buf;

        OSStatus sc = s->downmix_orig_cb(s->downmix_orig_refcon, ioActionFlags, inTimeStamp, inBusNumber, chunk, &in_list);
        if (sc != 0) {
            zero_audio_buffer_list(ioData);
            return sc;
        }

        if (ioData->mNumberBuffers == 1) {
            float *out = (float *)ioData->mBuffers[0].mData;
            if (!out) return 0;
            out += (size_t)done * 2u;
            for (uint32_t f = 0; f < chunk; f++) {
                downmix_mix_frame(s, f, nch, is_float, trace, &out[f * 2u], &out[f * 2u + 1u]);
            }
        } else {
            float *out_l = (float *)ioData->mBuffers[0].mData;
            float *out_r = (float *)ioData->mBuffers[1].mData;
            if (!out_l || !out_r) return 0;
            out_l += done;
            out_r += done;
            for (uint32_t f = 0; f < chunk; f++) {
                downmix_mix_frame(s, f, nch, is_float, trace, &out_l[f], &out_r[f]);
            }
            for (uint32_t b = 2u; b < ioData->mNumberBuffers; b++) {
                if (ioData->mBuffers[b].mData) {
                    memset((float *)ioData->mBuffers[b].mData + done, 0, chunk * sizeof(float));
                }
            }
        }
        done += chunk;
    }

    if (trace) {
        s->downmix_trace_calls++;
        if ((s->downmix_trace_calls % 200u) == 0u) {
            fprintf(stderr,
                    "[cell-audio] stream=%p ch=%u mask=0x%x calls=%llu front_peak=%.4f surround_peak=%.4f out_peak=%.4f\n",
                    s->unit, s->downmix_in_channels, s->downmix_mask,
                    (unsigned long long)s->downmix_trace_calls,
                    s->downmix_trace_front_peak, s->downmix_trace_surround_peak, s->downmix_trace_out_peak);
            s->downmix_trace_front_peak = 0.0f;
            s->downmix_trace_surround_peak = 0.0f;
            s->downmix_trace_out_peak = 0.0f;
        }
    }
    return 0;
}

static int cell_audio_auto_switch_enabled(void) {
    const char *env = getenv("CELL_AUDIO_AUTO_SWITCH");
    if (env && (!strcmp(env, "0") || !strcasecmp(env, "off"))) return 0;
    if (!cell_audio_off_path[0]) {
        Dl_info info;
        if (dladdr((const void *)cell_audio_auto_switch_enabled, &info) && info.dli_fname) {
            const char *slash = strrchr(info.dli_fname, '/');
            if (slash && (size_t)(slash - info.dli_fname) + 28 < sizeof(cell_audio_off_path))
                snprintf(cell_audio_off_path, sizeof(cell_audio_off_path), "%.*s/audio-auto-switch-off",
                         (int)(slash - info.dli_fname), info.dli_fname);
        }
    }
    return !cell_audio_off_path[0] || access(cell_audio_off_path, F_OK) != 0;
}

static uint32_t query_default_output_device(void) {
    if (!real_audio_get_prop) return 0;
    cell_audio_address addr = { 0x644f7574u /* 'dOut' */, 0x676c6f62u /* 'glob' */, 0 };
    uint32_t dev = 0, size = sizeof(dev);
    if (real_audio_get_prop(1 /* kAudioObjectSystemObject */, &addr, 0, NULL, &size, &dev) != 0 || dev == 0xffffffffu)
        return 0;
    return dev;
}

static int output_device_is_alive(uint32_t dev) {
    if (!dev || !real_audio_get_prop) return 0;
    cell_audio_address addr = { 0x6c69763fu /* 'liv?' */, 0x676c6f62u /* 'glob' */, 0 };
    uint32_t alive = 0, size = sizeof(alive);
    if (real_audio_get_prop(dev, &addr, 0, NULL, &size, &alive) != 0) return 1; /* drivers omitting liv? are usable */
    return alive != 0;
}

static uint32_t spatial_output_type_for_device(uint32_t dev) {
    if (!dev || !real_audio_get_prop) return 3; /* kSpatialMixerOutputType_ExternalSpeakers */
    cell_audio_address src_addr = { 0x73737263u /* 'ssrc' kAudioDevicePropertyDataSource */, 0x6f757470u /* 'outp' */, 0 };
    uint32_t source = 0, size = sizeof(source);
    if (real_audio_get_prop(dev, &src_addr, 0, NULL, &size, &source) == 0) {
        if (source == 0x6864706eu /* 'hdpn' */) return 2; /* Headphones */
        if (source == 0x6973706bu /* 'ispk' */) return 1; /* BuiltInSpeakers */
    }
    cell_audio_address tr_addr = { 0x7472616eu /* 'tran' */, 0x676c6f62u /* 'glob' */, 0 };
    uint32_t transport = 0; size = sizeof(transport);
    if (real_audio_get_prop(dev, &tr_addr, 0, NULL, &size, &transport) == 0) {
        if (transport == 0x626c746eu /* 'bltn' */) return 1;
        if (transport == 0x626c7565u /* 'blue' */ || transport == 0x626c6561u /* 'blea' */) {
            uint32_t result = 2; /* Headphones by default for Bluetooth audio */
            cell_audio_address name_addr = { 0x6c6e616du /* 'lnam' kAudioObjectPropertyName */, 0x676c6f62u /* 'glob' */, 0 };
            CFStringRef name = NULL;
            uint32_t name_size = sizeof(name);
            if (real_audio_get_prop(dev, &name_addr, 0, NULL, &name_size, &name) == 0 && name) {
                if (CFStringFind(name, CFSTR("Speaker"), kCFCompareCaseInsensitive).location != kCFNotFound
                    || CFStringFind(name, CFSTR("HomePod"), kCFCompareCaseInsensitive).location != kCFNotFound)
                    result = 3;
                CFRelease(name);
            }
            return result;
        }
    }
    return 3;
}

static cell_tracked_audio_unit *find_tracked_unit(void *unit) {
    if (!unit) return NULL;
    for (unsigned i = 0; i < CELL_AUDIO_MAX_UNITS; i++)
        if (cell_audio_units[i].unit == unit) return &cell_audio_units[i];
    return NULL;
}

static uint32_t remap_migrated_device(uint32_t object_id) {
    if (object_id <= 1) return object_id;
    uint32_t replacement = cell_last_default_output;
    if (!replacement || object_id == replacement) return object_id;
    for (unsigned i = 0; i < 8; i++)
        if (cell_migrated_devices[i] == object_id) return replacement;
    return object_id;
}

static void perform_default_output_switch(uint32_t expected_gen) {
    if (__sync_fetch_and_add(&cell_audio_switch_gen, 0) != expected_gen) return;
    if (!cell_audio_auto_switch_enabled()) return;
    uint32_t new_dev = query_default_output_device();
    if (!new_dev || !output_device_is_alive(new_dev)) return;

    pthread_mutex_lock(&cell_audio_lock);
    uint32_t prev_default = cell_last_default_output;
    if (prev_default && prev_default != new_dev) {
        int seen = 0;
        for (unsigned i = 0; i < 8; i++) if (cell_migrated_devices[i] == prev_default) { seen = 1; break; }
        if (!seen) cell_migrated_devices[cell_migrated_index++ % 8] = prev_default;
    }
    cell_last_default_output = new_dev;
    uint32_t spatial_type = spatial_output_type_for_device(new_dev);

    for (unsigned i = 0; i < CELL_AUDIO_MAX_UNITS; i++) {
        cell_tracked_audio_unit *s = &cell_audio_units[i];
        if (!s->unit || s->disposing) continue;
        if (s->subtype == 0x3364656du /* '3dem' AUSpatialMixer */) {
            real_unit_set_prop(s->unit, 0xc1cu /* kAudioUnitProperty_SpatialMixerOutputType */, 0, 0,
                               &spatial_type, sizeof(spatial_type));
            continue;
        }
        if (s->is_input || !s->tracks_default || s->current_device == new_dev) continue;
        int was_started = s->started;
        int was_init = s->initialized;
        if (was_started && real_output_stop) real_output_stop(s->unit);
        if (was_init && real_unit_uninit) real_unit_uninit(s->unit);
        OSStatus err = real_unit_set_prop(s->unit, 2000u /* kAudioOutputUnitProperty_CurrentDevice */,
                                          0 /* Global */, 0, &new_dev, sizeof(new_dev));
        if (err == 0) {
            s->current_device = new_dev;
            if (s->has_format)
                real_unit_set_prop(s->unit, 8u /* StreamFormat */, 1 /* Input */, 0, s->format, 40);
            if (s->has_layout && s->layout_size > 0)
                real_unit_set_prop(s->unit, 0x13u /* AudioChannelLayout */, 1 /* Input */, 0, s->layout, s->layout_size);
            if (s->has_callback)
                real_unit_set_prop(s->unit, 0x17u /* SetRenderCallback */, 1 /* Input */, 0, s->callback, 16);
            if (s->has_buffer_frames && s->buffer_frames > 0)
                real_unit_set_prop(s->unit, 0x6673697au /* 'fsiz' */, 0, 0, &s->buffer_frames, sizeof(s->buffer_frames));
        }
        if (was_init && real_unit_init) real_unit_init(s->unit);
        if (was_started && real_output_start) real_output_start(s->unit);
    }
    pthread_mutex_unlock(&cell_audio_lock);
}

static OSStatus on_default_output_changed(uint32_t object_id, uint32_t num_addresses,
                                          const cell_audio_address *addresses, void *client_data) {
    (void)object_id; (void)num_addresses; (void)addresses; (void)client_data;
    if (!cell_audio_queue) return 0;
    uint32_t gen = __sync_add_and_fetch(&cell_audio_switch_gen, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * (int64_t)NSEC_PER_MSEC), cell_audio_queue, ^{
        perform_default_output_switch(gen);
    });
    return 0;
}

static void ensure_audio_listener(void) {
    if (cell_audio_listener_installed || !real_audio_add_listener) return;
    cell_audio_listener_installed = 1;
    cell_last_default_output = query_default_output_device();
    cell_audio_queue = dispatch_queue_create("dev.cell.wine-audio-switch", DISPATCH_QUEUE_SERIAL);
    cell_audio_address addr = { 0x644f7574u /* 'dOut' */, 0x676c6f62u /* 'glob' */, 0 };
    real_audio_add_listener(1 /* kAudioObjectSystemObject */, &addr, on_default_output_changed, NULL);
}

static OSStatus cell_audio_get_prop(uint32_t obj, const cell_audio_address *addr, uint32_t qual_sz,
                                    const void *qual, uint32_t *data_sz, void *data) {
    OSStatus err = real_audio_get_prop(obj, addr, qual_sz, qual, data_sz, data);
    if ((err == (OSStatus)0x21646576u || err == (OSStatus)0x216f626au) && obj > 1) {
        pthread_mutex_lock(&cell_audio_lock);
        uint32_t mapped = remap_migrated_device(obj);
        pthread_mutex_unlock(&cell_audio_lock);
        if (mapped != obj) return real_audio_get_prop(mapped, addr, qual_sz, qual, data_sz, data);
    }
    return err;
}

static OSStatus cell_audio_get_size(uint32_t obj, const cell_audio_address *addr, uint32_t qual_sz,
                                    const void *qual, uint32_t *data_sz) {
    OSStatus err = real_audio_get_size(obj, addr, qual_sz, qual, data_sz);
    if ((err == (OSStatus)0x21646576u || err == (OSStatus)0x216f626au) && obj > 1) {
        pthread_mutex_lock(&cell_audio_lock);
        uint32_t mapped = remap_migrated_device(obj);
        pthread_mutex_unlock(&cell_audio_lock);
        if (mapped != obj) return real_audio_get_size(mapped, addr, qual_sz, qual, data_sz);
    }
    return err;
}

static OSStatus cell_comp_new(void *comp, void **out_unit) {
    OSStatus err = real_comp_new(comp, out_unit);
    if (err != 0 || !out_unit || !*out_unit || !real_comp_get_desc) return err;
    cell_audio_component_desc desc = {0};
    if (real_comp_get_desc(comp, &desc) != 0) return err;
    int is_hal = (desc.type == 0x61756f75u /* 'auou' */ && (desc.subtype == 0x6168616cu /* 'ahal' */ || desc.subtype == 0x64656620u /* 'def ' */));
    int is_spatial = (desc.type == 0x61756d78u /* 'aumx' */ && desc.subtype == 0x3364656du /* '3dem' */);
    if (!is_hal && !is_spatial) return err;

    pthread_mutex_lock(&cell_audio_lock);
    ensure_audio_listener();
    uint32_t cur_def = cell_last_default_output ? cell_last_default_output : query_default_output_device();
    if (cur_def) cell_last_default_output = cur_def;
    for (unsigned i = 0; i < CELL_AUDIO_MAX_UNITS; i++) {
        if (!cell_audio_units[i].unit) {
            memset(&cell_audio_units[i], 0, sizeof(cell_audio_units[i]));
            cell_audio_units[i].unit = *out_unit;
            cell_audio_units[i].subtype = desc.subtype;
            cell_audio_units[i].tracks_default = desc.subtype == 0x64656620u ? 1 : 0;
            cell_audio_units[i].current_device = cur_def;
            break;
        }
    }
    pthread_mutex_unlock(&cell_audio_lock);
    return err;
}

static OSStatus cell_comp_dispose(void *unit) {
    pthread_mutex_lock(&cell_audio_lock);
    cell_tracked_audio_unit *s = find_tracked_unit(unit);
    if (s) s->disposing = 1;
    pthread_mutex_unlock(&cell_audio_lock);

    OSStatus err = real_comp_dispose(unit);

    void *buf = NULL;
    pthread_mutex_lock(&cell_audio_lock);
    s = find_tracked_unit(unit);
    if (s) {
        buf = s->downmix_buf;
        memset(s, 0, sizeof(*s));
    }
    pthread_mutex_unlock(&cell_audio_lock);
    free(buf);
    return err;
}

static int try_configure_downmix_format(void *unit, uint32_t prop, uint32_t scope, uint32_t elem,
                                        const cell_asbd *req, OSStatus *out_err) {
    if (!cell_audio_downmix_enabled()) return 0;
    if (req->mFormatID != 0x6c70636du /* 'lpcm' */ || (req->mFormatFlags & 0x20u /* NonInterleaved */)) return 0;
    if (req->mChannelsPerFrame < 3u || req->mChannelsPerFrame > 32u) return 0;
    int is_f32 = ((req->mFormatFlags & 1u) != 0u && req->mBitsPerChannel == 32u);
    int is_s16 = ((req->mFormatFlags & 4u) != 0u && req->mBitsPerChannel == 16u);
    if (!is_f32 && !is_s16) return 0;
    uint32_t expected_bpf = req->mChannelsPerFrame * (req->mBitsPerChannel / 8u);
    if (expected_bpf == 0u || req->mBytesPerFrame != expected_bpf) return 0;

    pthread_mutex_lock(&cell_audio_lock);
    cell_tracked_audio_unit *s = find_tracked_unit(unit);
    int candidate = (s && !s->disposing && s->subtype != 0x3364656du && !s->is_input);
    uint32_t dev = s ? (s->current_device ? s->current_device : cell_last_default_output) : 0;
    pthread_mutex_unlock(&cell_audio_lock);
    if (!candidate) return 0;

    if (!dev) dev = query_default_output_device();
    uint32_t dev_ch = device_output_channels(dev);
    if (dev_ch == 0u || dev_ch > 2u || dev_ch >= req->mChannelsPerFrame) return 0;

    cell_asbd stereo = {0};
    stereo.mSampleRate = req->mSampleRate;
    stereo.mFormatID = 0x6c70636du;
    stereo.mFormatFlags = 1u | 8u; /* Float | Packed */
    stereo.mBytesPerPacket = 8u;
    stereo.mFramesPerPacket = 1u;
    stereo.mBytesPerFrame = 8u;
    stereo.mChannelsPerFrame = 2u;
    stereo.mBitsPerChannel = 32u;

    OSStatus err = real_unit_set_prop(unit, prop, scope, elem, &stereo, sizeof(stereo));
    *out_err = err;
    if (err == 0) {
        pthread_mutex_lock(&cell_audio_lock);
        s = find_tracked_unit(unit);
        if (s && !s->disposing) {
            s->downmix_active = 1;
            s->downmix_is_float = (uint8_t)is_f32;
            s->downmix_in_channels = req->mChannelsPerFrame;
            s->downmix_in_bytes_per_frame = req->mBytesPerFrame;
            s->downmix_mask = default_channel_mask(req->mChannelsPerFrame);
            compute_downmix_gains(s->downmix_in_channels, s->downmix_mask, s->downmix_l, s->downmix_r);
            memcpy(s->format, &stereo, 40);
            s->has_format = 1;
            s->has_layout = 0;
        }
        pthread_mutex_unlock(&cell_audio_lock);
    }
    return 1;
}

static int try_update_downmix_layout(void *unit, const void *data, uint32_t size) {
    pthread_mutex_lock(&cell_audio_lock);
    cell_tracked_audio_unit *s = find_tracked_unit(unit);
    int active = (s && !s->disposing && s->downmix_active);
    if (active && data && size >= sizeof(cell_channel_layout_hdr)) {
        const cell_channel_layout_hdr *hdr = (const cell_channel_layout_hdr *)data;
        if (hdr->mChannelLayoutTag == 0x10000u &&
            (uint32_t)__builtin_popcount(hdr->mChannelBitmap) == s->downmix_in_channels) {
            s->downmix_mask = hdr->mChannelBitmap;
            compute_downmix_gains(s->downmix_in_channels, s->downmix_mask, s->downmix_l, s->downmix_r);
        }
    }
    pthread_mutex_unlock(&cell_audio_lock);
    return active;
}

static int try_wrap_downmix_callback(void *unit, uint32_t prop, uint32_t scope, uint32_t elem,
                                     const cell_au_render_callback_struct *orig, OSStatus *out_err) {
    if (!orig || !orig->inputProc) return 0;

    pthread_mutex_lock(&cell_audio_lock);
    cell_tracked_audio_unit *s = find_tracked_unit(unit);
    int active = (s && !s->disposing && s->downmix_active && s->downmix_in_bytes_per_frame > 0u);
    uint32_t in_ch = active ? s->downmix_in_channels : 0u;
    uint32_t in_bpf = active ? s->downmix_in_bytes_per_frame : 0u;
    uint32_t in_mask = active ? s->downmix_mask : 0u;
    size_t cur_cap = active ? s->downmix_buf_bytes : 0u;
    pthread_mutex_unlock(&cell_audio_lock);
    if (!active) return 0;

    size_t need_bytes = (size_t)CELL_AUDIO_DOWNMIX_FRAMES * (size_t)in_bpf;
    void *new_buf = NULL, *old_buf = NULL;
    if (cur_cap < need_bytes) {
        new_buf = calloc(1, need_bytes);
        if (!new_buf) return 0;
    }

    cell_au_render_callback_struct wrapped = { NULL, NULL };
    int ready = 0;
    pthread_mutex_lock(&cell_audio_lock);
    s = find_tracked_unit(unit);
    if (s && !s->disposing && s->downmix_active) {
        if (new_buf) {
            old_buf = s->downmix_buf;
            s->downmix_buf = new_buf;
            s->downmix_buf_bytes = need_bytes;
            new_buf = NULL;
        }
        if (s->downmix_buf) {
            s->downmix_orig_cb = orig->inputProc;
            s->downmix_orig_refcon = orig->inputProcRefCon;
            s->downmix_max_frames = CELL_AUDIO_DOWNMIX_FRAMES;
            s->downmix_trace_calls = 0;
            s->downmix_trace_front_peak = 0.0f;
            s->downmix_trace_surround_peak = 0.0f;
            s->downmix_trace_out_peak = 0.0f;
            wrapped.inputProc = cell_downmix_render_cb;
            wrapped.inputProcRefCon = s;
            ready = 1;
        }
    }
    pthread_mutex_unlock(&cell_audio_lock);
    free(old_buf);
    free(new_buf);
    if (!ready) return 0;

    OSStatus err = real_unit_set_prop(unit, prop, scope, elem, &wrapped, sizeof(wrapped));
    *out_err = err;
    if (err == 0) {
        pthread_mutex_lock(&cell_audio_lock);
        s = find_tracked_unit(unit);
        if (s && !s->disposing) {
            memcpy(s->callback, &wrapped, sizeof(wrapped));
            s->has_callback = 1;
        }
        pthread_mutex_unlock(&cell_audio_lock);
        if (cell_audio_trace_enabled()) {
            fprintf(stderr, "[cell-audio] downmix armed unit=%p ch=%u mask=0x%x -> 2ch float32\n",
                    unit, in_ch, in_mask);
        }
    }
    return 1;
}

static OSStatus cell_unit_set_prop(void *unit, uint32_t prop, uint32_t scope, uint32_t elem,
                                   const void *data, uint32_t size) {
    OSStatus err = 0;
    if (unit && prop == 8u /* StreamFormat */ && scope == 1u && elem == 0u && data && size == sizeof(cell_asbd)) {
        if (try_configure_downmix_format(unit, prop, scope, elem, (const cell_asbd *)data, &err)) return err;
    } else if (unit && prop == 0x13u /* AudioChannelLayout */ && scope == 1u && elem == 0u) {
        if (try_update_downmix_layout(unit, data, size)) return 0;
    } else if (unit && prop == 0x17u /* SetRenderCallback */ && scope == 1u && elem == 0u &&
               data && size == sizeof(cell_au_render_callback_struct)) {
        if (try_wrap_downmix_callback(unit, prop, scope, elem, (const cell_au_render_callback_struct *)data, &err)) {
            return err;
        }
    }

    err = real_unit_set_prop(unit, prop, scope, elem, data, size);
    if (err != 0 || !unit) return err;
    pthread_mutex_lock(&cell_audio_lock);
    cell_tracked_audio_unit *s = find_tracked_unit(unit);
    if (s && s->subtype != 0x3364656du) {
        if (prop == 0x7d3u /* EnableIO */ && scope == 1 && elem == 1 && data && size == 4 && *(const uint32_t *)data != 0) {
            s->is_input = 1;
        } else if (prop == 2000u /* CurrentDevice */ && scope == 0 && data && size == 4) {
            uint32_t dev = *(const uint32_t *)data;
            uint32_t def = cell_last_default_output ? cell_last_default_output : query_default_output_device();
            if (def) cell_last_default_output = def;
            s->current_device = dev;
            if (!s->is_input && def && dev == def) s->tracks_default = 1;
        } else if (prop == 8u /* StreamFormat */ && scope == 1 && elem == 0 && data && size == 40) {
            s->downmix_active = 0;
            memcpy(s->format, data, 40);
            s->has_format = 1;
        } else if (prop == 0x17u /* SetRenderCallback */ && scope == 1 && elem == 0 && data && size == 16) {
            const cell_au_render_callback_struct *cb = (const cell_au_render_callback_struct *)data;
            s->downmix_orig_cb = NULL;
            s->downmix_orig_refcon = NULL;
            memcpy(s->callback, data, 16);
            s->has_callback = cb->inputProc != NULL ? 1 : 0;
        } else if (prop == 0x13u /* AudioChannelLayout */ && scope == 1 && elem == 0 && data && size > 0 && size <= sizeof(s->layout)) {
            memcpy(s->layout, data, size);
            s->layout_size = size;
            s->has_layout = 1;
        } else if (prop == 0x6673697au /* 'fsiz' */ && scope == 0 && data && size == 4) {
            s->buffer_frames = *(const uint32_t *)data;
            s->has_buffer_frames = 1;
        }
    }
    pthread_mutex_unlock(&cell_audio_lock);
    return err;
}

static OSStatus cell_unit_init(void *unit) {
    OSStatus err = real_unit_init(unit);
    if (err == 0) {
        pthread_mutex_lock(&cell_audio_lock);
        cell_tracked_audio_unit *s = find_tracked_unit(unit);
        if (s) s->initialized = 1;
        pthread_mutex_unlock(&cell_audio_lock);
    }
    return err;
}

static OSStatus cell_output_start(void *unit) {
    OSStatus err = real_output_start(unit);
    if (err == 0) {
        pthread_mutex_lock(&cell_audio_lock);
        cell_tracked_audio_unit *s = find_tracked_unit(unit);
        if (s) s->started = 1;
        pthread_mutex_unlock(&cell_audio_lock);
    }
    return err;
}

static OSStatus cell_output_stop(void *unit) {
    pthread_mutex_lock(&cell_audio_lock);
    cell_tracked_audio_unit *s = find_tracked_unit(unit);
    if (s) s->started = 0;
    pthread_mutex_unlock(&cell_audio_lock);
    return real_output_stop(unit);
}

static void bridge_coreaudio_output(const struct mach_header_64 *header, intptr_t slide, const char *path) {
    static int bridged;
    if (bridged) return;
    void *module = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
    if (!module) return;
    real_audio_get_prop = (audio_get_prop_fn)dlsym(module, "AudioObjectGetPropertyData");
    real_audio_get_size = (audio_get_size_fn)dlsym(module, "AudioObjectGetPropertyDataSize");
    real_audio_add_listener = (audio_listener_fn)dlsym(RTLD_DEFAULT, "AudioObjectAddPropertyListener");
    real_comp_new = (comp_new_fn)dlsym(module, "AudioComponentInstanceNew");
    real_comp_dispose = (comp_dispose_fn)dlsym(module, "AudioComponentInstanceDispose");
    real_comp_get_desc = (comp_desc_fn)dlsym(RTLD_DEFAULT, "AudioComponentGetDescription");
    real_unit_set_prop = (unit_set_prop_fn)dlsym(module, "AudioUnitSetProperty");
    real_unit_init = (unit_lifecycle_fn)dlsym(module, "AudioUnitInitialize");
    real_unit_uninit = (unit_lifecycle_fn)dlsym(RTLD_DEFAULT, "AudioUnitUninitialize");
    real_output_start = (unit_lifecycle_fn)dlsym(module, "AudioOutputUnitStart");
    real_output_stop = (unit_lifecycle_fn)dlsym(module, "AudioOutputUnitStop");
    dlclose(module);
    if (!real_audio_get_prop || !real_audio_get_size || !real_audio_add_listener || !real_comp_new
        || !real_comp_dispose || !real_comp_get_desc || !real_unit_set_prop || !real_unit_init
        || !real_unit_uninit || !real_output_start || !real_output_stop) return;
    bridged = 1;

    rebind_import(header, slide, "_AudioObjectGetPropertyData", (void *)cell_audio_get_prop);
    rebind_import(header, slide, "_AudioObjectGetPropertyDataSize", (void *)cell_audio_get_size);
    rebind_import(header, slide, "_AudioComponentInstanceNew", (void *)cell_comp_new);
    rebind_import(header, slide, "_AudioComponentInstanceDispose", (void *)cell_comp_dispose);
    rebind_import(header, slide, "_AudioUnitSetProperty", (void *)cell_unit_set_prop);
    rebind_import(header, slide, "_AudioUnitInitialize", (void *)cell_unit_init);
    rebind_import(header, slide, "_AudioOutputUnitStart", (void *)cell_output_start);
    rebind_import(header, slide, "_AudioOutputUnitStop", (void *)cell_output_stop);
}

/* ---- Bounded exit teardown for Wine processes ----
 * After NtTerminateProcess(0) stops every sibling thread, ntdll.so tears down PE DLLs and
 * invokes libc exit(), running atexit handlers such as MoltenVK's dispatch_sync pipeline-cache
 * flush. If another queue was torn down or wedged mid-submit, exit() hangs indefinitely. Arm
 * a 5-second watchdog on ExitProcess's NtTerminateProcess passes and on ntdll's _exit(). */
typedef void (*libc_exit_fn)(int);
typedef int (*nt_terminate_process_fn)(void *, int);
typedef struct {
    void **ServiceTable;
    uint64_t *CounterTable;
    uint64_t ServiceLimit;
    uint8_t *ArgumentTable;
} cell_ksdt;
static libc_exit_fn real_libc_exit;
static nt_terminate_process_fn real_nt_terminate_process;
static volatile int cell_exit_in_progress;

static void *wine_exit_watchdog(void *arg) {
    int status = (int)(intptr_t)arg;
    struct timespec ts = { 5, 0 };
    nanosleep(&ts, NULL);
    _exit(status);
}

static void arm_wine_exit_watchdog(int status) {
    if (__sync_bool_compare_and_swap(&cell_exit_in_progress, 0, 1)) {
        pthread_t thread;
        pthread_attr_t attr;
        if (pthread_attr_init(&attr) == 0) {
            pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
            pthread_create(&thread, &attr, wine_exit_watchdog, (void *)(intptr_t)status);
            pthread_attr_destroy(&attr);
        }
    }
}

static void cell_wine_exit(int status) {
    arm_wine_exit_watchdog(status);
    if (real_libc_exit) real_libc_exit(status);
    _exit(status);
}

static int cell_nt_terminate_process(void *handle, int status) {
    if (!handle || handle == (void *)(intptr_t)-1) {
        arm_wine_exit_watchdog(status);
    }
    return real_nt_terminate_process(handle, status);
}

static void bridge_wine_exit(const struct mach_header_64 *header, intptr_t slide, const char *path) {
    static int bridged;
    if (bridged) return;
    if (!real_libc_exit) real_libc_exit = (libc_exit_fn)dlsym(RTLD_DEFAULT, "exit");
    if (!real_libc_exit) return;
    bridged = 1;
    rebind_import(header, slide, "_exit", (void *)cell_wine_exit);

    void *module = path ? dlopen(path, RTLD_LAZY | RTLD_NOLOAD) : NULL;
    if (!module) return;
    cell_ksdt *ksdt = (cell_ksdt *)dlsym(module, "KeServiceDescriptorTable");
    void *orig = dlsym(module, "NtTerminateProcess");
    dlclose(module);
    if (!ksdt || !orig || !ksdt->ServiceTable || ksdt->ServiceLimit == 0 || ksdt->ServiceLimit > 4096) return;
    for (uint64_t i = 0; i < ksdt->ServiceLimit; i++) {
        if (ksdt->ServiceTable[i] != orig) continue;
        if (make_writable(&ksdt->ServiceTable[i], sizeof(void *))) {
            real_nt_terminate_process = (nt_terminate_process_fn)orig;
            ksdt->ServiceTable[i] = (void *)cell_nt_terminate_process;
        }
        break;
    }
}

static void on_runtime_image(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (header->magic != MH_MAGIC_64 || !dladdr(header, &info) || !info.dli_fname) return;
    size_t length = strlen(info.dli_fname);
    if (length >= 9 && strcmp(info.dli_fname + length - 9, "/ntdll.so") == 0) {
        bridge_wine_exit((const void *)header, slide, info.dli_fname);
        return;
    }
    if (length >= 17 && strcmp(info.dli_fname + length - 17, "/winecoreaudio.so") == 0) {
        bridge_coreaudio_output((const void *)header, slide, info.dli_fname);
    }
}

static void on_image(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (header->magic != MH_MAGIC_64 || !dladdr(header, &info) || !info.dli_fname) return;
    size_t length = strlen(info.dli_fname);
    if (length >= 17 && strcmp(info.dli_fname + length - 17, "/winegstreamer.so") == 0) {
        bridge_media_queues((const void *)header, slide, info.dli_fname);
        return;
    }
    if (length < 10 || strcmp(info.dli_fname + length - 10, "/win32u.so") != 0) return;
    INPUT_TRACE("Cell loaded win32u\n");
    rebind_import((const void *)header, slide, "_dlopen", (void *)cell_dlopen);
    if (gpu_vendor || vulkan_vram_budget_mb) rebind_dlsym((const void *)header, slide);
#if defined(__x86_64__)
    bridge_pointer_input((const void *)header, slide);
#endif
}

static uint64_t parse_vram_budget_mb(const char *env_name, uint64_t min_mb, uint64_t max_mb) {
    const char *budget = getenv(env_name);
    if (!budget || !*budget) return 0;
    if (strcasecmp(budget, "auto") == 0) {
        uint64_t mem = 0;
        size_t len = sizeof(mem);
        if (sysctlbyname("hw.memsize", &mem, &len, NULL, 0) != 0 || mem == 0) return 0;
        uint64_t total_mib = mem / (1024ULL * 1024ULL);
        if (total_mib <= 16384ULL) return 4096ULL;
        if (total_mib <= 24576ULL) return 6144ULL;
        if (total_mib <= 32768ULL) return 8192ULL;
        uint64_t scaled = (total_mib * 45ULL) / 100ULL;
        if (scaled < 8192ULL) scaled = 8192ULL;
        if (scaled > max_mb) scaled = max_mb;
        return scaled;
    }
    char *end = NULL;
    unsigned long val = strtoul(budget, &end, 10);
    if (!end || *end || val == 0) return 0;
    if (val < min_mb) val = (unsigned long)min_mb;
    if (val > max_mb) val = (unsigned long)max_mb;
    return (uint64_t)val;
}

static void present_vulkan_gpu(void) {
    const char *choice = getenv("CELL_VULKAN_GPU");
    unsigned vendor, device, driver;
    if (choice && strcasecmp(choice, "apple") == 0) gpu_vendor = 0;
    else if (choice && sscanf(choice, "%x:%x:%x", &vendor, &device, &driver) == 3) { gpu_vendor = vendor; gpu_device = device; gpu_driver = driver; }

    vulkan_vram_budget_mb = parse_vram_budget_mb("CELL_VULKAN_VRAM_BUDGET_MB", 1024ULL, 65536ULL);
    _dyld_register_func_for_add_image(on_image);
}

/* ---- D3DMetal VRAM budget & SDR/HDR guard on unified memory ----
 * 1) D3DMetal sets DedicatedVideoMemory and SharedSystemMemory to [MTLDevice recommendedMaxWorkingSetSize]
 *    (~12.1 GB each on a 16 GB Mac) and never lowers QueryVideoMemoryInfo().Budget under memory pressure.
 *    Clamp both initial adapter sizing and live QueryVideoMemoryInfo() budgets so D3D12 titles trim assets
 *    before macOS Jetsam terminates them.
 * 2) D3DMetal unconditionally advertises HDR10 support whenever NSScreen reports potential EDR headroom > 1.0
 *    (true even on SDR-only Liquid Retina Air displays, where maximumReferenceExtendedDynamicRange == 0.0 and
 *    maximumExtendedDynamicRange == 1.0), causing titles like Forza Horizon 5 to blow out highlights. Clamp
 *    DXGI/NVAPI/CAMetalLayer HDR to SDR unless the display supports true reference/active HDR or forced. */
static uint64_t d3dmetal_vram_budget_mb = 0;
static uint64_t d3dmetal_shared_budget_mb = 0;
static int d3dmetal_hdr_disabled = 0;
static int d3dmetal_frame_stats_enabled = 0;
static int d3dmetal_qos_guard_enabled = 0;
static uint64_t (*original_recommended_max_working_set_size)(id, SEL);
static void (*original_set_wants_edr)(id, SEL, BOOL);

static uint64_t cell_recommended_max_working_set_size(id device, SEL selector) {
    uint64_t actual = original_recommended_max_working_set_size(device, selector);
    if (!d3dmetal_vram_budget_mb) return actual;
    uint64_t cap = d3dmetal_vram_budget_mb * 1024ULL * 1024ULL;
    return actual > cap ? cap : actual;
}

static void install_metal_working_set_cap(void) {
    void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    if (!metal) return;
    typedef id (*create_device_fn)(void);
    create_device_fn create_device = (create_device_fn)dlsym(metal, "MTLCreateSystemDefaultDevice");
    dlclose(metal);
    if (!create_device) return;
    id device = create_device();
    if (!device) return;
    Class cls = object_getClass(device);
    Method method = cls ? class_getInstanceMethod(cls, sel("recommendedMaxWorkingSetSize")) : NULL;
    if (method && !original_recommended_max_working_set_size) {
        IMP imp = method_getImplementation(method);
        if (imp != (IMP)cell_recommended_max_working_set_size) {
            original_recommended_max_working_set_size = (uint64_t (*)(id, SEL))imp;
            method_setImplementation(method, (IMP)cell_recommended_max_working_set_size);
        }
    }
    ((void (*)(id, SEL))objc_msgSend)(device, sel("release"));
}

static void cell_set_wants_edr(id layer, SEL selector, BOOL wants) {
    original_set_wants_edr(layer, selector, d3dmetal_hdr_disabled ? NO : wants);
}

static void install_metal_hdr_guard(void) {
    dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY | RTLD_LOCAL);
    Class layer = objc_getClass("CAMetalLayer");
    Method setter = layer ? class_getInstanceMethod(layer, sel("setWantsExtendedDynamicRangeContent:")) : NULL;
    if (setter && !original_set_wants_edr) {
        IMP imp = method_getImplementation(setter);
        if (imp != (IMP)cell_set_wants_edr) {
            original_set_wants_edr = (void (*)(id, SEL, BOOL))imp;
            method_setImplementation(setter, (IMP)cell_set_wants_edr);
        }
    }
}

static int display_supports_true_hdr(void) {
    dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_LAZY | RTLD_LOCAL);
    Class screenClass = objc_getClass("NSScreen");
    if (!screenClass) return 1;
    id screens = sendObject((id)screenClass, "screens");
    long count = screens ? ((long (*)(id, SEL))objc_msgSend)(screens, sel("count")) : 0;
    if (count <= 0) {
        id mainScreen = sendObject((id)screenClass, "mainScreen");
        if (!mainScreen) return 1;
        double ref = responds(mainScreen, "maximumReferenceExtendedDynamicRangeColorComponentValue")
            ? ((double (*)(id, SEL))objc_msgSend)(mainScreen, sel("maximumReferenceExtendedDynamicRangeColorComponentValue")) : 0.0;
        double cur = responds(mainScreen, "maximumExtendedDynamicRangeColorComponentValue")
            ? ((double (*)(id, SEL))objc_msgSend)(mainScreen, sel("maximumExtendedDynamicRangeColorComponentValue")) : 1.0;
        return ref > 1.0 || cur > 1.25;
    }
    for (long i = 0; i < count; i++) {
        id screen = ((id (*)(id, SEL, long))objc_msgSend)(screens, sel("objectAtIndex:"), i);
        double ref = responds(screen, "maximumReferenceExtendedDynamicRangeColorComponentValue")
            ? ((double (*)(id, SEL))objc_msgSend)(screen, sel("maximumReferenceExtendedDynamicRangeColorComponentValue")) : 0.0;
        double cur = responds(screen, "maximumExtendedDynamicRangeColorComponentValue")
            ? ((double (*)(id, SEL))objc_msgSend)(screen, sel("maximumExtendedDynamicRangeColorComponentValue")) : 1.0;
        if (ref > 1.0 || cur > 1.25) return 1;
    }
    return 0;
}

#if defined(__x86_64__)
typedef struct {
    uint64_t Budget;
    uint64_t CurrentUsage;
    uint64_t AvailableForReservation;
    uint64_t CurrentReservation;
} cell_dxgi_video_memory_info;
_Static_assert(sizeof(cell_dxgi_video_memory_info) == 32 && offsetof(cell_dxgi_video_memory_info, CurrentUsage) == 8,
               "DXGI_QUERY_VIDEO_MEMORY_INFO layout");

typedef struct {
    void *iface;
    uint32_t node_index;
    uint32_t segment_group; /* 0 = LOCAL, 1 = NON_LOCAL */
    cell_dxgi_video_memory_info *info;
    int32_t result;
} cell_dxgi_query_vmem_params;
_Static_assert(offsetof(cell_dxgi_query_vmem_params, node_index) == 8
               && offsetof(cell_dxgi_query_vmem_params, segment_group) == 12
               && offsetof(cell_dxgi_query_vmem_params, info) == 16
               && offsetof(cell_dxgi_query_vmem_params, result) == 24,
               "DXGIAdapter_QueryVideoMemoryInfo_params layout");

typedef struct {
    uint16_t DeviceName[32];
    int32_t DesktopCoordinates[4];
    int32_t AttachedToDesktop;
    uint32_t Rotation;
    void *Monitor;
    uint32_t BitsPerColor;
    uint32_t ColorSpace;
    float RedPrimary[2];
    float GreenPrimary[2];
    float BluePrimary[2];
    float WhitePoint[2];
    float MinLuminance;
    float MaxLuminance;
    float MaxFullFrameLuminance;
} cell_dxgi_output_desc1;
_Static_assert(sizeof(cell_dxgi_output_desc1) == 0x98
               && offsetof(cell_dxgi_output_desc1, BitsPerColor) == 0x60
               && offsetof(cell_dxgi_output_desc1, ColorSpace) == 0x64
               && offsetof(cell_dxgi_output_desc1, MinLuminance) == 0x88
               && offsetof(cell_dxgi_output_desc1, MaxLuminance) == 0x8c
               && offsetof(cell_dxgi_output_desc1, MaxFullFrameLuminance) == 0x90,
               "DXGI_OUTPUT_DESC1 layout");

typedef struct {
    void *iface;
    cell_dxgi_output_desc1 *desc;
    int32_t result;
} cell_dxgi_output_get_desc1_params;
_Static_assert(offsetof(cell_dxgi_output_get_desc1_params, desc) == 8
               && offsetof(cell_dxgi_output_get_desc1_params, result) == 16,
               "DXGIOutput_GetDesc1_params layout");

typedef struct {
    void *iface;
    uint32_t color_space;
    uint32_t *support;
    int32_t result;
} cell_dxgi_check_colorspace_params;
_Static_assert(offsetof(cell_dxgi_check_colorspace_params, color_space) == 8
               && offsetof(cell_dxgi_check_colorspace_params, support) == 16
               && offsetof(cell_dxgi_check_colorspace_params, result) == 24,
               "DXGISwapChain_CheckColorSpaceSupport_params layout");

typedef struct {
    void *iface;
    uint32_t color_space;
    int32_t result;
} cell_dxgi_set_colorspace1_params;
_Static_assert(offsetof(cell_dxgi_set_colorspace1_params, color_space) == 8
               && offsetof(cell_dxgi_set_colorspace1_params, result) == 12,
               "DXGISwapChain_SetColorSpace1_params layout");

typedef struct {
    uint32_t PresentCount;
    uint32_t PresentRefreshCount;
    uint32_t SyncRefreshCount;
    uint32_t reserved0;
    int64_t SyncQPCTime;
    int64_t SyncGPUTime;
} cell_dxgi_frame_statistics;
_Static_assert(sizeof(cell_dxgi_frame_statistics) == 32
               && offsetof(cell_dxgi_frame_statistics, SyncQPCTime) == 16
               && offsetof(cell_dxgi_frame_statistics, SyncGPUTime) == 24,
               "DXGI_FRAME_STATISTICS layout");

typedef struct {
    void *iface;
    uint32_t sync_interval;
    uint32_t flags;
    int32_t result;
} cell_dxgi_present_params;
_Static_assert(offsetof(cell_dxgi_present_params, sync_interval) == 8
               && offsetof(cell_dxgi_present_params, flags) == 12
               && offsetof(cell_dxgi_present_params, result) == 16,
               "DXGISwapChain_Present_params layout");

typedef struct {
    void *iface;
    uint32_t sync_interval;
    uint32_t flags;
    const void *present_params;
    int32_t result;
} cell_dxgi_present1_params;
_Static_assert(offsetof(cell_dxgi_present1_params, sync_interval) == 8
               && offsetof(cell_dxgi_present1_params, flags) == 12
               && offsetof(cell_dxgi_present1_params, present_params) == 16
               && offsetof(cell_dxgi_present1_params, result) == 24,
               "DXGISwapChain_Present1_params layout");

typedef struct {
    void *iface;
    cell_dxgi_frame_statistics *stats;
    int32_t result;
} cell_dxgi_get_frame_statistics_params;
_Static_assert(offsetof(cell_dxgi_get_frame_statistics_params, stats) == 8
               && offsetof(cell_dxgi_get_frame_statistics_params, result) == 16,
               "DXGISwapChain_GetFrameStatistics_params layout");

typedef int (*dxgi_unpack_fn)(cell_dxgi_query_vmem_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_vtable_query_fn)(void *, uint32_t, uint32_t, cell_dxgi_video_memory_info *);
typedef int (*dxgi_output_desc1_unpack_fn)(cell_dxgi_output_get_desc1_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_output_desc1_vtable_fn)(void *, cell_dxgi_output_desc1 *);
typedef int (*dxgi_check_cs_unpack_fn)(cell_dxgi_check_colorspace_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_check_cs_vtable_fn)(void *, uint32_t, uint32_t *);
typedef int (*dxgi_set_cs1_unpack_fn)(cell_dxgi_set_colorspace1_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_set_cs1_vtable_fn)(void *, uint32_t);
typedef int (*dxgi_present_unpack_fn)(cell_dxgi_present_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_present_vtable_fn)(void *, uint32_t, uint32_t);
typedef int (*dxgi_present1_unpack_fn)(cell_dxgi_present1_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_present1_vtable_fn)(void *, uint32_t, uint32_t, const void *);
typedef int (*dxgi_frame_stats_unpack_fn)(cell_dxgi_get_frame_statistics_params *);
typedef int32_t (__attribute__((ms_abi)) *dxgi_frame_stats_vtable_fn)(void *, cell_dxgi_frame_statistics *);
typedef void *(__attribute__((ms_abi)) *nvapi_query_fn)(uint32_t);

static dxgi_unpack_fn real_dxgi_query_unpack;
static dxgi_vtable_query_fn real_dxgi_query_vtable;
static dxgi_output_desc1_unpack_fn real_dxgi_output_desc1_unpack;
static dxgi_output_desc1_vtable_fn real_dxgi_output_desc1_vtable;
static dxgi_check_cs_unpack_fn real_dxgi_check_cs_unpack;
static dxgi_check_cs_vtable_fn real_dxgi_check_cs_vtable;
static dxgi_set_cs1_unpack_fn real_dxgi_set_cs1_unpack;
static dxgi_set_cs1_vtable_fn real_dxgi_set_cs1_vtable;
static dxgi_present_unpack_fn real_dxgi_present_unpack;
static dxgi_present_vtable_fn real_dxgi_present_vtable;
static dxgi_present1_unpack_fn real_dxgi_present1_unpack;
static dxgi_present1_vtable_fn real_dxgi_present1_vtable;
static dxgi_frame_stats_unpack_fn real_dxgi_frame_stats_unpack;
static dxgi_frame_stats_vtable_fn real_dxgi_frame_stats_vtable;
static nvapi_query_fn real_nvapi_query_interface;

static volatile int64_t last_present_qpc = 0;
static volatile uint64_t frame_stats_log_count = 0;

static int64_t current_wine_qpc(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    __uint128_t ns = ((__uint128_t)mach_continuous_time() * tb.numer) / tb.denom;
    return (int64_t)(ns / 100ULL);
}

static void record_present_qpc_if_needed(uint32_t flags) {
    if (!d3dmetal_frame_stats_enabled || (flags & 1u) != 0u) return;
    __atomic_store_n(&last_present_qpc, current_wine_qpc(), __ATOMIC_RELEASE);
}

static void fill_frame_statistics_qpc(cell_dxgi_frame_statistics *stats) {
    if (!stats || !d3dmetal_frame_stats_enabled) return;
    int64_t qpc = __atomic_load_n(&last_present_qpc, __ATOMIC_ACQUIRE);
    if (!qpc) qpc = current_wine_qpc();
    stats->SyncQPCTime = qpc;
    const char *dbg = getenv("CELL_FRAME_STATS_DEBUG");
    if (dbg && strcmp(dbg, "1") == 0) {
        uint64_t n = __atomic_add_fetch(&frame_stats_log_count, 1, __ATOMIC_RELAXED);
        if (n <= 5ULL || (n % 300ULL) == 0ULL) {
            fprintf(stderr, "[frame_stats] call #%llu PresentCount=%u SyncQPCTime=%lld\n",
                    (unsigned long long)n, stats->PresentCount, (long long)stats->SyncQPCTime);
        }
    }
}

static int cell_dxgi_present_unpack(cell_dxgi_present_params *params) {
    int status = real_dxgi_present_unpack(params);
    if (status == 0 && params && params->result >= 0) record_present_qpc_if_needed(params->flags);
    return status;
}

__attribute__((ms_abi))
static int32_t cell_dxgi_present_vtable(void *iface, uint32_t sync_interval, uint32_t flags) {
    int32_t hr = real_dxgi_present_vtable(iface, sync_interval, flags);
    if (hr >= 0) record_present_qpc_if_needed(flags);
    return hr;
}

static int cell_dxgi_present1_unpack(cell_dxgi_present1_params *params) {
    int status = real_dxgi_present1_unpack(params);
    if (status == 0 && params && params->result >= 0) record_present_qpc_if_needed(params->flags);
    return status;
}

__attribute__((ms_abi))
static int32_t cell_dxgi_present1_vtable(void *iface, uint32_t sync_interval, uint32_t flags, const void *present_params) {
    int32_t hr = real_dxgi_present1_vtable(iface, sync_interval, flags, present_params);
    if (hr >= 0) record_present_qpc_if_needed(flags);
    return hr;
}

static int cell_dxgi_get_frame_stats_unpack(cell_dxgi_get_frame_statistics_params *params) {
    int status = real_dxgi_frame_stats_unpack(params);
    if (status == 0 && params && params->result >= 0 && params->stats) fill_frame_statistics_qpc(params->stats);
    return status;
}

__attribute__((ms_abi))
static int32_t cell_dxgi_get_frame_stats_vtable(void *iface, cell_dxgi_frame_statistics *stats) {
    int32_t hr = real_dxgi_frame_stats_vtable(iface, stats);
    if (hr >= 0 && stats) fill_frame_statistics_qpc(stats);
    return hr;
}

static void clamp_dxgi_output_desc1_sdr(cell_dxgi_output_desc1 *desc) {
    if (!desc || !d3dmetal_hdr_disabled) return;
    desc->BitsPerColor = 8;
    desc->ColorSpace = 0; /* DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 */
    desc->MinLuminance = 0.0f;
    desc->MaxLuminance = 250.0f;
    desc->MaxFullFrameLuminance = 250.0f;
}

static int cell_dxgi_output_desc1_unpack(cell_dxgi_output_get_desc1_params *params) {
    int status = real_dxgi_output_desc1_unpack(params);
    if (status == 0 && params && params->result >= 0 && params->desc) {
        clamp_dxgi_output_desc1_sdr(params->desc);
    }
    return status;
}

__attribute__((ms_abi))
static int32_t cell_dxgi_output_desc1_vtable(void *iface, cell_dxgi_output_desc1 *desc) {
    int32_t hr = real_dxgi_output_desc1_vtable(iface, desc);
    if (hr >= 0 && desc) clamp_dxgi_output_desc1_sdr(desc);
    return hr;
}

static int cell_dxgi_check_cs_unpack(cell_dxgi_check_colorspace_params *params) {
    if (d3dmetal_hdr_disabled && params && params->color_space != 0) {
        if (params->support) *params->support = 0;
        params->result = 0;
        return 0;
    }
    return real_dxgi_check_cs_unpack(params);
}

__attribute__((ms_abi))
static int32_t cell_dxgi_check_cs_vtable(void *iface, uint32_t color_space, uint32_t *support) {
    if (d3dmetal_hdr_disabled && color_space != 0) {
        if (support) *support = 0;
        return 0;
    }
    return real_dxgi_check_cs_vtable(iface, color_space, support);
}

static int cell_dxgi_set_cs1_unpack(cell_dxgi_set_colorspace1_params *params) {
    if (d3dmetal_hdr_disabled && params && params->color_space != 0) {
        params->color_space = 0;
    }
    return real_dxgi_set_cs1_unpack(params);
}

__attribute__((ms_abi))
static int32_t cell_dxgi_set_cs1_vtable(void *iface, uint32_t color_space) {
    if (d3dmetal_hdr_disabled && color_space != 0) color_space = 0;
    return real_dxgi_set_cs1_vtable(iface, color_space);
}

__attribute__((ms_abi))
static void *cell_nvapi_query_interface(uint32_t id) {
    if (d3dmetal_hdr_disabled) {
        switch (id) {
        case 0x84f2a8dfu: /* NvAPI_Disp_GetHdrCapabilities */
        case 0x351da224u: /* NvAPI_Disp_HdrColorControl */
        case 0x473b6cafu: /* NvAPI_Disp_SetSourceColorSpace */
        case 0x905eb63bu: /* NvAPI_Disp_SetSourceHdrMetadata */
        case 0xdd6da362u: /* NvAPI_Disp_SetHdrToneMapping */
            return NULL;
        }
    }
    return real_nvapi_query_interface ? real_nvapi_query_interface(id) : NULL;
}

static void *cell_d3dmetal_dlsym(void *handle, const char *name) {
    void *fn = dlsym(handle, name);
    if (d3dmetal_hdr_disabled && fn && name && strcmp(name, "nvapi_QueryInterface") == 0) {
        if (fn != (void *)cell_nvapi_query_interface) real_nvapi_query_interface = (nvapi_query_fn)fn;
        return (void *)cell_nvapi_query_interface;
    }
    return fn;
}

static void clamp_dxgi_video_memory_info(uint32_t segment_group, cell_dxgi_video_memory_info *info) {
    if (!info || !d3dmetal_vram_budget_mb || segment_group > 1u) return;
    int32_t pressure = 1;
    uint64_t phys_footprint = current_phys_footprint_and_pressure(&pressure);
    uint64_t base_cap = ((segment_group == 0u) ? d3dmetal_vram_budget_mb : d3dmetal_shared_budget_mb) * 1024ULL * 1024ULL;
    uint64_t effective_cap = base_cap;
    if (segment_group == 0u) {
        effective_cap = dynamic_local_vram_cap(base_cap, phys_footprint, info->CurrentUsage, pressure);
    } else if (pressure >= 4) {
        uint64_t relief = 1024ULL << 20;
        if (relief < effective_cap) effective_cap = relief;
    } else if (pressure >= 2) {
        uint64_t relief = (base_cap * 75ULL) / 100ULL;
        if (relief < effective_cap) effective_cap = relief;
    }
    if (info->Budget > effective_cap) info->Budget = effective_cap;
    if (info->AvailableForReservation > info->Budget / 2ULL) info->AvailableForReservation = info->Budget / 2ULL;
}

static int cell_dxgi_query_vmem_unpack(cell_dxgi_query_vmem_params *params) {
    int status = real_dxgi_query_unpack(params);
    if (status == 0 && params && params->result >= 0 && params->info) {
        clamp_dxgi_video_memory_info(params->segment_group, params->info);
    }
    return status;
}

__attribute__((ms_abi))
static int32_t cell_dxgi_query_vmem_vtable(void *iface, uint32_t node_index, uint32_t segment_group,
                                           cell_dxgi_video_memory_info *info) {
    int32_t hr = real_dxgi_query_vtable(iface, node_index, segment_group, info);
    if (hr >= 0 && info) clamp_dxgi_video_memory_info(segment_group, info);
    return hr;
}

static void patch_table_slot(void **table, size_t index, void *replacement, void **saved_original) {
    if (!table || !table[index] || table[index] == replacement) return;
    if (!make_writable(&table[index], sizeof(void *))) return;
    *saved_original = table[index];
    table[index] = replacement;
}

static int path_ends_with(const char *path, const char *suffix) {
    size_t plen = strlen(path), slen = strlen(suffix);
    return plen >= slen && strcmp(path + plen - slen, suffix) == 0;
}

/* ---- D3DMetal host QoS / TSD slot guard on macOS ----
 * Highball Wine 11 mirrors TEB->Tib.FiberData into %gs:0x20 while PE code executes (0008/0009),
 * overwriting macOS's pthread QoS slot (saved in TEB+0x340 as host_qos). When D3DMetal transitions
 * directly from a PE fiber thread into Metal/libdispatch without crossing Wine's syscall dispatcher,
 * _dispatch_block_invoke_direct reads the Windows fiber pointer from %gs:0x20 as a QoS/voucher
 * pointer, causing _dispatch_set_priority_and_voucher_slow to fault and trap RtlUnwindEx in a loop.
 * Rebind D3DMetal/libd3dshared native entrypoints to temporarily restore host_qos (%gs:0x20) and
 * host_slot13 (%gs:0x68) across native execution, then restore PE slots on return. */
typedef void *(*d3dm_autorelease_push_fn)(void);
typedef void (*d3dm_autorelease_pop_fn)(void *);
typedef void (*d3dm_dispatch_sync_fn)(dispatch_queue_t, dispatch_block_t);
typedef void (*d3dm_dispatch_async_fn)(dispatch_queue_t, dispatch_block_t);
typedef void (*d3dm_dispatch_apply_fn)(size_t, dispatch_queue_t, void (^)(size_t));
typedef void (*d3dm_dispatch_once_fn)(dispatch_once_t *, dispatch_block_t);
typedef void (*d3dm_dispatch_activate_fn)(dispatch_object_t);
typedef int (*d3dm_pthread_create_fn)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);

static d3dm_autorelease_push_fn real_d3dm_autorelease_push;
static d3dm_autorelease_pop_fn real_d3dm_autorelease_pop;
static d3dm_dispatch_sync_fn real_d3dm_dispatch_sync;
static d3dm_dispatch_async_fn real_d3dm_dispatch_async;
static d3dm_dispatch_apply_fn real_d3dm_dispatch_apply;
static d3dm_dispatch_once_fn real_d3dm_dispatch_once;
static d3dm_dispatch_activate_fn real_d3dm_dispatch_activate;
static d3dm_pthread_create_fn real_d3dm_pthread_create;

typedef struct {
    uint64_t teb;
    uint32_t depth;
    uint8_t swapped_qos;
    uint8_t swapped_slot13;
} cell_d3dm_gs_tls;

static _Thread_local cell_d3dm_gs_tls cell_d3dm_tls;
static volatile uint64_t d3dm_qos_swap_count;

static inline uint64_t cell_read_gs64_20(void) {
    uint64_t v;
    __asm__ volatile("movq %%gs:0x20, %0" : "=r"(v));
    return v;
}

static inline uint64_t cell_read_gs64_30(void) {
    uint64_t v;
    __asm__ volatile("movq %%gs:0x30, %0" : "=r"(v));
    return v;
}

static inline uint64_t cell_read_gs64_60(void) {
    uint64_t v;
    __asm__ volatile("movq %%gs:0x60, %0" : "=r"(v));
    return v;
}

static inline uint64_t cell_read_gs64_68(void) {
    uint64_t v;
    __asm__ volatile("movq %%gs:0x68, %0" : "=r"(v));
    return v;
}

static inline void cell_write_gs64_20(uint64_t v) {
    __asm__ volatile("movq %0, %%gs:0x20" :: "r"(v) : "memory");
}

static inline void cell_write_gs64_68(uint64_t v) {
    __asm__ volatile("movq %0, %%gs:0x68" :: "r"(v) : "memory");
}

static int d3dm_qos_trace_enabled(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *env = getenv("CELL_D3DMETAL_QOS_GUARD_TRACE");
        cached = (env && !strcmp(env, "1")) ? 1 : 0;
    }
    return cached;
}

static void cell_d3dm_gs_enter(void) {
    if (!d3dmetal_qos_guard_enabled) return;
    cell_d3dm_gs_tls *tls = &cell_d3dm_tls;
    if (tls->depth == 0u) {
        uint64_t teb = cell_read_gs64_30();
        if (teb >= 0x10000ULL && (teb & 0xfffULL) == 0ULL &&
            *(const uint64_t *)(uintptr_t)(teb + 0x30u) == teb &&
            *(const uint64_t *)(uintptr_t)(teb + 0x60u) == cell_read_gs64_60()) {
            uint64_t host_qos = *(const uint64_t *)(uintptr_t)(teb + 0x340u);
            uint64_t fiber = *(const uint64_t *)(uintptr_t)(teb + 0x20u);
            uint64_t cur_gs20 = cell_read_gs64_20();
            if ((host_qos >> 32) == 0ULL && (host_qos & 0xffULL) == 0xffULL &&
                cur_gs20 == fiber && cur_gs20 != host_qos) {
                tls->teb = teb;
                tls->swapped_qos = 1;
                cell_write_gs64_20(host_qos);

                uint64_t host_slot13 = *(const uint64_t *)(uintptr_t)(teb + 0x348u);
                uint64_t cur_gs68 = cell_read_gs64_68();
                if (host_slot13 > 0x100000000ULL && (cur_gs68 >> 32) == 0ULL) {
                    *(uint32_t *)(uintptr_t)(teb + 0x68u) = (uint32_t)cur_gs68;
                    cell_write_gs64_68(host_slot13);
                    tls->swapped_slot13 = 1;
                }
                if (d3dm_qos_trace_enabled()) {
                    uint64_t n = __atomic_add_fetch(&d3dm_qos_swap_count, 1ULL, __ATOMIC_RELAXED);
                    if (n <= 8ULL || (n % 50000ULL) == 0ULL) {
                        fprintf(stderr,
                                "[cell-d3dm-qos] swap#%llu teb=0x%llx fiber=0x%llx -> host_qos=0x%llx slot13=%u\n",
                                (unsigned long long)n, (unsigned long long)teb,
                                (unsigned long long)fiber, (unsigned long long)host_qos,
                                (unsigned)tls->swapped_slot13);
                    }
                }
            }
        }
    } else if (tls->swapped_qos && tls->teb) {
        uint64_t host_qos = *(const uint64_t *)(uintptr_t)(tls->teb + 0x340u);
        if (cell_read_gs64_20() != host_qos) cell_write_gs64_20(host_qos);
        if (tls->swapped_slot13) {
            uint64_t host_slot13 = *(const uint64_t *)(uintptr_t)(tls->teb + 0x348u);
            if (cell_read_gs64_68() != host_slot13) cell_write_gs64_68(host_slot13);
        }
    }
    tls->depth++;
}

static void cell_d3dm_gs_leave(void) {
    cell_d3dm_gs_tls *tls = &cell_d3dm_tls;
    if (tls->depth == 0u) return;
    tls->depth--;
    if (tls->depth == 0u && tls->swapped_qos) {
        uint64_t teb = tls->teb;
        cell_write_gs64_20(*(const uint64_t *)(uintptr_t)(teb + 0x20u));
        if (tls->swapped_slot13) {
            cell_write_gs64_68((uint64_t)*(const uint32_t *)(uintptr_t)(teb + 0x68u));
        }
        tls->swapped_qos = 0;
        tls->swapped_slot13 = 0;
        tls->teb = 0;
    }
}

static void *cell_d3dm_autorelease_push(void) {
    cell_d3dm_gs_enter();
    return real_d3dm_autorelease_push ? real_d3dm_autorelease_push() : NULL;
}

static void cell_d3dm_autorelease_pop(void *pool) {
    if (real_d3dm_autorelease_pop) real_d3dm_autorelease_pop(pool);
    cell_d3dm_gs_leave();
}

static void cell_d3dm_dispatch_sync(dispatch_queue_t q, dispatch_block_t block) {
    cell_d3dm_gs_enter();
    if (real_d3dm_dispatch_sync) real_d3dm_dispatch_sync(q, block);
    cell_d3dm_gs_leave();
}

static void cell_d3dm_dispatch_async(dispatch_queue_t q, dispatch_block_t block) {
    cell_d3dm_gs_enter();
    if (real_d3dm_dispatch_async) real_d3dm_dispatch_async(q, block);
    cell_d3dm_gs_leave();
}

static void cell_d3dm_dispatch_apply(size_t iterations, dispatch_queue_t q, void (^block)(size_t)) {
    cell_d3dm_gs_enter();
    if (real_d3dm_dispatch_apply) real_d3dm_dispatch_apply(iterations, q, block);
    cell_d3dm_gs_leave();
}

static void cell_d3dm_dispatch_once(dispatch_once_t *predicate, dispatch_block_t block) {
    cell_d3dm_gs_enter();
    if (real_d3dm_dispatch_once) real_d3dm_dispatch_once(predicate, block);
    cell_d3dm_gs_leave();
}

static void cell_d3dm_dispatch_activate(dispatch_object_t object) {
    cell_d3dm_gs_enter();
    if (real_d3dm_dispatch_activate) real_d3dm_dispatch_activate(object);
    cell_d3dm_gs_leave();
}

static int cell_d3dm_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                                    void *(*start_routine)(void *), void *arg) {
    cell_d3dm_gs_enter();
    int r = real_d3dm_pthread_create ? real_d3dm_pthread_create(thread, attr, start_routine, arg) : -1;
    cell_d3dm_gs_leave();
    return r;
}

static void resolve_d3dmetal_qos_originals(void) {
    if (!real_d3dm_autorelease_push) real_d3dm_autorelease_push = (d3dm_autorelease_push_fn)dlsym(RTLD_DEFAULT, "objc_autoreleasePoolPush");
    if (!real_d3dm_autorelease_pop) real_d3dm_autorelease_pop = (d3dm_autorelease_pop_fn)dlsym(RTLD_DEFAULT, "objc_autoreleasePoolPop");
    if (!real_d3dm_dispatch_sync) real_d3dm_dispatch_sync = (d3dm_dispatch_sync_fn)dlsym(RTLD_DEFAULT, "dispatch_sync");
    if (!real_d3dm_dispatch_async) real_d3dm_dispatch_async = (d3dm_dispatch_async_fn)dlsym(RTLD_DEFAULT, "dispatch_async");
    if (!real_d3dm_dispatch_apply) real_d3dm_dispatch_apply = (d3dm_dispatch_apply_fn)dlsym(RTLD_DEFAULT, "dispatch_apply");
    if (!real_d3dm_dispatch_once) real_d3dm_dispatch_once = (d3dm_dispatch_once_fn)dlsym(RTLD_DEFAULT, "dispatch_once");
    if (!real_d3dm_dispatch_activate) real_d3dm_dispatch_activate = (d3dm_dispatch_activate_fn)dlsym(RTLD_DEFAULT, "dispatch_activate");
    if (!real_d3dm_pthread_create) real_d3dm_pthread_create = (d3dm_pthread_create_fn)dlsym(RTLD_DEFAULT, "pthread_create");
}

static void on_d3dmetal_image(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (header->magic != MH_MAGIC_64 || !dladdr(header, &info) || !info.dli_fname) return;
    const char *path = info.dli_fname;
    if (path_ends_with(path, "/libd3dshared.dylib") || path_ends_with(path, "/nvapi64.so")) {
        if (d3dmetal_hdr_disabled) {
            rebind_import((const struct mach_header_64 *)header, slide, "_dlsym", (void *)cell_d3dmetal_dlsym);
        }
        if (d3dmetal_qos_guard_enabled && path_ends_with(path, "/libd3dshared.dylib")) {
            resolve_d3dmetal_qos_originals();
            if (real_d3dm_dispatch_once)
                rebind_import((const struct mach_header_64 *)header, slide, "_dispatch_once", (void *)cell_d3dm_dispatch_once);
            if (real_d3dm_pthread_create)
                rebind_import((const struct mach_header_64 *)header, slide, "_pthread_create", (void *)cell_d3dm_pthread_create);
        }
        return;
    }
    if (!strstr(path, "/D3DMetal.framework/")) return;
    if (!path_ends_with(path, "/D3DMetal")) return;

    if (d3dmetal_qos_guard_enabled) {
        resolve_d3dmetal_qos_originals();
        const struct mach_header_64 *h64 = (const struct mach_header_64 *)header;
        if (real_d3dm_autorelease_push) rebind_import(h64, slide, "_objc_autoreleasePoolPush", (void *)cell_d3dm_autorelease_push);
        if (real_d3dm_autorelease_pop) rebind_import(h64, slide, "_objc_autoreleasePoolPop", (void *)cell_d3dm_autorelease_pop);
        if (real_d3dm_dispatch_sync) rebind_import(h64, slide, "_dispatch_sync", (void *)cell_d3dm_dispatch_sync);
        if (real_d3dm_dispatch_async) rebind_import(h64, slide, "_dispatch_async", (void *)cell_d3dm_dispatch_async);
        if (real_d3dm_dispatch_apply) rebind_import(h64, slide, "_dispatch_apply", (void *)cell_d3dm_dispatch_apply);
        if (real_d3dm_dispatch_once) rebind_import(h64, slide, "_dispatch_once", (void *)cell_d3dm_dispatch_once);
        if (real_d3dm_dispatch_activate) rebind_import(h64, slide, "_dispatch_activate", (void *)cell_d3dm_dispatch_activate);
        if (real_d3dm_pthread_create) rebind_import(h64, slide, "_pthread_create", (void *)cell_d3dm_pthread_create);
    }
    void *module = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
    if (!module) return;

    void **(*get_unpack_table)(void) = (void **(*)(void))dlsym(module, "DXGIAdapter_GetUnpackTable");
    void **(*get_vtable)(void) = (void **(*)(void))dlsym(module, "DXGIAdapter_GetVTable");
    unsigned long (*get_vtable_size)(void) = (unsigned long (*)(void))dlsym(module, "DXGIAdapter_GetVTableSize");
    void **(*get_output_unpack)(void) = (void **(*)(void))dlsym(module, "DXGIOutput_GetUnpackTable");
    void **(*get_output_vtable)(void) = (void **(*)(void))dlsym(module, "DXGIOutput_GetVTable");
    unsigned long (*get_output_vtable_size)(void) = (unsigned long (*)(void))dlsym(module, "DXGIOutput_GetVTableSize");
    void **(*get_sc_unpack)(void) = (void **(*)(void))dlsym(module, "DXGISwapChain_GetUnpackTable");
    void **(*get_sc_vtable)(void) = (void **(*)(void))dlsym(module, "DXGISwapChain_GetVTable");
    unsigned long (*get_sc_vtable_size)(void) = (unsigned long (*)(void))dlsym(module, "DXGISwapChain_GetVTableSize");
    dlclose(module);

    if (d3dmetal_vram_budget_mb) {
        if (get_unpack_table) {
            patch_table_slot(get_unpack_table(), 14, (void *)cell_dxgi_query_vmem_unpack, (void **)&real_dxgi_query_unpack);
        }
        if (get_vtable && get_vtable_size && get_vtable_size() > 14ul) {
            patch_table_slot(get_vtable(), 14, (void *)cell_dxgi_query_vmem_vtable, (void **)&real_dxgi_query_vtable);
        }
    }
    if (d3dmetal_hdr_disabled) {
        if (get_output_unpack) {
            patch_table_slot(get_output_unpack(), 27, (void *)cell_dxgi_output_desc1_unpack, (void **)&real_dxgi_output_desc1_unpack);
        }
        if (get_output_vtable && get_output_vtable_size && get_output_vtable_size() > 27ul) {
            patch_table_slot(get_output_vtable(), 27, (void *)cell_dxgi_output_desc1_vtable, (void **)&real_dxgi_output_desc1_vtable);
        }
        if (get_sc_unpack) {
            void **sc_unpack = get_sc_unpack();
            patch_table_slot(sc_unpack, 37, (void *)cell_dxgi_check_cs_unpack, (void **)&real_dxgi_check_cs_unpack);
            patch_table_slot(sc_unpack, 38, (void *)cell_dxgi_set_cs1_unpack, (void **)&real_dxgi_set_cs1_unpack);
        }
        if (get_sc_vtable && get_sc_vtable_size && get_sc_vtable_size() > 38ul) {
            void **sc_vtable = get_sc_vtable();
            patch_table_slot(sc_vtable, 37, (void *)cell_dxgi_check_cs_vtable, (void **)&real_dxgi_check_cs_vtable);
            patch_table_slot(sc_vtable, 38, (void *)cell_dxgi_set_cs1_vtable, (void **)&real_dxgi_set_cs1_vtable);
        }
    }
    if (d3dmetal_frame_stats_enabled) {
        if (get_sc_unpack) {
            void **sc_unpack = get_sc_unpack();
            patch_table_slot(sc_unpack, 8, (void *)cell_dxgi_present_unpack, (void **)&real_dxgi_present_unpack);
            patch_table_slot(sc_unpack, 16, (void *)cell_dxgi_get_frame_stats_unpack, (void **)&real_dxgi_frame_stats_unpack);
            patch_table_slot(sc_unpack, 22, (void *)cell_dxgi_present1_unpack, (void **)&real_dxgi_present1_unpack);
        }
        if (get_sc_vtable && get_sc_vtable_size && get_sc_vtable_size() > 22ul) {
            void **sc_vtable = get_sc_vtable();
            patch_table_slot(sc_vtable, 8, (void *)cell_dxgi_present_vtable, (void **)&real_dxgi_present_vtable);
            patch_table_slot(sc_vtable, 16, (void *)cell_dxgi_get_frame_stats_vtable, (void **)&real_dxgi_frame_stats_vtable);
            patch_table_slot(sc_vtable, 22, (void *)cell_dxgi_present1_vtable, (void **)&real_dxgi_present1_vtable);
        }
    }
}

static void register_d3dmetal_image_hook(void) {
    static int registered;
    if (registered) return;
    registered = 1;
    _dyld_register_func_for_add_image(on_d3dmetal_image);
}
#endif

static void configure_d3dmetal_frame_stats(void) {
    const char *graphics = getenv("CELL_GRAPHICS");
    if (!graphics || strcasecmp(graphics, "d3dmetal") != 0) return;
    const char *override = getenv("CELL_D3DMETAL_FRAME_STATS");
    if (override && strcmp(override, "0") == 0) return;
    d3dmetal_frame_stats_enabled = 1;
#if defined(__x86_64__)
    register_d3dmetal_image_hook();
#endif
}

static void configure_d3dmetal_qos_guard(void) {
    const char *graphics = getenv("CELL_GRAPHICS");
    if (!graphics || strcasecmp(graphics, "d3dmetal") != 0) return;
    const char *override = getenv("CELL_D3DMETAL_QOS_GUARD");
    if (override && strcmp(override, "0") == 0) return;
    d3dmetal_qos_guard_enabled = 1;
#if defined(__x86_64__)
    register_d3dmetal_image_hook();
#endif
}

static void configure_d3dmetal_vram_budget(void) {
    d3dmetal_vram_budget_mb = parse_vram_budget_mb("CELL_D3DMETAL_VRAM_BUDGET_MB", 1024ULL, 65536ULL);
    if (!d3dmetal_vram_budget_mb) return;
    uint64_t shared_mb = parse_vram_budget_mb("CELL_D3DMETAL_SHARED_BUDGET_MB", 1024ULL, 32768ULL);
    if (!shared_mb) {
        shared_mb = d3dmetal_vram_budget_mb / 2ULL;
        if (shared_mb < 1024ULL) shared_mb = 1024ULL;
    }
    d3dmetal_shared_budget_mb = shared_mb;
    install_metal_working_set_cap();
#if defined(__x86_64__)
    register_d3dmetal_image_hook();
#endif
}

static void configure_d3dmetal_hdr_guard(void) {
    const char *mode = getenv("CELL_D3DMETAL_HDR");
    if (!mode || !*mode) return;
    if (strcmp(mode, "0") == 0) {
        d3dmetal_hdr_disabled = 1;
    } else if (strcasecmp(mode, "auto") == 0) {
        d3dmetal_hdr_disabled = !display_supports_true_hdr();
    } else {
        d3dmetal_hdr_disabled = 0;
    }
    if (!d3dmetal_hdr_disabled) return;
    install_metal_hdr_guard();
#if defined(__x86_64__)
    register_d3dmetal_image_hook();
#endif
}

/* ---- D3DMetal 4 placement-sparse small-BC texture workaround ----
 * On Apple Silicon Macs (macOS 26/27), Metal overlaps mip storage on placement-sparse block-compressed
 * textures whose base level is one block wide (width <= 4 or height <= 4, e.g. 4x4, 8x4), causing smaller
 * mips to sample as zero. Forza Horizon 5 samples tiny 4x4/8x4 default sparse BC textures on destructible
 * props and prickly-pear cactuses, turning them pitch black. Redirect those textures to non-sparse private
 * storage while preserving tailSizeInBytes and ignoring sparse mapping updates on them. */
static char sparse_bc_page_key;
static CFNumberRef sparse_bc_page_16k = NULL;
static CFNumberRef sparse_bc_page_64k = NULL;
static CFNumberRef sparse_bc_page_256k = NULL;
static SEL sparse_sel_page_size = NULL;
static SEL sparse_sel_set_page_size = NULL;
static SEL sparse_sel_pixel_format = NULL;
static SEL sparse_sel_texture_type = NULL;
static SEL sparse_sel_depth = NULL;
static SEL sparse_sel_width = NULL;
static SEL sparse_sel_height = NULL;
static SEL sparse_sel_tail_size = NULL;
static SEL sparse_sel_copy = NULL;
static SEL sparse_sel_release = NULL;
static id (*orig_new_texture_with_descriptor)(id, SEL, id) = NULL;
static unsigned long (*orig_tail_size_in_bytes)(id, SEL) = NULL;
static void (*orig_update_texture_mappings)(id, SEL, id, id, const void *, unsigned long) = NULL;
static pthread_mutex_t sparse_tex_swizzle_lock = PTHREAD_MUTEX_INITIALIZER;
static int sparse_tex_swizzled = 0;

static unsigned long cell_sparse_tail_size_in_bytes(id self, SEL selector) {
    CFNumberRef num = (CFNumberRef)objc_getAssociatedObject(self, &sparse_bc_page_key);
    if (num) {
        long val = 0;
        if (CFNumberGetValue(num, kCFNumberLongType, &val) && val > 0) return (unsigned long)val;
    }
    return orig_tail_size_in_bytes(self, selector);
}

static void ensure_sparse_texture_tail_swizzled(id tex) {
    if (__atomic_load_n(&sparse_tex_swizzled, __ATOMIC_ACQUIRE)) return;
    pthread_mutex_lock(&sparse_tex_swizzle_lock);
    if (!sparse_tex_swizzled) {
        Class texClass = object_getClass(tex);
        Method m = texClass ? class_getInstanceMethod(texClass, sparse_sel_tail_size) : NULL;
        if (m) {
            IMP imp = method_getImplementation(m);
            if (imp != (IMP)cell_sparse_tail_size_in_bytes) {
                orig_tail_size_in_bytes = (unsigned long (*)(id, SEL))imp;
                method_setImplementation(m, (IMP)cell_sparse_tail_size_in_bytes);
            }
        }
        __atomic_store_n(&sparse_tex_swizzled, 1, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&sparse_tex_swizzle_lock);
}

static int is_bc_pixel_format(unsigned long fmt) {
    return (fmt >= 130UL && fmt <= 135UL) || (fmt >= 140UL && fmt <= 143UL) || (fmt >= 150UL && fmt <= 153UL);
}

static id cell_new_texture_with_descriptor(id self, SEL selector, id desc) {
    if (!desc) return orig_new_texture_with_descriptor(self, selector, desc);
    long pageSize = ((long (*)(id, SEL))objc_msgSend)(desc, sparse_sel_page_size);
    if (pageSize == 0) return orig_new_texture_with_descriptor(self, selector, desc);

    unsigned long fmt = ((unsigned long (*)(id, SEL))objc_msgSend)(desc, sparse_sel_pixel_format);
    unsigned long ttype = ((unsigned long (*)(id, SEL))objc_msgSend)(desc, sparse_sel_texture_type);
    unsigned long depth = ((unsigned long (*)(id, SEL))objc_msgSend)(desc, sparse_sel_depth);
    unsigned long width = ((unsigned long (*)(id, SEL))objc_msgSend)(desc, sparse_sel_width);
    unsigned long height = ((unsigned long (*)(id, SEL))objc_msgSend)(desc, sparse_sel_height);

    if (is_bc_pixel_format(fmt) &&
        (ttype == 2UL || ttype == 3UL) &&
        depth == 1UL &&
        (width <= 4UL || height <= 4UL) &&
        width <= 1024UL && height <= 1024UL) {
        id copy = ((id (*)(id, SEL))objc_msgSend)(desc, sparse_sel_copy);
        if (copy) {
            ((void (*)(id, SEL, long))objc_msgSend)(copy, sparse_sel_set_page_size, 0L);
            id tex = orig_new_texture_with_descriptor(self, selector, copy);
            ((void (*)(id, SEL))objc_msgSend)(copy, sparse_sel_release);
            if (tex) {
                ensure_sparse_texture_tail_swizzled(tex);
                CFNumberRef tag = sparse_bc_page_64k;
                if (pageSize == 101L) tag = sparse_bc_page_16k;
                else if (pageSize == 103L) tag = sparse_bc_page_256k;
                objc_setAssociatedObject(tex, &sparse_bc_page_key, (id)tag, OBJC_ASSOCIATION_ASSIGN);
            }
            return tex;
        }
    }
    return orig_new_texture_with_descriptor(self, selector, desc);
}

static void cell_update_texture_mappings(id self, SEL selector, id texture, id heap, const void *operations,
                                         unsigned long count) {
    if (texture && objc_getAssociatedObject(texture, &sparse_bc_page_key)) return;
    orig_update_texture_mappings(self, selector, texture, heap, operations, count);
}

static void configure_d3dmetal_sparse_small_bc_fix(void) {
    const char *flag = getenv("CELL_D3DMETAL_SPARSE_SMALL_BC_FIX");
    if (!flag || strcmp(flag, "1") != 0) return;

    void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    if (!metal) return;
    typedef id (*create_device_fn)(void);
    create_device_fn create_device = (create_device_fn)dlsym(metal, "MTLCreateSystemDefaultDevice");
    dlclose(metal);
    if (!create_device) return;

    id device = create_device();
    if (!device) return;

    sparse_sel_page_size = sel_registerName("placementSparsePageSize");
    sparse_sel_set_page_size = sel_registerName("setPlacementSparsePageSize:");
    sparse_sel_pixel_format = sel_registerName("pixelFormat");
    sparse_sel_texture_type = sel_registerName("textureType");
    sparse_sel_depth = sel_registerName("depth");
    sparse_sel_width = sel_registerName("width");
    sparse_sel_height = sel_registerName("height");
    sparse_sel_tail_size = sel_registerName("tailSizeInBytes");
    sparse_sel_copy = sel_registerName("copy");
    sparse_sel_release = sel_registerName("release");

    Class descClass = objc_getClass("MTLTextureDescriptor");
    SEL selNewMTL4Queue = sel_registerName("newMTL4CommandQueue");
    SEL selResponds = sel_registerName("respondsToSelector:");
    if (!descClass ||
        !class_respondsToSelector(descClass, sparse_sel_page_size) ||
        !((BOOL (*)(id, SEL, SEL))objc_msgSend)(device, selResponds, selNewMTL4Queue)) {
        ((void (*)(id, SEL))objc_msgSend)(device, sparse_sel_release);
        return;
    }

    id q4 = ((id (*)(id, SEL))objc_msgSend)(device, selNewMTL4Queue);
    if (!q4) {
        ((void (*)(id, SEL))objc_msgSend)(device, sparse_sel_release);
        return;
    }

    SEL selUpdate = sel_registerName("updateTextureMappings:heap:operations:count:");
    Class q4Class = object_getClass(q4);
    Method mUpdate = q4Class ? class_getInstanceMethod(q4Class, selUpdate) : NULL;
    Class devClass = object_getClass(device);
    SEL selNewTex = sel_registerName("newTextureWithDescriptor:");
    Method mNewTex = devClass ? class_getInstanceMethod(devClass, selNewTex) : NULL;

    if (mUpdate && mNewTex) {
        long v16k = 16384L, v64k = 65536L, v256k = 262144L;
        sparse_bc_page_16k = CFNumberCreate(kCFAllocatorDefault, kCFNumberLongType, &v16k);
        sparse_bc_page_64k = CFNumberCreate(kCFAllocatorDefault, kCFNumberLongType, &v64k);
        sparse_bc_page_256k = CFNumberCreate(kCFAllocatorDefault, kCFNumberLongType, &v256k);

        IMP impNewTex = method_getImplementation(mNewTex);
        if (impNewTex != (IMP)cell_new_texture_with_descriptor) {
            orig_new_texture_with_descriptor = (id (*)(id, SEL, id))impNewTex;
            method_setImplementation(mNewTex, (IMP)cell_new_texture_with_descriptor);
        }

        IMP impUpdate = method_getImplementation(mUpdate);
        if (impUpdate != (IMP)cell_update_texture_mappings) {
            orig_update_texture_mappings = (void (*)(id, SEL, id, id, const void *, unsigned long))impUpdate;
            method_setImplementation(mUpdate, (IMP)cell_update_texture_mappings);
        }
    }

    ((void (*)(id, SEL))objc_msgSend)(q4, sparse_sel_release);
    ((void (*)(id, SEL))objc_msgSend)(device, sparse_sel_release);
}

/* ---- Dual-source blending + MRT guard (VKD3D-Proton / MoltenVK) ----
 * Forza Horizon 4 under VKD3D-Proton + MoltenVK creates D3D12 pipelines whose blend state references
 * SRC1_* dual-source blend factors while multiple color attachments (or no SV_Target1 output) are
 * present in the dynamic-rendering pipeline descriptor. On Apple Silicon Metal:
 *   1) Enabling dual-source blending with >1 non-invalid colorAttachment aborts inside
 *      -[MTLRenderPipelineDescriptorInternal validateWithDevice:error:] ("Dual source blending is used
 *      in combination with multiple render targets", SIGABRT).
 *   2) A shader with SRC1_* blend factors that omits color(0), index(1) fails compilation instead of
 *      D3D12's unwritten-SRC1 == (0,0,0,0) behavior.
 * Intercept MTLDevice render-pipeline creation: when dual-source factors appear only on RT0 with >1 RT,
 * first try clearing auxiliary RTs (preserving true dual-source pass if shader outputs index(1)); if
 * Metal reports missing color(0), index(1), retry with original attachments and SRC1_* -> Zero/One. */
static int dsmrt_trace_enabled = 0;
static volatile uint64_t dsmrt_sanitized_count = 0;
static volatile uint64_t dsmrt_retried_count = 0;
static _Thread_local int dsmrt_in_hook = 0;

static SEL dsmrt_sel_color_attachments;
static SEL dsmrt_sel_object_at_indexed_subscript;
static SEL dsmrt_sel_pixel_format;
static SEL dsmrt_sel_set_pixel_format;
static SEL dsmrt_sel_is_blending_enabled;
static SEL dsmrt_sel_set_blending_enabled;
static SEL dsmrt_sel_set_write_mask;
static SEL dsmrt_sel_src_rgb;
static SEL dsmrt_sel_set_src_rgb;
static SEL dsmrt_sel_dst_rgb;
static SEL dsmrt_sel_set_dst_rgb;
static SEL dsmrt_sel_src_alpha;
static SEL dsmrt_sel_set_src_alpha;
static SEL dsmrt_sel_dst_alpha;
static SEL dsmrt_sel_set_dst_alpha;
static SEL dsmrt_sel_copy;
static SEL dsmrt_sel_retain;
static SEL dsmrt_sel_release;
static SEL dsmrt_sel_localized_description;
static SEL dsmrt_sel_utf8_string;

static id (*orig_dsmrt_new_pso_err)(id, SEL, id, id *);
static id (*orig_dsmrt_new_pso_opt_err)(id, SEL, id, unsigned long, id *, id *);
typedef void (^dsmrt_pso_cb_t)(id pso, id err);
typedef void (^dsmrt_pso_opt_cb_t)(id pso, id reflection, id err);
static void (*orig_dsmrt_new_pso_cb)(id, SEL, id, dsmrt_pso_cb_t);
static void (*orig_dsmrt_new_pso_opt_cb)(id, SEL, id, unsigned long, dsmrt_pso_opt_cb_t);

static inline int is_dual_src_blend_factor(unsigned long factor) {
    /* MTLBlendFactorSource1Color (15) .. OneMinusSource1Alpha (18) */
    return factor >= 15UL && factor <= 18UL;
}

static inline unsigned long fallback_dual_src_factor(unsigned long factor) {
    /* D3D12 treats unwritten SV_Target1 as (0,0,0,0): SRC1 -> Zero (0), INV_SRC1 -> One (1). */
    if (factor == 15UL || factor == 17UL) return 0UL;
    if (factor == 16UL || factor == 18UL) return 1UL;
    return factor;
}

static void scan_dual_src_mrt_descriptor(id desc, int *activeCountOut, int *dualOnZeroOut, int *dualOnNonZeroOut) {
    int active = 0;
    int dualZero = 0;
    int dualNonZero = 0;
    id attachments = ((id (*)(id, SEL))objc_msgSend)(desc, dsmrt_sel_color_attachments);
    if (attachments) {
        for (unsigned long i = 0; i < 8UL; i++) {
            id att = ((id (*)(id, SEL, unsigned long))objc_msgSend)(attachments, dsmrt_sel_object_at_indexed_subscript, i);
            if (!att) continue;
            unsigned long fmt = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_pixel_format);
            if (fmt == 0UL) continue;
            active++;
            if (!((BOOL (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_is_blending_enabled)) continue;
            unsigned long srgb = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_src_rgb);
            unsigned long drgb = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_dst_rgb);
            unsigned long sa = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_src_alpha);
            unsigned long da = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_dst_alpha);
            if (is_dual_src_blend_factor(srgb) || is_dual_src_blend_factor(drgb) ||
                is_dual_src_blend_factor(sa) || is_dual_src_blend_factor(da)) {
                if (i == 0UL) dualZero = 1;
                else dualNonZero = 1;
            }
        }
    }
    *activeCountOut = active;
    *dualOnZeroOut = dualZero;
    *dualOnNonZeroOut = dualNonZero;
}

static id copy_stripping_dual_src(id origDesc) {
    id copy = ((id (*)(id, SEL))objc_msgSend)(origDesc, dsmrt_sel_copy);
    if (!copy) return nil;
    id attachments = ((id (*)(id, SEL))objc_msgSend)(copy, dsmrt_sel_color_attachments);
    if (attachments) {
        for (unsigned long i = 0; i < 8UL; i++) {
            id att = ((id (*)(id, SEL, unsigned long))objc_msgSend)(attachments, dsmrt_sel_object_at_indexed_subscript, i);
            if (!att) continue;
            if (((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_pixel_format) == 0UL) continue;
            if (!((BOOL (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_is_blending_enabled)) continue;
            unsigned long srgb = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_src_rgb);
            unsigned long drgb = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_dst_rgb);
            unsigned long sa = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_src_alpha);
            unsigned long da = ((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_dst_alpha);
            if (is_dual_src_blend_factor(srgb))
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(att, dsmrt_sel_set_src_rgb, fallback_dual_src_factor(srgb));
            if (is_dual_src_blend_factor(drgb))
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(att, dsmrt_sel_set_dst_rgb, fallback_dual_src_factor(drgb));
            if (is_dual_src_blend_factor(sa))
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(att, dsmrt_sel_set_src_alpha, fallback_dual_src_factor(sa));
            if (is_dual_src_blend_factor(da))
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(att, dsmrt_sel_set_dst_alpha, fallback_dual_src_factor(da));
        }
    }
    return copy;
}

static id make_first_attempt_desc(id origDesc, int activeCount, int dualOnZero, int dualOnNonZero) {
    if (activeCount <= 1 && !dualOnNonZero) return origDesc;
    if (dualOnZero && !dualOnNonZero) {
        id copy = ((id (*)(id, SEL))objc_msgSend)(origDesc, dsmrt_sel_copy);
        if (!copy) return origDesc;
        id attachments = ((id (*)(id, SEL))objc_msgSend)(copy, dsmrt_sel_color_attachments);
        if (attachments) {
            for (unsigned long i = 1; i < 8UL; i++) {
                id att = ((id (*)(id, SEL, unsigned long))objc_msgSend)(attachments, dsmrt_sel_object_at_indexed_subscript, i);
                if (!att) continue;
                if (((unsigned long (*)(id, SEL))objc_msgSend)(att, dsmrt_sel_pixel_format) == 0UL) continue;
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(att, dsmrt_sel_set_pixel_format, 0UL);
                ((void (*)(id, SEL, BOOL))objc_msgSend)(att, dsmrt_sel_set_blending_enabled, NO);
                ((void (*)(id, SEL, unsigned long))objc_msgSend)(att, dsmrt_sel_set_write_mask, 0UL);
            }
        }
        return copy;
    }
    return copy_stripping_dual_src(origDesc) ?: origDesc;
}

static int is_missing_dual_src_index1_error(id err) {
    if (!err) return 0;
    id msg = ((id (*)(id, SEL))objc_msgSend)(err, dsmrt_sel_localized_description);
    const char *cstr = msg ? ((const char *(*)(id, SEL))objc_msgSend)(msg, dsmrt_sel_utf8_string) : NULL;
    return cstr && strstr(cstr, "index(1)") != NULL && strstr(cstr, "blending") != NULL;
}

static void log_dsmrt_event(const char *kind, uint64_t count, int activeCount, int dualZero, int dualNonZero) {
    if (!dsmrt_trace_enabled) return;
    if (count <= 16ULL || (count % 100ULL) == 0ULL) {
        fprintf(stderr, "[cell-metal-dual-src] %s#%llu active=%d dual0=%d dualN=%d\n",
                kind, (unsigned long long)count, activeCount, dualZero, dualNonZero);
    }
}

static id cell_dsmrt_new_pso_err(id self, SEL _cmd, id desc, id *errorOut) {
    if (!desc || dsmrt_in_hook) {
        return orig_dsmrt_new_pso_err(self, _cmd, desc, errorOut);
    }
    int activeCount = 0, dualZero = 0, dualNonZero = 0;
    scan_dual_src_mrt_descriptor(desc, &activeCount, &dualZero, &dualNonZero);
    if (!dualZero && !dualNonZero) {
        return orig_dsmrt_new_pso_err(self, _cmd, desc, errorOut);
    }

    id firstDesc = make_first_attempt_desc(desc, activeCount, dualZero, dualNonZero);
    if (firstDesc != desc) {
        uint64_t n = __atomic_add_fetch(&dsmrt_sanitized_count, 1ULL, __ATOMIC_RELAXED);
        log_dsmrt_event("sanitize-sync", n, activeCount, dualZero, dualNonZero);
    }

    id localErr = nil;
    dsmrt_in_hook++;
    id pso = orig_dsmrt_new_pso_err(self, _cmd, firstDesc, &localErr);
    dsmrt_in_hook--;

    if (!pso && localErr && is_missing_dual_src_index1_error(localErr)) {
        id fb = copy_stripping_dual_src(desc);
        if (fb) {
            uint64_t r = __atomic_add_fetch(&dsmrt_retried_count, 1ULL, __ATOMIC_RELAXED);
            log_dsmrt_event("retry-sync", r, activeCount, dualZero, dualNonZero);
            localErr = nil;
            dsmrt_in_hook++;
            pso = orig_dsmrt_new_pso_err(self, _cmd, fb, &localErr);
            dsmrt_in_hook--;
            ((void (*)(id, SEL))objc_msgSend)(fb, dsmrt_sel_release);
        }
    }

    if (errorOut) *errorOut = localErr;
    if (firstDesc != desc) ((void (*)(id, SEL))objc_msgSend)(firstDesc, dsmrt_sel_release);
    return pso;
}

static id cell_dsmrt_new_pso_opt_err(id self, SEL _cmd, id desc, unsigned long options,
                                     id *reflectionOut, id *errorOut) {
    if (!desc || dsmrt_in_hook) {
        return orig_dsmrt_new_pso_opt_err(self, _cmd, desc, options, reflectionOut, errorOut);
    }
    int activeCount = 0, dualZero = 0, dualNonZero = 0;
    scan_dual_src_mrt_descriptor(desc, &activeCount, &dualZero, &dualNonZero);
    if (!dualZero && !dualNonZero) {
        return orig_dsmrt_new_pso_opt_err(self, _cmd, desc, options, reflectionOut, errorOut);
    }

    id firstDesc = make_first_attempt_desc(desc, activeCount, dualZero, dualNonZero);
    if (firstDesc != desc) {
        uint64_t n = __atomic_add_fetch(&dsmrt_sanitized_count, 1ULL, __ATOMIC_RELAXED);
        log_dsmrt_event("sanitize-opt-sync", n, activeCount, dualZero, dualNonZero);
    }

    id localErr = nil;
    dsmrt_in_hook++;
    id pso = orig_dsmrt_new_pso_opt_err(self, _cmd, firstDesc, options, reflectionOut, &localErr);
    dsmrt_in_hook--;

    if (!pso && !(options & 4UL) && localErr && is_missing_dual_src_index1_error(localErr)) {
        id fb = copy_stripping_dual_src(desc);
        if (fb) {
            uint64_t r = __atomic_add_fetch(&dsmrt_retried_count, 1ULL, __ATOMIC_RELAXED);
            log_dsmrt_event("retry-opt-sync", r, activeCount, dualZero, dualNonZero);
            localErr = nil;
            dsmrt_in_hook++;
            pso = orig_dsmrt_new_pso_opt_err(self, _cmd, fb, options, reflectionOut, &localErr);
            dsmrt_in_hook--;
            ((void (*)(id, SEL))objc_msgSend)(fb, dsmrt_sel_release);
        }
    }

    if (errorOut) *errorOut = localErr;
    if (firstDesc != desc) ((void (*)(id, SEL))objc_msgSend)(firstDesc, dsmrt_sel_release);
    return pso;
}

static void cell_dsmrt_new_pso_cb(id self, SEL _cmd, id desc, dsmrt_pso_cb_t completionHandler) {
    if (!desc || dsmrt_in_hook) {
        orig_dsmrt_new_pso_cb(self, _cmd, desc, completionHandler);
        return;
    }
    int activeCount = 0, dualZero = 0, dualNonZero = 0;
    scan_dual_src_mrt_descriptor(desc, &activeCount, &dualZero, &dualNonZero);
    if (!dualZero && !dualNonZero) {
        orig_dsmrt_new_pso_cb(self, _cmd, desc, completionHandler);
        return;
    }

    id firstDesc = make_first_attempt_desc(desc, activeCount, dualZero, dualNonZero);
    if (firstDesc != desc) {
        uint64_t n = __atomic_add_fetch(&dsmrt_sanitized_count, 1ULL, __ATOMIC_RELAXED);
        log_dsmrt_event("sanitize-async", n, activeCount, dualZero, dualNonZero);
    }

    id devRetained = ((id (*)(id, SEL))objc_msgSend)(self, dsmrt_sel_retain);
    id origDescCopy = ((id (*)(id, SEL))objc_msgSend)(desc, dsmrt_sel_copy);
    dsmrt_pso_cb_t handlerCopy = completionHandler ? Block_copy(completionHandler) : NULL;

    dsmrt_pso_cb_t wrapper = ^(id pso, id err) {
        if (!pso && err && origDescCopy && is_missing_dual_src_index1_error(err)) {
            id fb = copy_stripping_dual_src(origDescCopy);
            if (fb) {
                uint64_t r = __atomic_add_fetch(&dsmrt_retried_count, 1ULL, __ATOMIC_RELAXED);
                log_dsmrt_event("retry-async", r, activeCount, dualZero, dualNonZero);
                dsmrt_in_hook++;
                orig_dsmrt_new_pso_cb(devRetained, _cmd, fb, handlerCopy);
                dsmrt_in_hook--;
                ((void (*)(id, SEL))objc_msgSend)(fb, dsmrt_sel_release);
                if (origDescCopy) ((void (*)(id, SEL))objc_msgSend)(origDescCopy, dsmrt_sel_release);
                ((void (*)(id, SEL))objc_msgSend)(devRetained, dsmrt_sel_release);
                if (handlerCopy) Block_release(handlerCopy);
                return;
            }
        }
        if (handlerCopy) handlerCopy(pso, err);
        if (origDescCopy) ((void (*)(id, SEL))objc_msgSend)(origDescCopy, dsmrt_sel_release);
        ((void (*)(id, SEL))objc_msgSend)(devRetained, dsmrt_sel_release);
        if (handlerCopy) Block_release(handlerCopy);
    };

    dsmrt_in_hook++;
    orig_dsmrt_new_pso_cb(self, _cmd, firstDesc, wrapper);
    dsmrt_in_hook--;

    if (firstDesc != desc) ((void (*)(id, SEL))objc_msgSend)(firstDesc, dsmrt_sel_release);
}

static void cell_dsmrt_new_pso_opt_cb(id self, SEL _cmd, id desc, unsigned long options,
                                      dsmrt_pso_opt_cb_t completionHandler) {
    if (!desc || dsmrt_in_hook) {
        orig_dsmrt_new_pso_opt_cb(self, _cmd, desc, options, completionHandler);
        return;
    }
    int activeCount = 0, dualZero = 0, dualNonZero = 0;
    scan_dual_src_mrt_descriptor(desc, &activeCount, &dualZero, &dualNonZero);
    if (!dualZero && !dualNonZero) {
        orig_dsmrt_new_pso_opt_cb(self, _cmd, desc, options, completionHandler);
        return;
    }

    id firstDesc = make_first_attempt_desc(desc, activeCount, dualZero, dualNonZero);
    if (firstDesc != desc) {
        uint64_t n = __atomic_add_fetch(&dsmrt_sanitized_count, 1ULL, __ATOMIC_RELAXED);
        log_dsmrt_event("sanitize-opt-async", n, activeCount, dualZero, dualNonZero);
    }

    id devRetained = ((id (*)(id, SEL))objc_msgSend)(self, dsmrt_sel_retain);
    id origDescCopy = ((id (*)(id, SEL))objc_msgSend)(desc, dsmrt_sel_copy);
    dsmrt_pso_opt_cb_t handlerCopy = completionHandler ? Block_copy(completionHandler) : NULL;

    dsmrt_pso_opt_cb_t wrapper = ^(id pso, id reflection, id err) {
        if (!pso && !(options & 4UL) && err && origDescCopy && is_missing_dual_src_index1_error(err)) {
            id fb = copy_stripping_dual_src(origDescCopy);
            if (fb) {
                uint64_t r = __atomic_add_fetch(&dsmrt_retried_count, 1ULL, __ATOMIC_RELAXED);
                log_dsmrt_event("retry-opt-async", r, activeCount, dualZero, dualNonZero);
                dsmrt_in_hook++;
                orig_dsmrt_new_pso_opt_cb(devRetained, _cmd, fb, options, handlerCopy);
                dsmrt_in_hook--;
                ((void (*)(id, SEL))objc_msgSend)(fb, dsmrt_sel_release);
                if (origDescCopy) ((void (*)(id, SEL))objc_msgSend)(origDescCopy, dsmrt_sel_release);
                ((void (*)(id, SEL))objc_msgSend)(devRetained, dsmrt_sel_release);
                if (handlerCopy) Block_release(handlerCopy);
                return;
            }
        }
        if (handlerCopy) handlerCopy(pso, reflection, err);
        if (origDescCopy) ((void (*)(id, SEL))objc_msgSend)(origDescCopy, dsmrt_sel_release);
        ((void (*)(id, SEL))objc_msgSend)(devRetained, dsmrt_sel_release);
        if (handlerCopy) Block_release(handlerCopy);
    };

    dsmrt_in_hook++;
    orig_dsmrt_new_pso_opt_cb(self, _cmd, firstDesc, options, wrapper);
    dsmrt_in_hook--;

    if (firstDesc != desc) ((void (*)(id, SEL))objc_msgSend)(firstDesc, dsmrt_sel_release);
}

static int env_non_empty(const char *name) {
    const char *v = getenv(name);
    return v && v[0] != '\0';
}

static void configure_metal_dual_source_mrt_fix(void) {
    const char *override = getenv("CELL_METAL_DUAL_SRC_MRT_FIX");
    if (override && strcmp(override, "0") == 0) return;
    int enabled = (override && strcmp(override, "1") == 0) ||
                  env_non_empty("CELL_HORIZON4_VULKAN_ACTIVE") ||
                  env_non_empty("CX_LIBVULKAN") ||
                  env_non_empty("VK_ICD_FILENAMES");
    if (!enabled) return;

    const char *trace = getenv("CELL_METAL_DUAL_SRC_MRT_TRACE");
    dsmrt_trace_enabled = (trace && strcmp(trace, "1") == 0);

    void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    if (!metal) return;
    typedef id (*create_device_fn)(void);
    create_device_fn create_device = (create_device_fn)dlsym(metal, "MTLCreateSystemDefaultDevice");
    dlclose(metal);
    if (!create_device) return;

    id device = create_device();
    if (!device) return;

    dsmrt_sel_color_attachments = sel_registerName("colorAttachments");
    dsmrt_sel_object_at_indexed_subscript = sel_registerName("objectAtIndexedSubscript:");
    dsmrt_sel_pixel_format = sel_registerName("pixelFormat");
    dsmrt_sel_set_pixel_format = sel_registerName("setPixelFormat:");
    dsmrt_sel_is_blending_enabled = sel_registerName("isBlendingEnabled");
    dsmrt_sel_set_blending_enabled = sel_registerName("setBlendingEnabled:");
    dsmrt_sel_set_write_mask = sel_registerName("setWriteMask:");
    dsmrt_sel_src_rgb = sel_registerName("sourceRGBBlendFactor");
    dsmrt_sel_set_src_rgb = sel_registerName("setSourceRGBBlendFactor:");
    dsmrt_sel_dst_rgb = sel_registerName("destinationRGBBlendFactor");
    dsmrt_sel_set_dst_rgb = sel_registerName("setDestinationRGBBlendFactor:");
    dsmrt_sel_src_alpha = sel_registerName("sourceAlphaBlendFactor");
    dsmrt_sel_set_src_alpha = sel_registerName("setSourceAlphaBlendFactor:");
    dsmrt_sel_dst_alpha = sel_registerName("destinationAlphaBlendFactor");
    dsmrt_sel_set_dst_alpha = sel_registerName("setDestinationAlphaBlendFactor:");
    dsmrt_sel_copy = sel_registerName("copy");
    dsmrt_sel_retain = sel_registerName("retain");
    dsmrt_sel_release = sel_registerName("release");
    dsmrt_sel_localized_description = sel_registerName("localizedDescription");
    dsmrt_sel_utf8_string = sel_registerName("UTF8String");

    Class devClass = object_getClass(device);
    if (devClass) {
        Method m;
        if ((m = class_getInstanceMethod(devClass, sel_registerName("newRenderPipelineStateWithDescriptor:error:"))) != NULL) {
            IMP imp = method_getImplementation(m);
            if (imp != (IMP)cell_dsmrt_new_pso_err) {
                orig_dsmrt_new_pso_err = (id (*)(id, SEL, id, id *))imp;
                method_setImplementation(m, (IMP)cell_dsmrt_new_pso_err);
            }
        }
        if ((m = class_getInstanceMethod(devClass, sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:"))) != NULL) {
            IMP imp = method_getImplementation(m);
            if (imp != (IMP)cell_dsmrt_new_pso_opt_err) {
                orig_dsmrt_new_pso_opt_err = (id (*)(id, SEL, id, unsigned long, id *, id *))imp;
                method_setImplementation(m, (IMP)cell_dsmrt_new_pso_opt_err);
            }
        }
        if ((m = class_getInstanceMethod(devClass, sel_registerName("newRenderPipelineStateWithDescriptor:completionHandler:"))) != NULL) {
            IMP imp = method_getImplementation(m);
            if (imp != (IMP)cell_dsmrt_new_pso_cb) {
                orig_dsmrt_new_pso_cb = (void (*)(id, SEL, id, dsmrt_pso_cb_t))imp;
                method_setImplementation(m, (IMP)cell_dsmrt_new_pso_cb);
            }
        }
        if ((m = class_getInstanceMethod(devClass, sel_registerName("newRenderPipelineStateWithDescriptor:options:completionHandler:"))) != NULL) {
            IMP imp = method_getImplementation(m);
            if (imp != (IMP)cell_dsmrt_new_pso_opt_cb) {
                orig_dsmrt_new_pso_opt_cb = (void (*)(id, SEL, id, unsigned long, dsmrt_pso_opt_cb_t))imp;
                method_setImplementation(m, (IMP)cell_dsmrt_new_pso_opt_cb);
            }
        }
    }

    ((void (*)(id, SEL))objc_msgSend)(device, dsmrt_sel_release);
}

/* ---- Modifier keys after switching apps ----
 * Wine's Mac driver learns about modifier keys only from events its own app receives. Holding Command (Cell maps it
 * to Ctrl) and switching to another app with it (Cmd-Tab, a shortcut) sent the key's release to the other app, so
 * Wine kept Ctrl held: the next plain click in Steam's library was a Ctrl-click and picked several games. When this
 * app stops being the active one, every Wine window is told that no modifier is held (Wine sends the key-ups) and
 * the driver's remembered "last modifier change" is replaced, so becoming active again doesn't bring them back. */
static void release_modifiers(CFNotificationCenterRef center, void *observer, CFNotificationName notification,
                              const void *object, CFDictionaryRef info) {
    @autoreleasepool {
        Class controllerClass = objc_getClass("WineApplicationController"), windowClass = objc_getClass("WineWindow");
        Class eventClass = objc_getClass("NSEvent"), processClass = objc_getClass("NSProcessInfo");
        Class application = objc_getClass("NSApplication");
        if (!controllerClass || !windowClass || !eventClass || !processClass || !application) return;
        @try {
            id controller = sendObject((id)controllerClass, "sharedController");
            id app = sendObject((id)application, "sharedApplication");
            id windows = sendObject(app, "windows");
            if (!responds(controller, "setLastFlagsChanged:") || !windows) return;
            double now = ((double (*)(id, SEL))objc_msgSend)(sendObject((id)processClass, "processInfo"), sel("systemUptime"));
            BOOL gaining = !CFEqual(notification, CFSTR("NSApplicationDidResignActiveNotification"));
            unsigned long physical = ((unsigned long (*)(id, SEL))objc_msgSend)((id)eventClass, sel("modifierFlags"));
            unsigned long flags = gaining ? physical : (physical & (1UL << 16)); /* retain Caps Lock */
            long count = ((long (*)(id, SEL))objc_msgSend)(windows, sel("count"));
            id released = nil;
            for (long i = 0; i < count; i++) {
                id window = ((id (*)(id, SEL, long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
                if (!((BOOL (*)(id, SEL, Class))objc_msgSend)(window, sel("isKindOfClass:"), windowClass)) continue;
                long number = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
                CGPoint origin = { 0, 0 };
                id event = ((id (*)(id, SEL, unsigned long, CGPoint, unsigned long, double, long, id, id, id, BOOL, unsigned short))objc_msgSend)(
                    (id)eventClass, sel("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"),
                    12 /* NSEventTypeFlagsChanged */, origin, flags, now, number, nil, (id)CFSTR(""), (id)CFSTR(""), NO, 0x37);
                if (!event) continue;
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("flagsChanged:"), event);
                // The previous process can exit while holding a modifier. This window's local flags may
                // already be zero, while wineserver's shared key state is still down. Reconcile on focus.
                if (gaining && !(physical & (0xFUL << 17)) && responds(window, "postKey:pressed:modifiers:event:")) {
                    static const unsigned short keys[] = { 0x38, 0x3c, 0x3b, 0x3e, 0x3a, 0x3d, 0x37, 0x36 };
                    for (unsigned k = 0; k < sizeof(keys) / sizeof(keys[0]); k++)
                        ((void (*)(id, SEL, unsigned short, BOOL, unsigned long, id))objc_msgSend)(
                            window, sel("postKey:pressed:modifiers:event:"), keys[k], NO, flags, event);
                }
                released = event;
            }
            if (released) ((void (*)(id, SEL, id))objc_msgSend)(controller, sel("setLastFlagsChanged:"), released);
        } @catch (id ignored) { }
    }
}

/* The shortcut lives in another process: even a blocked Cocoa event loop cannot swallow Command-Q.
 * Do not let a game bootstrap's inherited variables turn Steam or its browser into a force-quit target. */
static int steam_game_id(const char *id) {
    if (!id || *id < '1' || *id > '9') return 0;
    char *end;
    unsigned long value = strtoul(id, &end, 10);
    return !*end && value <= 0xffffff; /* regular Steam AppID, not an encoded shortcut or mod */
}

static int steam_program_path(char resolved[PATH_MAX]) {
    const char *prefix = getenv("WINEPREFIX");
    const char *path = program_path;
    if (!path) return 0;
    char mapped[PATH_MAX];
    if (prefix && path[0] && path[1] == ':' && (path[2] == '\\' || path[2] == '/')) {
        char drive = path[0] >= 'A' && path[0] <= 'Z' ? path[0] + ('a' - 'A') : path[0];
        if (drive < 'a' || drive > 'z') return 0;
        int size = snprintf(mapped, sizeof(mapped), "%s/dosdevices/%c:/%s", prefix, drive, path + 3);
        if (size < 0 || size >= (int)sizeof(mapped)) return 0;
        for (char *p = mapped + strlen(prefix); *p; p++) if (*p == '\\') *p = '/';
        path = mapped;
    }
    return realpath(path, resolved) != NULL;
}

static void route_steam_compatibility_launch(void) {
    const char *planned = getenv("CELL_PLANNED_PROGRAM");
    if (planned && strcasecmp(planned, program) == 0) return;
    const char *runtime = getenv("CELL_WINE_ENGINE_ID");
    const char *path = getenv("CELL_STEAM_COMPAT_ROUTES"), *helper = getenv("CELL_STEAM_COMPAT_HELPER");
    const char *prefix = getenv("WINEPREFIX");
    const char *game = getenv("SteamAppId");
    if (!steam_game_id(game)) game = getenv("SteamGameId");
    if (!steam_game_id(game)) game = NULL;
    char old_engine[PATH_MAX], old_path[PATH_MAX], old_helper[PATH_MAX], resolved[PATH_MAX];
    if (!runtime) {
        // Steam might have started before the new Cell build. Its child uses the same loader path.
        uint32_t size = sizeof(old_engine);
        if (_NSGetExecutablePath(old_engine, &size)) return;
        char *id = strstr(old_engine, "/Runtimes/");
        if (!id) return;
        id += strlen("/Runtimes/");
        char *end = strchr(id, '/');
        if (!end) return;
        *end = 0;
        runtime = id;
    }
    if (!path && prefix) {
        size_t size = strlen(prefix);
        if (size < 7 || strcmp(prefix + size - 7, "/prefix") || size >= PATH_MAX - 26) return;
        snprintf(old_path, sizeof(old_path), "%.*s/steam-compatibility.tsv", (int)(size - 7), prefix);
        path = old_path;
    }
    if (!path || (!game && !steam_program_path(resolved))) return;

    char app[37] = {0}, line[PATH_MAX + 512], matched_game[16], minimum[24] = {0};
    FILE *file = fopen(path, "r");
    if (!file) return;
    while (fgets(line, sizeof(line), file)) {
        line[strcspn(line, "\r\n")] = 0;
        if (line[0] == '#') {
            if (strlen(line + 1) < sizeof(old_helper)) { strcpy(old_helper, line + 1); helper = old_helper; }
            continue;
        }
        char *fields = line;
        char *engine = strsep(&fields, "\t"), *id = strsep(&fields, "\t");
        char *name = strsep(&fields, "\t"), *uuid = strsep(&fields, "\t"), *folder = strsep(&fields, "\t");
        char *version = strsep(&fields, "\t");
        if (!engine || !steam_game_id(id) || !name || !uuid || strcmp(engine, runtime) || strcmp(name, program)) continue;
        if (game ? strcmp(game, id) : !folder || !*folder || strncasecmp(resolved, folder, strlen(folder)) || resolved[strlen(folder)] != '/') continue;
        if (strlen(uuid) != 36 || strspn(uuid, "0123456789abcdefABCDEF-") != 36) continue;
        memcpy(app, uuid, 36);
        if (version && strlen(version) < sizeof(minimum) && strspn(version, "0123456789.") == strlen(version)) strcpy(minimum, version);
        snprintf(matched_game, sizeof(matched_game), "%s", id);
        break;
    }
    fclose(file);
    if (!app[0] || !helper || helper[0] != '/') return;

    char *args[] = {(char *)helper, "launch", "--app", app, "--from-steam-compatibility", NULL, NULL, NULL};
    if (minimum[0]) { args[5] = "--require-wine"; args[6] = minimum; }
    /* The host launcher needs the same Cell library location and user environment (HOME/TMPDIR/USER)
     * without Wine-specific injection, otherwise Sikarugir Wine exits silently when spawned. */
    char *cell_home = NULL, *user_home = NULL, *user_name = NULL, *log_name = NULL, *tmp_dir = NULL;
    const char *custom = getenv("CELL_HOME"), *legacy = getenv("CHAMBER_HOME");
    if (custom && *custom) asprintf(&cell_home, "CELL_HOME=%s", custom);
    else if (legacy && *legacy) asprintf(&cell_home, "CHAMBER_HOME=%s", legacy);
    const char *env_home = getenv("HOME");
    if (env_home && *env_home) asprintf(&user_home, "HOME=%s", env_home);
    const char *env_user = getenv("USER");
    if (env_user && *env_user) asprintf(&user_name, "USER=%s", env_user);
    const char *env_logname = getenv("LOGNAME");
    if (env_logname && *env_logname) asprintf(&log_name, "LOGNAME=%s", env_logname);
    const char *env_tmp = getenv("TMPDIR");
    if (env_tmp && *env_tmp) asprintf(&tmp_dir, "TMPDIR=%s", env_tmp);
    char resources[PATH_MAX + 40];
    const char *helpers_dir = strstr(helper, "/Contents/Helpers/cell");
    char *env[9] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL};
    size_t used = 1;
    if (user_home) env[used++] = user_home;
    if (user_name) env[used++] = user_name;
    if (log_name) env[used++] = log_name;
    if (tmp_dir) env[used++] = tmp_dir;
    if (cell_home) env[used++] = cell_home;
    if (helpers_dir && !strcmp(helpers_dir, "/Contents/Helpers/cell")) {
        snprintf(resources, sizeof(resources), "CELL_PACKAGED_RESOURCES=%.*s/Contents/Resources", (int)(helpers_dir - helper), helper);
        env[used++] = resources;
    }
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t files;
    posix_spawnattr_init(&attr);
    posix_spawn_file_actions_init(&files);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_addinherit_np(&files, STDOUT_FILENO);
    posix_spawn_file_actions_addinherit_np(&files, STDERR_FILENO);
    pid_t host;
    int result = posix_spawn(&host, helper, &files, &attr, args, env);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attr);
    free(cell_home);
    free(user_home);
    free(user_name);
    free(log_name);
    free(tmp_dir);
    if (!result) {
        fprintf(stderr, "Cell: rerouted Steam game %s to its compatibility engine\n", matched_game);
        _exit(0);
    }
}

static int vsync_for_program(const char *setting, const char *scope) {
    const char *mode = getenv(setting), *owner = getenv(scope);
    if (!mode || !owner || (strcmp(mode, "0") && strcmp(mode, "1"))) return -1;
    if (strcasecmp(owner, program) &&
        (strcasecmp(owner, "steam.exe") || (strcmp(program, "steamwebhelper.exe") && strcmp(program, "steamwebhelper_real.exe"))) &&
        (strcasecmp(owner, "epicgameslauncher.exe") || strcmp(program, "epicwebhelper.exe") != 0)) return -1;
    return *mode == '1';
}

static void configure_dxvk_vsync(void) {
    const char *added = getenv("CELL_DXVK_VSYNC_ADDED"), *current = getenv("DXVK_CONFIG");
    size_t length = current ? strlen(current) : 0, suffix = added ? strlen(added) : 0;
    if (suffix && length >= suffix && !strcmp(current + length - suffix, added)) length -= suffix;
    int value = vsync_for_program("CELL_DXVK_VSYNC", "CELL_DXVK_VSYNC_PROGRAM");
    if (!suffix && value < 0) return;
    char option[80] = {0}, *new_config = NULL;
    if (value >= 0) snprintf(option, sizeof(option), "%sdxgi.syncInterval=%d;d3d9.presentInterval=%d", length ? ";" : "", value, value);
    if (asprintf(&new_config, "%.*s%s", (int)length, current ?: "", option) < 0) return;
    if (*new_config) setenv("DXVK_CONFIG", new_config, 1);
    else unsetenv("DXVK_CONFIG");
    free(new_config);
    if (*option) setenv("CELL_DXVK_VSYNC_ADDED", option, 1);
    else unsetenv("CELL_DXVK_VSYNC_ADDED");
}

static int metal_vsync;
static void (*original_set_layer_sync)(id, SEL, BOOL);
static id (*original_next_drawable)(id, SEL);

static void set_layer_sync(id layer, SEL selector, BOOL requested) {
    (void)requested;
    original_set_layer_sync(layer, selector, metal_vsync);
}

static id next_layer_drawable(id layer, SEL selector) {
    if (sendBool(layer, "displaySyncEnabled") != metal_vsync)
        original_set_layer_sync(layer, sel("setDisplaySyncEnabled:"), metal_vsync);
    return original_next_drawable(layer, selector);
}

static void configure_metal_vsync(void) {
    metal_vsync = vsync_for_program("CELL_METAL_VSYNC", "CELL_METAL_VSYNC_PROGRAM");
    if (metal_vsync < 0) return;
    dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY | RTLD_LOCAL);
    Class layer = objc_getClass("CAMetalLayer");
    Method setter = layer ? class_getInstanceMethod(layer, sel("setDisplaySyncEnabled:")) : NULL;
    Method next = layer ? class_getInstanceMethod(layer, sel("nextDrawable")) : NULL;
    if (!setter || !next) return;
    original_set_layer_sync = (void (*)(id, SEL, BOOL))method_getImplementation(setter);
    original_next_drawable = (id (*)(id, SEL))method_getImplementation(next);
    method_setImplementation(setter, (IMP)set_layer_sync);
    method_setImplementation(next, (IMP)next_layer_drawable);
}

// SDL creates its main window after Wine initializes. Finder may still own the
// key window, so look for the titled game window directly on the Cocoa thread.
static void transport_fullscreen(int remaining) {
    if (!remaining) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            id app = sendObject((id)objc_getClass("NSApplication"), "sharedApplication");
            id windows = sendObject(app, "windows");
            unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel("count"));
            for (unsigned long i = 0; i < count; i++) {
                id w = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel("objectAtIndex:"), i);
                if (!sendBool(w, "isVisible") || sendBool(w, "isMiniaturized") || sendObject(w, "parentWindow")) continue;
                const char *title = ((const char *(*)(id, SEL))objc_msgSend)(sendObject(w, "title"), sel("UTF8String"));
                if (!title || !strcasestr(title, "Transport Fever 2")) continue;
                unsigned long style = ((unsigned long (*)(id, SEL))objc_msgSend)(w, sel("styleMask"));
                if (style & (1UL << 14)) return;
                if (!(style & 1) || sendRect(w, "frame").size.width < 320) continue;
                ((void (*)(id, SEL, BOOL))objc_msgSend)(app, sel("activateIgnoringOtherApps:"), YES);
                ((void (*)(id, SEL, id))objc_msgSend)(w, sel("makeKeyAndOrderFront:"), nil);
                ((void (*)(id, SEL, id))objc_msgSend)(w, sel("toggleFullScreen:"), nil);
                return;
            }
            transport_fullscreen(remaining - 1);
        }
    });
}

static void start_game_hotkey(void) {
    static int started;
    if (started) return;
    const char *steam_helpers[] = { "steam.exe", "steamwebhelper.exe", "steamwebhelper_real.exe", "steamservice.exe",
                                   "gameoverlayui.exe", "gameoverlayui64.exe",
                                   "epicgameslauncher.exe", "epicwebhelper.exe",
                                   "eadesktop.exe", "easteamlauncher.exe",
                                   "easteamauthhelper.exe", "eabackgroundservice.exe", NULL };
    for (int i = 0; steam_helpers[i]; i++) if (!strcmp(program, steam_helpers[i])) return;
    const char *mode = getenv("CELL_GAME_FORCE_QUIT"), *owner = getenv("CELL_GAME_FORCE_QUIT_PROGRAM");
    int game = 0;
    if (mode && owner && !strcasecmp(owner, program)) game = !strcmp(mode, "1");
    else {
        // Steam supplies this even for games installed after Cell last refreshed its library.
        game = steam_game_id(getenv("SteamAppId")) || steam_game_id(getenv("SteamGameId"));
    }
    const char *helper = getenv("CELL_GAME_HOTKEY_HELPER"), *requests = getenv("CELL_GAME_QUIT_REQUESTS");
    char helper_path[2048], requests_path[2048];
    // A Steam client already running before an update has the older environment. Its new children still
    // load this library from Support, where the companion is installed beside it.
    Dl_info library;
    if ((!helper || !requests) && dladdr((const void *)start_game_hotkey, &library) && library.dli_fname) {
        const char *slash = strrchr(library.dli_fname, '/');
        size_t directory = slash ? (size_t)(slash - library.dli_fname) : 0;
        if (directory && directory + 32 < sizeof(helper_path)) {
            snprintf(helper_path, sizeof(helper_path), "%.*s/cell-game-hotkey", (int)directory, library.dli_fname);
            snprintf(requests_path, sizeof(requests_path), "%.*s/ForceQuitRequests", (int)directory, library.dli_fname);
            if (!helper) helper = helper_path;
            if (!requests) requests = requests_path;
        }
    }
    if (!game) return;
    started = 1;
    const char *fullscreen = getenv("CELL_START_FULLSCREEN");
    if (!strcasecmp(program, "transportfever2.exe") && fullscreen && !strcmp(fullscreen, "1"))
        transport_fullscreen(60);
    if (!helper || !requests || access(helper, X_OK)) { started = 0; return; }
    char pid[32]; snprintf(pid, sizeof(pid), "%d", getpid());
    const char *pause = getenv("CELL_PAUSE_IN_BACKGROUND");
    char *arguments[] = { (char *)helper, pid, (char *)requests,
                          mode && owner && !strcasecmp(owner, program) && pause && !strcmp(pause, "1") ? "1" : NULL, NULL };
    char **current = *_NSGetEnviron(); size_t count = 0;
    while (current[count]) count++;
    char **environment = calloc(count + 1, sizeof(char *));
    if (!environment) return;
    size_t used = 0;
    for (size_t i = 0; i < count; i++) if (strncmp(current[i], "DYLD_", 5)) environment[used++] = current[i];
    posix_spawnattr_t attributes; posix_spawn_file_actions_t files;
    posix_spawnattr_init(&attributes); posix_spawn_file_actions_init(&files);
    // A companion must not keep Wine's private sockets open after the game dies.
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_addinherit_np(&files, STDOUT_FILENO);
    posix_spawn_file_actions_addinherit_np(&files, STDERR_FILENO);
    pid_t child;
    int error = posix_spawn(&child, helper, &files, &attributes, arguments, environment);
    if (error) fprintf(stderr, "Cell: unable to start game shortcut (%d)\n", error);
    posix_spawn_file_actions_destroy(&files); posix_spawnattr_destroy(&attributes); free(environment);
}

typedef void (*post_key_function)(id, SEL, unsigned short, BOOL, unsigned long, id);
static post_key_function original_post_key;
static unsigned short mapped_keys[128];

static void post_mapped_key(id window, SEL selector, unsigned short code, BOOL pressed, unsigned long flags, id event) {
    if (code < 128 && mapped_keys[code]) code = mapped_keys[code] - 1;
    original_post_key(window, selector, code, pressed, flags, event);
}

static void install_key_map(void) {
    const char *map = getenv("CELL_KEY_MAP"), *owner = getenv("CELL_KEY_MAP_PROGRAM");
    if (!map || !*map || !owner || strcasecmp(owner, program) || original_post_key) return;
    while (*map) {
        unsigned from, to;
        int consumed = 0;
        if (sscanf(map, "%u:%u%n", &from, &to, &consumed) != 2 || from >= 128 || to >= 128) return;
        mapped_keys[from] = to + 1;
        map += consumed;
        if (!*map) break;
        if (*map++ != ',') return;
    }
    Class window = objc_getClass("WineWindow");
    Method method = window ? class_getInstanceMethod(window, sel("postKey:pressed:modifiers:event:")) : NULL;
    if (!method) return;
    original_post_key = (post_key_function)method_getImplementation(method);
    method_setImplementation(method, (IMP)post_mapped_key);
}

/* ---- Memory leak guard (the Memory Leak Guard plugin: CELL_MEMORY_WATCH=1) ----
 * Some games keep growing for as long as they run (Forza Horizon 4 and 5) until macOS swaps, the game stutters and
 * it eventually crashes. Memory a game still holds can't be taken back from outside without breaking it, and asking
 * the allocator for freed pages doesn't help Wine games: under Rosetta neither malloc_zone_pressure_relief (only a
 * fallback stub on macOS 27's default zone) nor madvise/mach_vm_behavior_set(REUSABLE) lowers the footprint (measured
 * 2026-11-25; natively REUSABLE takes 513 MB to 1 MB, translated it stays at 515 MB). So this watches instead: every
 * CELL_MEMORY_WATCH_INTERVAL minutes (default 2) it logs the footprint when it has moved by 256 MB, and once past
 * CELL_MEMORY_WARN_GB (gigabytes; "auto" = 75% of the Mac's memory; "off") it logs a line for the plugin's diagnostic
 * and, with CELL_MEMORY_NOTIFY=1, shows a Mac notification to save and restart — again for every further eighth of
 * the Mac's memory, and when macOS reports critical memory pressure (at most every 10 minutes). */
static uint64_t memory_warn_bytes, memory_step_bytes, memory_next_warning, memory_last_logged;
static int memory_notify;
static time_t memory_last_pressure_notice;

static uint64_t memory_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

/* A Mac notification through osascript, without Wine's variables or open files. */
static void memory_notification(const char *message) {
    if (!memory_notify) return;
    char script[512];
    snprintf(script, sizeof(script), "display notification \"%s\" with title \"Cell\" subtitle \"Memory Leak Guard\"", message);
    char *arguments[] = { "/usr/bin/osascript", "-e", script, NULL };
    char **current = *_NSGetEnviron(); size_t count = 0;
    while (current[count]) count++;
    char **environment = calloc(count + 1, sizeof(char *));
    if (!environment) return;
    size_t used = 0;
    for (size_t i = 0; i < count; i++) if (strncmp(current[i], "DYLD_", 5)) environment[used++] = current[i];
    posix_spawnattr_t attributes; posix_spawn_file_actions_t files;
    posix_spawnattr_init(&attributes); posix_spawn_file_actions_init(&files);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&files, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t child;
    if (!posix_spawn(&child, arguments[0], &files, &attributes, arguments, environment)) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ int status; waitpid(child, &status, 0); });
    }
    posix_spawn_file_actions_destroy(&files); posix_spawnattr_destroy(&attributes); free(environment);
}

static void check_memory(void) {
    const uint64_t mb = 1024ULL * 1024ULL;
    uint64_t now = memory_footprint();
    if (!now) return;
    if (now > memory_last_logged + 256 * mb || now + 256 * mb < memory_last_logged) {
        fprintf(stderr, "Cell memory: footprint %llu MB\n", (unsigned long long)(now / mb));
        memory_last_logged = now;
    }
    if (!memory_next_warning || now < memory_next_warning) return;
    fprintf(stderr, "Cell memory: footprint %llu MB passed the %llu MB limit; the game itself holds this memory\n",
            (unsigned long long)(now / mb), (unsigned long long)(memory_next_warning / mb));
    char message[200];
    snprintf(message, sizeof(message), "This game now uses %.1f GB and keeps growing. Save, then restart it before the Mac starts swapping.",
             (double)now / (1024.0 * mb));
    memory_notification(message);
    while (memory_next_warning <= now) memory_next_warning += memory_step_bytes;
}

static void start_memory_watch(void) {
    static int started;
    const char *mode = getenv("CELL_MEMORY_WATCH");
    if (started || !mode || strcmp(mode, "1")) return;
    // The plugin's variables reach whatever Cell starts for the game; only the game itself is watched.
    const char *launchers[] = { "steam.exe", "steamwebhelper.exe", "steamwebhelper_real.exe", "steamservice.exe",
                                "gameoverlayui.exe", "gameoverlayui64.exe",
                                "epicgameslauncher.exe", "epicwebhelper.exe",
                                "steamerrorreporter.exe", "steamerrorreporter64.exe", "crashpad_handler.exe", NULL };
    for (int i = 0; launchers[i]; i++) if (!strcmp(program, launchers[i])) return;
    started = 1;

    const char *interval_text = getenv("CELL_MEMORY_WATCH_INTERVAL");
    double minutes = interval_text ? atof(interval_text) : 0;
    if (!(minutes > 0)) minutes = 2;
    if (minutes < 0.25) minutes = 0.25;
    if (minutes > 60) minutes = 60;

    uint64_t total = 0;
    size_t length = sizeof(total);
    sysctlbyname("hw.memsize", &total, &length, NULL, 0);
    memory_step_bytes = total ? total / 8 : 2ULL << 30;
    const char *warn = getenv("CELL_MEMORY_WARN_GB");
    if (!warn || !*warn || !strcasecmp(warn, "auto") || !strcasecmp(warn, "automatic")) memory_warn_bytes = total / 4 * 3;
    else if (strcasecmp(warn, "off") && atof(warn) > 0) memory_warn_bytes = (uint64_t)(atof(warn) * 1024.0 * 1024.0 * 1024.0);
    memory_next_warning = memory_warn_bytes;
    const char *notify = getenv("CELL_MEMORY_NOTIFY");
    memory_notify = !notify || strcmp(notify, "0");

    dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    dispatch_queue_t queue = dispatch_queue_create("dev.cell.memory-watch", attributes);
    uint64_t period = (uint64_t)(minutes * 60.0 * NSEC_PER_SEC);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)period), period, period / 10);
    dispatch_source_set_event_handler(timer, ^{ check_memory(); });
    dispatch_resume(timer);
    dispatch_source_t pressure = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, DISPATCH_MEMORYPRESSURE_CRITICAL, queue);
    dispatch_source_set_event_handler(pressure, ^{
        uint64_t now = memory_footprint();
        fprintf(stderr, "Cell memory: macOS reports critical memory pressure; footprint %llu MB\n",
                (unsigned long long)(now / (1024ULL * 1024ULL)));
        time_t clock = time(NULL);
        if (clock - memory_last_pressure_notice < 600) return;
        memory_last_pressure_notice = clock;
        char message[200];
        snprintf(message, sizeof(message), "The Mac is low on memory (this game uses %.1f GB). Save, then restart the game.",
                 (double)now / (1024.0 * 1024.0 * 1024.0));
        memory_notification(message);
    });
    dispatch_resume(pressure);
    fprintf(stderr, "Cell memory: watching %s every %g min (warn at %llu MB)\n", program, minutes,
            (unsigned long long)(memory_warn_bytes / (1024ULL * 1024ULL)));
}

static void (*original_wine_send_event)(id, SEL, id);
static void (*original_wine_handle_scroll_wheel)(id, SEL, id);
static void (*original_set_frame_from_wine)(id, SEL, CGRect);
static void (*original_set_window_features)(id, SEL, const void *);
static void (*original_adjust_fullscreen_behavior)(id, SEL, unsigned long);
static void (*original_make_key_and_order_front)(id, SEL, id);
static void (*original_window_did_enter_fs)(id, SEL, id);
static void (*original_window_did_exit_fs)(id, SEL, id);
static BOOL (*original_implicitly_disallow_tiling)(id, SEL);
static BOOL (*original_prevent_resizing)(id, SEL);
static void (*original_set_wine_min_max_size)(id, SEL, CGSize, CGSize);
static void (*original_set_content_min_size)(id, SEL, CGSize);
static void (*original_set_content_max_size)(id, SEL, CGSize);
static void (*original_set_style_mask)(id, SEL, unsigned long);
static void (*original_set_collection_behavior)(id, SEL, unsigned long);

static ptrdiff_t wine_drag_phase_offset = -1;
static BOOL native_drag_hook_installed;
static BOOL native_drag_active;
static BOOL native_drag_ws_started;
static long active_drag_window_number;
static CFAbsoluteTime active_drag_started_at;
static int drag_fallback_released_polls;
static BOOL native_drag_trace;
static BOOL configuring_native_window;

static id last_mousedown_event;
static long last_mousedown_window;
static CFAbsoluteTime last_mousedown_time;
static BOOL last_mousedown_in_empty_titlebar;
static CGPoint last_mousedown_point;
static CFAbsoluteTime last_native_drag_ended_at;
static CGRect last_drag_before_frame;
static BOOL last_drag_did_resize;
static int last_drag_resize_resync_count;

static long chrome_configured_win[8];
static BOOL chrome_configured_fs[8];
static int chrome_configured_count;

static long pending_dblclick_window;
static CFAbsoluteTime pending_dblclick_time;
static CGPoint pending_dblclick_point;
static CFAbsoluteTime last_dblclick_handled_at;
static CGRect saved_pre_fill_frame;
static long saved_pre_fill_window;

enum {
    CELL_DBLCLICK_MAXIMIZE = 0,
    CELL_DBLCLICK_FILL = 1,
    CELL_DBLCLICK_MINIMIZE = 2,
    CELL_DBLCLICK_NONE = 3,
};

static FILE *native_drag_trace_fp(void) {
    static FILE *fp = NULL;
    static BOOL opened = NO;
    if (!opened) {
        opened = YES;
        const char *env = getenv("CELL_NATIVE_WINDOW_DRAG_TRACE");
        if (env && env[0] == '/') fp = fopen(env, "a");
    }
    return fp;
}

#define NATIVE_DRAG_LOG(...) do { \
    if (native_drag_trace) { \
        fprintf(stderr, __VA_ARGS__); \
        fflush(stderr); \
        FILE *tfp_ = native_drag_trace_fp(); \
        if (tfp_) { \
            fprintf(tfp_, __VA_ARGS__); \
            fflush(tfp_); \
        } \
    } \
} while (0)

static id wine_app_controller(void) {
    Class cls = objc_getClass("WineApplicationController");
    if (!cls || !responds((id)cls, "sharedController")) return nil;
    return sendObject((id)cls, "sharedController");
}

static int read_drag_phase(id window) {
    if (!window || wine_drag_phase_offset < 0) return 0;
    return *(const int *)((const char *)window + wine_drag_phase_offset);
}

static BOOL is_native_tileable_steam_window(id window, BOOL allow_small_for_features) {
    if (!window || !native_window_drag_enabled()) return NO;
    if (sendObject(window, "parentWindow") || sendBool(window, "isSheet")) return NO;
    unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
    BOOL is_fs = (mask & (1UL << 14)) != 0;
    long level = ((long (*)(id, SEL))objc_msgSend)(window, sel("level"));
    if (!is_fs && level != 0) return NO;
    if (responds(window, "isFloatingPanel") && sendBool(window, "isFloatingPanel")) return NO;
    if (!sendBool(window, "canBecomeMainWindow")) return NO;
    if (!allow_small_for_features) {
        CGRect frame = sendRect(window, "frame");
        if (frame.size.width < 400.0 || frame.size.height < 260.0) return NO;
    }
    return YES;
}

static void apply_native_tile_size_bounds(id window) {
    if (!window) return;
    CGSize tile_min = CGSizeMake(400.0, 300.0);
    CGSize tile_max = CGSizeMake(100000.0, 100000.0);
    if (original_set_content_min_size) {
        original_set_content_min_size(window, sel("setContentMinSize:"), tile_min);
    } else if (responds(window, "setContentMinSize:")) {
        ((void (*)(id, SEL, CGSize))objc_msgSend)(window, sel("setContentMinSize:"), tile_min);
    }
    if (original_set_content_max_size) {
        original_set_content_max_size(window, sel("setContentMaxSize:"), tile_max);
    } else if (responds(window, "setContentMaxSize:")) {
        ((void (*)(id, SEL, CGSize))objc_msgSend)(window, sel("setContentMaxSize:"), tile_max);
    }
    if (responds(window, "setMinFullScreenContentSize:")) {
        ((void (*)(id, SEL, CGSize))objc_msgSend)(window, sel("setMinFullScreenContentSize:"), tile_min);
    }
}

static void apply_native_steam_window_chrome(id window) {
    if (!window) return;
    unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
    BOOL is_fs = (mask & (1UL << 14)) != 0;
    if (responds(window, "setTitlebarAppearsTransparent:")) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setTitlebarAppearsTransparent:"), YES);
    }
    if (responds(window, "setTitleVisibility:")) {
        ((void (*)(id, SEL, long))objc_msgSend)(window, sel("setTitleVisibility:"), 1L);
    }
    if (responds(window, "setTitlebarSeparatorStyle:")) {
        ((void (*)(id, SEL, long))objc_msgSend)(window, sel("setTitlebarSeparatorStyle:"), 1L);
    }
    if (responds(window, "setMovable:")) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setMovable:"), YES);
    }
    if (responds(window, "setMovableByWindowBackground:")) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setMovableByWindowBackground:"), NO);
    }
    if (responds(window, "setHasShadow:")) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, sel("setHasShadow:"), YES);
    }
    if (responds(window, "standardWindowButton:")) {
        BOOL hide_buttons = !is_fs;
        for (unsigned long btn = 0; btn <= 2; btn++) {
            id b = ((id (*)(id, SEL, unsigned long))objc_msgSend)(window, sel("standardWindowButton:"), btn);
            if (b && responds(b, "setHidden:")) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(b, sel("setHidden:"), hide_buttons);
            }
        }
    }
}

static BOOL is_chrome_configured(long win_num, BOOL is_fs) {
    if (win_num <= 0) return NO;
    for (int i = 0; i < chrome_configured_count; i++) {
        if (chrome_configured_win[i] == win_num) {
            return chrome_configured_fs[i] == is_fs;
        }
    }
    return NO;
}

static void mark_chrome_configured(long win_num, BOOL is_fs) {
    if (win_num <= 0) return;
    for (int i = 0; i < chrome_configured_count; i++) {
        if (chrome_configured_win[i] == win_num) {
            chrome_configured_fs[i] = is_fs;
            return;
        }
    }
    int idx = chrome_configured_count < 8 ? chrome_configured_count++ : (int)(win_num % 8);
    chrome_configured_win[idx] = win_num;
    chrome_configured_fs[idx] = is_fs;
}

static unsigned long native_steam_target_style_mask(unsigned long cur_mask) {
    return (1UL << 0)  /* Titled */
         | (1UL << 1)  /* Closable */
         | (1UL << 2)  /* Miniaturizable */
         | (1UL << 3)  /* Resizable */
         | (1UL << 15) /* FullSizeContentView */
         | (cur_mask & (1UL << 14)); /* Preserve FullScreen */
}

static unsigned long native_steam_target_collection_behavior(unsigned long cur_cb) {
    unsigned long clear_cb = (1UL << 8)   /* FullScreenAuxiliary */
                           | (1UL << 9)   /* FullScreenNone */
                           | (1UL << 12)  /* FullScreenDisallowsTiling */
                           | (1UL << 17); /* Auxiliary */
    unsigned long set_cb   = (1UL << 2)   /* Managed */
                           | (1UL << 5)   /* ParticipatesInCycle */
                           | (1UL << 7)   /* FullScreenPrimary */
                           | (1UL << 11)  /* FullScreenAllowsTiling */
                           | (1UL << 16); /* Primary */
    return (cur_cb & ~clear_cb) | set_cb;
}

static void configure_native_steam_window(id window, BOOL allow_small_for_features) {
    if (configuring_native_window || !is_native_tileable_steam_window(window, allow_small_for_features)) return;
    configuring_native_window = YES;

    unsigned long cur_mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
    unsigned long target_mask = native_steam_target_style_mask(cur_mask);
    BOOL mask_changed = (cur_mask != target_mask);
    if (mask_changed) {
        ((void (*)(id, SEL, unsigned long))objc_msgSend)(window, sel("setStyleMask:"), target_mask);
    }

    unsigned long cur_cb = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("collectionBehavior"));
    unsigned long target_cb = native_steam_target_collection_behavior(cur_cb);
    BOOL cb_changed = (cur_cb != target_cb);
    if (cb_changed) {
        ((void (*)(id, SEL, unsigned long))objc_msgSend)(window, sel("setCollectionBehavior:"), target_cb);
    }

    long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    BOOL is_fs = (target_mask & (1UL << 14)) != 0;
    if (mask_changed || cb_changed || !is_chrome_configured(win_num, is_fs)) {
        apply_native_steam_window_chrome(window);
        apply_native_tile_size_bounds(window);
        mark_chrome_configured(win_num, is_fs);
    }

    if (native_drag_trace && (mask_changed || cb_changed)) {
        int supports_tiling = responds(window, "_cgsWindowSaysSupportsTiling")
            ? (sendBool(window, "_cgsWindowSaysSupportsTiling") ? 1 : 0) : -1;
        int can_fs_tile = responds(window, "_canEnterFullScreenOrTileMode")
            ? (sendBool(window, "_canEnterFullScreenOrTileMode") ? 1 : 0) : -1;
        int disallow_tiling = responds(window, "_implicitlyDisallowTiling")
            ? (sendBool(window, "_implicitlyDisallowTiling") ? 1 : 0) : -1;
        int prevent_resize = responds(window, "preventResizing")
            ? (sendBool(window, "preventResizing") ? 1 : 0) : -1;
        NATIVE_DRAG_LOG("[cell-native-drag] configured window=%ld style=0x%lx cb=0x%lx supportsTiling=%d canEnterFS=%d disallowTiling=%d preventResizing=%d\n",
                        win_num, target_mask, target_cb, supports_tiling, can_fs_tile, disallow_tiling, prevent_resize);
    }

    configuring_native_window = NO;
}

static int read_system_titlebar_double_click_action(void) {
    CFPropertyListRef val = CFPreferencesCopyAppValue(CFSTR("AppleActionOnDoubleClick"), kCFPreferencesAnyApplication);
    int action = CELL_DBLCLICK_MAXIMIZE;
    if (val) {
        if (CFGetTypeID(val) == CFStringGetTypeID()) {
            CFStringRef str = (CFStringRef)val;
            if (CFStringCompare(str, CFSTR("Fill"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
                action = CELL_DBLCLICK_FILL;
            } else if (CFStringCompare(str, CFSTR("Minimize"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
                action = CELL_DBLCLICK_MINIMIZE;
            } else if (CFStringCompare(str, CFSTR("None"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
                action = CELL_DBLCLICK_NONE;
            } else if (CFStringCompare(str, CFSTR("Maximize"), kCFCompareCaseInsensitive) == kCFCompareEqualTo
                    || CFStringCompare(str, CFSTR("Zoom"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
                action = CELL_DBLCLICK_MAXIMIZE;
            }
        }
        CFRelease(val);
    }
    return action;
}

static void perform_native_fill_toggle(id window) {
    id screen = sendObject(window, "screen");
    if (!screen) return;
    CGRect visible = sendRect(screen, "visibleFrame");
    CGRect current = sendRect(window, "frame");
    long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    BOOL already_filled = fabs(current.origin.x - visible.origin.x) <= 2.0
                       && fabs(current.origin.y - visible.origin.y) <= 2.0
                       && fabs(current.size.width - visible.size.width) <= 2.0
                       && fabs(current.size.height - visible.size.height) <= 2.0;
    CGRect target;
    if (already_filled && saved_pre_fill_window == win_num
        && saved_pre_fill_frame.size.width >= 400.0 && saved_pre_fill_frame.size.height >= 260.0) {
        target = saved_pre_fill_frame;
    } else {
        saved_pre_fill_frame = current;
        saved_pre_fill_window = win_num;
        target = visible;
    }
    ((void (*)(id, SEL, CGRect, BOOL, BOOL))objc_msgSend)(
        window, sel("setFrame:display:animate:"), target, YES, YES);
}

static void execute_system_titlebar_double_click(id window) {
    if (!window) return;
    configure_native_steam_window(window, NO);
    int action = read_system_titlebar_double_click_action();
    if (native_drag_trace) {
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        NATIVE_DRAG_LOG("[cell-native-drag] titlebar double-click window=%ld action=%d\n", win_num, action);
    }
    unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
    switch (action) {
        case CELL_DBLCLICK_NONE:
            break;
        case CELL_DBLCLICK_MINIMIZE:
            if (!(mask & (1UL << 14)) && responds(window, "miniaturize:")) {
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("miniaturize:"), nil);
            }
            return;
        case CELL_DBLCLICK_FILL:
            if (responds(window, "_zoomFill:")) {
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("_zoomFill:"), nil);
            } else {
                perform_native_fill_toggle(window);
            }
            break;
        case CELL_DBLCLICK_MAXIMIZE:
        default:
            if (responds(window, "performZoom:")) {
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("performZoom:"), nil);
            } else if (responds(window, "zoom:")) {
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("zoom:"), nil);
            } else {
                perform_native_fill_toggle(window);
            }
            break;
    }
    long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    if (responds(window, "windowDidResize:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(window, sel("windowDidResize:"), nil);
    }
    if (responds(window, "windowDidMove:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(window, sel("windowDidMove:"), nil);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            Class app_cls = objc_getClass("NSApplication");
            id app = app_cls ? sendObject((id)app_cls, "sharedApplication") : nil;
            id w = (app && win_num > 0 && responds(app, "windowWithWindowNumber:"))
                ? ((id (*)(id, SEL, long))objc_msgSend)(app, sel("windowWithWindowNumber:"), win_num)
                : nil;
            if (w) {
                if (responds(w, "windowDidResize:")) ((void (*)(id, SEL, id))objc_msgSend)(w, sel("windowDidResize:"), nil);
                if (responds(w, "windowDidMove:")) ((void (*)(id, SEL, id))objc_msgSend)(w, sel("windowDidMove:"), nil);
            }
        }
    });
}

static id wine_window_for_number(long win_num) {
    if (win_num <= 0) return nil;
    Class app_cls = objc_getClass("NSApplication");
    id app = app_cls ? sendObject((id)app_cls, "sharedApplication") : nil;
    if (!app || !responds(app, "windowWithWindowNumber:")) return nil;
    return ((id (*)(id, SEL, long))objc_msgSend)(app, sel("windowWithWindowNumber:"), win_num);
}

static void clear_last_mousedown(void) {
    if (last_mousedown_event) {
        ((void (*)(id, SEL))objc_msgSend)(last_mousedown_event, sel("release"));
        last_mousedown_event = nil;
    }
    last_mousedown_window = 0;
    last_mousedown_time = 0;
    last_mousedown_in_empty_titlebar = NO;
    last_mousedown_point = CGPointZero;
}

static void set_last_mousedown(id window, id event) {
    clear_last_mousedown();
    if (!window || !event) return;
    last_mousedown_event = sendObject(event, "retain");
    last_mousedown_window = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    last_mousedown_time = CFAbsoluteTimeGetCurrent();
}

static void dispatch_synthetic_mouse_up(id window) {
    if (!window) return;
    id controller = wine_app_controller();
    Class event_cls = objc_getClass("NSEvent");
    id up = nil;
    if (event_cls) {
        CGPoint screen_pt = ((CGPoint (*)(id, SEL))objc_msgSend)((id)event_cls, sel("mouseLocation"));
        CGRect frame = sendRect(window, "frame");
        CGPoint win_pt = CGPointMake(screen_pt.x - frame.origin.x, screen_pt.y - frame.origin.y);
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        double timestamp = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        if (timestamp <= 0.0 && last_mousedown_event) {
            timestamp = ((double (*)(id, SEL))objc_msgSend)(last_mousedown_event, sel("timestamp")) + 0.01;
        }
        up = ((id (*)(id, SEL, unsigned long, CGPoint, unsigned long, double, long, id, long, long, float))objc_msgSend)(
            (id)event_cls,
            sel("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
            2UL /* NSEventTypeLeftMouseUp */,
            win_pt,
            0UL,
            timestamp,
            win_num,
            nil,
            0L,
            1L,
            0.0f);
    }
    if (controller && responds(controller, "window:isBeingDragged:")) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, sel("window:isBeingDragged:"), window, NO);
    }
    if (up && controller && responds(controller, "handleMouseButton:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, sel("handleMouseButton:"), up);
    }
    if (controller && responds(controller, "releaseMouseCapture")) {
        ((void (*)(id, SEL))objc_msgSend)(controller, sel("releaseMouseCapture"));
    }
    if (up && original_wine_send_event) {
        original_wine_send_event(window, sel("sendEvent:"), up);
    }
}

static void finish_native_window_drag(long win_num, const char *reason) {
    native_drag_active = NO;
    native_drag_ws_started = NO;
    active_drag_window_number = 0;
    active_drag_started_at = 0;
    drag_fallback_released_polls = 0;
    pending_dblclick_window = 0;
    pending_dblclick_time = 0;
    pending_dblclick_point = CGPointZero;
    last_native_drag_ended_at = CFAbsoluteTimeGetCurrent();

    id window = wine_window_for_number(win_num);
    if (!window) return;

    CGRect before = last_drag_before_frame;
    CGRect after = sendRect(window, "frame");
    last_drag_did_resize = fabs(after.size.width - before.size.width) >= 1.0
                        || fabs(after.size.height - before.size.height) >= 1.0;
    last_drag_resize_resync_count = 0;

    if (read_drag_phase(window) > 0 && responds(window, "endWindowDragging")) {
        ((void (*)(id, SEL))objc_msgSend)(window, sel("endWindowDragging"));
    }
    if (responds(window, "windowDidMove:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(window, sel("windowDidMove:"), nil);
    }
    if (last_drag_did_resize && responds(window, "windowDidResize:")) {
        ((void (*)(id, SEL, id))objc_msgSend)(window, sel("windowDidResize:"), nil);
    }
    dispatch_synthetic_mouse_up(window);
    clear_last_mousedown();

    NATIVE_DRAG_LOG("[cell-native-drag] end reason=%s win=%ld origin=(%.1f,%.1f) size=(%.1f,%.1f) delta=(%.1f,%.1f) resized=%d\n",
                    reason ? reason : "unknown", win_num, after.origin.x, after.origin.y,
                    after.size.width, after.size.height,
                    after.origin.x - before.origin.x, after.origin.y - before.origin.y,
                    last_drag_did_resize ? 1 : 0);

    __block CGRect last_synced = after;
    double delays[2] = { 0.25, 0.55 };
    for (int i = 0; i < 2; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool {
                id w = wine_window_for_number(win_num);
                if (!w || native_drag_active) return;
                CGRect now_frame = sendRect(w, "frame");
                BOOL changed = fabs(now_frame.origin.x - last_synced.origin.x) >= 1.0
                            || fabs(now_frame.origin.y - last_synced.origin.y) >= 1.0
                            || fabs(now_frame.size.width - last_synced.size.width) >= 1.0
                            || fabs(now_frame.size.height - last_synced.size.height) >= 1.0;
                if (changed) {
                    last_synced = now_frame;
                    last_drag_did_resize = YES;
                    last_native_drag_ended_at = CFAbsoluteTimeGetCurrent();
                    if (responds(w, "windowDidMove:")) ((void (*)(id, SEL, id))objc_msgSend)(w, sel("windowDidMove:"), nil);
                    if (responds(w, "windowDidResize:")) ((void (*)(id, SEL, id))objc_msgSend)(w, sel("windowDidResize:"), nil);
                    NATIVE_DRAG_LOG("[cell-native-drag] post-tile-sync win=%ld origin=(%.1f,%.1f) size=(%.1f,%.1f)\n",
                                    win_num, now_frame.origin.x, now_frame.origin.y, now_frame.size.width, now_frame.size.height);
                }
            }
        });
    }
}

static void native_drag_will_start_cb(CFNotificationCenterRef center, void *observer, CFNotificationName name,
                                      const void *object, CFDictionaryRef info) {
    if (!object || !pthread_main_np()) return;
    Class wine = objc_getClass("WineWindow");
    id obj = (id)object;
    if (!wine || !((BOOL (*)(id, SEL, Class))objc_msgSend)(obj, sel("isKindOfClass:"), wine)) return;
    long win_num = ((long (*)(id, SEL))objc_msgSend)(obj, sel("windowNumber"));
    if (native_drag_active && win_num == active_drag_window_number) {
        native_drag_ws_started = YES;
        NATIVE_DRAG_LOG("[cell-native-drag] ws-start win=%ld\n", win_num);
    }
}

static void native_drag_did_end_cb(CFNotificationCenterRef center, void *observer, CFNotificationName name,
                                   const void *object, CFDictionaryRef info) {
    if (!object || !pthread_main_np()) return;
    Class wine = objc_getClass("WineWindow");
    id obj = (id)object;
    if (!wine || !((BOOL (*)(id, SEL, Class))objc_msgSend)(obj, sel("isKindOfClass:"), wine)) return;
    long win_num = ((long (*)(id, SEL))objc_msgSend)(obj, sel("windowNumber"));
    if ((native_drag_active && win_num == active_drag_window_number)
        || is_native_tileable_steam_window(obj, NO)) {
        finish_native_window_drag(win_num, "ws-end");
    }
}

static void schedule_native_drag_fallback(long win_num) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (!native_drag_active || active_drag_window_number != win_num) return;
            Class event_cls = objc_getClass("NSEvent");
            unsigned long buttons = event_cls
                ? ((unsigned long (*)(id, SEL))objc_msgSend)((id)event_cls, sel("pressedMouseButtons"))
                : 0UL;
            if ((buttons & 1UL) != 0) {
                drag_fallback_released_polls = 0;
                schedule_native_drag_fallback(win_num);
                return;
            }
            drag_fallback_released_polls++;
            if ((!native_drag_ws_started && drag_fallback_released_polls >= 1)
                || (native_drag_ws_started && drag_fallback_released_polls >= 2)) {
                finish_native_window_drag(win_num, native_drag_ws_started ? "ws-stuck-fallback" : "no-ws-start-fallback");
                return;
            }
            schedule_native_drag_fallback(win_num);
        }
    });
}

static void run_native_window_drag(id window, id event, const char *reason) {
    if (!window || !event || native_drag_active) return;
    if (!responds(window, "performWindowDragWithEvent:")) return;

    configure_native_steam_window(window, NO);
    id controller = wine_app_controller();
    if (controller && responds(controller, "releaseMouseCapture")) {
        ((void (*)(id, SEL))objc_msgSend)(controller, sel("releaseMouseCapture"));
    }

    CGRect before = sendRect(window, "frame");
    long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    native_drag_active = YES;
    native_drag_ws_started = NO;
    active_drag_window_number = win_num;
    active_drag_started_at = CFAbsoluteTimeGetCurrent();
    drag_fallback_released_polls = 0;
    pending_dblclick_window = 0;
    pending_dblclick_time = 0;
    pending_dblclick_point = CGPointZero;
    last_drag_before_frame = before;
    last_drag_did_resize = NO;
    last_drag_resize_resync_count = 0;

    NATIVE_DRAG_LOG("[cell-native-drag] start reason=%s win=%ld origin=(%.1f,%.1f) size=(%.1f,%.1f)\n",
                    reason ? reason : "unknown", win_num, before.origin.x, before.origin.y,
                    before.size.width, before.size.height);
    ((void (*)(id, SEL, id))objc_msgSend)(window, sel("performWindowDragWithEvent:"), event);
    clear_last_mousedown();
    schedule_native_drag_fallback(win_num);
}

static long (*original_event_button_number)(id, SEL);
static id cell_override_button_event = nil;
static long cell_override_button_number = -1;

static long cell_event_button_number(id self, SEL selector) {
    if (cell_override_button_event && self == cell_override_button_event && cell_override_button_number >= 0) {
        return cell_override_button_number;
    }
    return original_event_button_number(self, selector);
}

static BOOL swipe_active = NO;
static BOOL swipe_fired = NO;
static BOOL swipe_locked_vertical = NO;
static double swipe_accum_x = 0.0;
static double swipe_accum_y = 0.0;
static CFAbsoluteTime swipe_last_fire_time = 0.0;
static CFAbsoluteTime swipe_suppress_horiz_until = 0.0;

static void dispatch_launcher_nav_button(id controller, id window, CGPoint loc, BOOL go_back) {
    if (!controller) {
        Class app_cls = objc_getClass("NSApplication");
        id app = app_cls ? sendObject((id)app_cls, "sharedApplication") : nil;
        if (app && responds(app, "wineController")) controller = sendObject(app, "wineController");
    }
    if (!controller || !window || !responds(controller, "handleMouseButton:")) return;
    Class event_cls = objc_getClass("NSEvent");
    if (!event_cls) return;
    long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
    double timestamp = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    CGRect frame = sendRect(window, "frame");
    CGPoint clamped = loc;
    if (frame.size.width > 1.0 && frame.size.height > 1.0) {
        if (clamped.x < 1.0) clamped.x = frame.size.width * 0.5;
        if (clamped.x > frame.size.width - 1.0) clamped.x = frame.size.width * 0.5;
        if (clamped.y < 1.0) clamped.y = frame.size.height * 0.5;
        if (clamped.y > frame.size.height - 1.0) clamped.y = frame.size.height * 0.5;
    }
    id down = ((id (*)(id, SEL, unsigned long, CGPoint, unsigned long, double, long, id, long, long, float))objc_msgSend)(
        (id)event_cls,
        sel("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
        25UL /* NSEventTypeOtherMouseDown */,
        clamped, 0UL, timestamp, win_num, nil, 0L, 1L, 1.0f);
    id up = ((id (*)(id, SEL, unsigned long, CGPoint, unsigned long, double, long, id, long, long, float))objc_msgSend)(
        (id)event_cls,
        sel("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
        26UL /* NSEventTypeOtherMouseUp */,
        clamped, 0UL, timestamp + 0.025, win_num, nil, 0L, 1L, 0.0f);
    long button_number = go_back ? 3L : 4L; /* 3 = XBUTTON1 (Back), 4 = XBUTTON2 (Forward) */
    if (down) {
        cell_override_button_event = down;
        cell_override_button_number = button_number;
        ((void (*)(id, SEL, id))objc_msgSend)(controller, sel("handleMouseButton:"), down);
        cell_override_button_event = nil;
        cell_override_button_number = -1;
    }
    if (up) {
        id retained_ctrl = sendObject(controller, "retain");
        id retained_win = sendObject(window, "retain");
        id retained_up = sendObject(up, "retain");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool {
                if (retained_ctrl && retained_win && sendBool(retained_win, "isVisible")
                    && responds(retained_ctrl, "handleMouseButton:")) {
                    cell_override_button_event = retained_up;
                    cell_override_button_number = button_number;
                    ((void (*)(id, SEL, id))objc_msgSend)(retained_ctrl, sel("handleMouseButton:"), retained_up);
                    cell_override_button_event = nil;
                    cell_override_button_number = -1;
                }
                if (retained_up) ((void (*)(id, SEL))objc_msgSend)(retained_up, sel("release"));
                if (retained_win) ((void (*)(id, SEL))objc_msgSend)(retained_win, sel("release"));
                if (retained_ctrl) ((void (*)(id, SEL))objc_msgSend)(retained_ctrl, sel("release"));
            }
        });
    }
}

static double epic_scroll_accum_x = 0.0;
static double epic_scroll_accum_y = 0.0;
static CFAbsoluteTime epic_scroll_last_emit = 0.0;
static unsigned long long epic_scroll_gen = 0;

static void flush_epic_scroll_event(id controller, SEL selector, id event, CGEventRef cg,
                                    int64_t orig_y, int64_t orig_x,
                                    unsigned long phase, unsigned long momentum, CFAbsoluteTime now) {
    int64_t emit_y = (int64_t)trunc(epic_scroll_accum_y);
    int64_t emit_x = (int64_t)trunc(epic_scroll_accum_x);
    epic_scroll_accum_y -= (double)emit_y;
    epic_scroll_accum_x -= (double)emit_x;
    if (phase == 8UL || phase == 16UL || momentum == 8UL) {
        if (emit_y == 0 && fabs(epic_scroll_accum_y) >= 0.35) {
            emit_y = (epic_scroll_accum_y > 0.0) ? 1 : -1;
        }
        if (emit_x == 0 && fabs(epic_scroll_accum_x) >= 0.35) {
            emit_x = (epic_scroll_accum_x > 0.0) ? 1 : -1;
        }
        epic_scroll_accum_y = 0.0;
        epic_scroll_accum_x = 0.0;
    }
    epic_scroll_gen++;
    if (emit_y == 0 && emit_x == 0) return;

    epic_scroll_last_emit = now;
    CGEventSetIntegerValueField(cg, (CGEventField)96 /* kCGScrollWheelEventPointDeltaAxis1 */, emit_y);
    CGEventSetIntegerValueField(cg, (CGEventField)97 /* kCGScrollWheelEventPointDeltaAxis2 */, emit_x);
    original_wine_handle_scroll_wheel(controller, selector, event);
    CGEventSetIntegerValueField(cg, (CGEventField)96 /* kCGScrollWheelEventPointDeltaAxis1 */, orig_y);
    CGEventSetIntegerValueField(cg, (CGEventField)97 /* kCGScrollWheelEventPointDeltaAxis2 */, orig_x);
}

static void cell_wine_handle_scroll_wheel(id controller, SEL selector, id event) {
    if (!event || !pthread_main_np() || !original_wine_handle_scroll_wheel) {
        if (original_wine_handle_scroll_wheel) original_wine_handle_scroll_wheel(controller, selector, event);
        return;
    }
    if (native_drag_active || !launcher_gestures_enabled()) {
        original_wine_handle_scroll_wheel(controller, selector, event);
        return;
    }
    id window = sendObject(event, "window");
    if (!window && responds(controller, "frontWineWindow")) {
        window = sendObject(controller, "frontWineWindow");
    }
    if (!window || !sendBool(window, "isVisible")) {
        original_wine_handle_scroll_wheel(controller, selector, event);
        return;
    }
    if (responds(event, "hasPreciseScrollingDeltas") && sendBool(event, "hasPreciseScrollingDeltas")) {
        double dx = ((double (*)(id, SEL))objc_msgSend)(event, sel("scrollingDeltaX"));
        double dy = ((double (*)(id, SEL))objc_msgSend)(event, sel("scrollingDeltaY"));
        unsigned long phase = ((unsigned long (*)(id, SEL))objc_msgSend)(event, sel("phase"));
        unsigned long momentum = ((unsigned long (*)(id, SEL))objc_msgSend)(event, sel("momentumPhase"));
        BOOL inverted = responds(event, "isDirectionInvertedFromDevice")
            ? sendBool(event, "isDirectionInvertedFromDevice") : NO;
        double finger_dx = inverted ? dx : -dx;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (momentum != 0) {
            if (now < swipe_suppress_horiz_until && fabs(dx) > fabs(dy) * 1.5) {
                return;
            }
        } else if (phase == 1UL /* Began */ || phase == 32UL /* MayBegin */) {
            swipe_active = YES;
            swipe_fired = NO;
            swipe_locked_vertical = NO;
            swipe_accum_x = 0.0;
            swipe_accum_y = 0.0;
        } else if (phase == 4UL /* Changed */) {
            if (!swipe_active) {
                swipe_active = YES;
                swipe_fired = NO;
                swipe_locked_vertical = NO;
                swipe_accum_x = 0.0;
                swipe_accum_y = 0.0;
            }
            swipe_accum_x += finger_dx;
            swipe_accum_y += fabs(dy);
            if (swipe_accum_y > 18.0 && swipe_accum_y > fabs(swipe_accum_x) * 0.7) {
                swipe_locked_vertical = YES;
            }
            if (!swipe_fired && !swipe_locked_vertical
                && fabs(swipe_accum_x) >= 55.0
                && fabs(swipe_accum_x) > swipe_accum_y * 2.0
                && (now - swipe_last_fire_time) >= 0.40) {
                CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
                swipe_fired = YES;
                swipe_last_fire_time = now;
                swipe_suppress_horiz_until = now + 0.30;
                dispatch_launcher_nav_button(controller, window, loc, swipe_accum_x > 0.0);
                return;
            }
            if (swipe_fired) {
                return;
            }
        } else if (phase == 8UL /* Ended */ || phase == 16UL /* Cancelled */) {
            if (phase == 8UL && !swipe_fired && !swipe_locked_vertical
                && fabs(swipe_accum_x) >= 36.0
                && fabs(swipe_accum_x) > swipe_accum_y * 2.2
                && (now - swipe_last_fire_time) >= 0.40) {
                CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
                swipe_last_fire_time = now;
                swipe_suppress_horiz_until = now + 0.30;
                dispatch_launcher_nav_button(controller, window, loc, swipe_accum_x > 0.0);
            }
            swipe_active = NO;
            swipe_fired = NO;
            swipe_locked_vertical = NO;
        }
        if (is_epic_ui_process() && responds(event, "CGEvent")) {
            CGEventRef cg = ((CGEventRef (*)(id, SEL))objc_msgSend)(event, sel("CGEvent"));
            if (cg && CGEventGetIntegerValueField(cg, (CGEventField)88 /* kCGScrollWheelEventIsContinuous */) != 0) {
                int64_t orig_y = CGEventGetIntegerValueField(cg, (CGEventField)96 /* kCGScrollWheelEventPointDeltaAxis1 */);
                int64_t orig_x = CGEventGetIntegerValueField(cg, (CGEventField)97 /* kCGScrollWheelEventPointDeltaAxis2 */);
                if (momentum == 0 && (phase == 1UL /* Began */ || phase == 32UL /* MayBegin */)) {
                    epic_scroll_accum_x = 0.0;
                    epic_scroll_accum_y = 0.0;
                    epic_scroll_gen++;
                }
                if ((dy > 0.0 && epic_scroll_accum_y < 0.0) || (dy < 0.0 && epic_scroll_accum_y > 0.0)) {
                    epic_scroll_accum_y = 0.0;
                }
                if ((dx > 0.0 && epic_scroll_accum_x < 0.0) || (dx < 0.0 && epic_scroll_accum_x > 0.0)) {
                    epic_scroll_accum_x = 0.0;
                }
                epic_scroll_accum_y += dy * 1.85;
                epic_scroll_accum_x += dx * 1.5;

                BOOL is_gesture_end = (phase == 8UL || phase == 16UL || momentum == 8UL);
                if (is_gesture_end || epic_scroll_last_emit == 0.0 || (now - epic_scroll_last_emit) >= 0.016) {
                    flush_epic_scroll_event(controller, selector, event, cg, orig_y, orig_x, phase, momentum, now);
                    return;
                }
                unsigned long long gen = ++epic_scroll_gen;
                id retained_ctrl = sendObject(controller, "retain");
                id retained_win = sendObject(window, "retain");
                id retained_ev = sendObject(event, "retain");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        if (gen == epic_scroll_gen && retained_ctrl && retained_win && retained_ev
                            && sendBool(retained_win, "isVisible")
                            && (fabs(epic_scroll_accum_y) >= 1.0 || fabs(epic_scroll_accum_x) >= 1.0)) {
                            CGEventRef delayed_cg = ((CGEventRef (*)(id, SEL))objc_msgSend)(retained_ev, sel("CGEvent"));
                            if (delayed_cg) {
                                int64_t d_orig_y = CGEventGetIntegerValueField(delayed_cg, (CGEventField)96);
                                int64_t d_orig_x = CGEventGetIntegerValueField(delayed_cg, (CGEventField)97);
                                flush_epic_scroll_event(retained_ctrl, selector, retained_ev, delayed_cg,
                                                        d_orig_y, d_orig_x, 0UL, 0UL, CFAbsoluteTimeGetCurrent());
                            }
                        }
                        if (retained_ev) ((void (*)(id, SEL))objc_msgSend)(retained_ev, sel("release"));
                        if (retained_win) ((void (*)(id, SEL))objc_msgSend)(retained_win, sel("release"));
                        if (retained_ctrl) ((void (*)(id, SEL))objc_msgSend)(retained_ctrl, sel("release"));
                    }
                });
                return;
            }
        }
    }
    original_wine_handle_scroll_wheel(controller, selector, event);
}

static void cell_wine_send_event(id window, SEL selector, id event) {
    if (!event || !pthread_main_np()) {
        original_wine_send_event(window, selector, event);
        return;
    }
    unsigned long type = ((unsigned long (*)(id, SEL))objc_msgSend)(event, sel("type"));
    if (native_drag_active) {
        if (type == 1UL /* NSEventTypeLeftMouseDown */) {
            finish_native_window_drag(active_drag_window_number, "stale-mousedown-reset");
        } else if (type == 2UL /* NSEventTypeLeftMouseUp */) {
            finish_native_window_drag(active_drag_window_number, "mouse-up-fallback");
            original_wine_send_event(window, selector, event);
            return;
        } else {
            if (type == 5UL /* NSEventTypeMouseMoved */ && active_drag_started_at > 0
                && (CFAbsoluteTimeGetCurrent() - active_drag_started_at) >= 0.25) {
                Class event_cls = objc_getClass("NSEvent");
                unsigned long buttons = event_cls
                    ? ((unsigned long (*)(id, SEL))objc_msgSend)((id)event_cls, sel("pressedMouseButtons"))
                    : 0UL;
                if ((buttons & 1UL) == 0) {
                    finish_native_window_drag(active_drag_window_number, "mouse-moved-reset");
                }
            }
            if (native_drag_active) {
                original_wine_send_event(window, selector, event);
                return;
            }
        }
    }
    if (!native_drag_active && launcher_gestures_enabled() && sendBool(window, "isVisible")) {
        if (type == 31UL /* NSEventTypeSwipe */) {
            double dx = ((double (*)(id, SEL))objc_msgSend)(event, sel("deltaX"));
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (fabs(dx) > 0.1 && (now - swipe_last_fire_time) >= 0.40) {
                CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
                swipe_last_fire_time = now;
                dispatch_launcher_nav_button(nil, window, loc, dx > 0.0);
                return;
            }
        }
    }
    if (!native_window_drag_enabled()) {
        original_wine_send_event(window, selector, event);
        return;
    }
    if (type == 10UL /* NSEventTypeKeyDown */ && is_native_tileable_steam_window(window, NO)) {
        unsigned long mods = ((unsigned long (*)(id, SEL))objc_msgSend)(event, sel("modifierFlags")) & 0x1E0000UL;
        unsigned short key = ((unsigned short (*)(id, SEL))objc_msgSend)(event, sel("keyCode"));
        if (mods == ((1UL << 18) | (1UL << 20)) && key == 3 /* F: Ctrl+Cmd+F */) {
            configure_native_steam_window(window, NO);
            if (responds(window, "toggleFullScreen:")) {
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("toggleFullScreen:"), nil);
            }
            return;
        }
        if (mods == (1UL << 20) && key == 46 /* M: Cmd+M */) {
            if (responds(window, "miniaturize:")) {
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("miniaturize:"), nil);
            }
            return;
        }
    }
    if (type == 1UL /* NSEventTypeLeftMouseDown */) {
        configure_native_steam_window(window, NO);
        set_last_mousedown(window, event);
        long clicks = ((long (*)(id, SEL))objc_msgSend)(event, sel("clickCount"));
        if (is_native_tileable_steam_window(window, NO)) {
            unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
            CGRect frame = sendRect(window, "frame");
            CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
            double dist_from_top = frame.size.height - loc.y;
            if (clicks == 2 && !(mask & (1UL << 14)) && dist_from_top >= 0.0 && dist_from_top <= 48.0
                && loc.x >= 0.0 && loc.x < frame.size.width - 115.0) {
                CFAbsoluteTime now_click = CFAbsoluteTimeGetCurrent();
                if (last_native_drag_ended_at == 0 || (now_click - last_native_drag_ended_at) > 0.60) {
                    pending_dblclick_window = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
                    pending_dblclick_time = now_click;
                    pending_dblclick_point = loc;
                }
            } else if (is_steam_ui_process() && clicks == 1 && !(mask & (1UL << 14)) && frame.size.width >= 700.0
                       && dist_from_top >= 0.0 && dist_from_top <= 34.0
                       && loc.x >= 260.0 && loc.x <= frame.size.width - 390.0) {
                last_mousedown_in_empty_titlebar = YES;
                last_mousedown_point = loc;
            }
        }
    } else if (type == 2UL /* NSEventTypeLeftMouseUp */) {
        if (pending_dblclick_window != 0) {
            CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
            if (hypot(loc.x - pending_dblclick_point.x, loc.y - pending_dblclick_point.y) >= 4.0) {
                pending_dblclick_window = 0;
            }
        }
        clear_last_mousedown();
    } else if (type == 6UL /* NSEventTypeLeftMouseDragged */) {
        if (pending_dblclick_window != 0) {
            CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
            if (hypot(loc.x - pending_dblclick_point.x, loc.y - pending_dblclick_point.y) >= 3.0) {
                pending_dblclick_window = 0;
            }
        }
        if (!native_drag_active && last_mousedown_in_empty_titlebar && last_mousedown_event) {
            long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
            if (win_num == last_mousedown_window) {
                CGPoint loc = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel("locationInWindow"));
                if (hypot(loc.x - last_mousedown_point.x, loc.y - last_mousedown_point.y) >= 3.0) {
                    id trigger = sendObject(last_mousedown_event, "retain");
                    run_native_window_drag(window, trigger, "titlebar-drag");
                    if (trigger) ((void (*)(id, SEL))objc_msgSend)(trigger, sel("release"));
                    return;
                }
            }
        }
    }
    int phase_before = read_drag_phase(window);
    if (type == 6UL /* NSEventTypeLeftMouseDragged */ && phase_before > 0) {
        run_native_window_drag(window, event, "phase-drag");
        return;
    }
    original_wine_send_event(window, selector, event);
    int phase_after = read_drag_phase(window);
    if (phase_before == 0 && phase_after > 0 && (type == 1UL || type == 6UL)) {
        run_native_window_drag(window, event, "phase-start");
    }
}

static void cell_set_frame_from_wine(id window, SEL selector, CGRect rect) {
    if (!pthread_main_np()) {
        original_set_frame_from_wine(window, selector, rect);
        return;
    }
    CGRect current = sendRect(window, "frame");
    BOOL size_changed = fabs(rect.size.width - current.size.width) >= 1.0
                     || fabs(rect.size.height - current.size.height) >= 1.0;
    BOOL origin_changed = fabs(rect.origin.x - current.origin.x) >= 1.0
                       || fabs(rect.origin.y - current.origin.y) >= 1.0;

    if (native_drag_active) {
        return;
    }

    Class event_cls = objc_getClass("NSEvent");
    unsigned long buttons = event_cls
        ? ((unsigned long (*)(id, SEL))objc_msgSend)((id)event_cls, sel("pressedMouseButtons"))
        : 0UL;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    if ((buttons & 1UL) == 0 && last_native_drag_ended_at > 0 && (now - last_native_drag_ended_at) < 0.60) {
        if (last_drag_did_resize) {
            NATIVE_DRAG_LOG("[cell-native-drag] suppressed post-tile setFrameFromWine:(%.1f,%.1f,%.1f,%.1f)\n",
                            rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
            if (size_changed && last_drag_resize_resync_count < 2 && responds(window, "windowDidResize:")) {
                last_drag_resize_resync_count++;
                ((void (*)(id, SEL, id))objc_msgSend)(window, sel("windowDidResize:"), nil);
            }
            return;
        }
        if (!size_changed && origin_changed) {
            NATIVE_DRAG_LOG("[cell-native-drag] suppressed stale post-drag setFrameFromWine:(%.1f,%.1f,%.1f,%.1f)\n",
                            rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
            return;
        }
    }

    if (last_dblclick_handled_at > 0 && (now - last_dblclick_handled_at) < 0.30 && (buttons & 1UL) == 0) {
        NATIVE_DRAG_LOG("[cell-native-drag] suppressed trailing double-click setFrameFromWine:(%.1f,%.1f,%.1f,%.1f)\n",
                        rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
        return;
    }

    if ((size_changed || origin_changed) && (buttons & 1UL) == 0
        && pending_dblclick_window != 0 && (now - pending_dblclick_time) < 0.45) {
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        if (win_num == pending_dblclick_window) {
            pending_dblclick_window = 0;
            last_dblclick_handled_at = now;
            execute_system_titlebar_double_click(window);
            return;
        }
    }

    if (!size_changed && origin_changed && (buttons & 1UL) != 0
        && last_mousedown_event && sendBool(window, "isVisible")
        && current.size.width >= 200.0 && current.size.height >= 120.0
        && read_drag_phase(window) == 0) {
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        if (win_num == last_mousedown_window && (now - last_mousedown_time) < 10.0) {
            id trigger = sendObject(last_mousedown_event, "retain");
            run_native_window_drag(window, trigger, "frame-move");
            if (trigger) ((void (*)(id, SEL))objc_msgSend)(trigger, sel("release"));
            return;
        }
    }

    original_set_frame_from_wine(window, selector, rect);
}

static void cell_set_window_features(id window, SEL selector, const void *features) {
    original_set_window_features(window, selector, features);
    unsigned char bits = features ? *(const unsigned char *)features : 0;
    BOOL utility = (bits & 0x20) != 0;
    BOOL prevents_activation = (bits & 0x80) != 0;
    BOOL resizable = (bits & 0x08) != 0;
    if (!utility && !prevents_activation) {
        configure_native_steam_window(window, resizable);
    }
}

static void cell_adjust_fullscreen_behavior(id window, SEL selector, unsigned long behavior) {
    original_adjust_fullscreen_behavior(window, selector, behavior);
    if (!configuring_native_window) configure_native_steam_window(window, NO);
}

static void cell_make_key_and_order_front(id window, SEL selector, id sender) {
    original_make_key_and_order_front(window, selector, sender);
    configure_native_steam_window(window, NO);
    if (steam_bring_to_front_enabled() && !steam_brought_to_front) {
        Class app_cls = objc_getClass("NSApplication");
        id app = app_cls ? sendObject((id)app_cls, "sharedApplication") : nil;
        try_bring_steam_to_front(app, window);
    }
}

static void cell_window_did_enter_fs(id window, SEL selector, id notification) {
    original_window_did_enter_fs(window, selector, notification);
    if (is_native_tileable_steam_window(window, YES)) {
        apply_native_steam_window_chrome(window);
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
        mark_chrome_configured(win_num, (mask & (1UL << 14)) != 0);
    }
}

static void cell_window_did_exit_fs(id window, SEL selector, id notification) {
    original_window_did_exit_fs(window, selector, notification);
    if (is_native_tileable_steam_window(window, YES)) {
        apply_native_steam_window_chrome(window);
        long win_num = ((long (*)(id, SEL))objc_msgSend)(window, sel("windowNumber"));
        unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
        mark_chrome_configured(win_num, (mask & (1UL << 14)) != 0);
    }
}

static BOOL cell_implicitly_disallow_tiling(id window, SEL selector) {
    if (is_native_tileable_steam_window(window, NO)) return NO;
    return original_implicitly_disallow_tiling ? original_implicitly_disallow_tiling(window, selector) : NO;
}

static BOOL cell_prevent_resizing(id window, SEL selector) {
    if (is_native_tileable_steam_window(window, NO)
        && !(responds(window, "disabled") && sendBool(window, "disabled"))) {
        return NO;
    }
    return original_prevent_resizing ? original_prevent_resizing(window, selector) : NO;
}

static void cell_set_wine_min_max_size(id window, SEL selector, CGSize min_size, CGSize max_size) {
    if (is_native_tileable_steam_window(window, YES)) {
        min_size.width = fmin(min_size.width, 400.0);
        min_size.height = fmin(min_size.height, 300.0);
        max_size.width = fmax(max_size.width, 100000.0);
        max_size.height = fmax(max_size.height, 100000.0);
    }
    if (original_set_wine_min_max_size) original_set_wine_min_max_size(window, selector, min_size, max_size);
}

static void cell_set_content_min_size(id window, SEL selector, CGSize min_size) {
    if (is_native_tileable_steam_window(window, YES)) {
        min_size.width = fmin(min_size.width, 400.0);
        min_size.height = fmin(min_size.height, 300.0);
    }
    if (original_set_content_min_size) original_set_content_min_size(window, selector, min_size);
}

static void cell_set_content_max_size(id window, SEL selector, CGSize max_size) {
    if (is_native_tileable_steam_window(window, YES)) {
        max_size.width = fmax(max_size.width, 100000.0);
        max_size.height = fmax(max_size.height, 100000.0);
    }
    if (original_set_content_max_size) original_set_content_max_size(window, selector, max_size);
}

static void cell_set_style_mask(id window, SEL selector, unsigned long mask) {
    if (pthread_main_np() && !configuring_native_window && is_native_tileable_steam_window(window, YES)) {
        mask = native_steam_target_style_mask(mask);
        unsigned long cur = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("styleMask"));
        if (cur == mask) return;
    }
    if (original_set_style_mask) original_set_style_mask(window, selector, mask);
}

static void cell_set_collection_behavior(id window, SEL selector, unsigned long behavior) {
    if (pthread_main_np() && !configuring_native_window && is_native_tileable_steam_window(window, YES)) {
        behavior = native_steam_target_collection_behavior(behavior);
        unsigned long cur = ((unsigned long (*)(id, SEL))objc_msgSend)(window, sel("collectionBehavior"));
        if (cur == behavior) return;
    }
    if (original_set_collection_behavior) original_set_collection_behavior(window, selector, behavior);
}

static void install_native_window_drag_hook(void) {
    BOOL want_drag = native_window_drag_enabled();
    BOOL want_gestures = launcher_gestures_enabled();
    if (native_drag_hook_installed || (!want_drag && !want_gestures)) return;
    Class wine = objc_getClass("WineWindow");
    if (!wine) return;
    const char *trace_env = getenv("CELL_NATIVE_WINDOW_DRAG_TRACE");
    native_drag_trace = trace_env && strcmp(trace_env, "0") != 0 && *trace_env;

    Method send_m = class_getInstanceMethod(wine, sel("sendEvent:"));
    if (send_m) {
        original_wine_send_event = (void (*)(id, SEL, id))method_getImplementation(send_m);
        method_setImplementation(send_m, (IMP)cell_wine_send_event);
    }
    Class event_cls = objc_getClass("NSEvent");
    Method btn_m = event_cls ? class_getInstanceMethod(event_cls, sel("buttonNumber")) : NULL;
    if (btn_m) {
        original_event_button_number = (long (*)(id, SEL))method_getImplementation(btn_m);
        method_setImplementation(btn_m, (IMP)cell_event_button_number);
    }
    Class ctrl_cls = objc_getClass("WineApplicationController");
    Method scroll_m = ctrl_cls ? class_getInstanceMethod(ctrl_cls, sel("handleScrollWheel:")) : NULL;
    if (scroll_m) {
        original_wine_handle_scroll_wheel = (void (*)(id, SEL, id))method_getImplementation(scroll_m);
        method_setImplementation(scroll_m, (IMP)cell_wine_handle_scroll_wheel);
    }
    NATIVE_DRAG_LOG("[cell-native-drag] installed handleScrollWheel hook=%d for program=%s\n", scroll_m != NULL, program);
    if (!want_drag) {
        native_drag_hook_installed = YES;
        NATIVE_DRAG_LOG("[cell-native-drag] installed gesture-only hook for program=%s\n", program);
        return;
    }

    Ivar drag_ivar = class_getInstanceVariable(wine, "draggingPhase");
    if (drag_ivar) wine_drag_phase_offset = ivar_getOffset(drag_ivar);

    Method frame_m = class_getInstanceMethod(wine, sel("setFrameFromWine:"));
    if (frame_m) {
        original_set_frame_from_wine = (void (*)(id, SEL, CGRect))method_getImplementation(frame_m);
        method_setImplementation(frame_m, (IMP)cell_set_frame_from_wine);
    }

    Method features_m = class_getInstanceMethod(wine, sel("setWindowFeatures:"));
    if (features_m) {
        original_set_window_features = (void (*)(id, SEL, const void *))method_getImplementation(features_m);
        method_setImplementation(features_m, (IMP)cell_set_window_features);
    }
    Method fs_beh_m = class_getInstanceMethod(wine, sel("adjustFullScreenBehavior:"));
    if (fs_beh_m) {
        original_adjust_fullscreen_behavior = (void (*)(id, SEL, unsigned long))method_getImplementation(fs_beh_m);
        method_setImplementation(fs_beh_m, (IMP)cell_adjust_fullscreen_behavior);
    }
    Method front_m = class_getInstanceMethod(wine, sel("makeKeyAndOrderFront:"));
    if (front_m) {
        original_make_key_and_order_front = (void (*)(id, SEL, id))method_getImplementation(front_m);
        method_setImplementation(front_m, (IMP)cell_make_key_and_order_front);
    }
    Method enter_fs_m = class_getInstanceMethod(wine, sel("windowDidEnterFullScreen:"));
    if (enter_fs_m) {
        original_window_did_enter_fs = (void (*)(id, SEL, id))method_getImplementation(enter_fs_m);
        method_setImplementation(enter_fs_m, (IMP)cell_window_did_enter_fs);
    }
    Method exit_fs_m = class_getInstanceMethod(wine, sel("windowDidExitFullScreen:"));
    if (exit_fs_m) {
        original_window_did_exit_fs = (void (*)(id, SEL, id))method_getImplementation(exit_fs_m);
        method_setImplementation(exit_fs_m, (IMP)cell_window_did_exit_fs);
    }
    Method prevent_m = class_getInstanceMethod(wine, sel("preventResizing"));
    if (prevent_m) {
        original_prevent_resizing = (BOOL (*)(id, SEL))method_getImplementation(prevent_m);
        method_setImplementation(prevent_m, (IMP)cell_prevent_resizing);
    }
    Method minmax_m = class_getInstanceMethod(wine, sel("setWineMinSize:maxSize:"));
    if (minmax_m) {
        original_set_wine_min_max_size = (void (*)(id, SEL, CGSize, CGSize))method_getImplementation(minmax_m);
        method_setImplementation(minmax_m, (IMP)cell_set_wine_min_max_size);
    }

    Class super_cls = class_getSuperclass(wine);
    Method cmin_m = class_getInstanceMethod(wine, sel("setContentMinSize:"));
    if (cmin_m) {
        BOOL added = class_addMethod(wine, sel("setContentMinSize:"),
                                     (IMP)cell_set_content_min_size,
                                     method_getTypeEncoding(cmin_m));
        if (added) {
            if (super_cls) {
                original_set_content_min_size = (void (*)(id, SEL, CGSize))class_getMethodImplementation(
                    super_cls, sel("setContentMinSize:"));
            }
        } else {
            original_set_content_min_size = (void (*)(id, SEL, CGSize))method_getImplementation(cmin_m);
            method_setImplementation(cmin_m, (IMP)cell_set_content_min_size);
        }
    }
    Method cmax_m = class_getInstanceMethod(wine, sel("setContentMaxSize:"));
    if (cmax_m) {
        BOOL added = class_addMethod(wine, sel("setContentMaxSize:"),
                                     (IMP)cell_set_content_max_size,
                                     method_getTypeEncoding(cmax_m));
        if (added) {
            if (super_cls) {
                original_set_content_max_size = (void (*)(id, SEL, CGSize))class_getMethodImplementation(
                    super_cls, sel("setContentMaxSize:"));
            }
        } else {
            original_set_content_max_size = (void (*)(id, SEL, CGSize))method_getImplementation(cmax_m);
            method_setImplementation(cmax_m, (IMP)cell_set_content_max_size);
        }
    }
    Method disallow_m = class_getInstanceMethod(wine, sel("_implicitlyDisallowTiling"));
    if (disallow_m) {
        BOOL added = class_addMethod(wine, sel("_implicitlyDisallowTiling"),
                                     (IMP)cell_implicitly_disallow_tiling,
                                     method_getTypeEncoding(disallow_m));
        if (added) {
            if (super_cls) {
                original_implicitly_disallow_tiling = (BOOL (*)(id, SEL))class_getMethodImplementation(
                    super_cls, sel("_implicitlyDisallowTiling"));
            }
        } else {
            original_implicitly_disallow_tiling = (BOOL (*)(id, SEL))method_getImplementation(disallow_m);
            method_setImplementation(disallow_m, (IMP)cell_implicitly_disallow_tiling);
        }
    }
    Method style_m = class_getInstanceMethod(wine, sel("setStyleMask:"));
    if (style_m) {
        BOOL added = class_addMethod(wine, sel("setStyleMask:"),
                                     (IMP)cell_set_style_mask,
                                     method_getTypeEncoding(style_m));
        if (added) {
            if (super_cls) {
                original_set_style_mask = (void (*)(id, SEL, unsigned long))class_getMethodImplementation(
                    super_cls, sel("setStyleMask:"));
            }
        } else {
            original_set_style_mask = (void (*)(id, SEL, unsigned long))method_getImplementation(style_m);
            method_setImplementation(style_m, (IMP)cell_set_style_mask);
        }
    }
    Method cb_m = class_getInstanceMethod(wine, sel("setCollectionBehavior:"));
    if (cb_m) {
        BOOL added = class_addMethod(wine, sel("setCollectionBehavior:"),
                                     (IMP)cell_set_collection_behavior,
                                     method_getTypeEncoding(cb_m));
        if (added) {
            if (super_cls) {
                original_set_collection_behavior = (void (*)(id, SEL, unsigned long))class_getMethodImplementation(
                    super_cls, sel("setCollectionBehavior:"));
            }
        } else {
            original_set_collection_behavior = (void (*)(id, SEL, unsigned long))method_getImplementation(cb_m);
            method_setImplementation(cb_m, (IMP)cell_set_collection_behavior);
        }
    }

    Class nc_cls = objc_getClass("NSNotificationCenter");
    Class q_cls = objc_getClass("NSOperationQueue");
    id main_q = q_cls ? sendObject((id)q_cls, "mainQueue") : nil;
    id nc = nc_cls ? sendObject((id)nc_cls, "defaultCenter") : nil;
    if (nc && responds(nc, "addObserverForName:object:queue:usingBlock:")) {
        void (^will_start_block)(id) = ^(id note) {
            id obj = note ? sendObject(note, "object") : nil;
            native_drag_will_start_cb(NULL, NULL, NULL, obj, NULL);
        };
        void (^did_end_block)(id) = ^(id note) {
            id obj = note ? sendObject(note, "object") : nil;
            native_drag_did_end_cb(NULL, NULL, NULL, obj, NULL);
        };
        ((id (*)(id, SEL, id, id, id, void (^)(id)))objc_msgSend)(
            nc, sel("addObserverForName:object:queue:usingBlock:"),
            (id)CFSTR("NSWindowWillStartDraggingNotification"), nil, main_q, will_start_block);
        ((id (*)(id, SEL, id, id, id, void (^)(id)))objc_msgSend)(
            nc, sel("addObserverForName:object:queue:usingBlock:"),
            (id)CFSTR("NSWindowDidEndDraggingNotification"), nil, main_q, did_end_block);
    }

    native_drag_hook_installed = YES;
    NATIVE_DRAG_LOG("[cell-native-drag] installed hook for program=%s drag_ivar_offset=%td\n",
                    program, wine_drag_phase_offset);
}

static void cocoa_started(CFNotificationCenterRef center, void *observer, CFNotificationName notification,
                          const void *object, CFDictionaryRef info) {
    @autoreleasepool {
        rename_application(center, observer, notification, object, info);
        install_key_map();
        install_native_window_drag_hook();
        start_game_hotkey();
        start_memory_watch();
        static int resign_observer;
        CFNotificationCenterAddObserver(center, &resign_observer, release_modifiers, CFSTR("NSApplicationDidResignActiveNotification"),
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, &resign_observer, release_modifiers, CFSTR("NSApplicationDidBecomeActiveNotification"),
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, &resign_observer, release_modifiers, CFSTR("NSWindowDidBecomeKeyNotification"),
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        if (is_webview_browser()) install_webview_level_hook();
        CFNotificationCenterAddObserver(center, &resign_observer, webview_app_changed, CFSTR("NSApplicationDidBecomeActiveNotification"),
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, &resign_observer, webview_app_changed, CFSTR("NSApplicationDidResignActiveNotification"),
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        if (focus_recovery_enabled()) {
            const CFStringRef notifications[] = { CFSTR("NSApplicationWillResignActiveNotification"),
                CFSTR("NSApplicationDidResignActiveNotification"), CFSTR("NSApplicationDidBecomeActiveNotification"),
                CFSTR("NSMenuDidBeginTrackingNotification"), CFSTR("NSMenuDidEndTrackingNotification") };
            for (unsigned i = 0; i < sizeof(notifications) / sizeof(notifications[0]); i++)
                CFNotificationCenterAddObserver(center, &resign_observer, capture_focus_changed, notifications[i],
                                                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            if (!workspace_space_observer_installed) {
                Class ws_cls = objc_getClass("NSWorkspace");
                Class q_cls = objc_getClass("NSOperationQueue");
                id ws = ws_cls ? sendObject((id)ws_cls, "sharedWorkspace") : nil;
                id ws_nc = ws ? sendObject(ws, "notificationCenter") : nil;
                id main_q = q_cls ? sendObject((id)q_cls, "mainQueue") : nil;
                if (ws_nc && responds(ws_nc, "addObserverForName:object:queue:usingBlock:")) {
                    void (^space_block)(id) = ^(id note) {
                        (void)note;
                        release_capture_for_switch();
                    };
                    ((id (*)(id, SEL, id, id, id, void (^)(id)))objc_msgSend)(
                        ws_nc, sel("addObserverForName:object:queue:usingBlock:"),
                        (id)CFSTR("NSWorkspaceActiveSpaceDidChangeNotification"), nil, main_q, space_block);
                    workspace_space_observer_installed = YES;
                }
            }
        }
    }
}

/* ---- The program's own name for the process (Activity Monitor, ps, top) ----
 * macOS names a process after the file it was started from, so every Windows program was "wine64". Before Wine
 * starts, the process starts itself again from a hard link of the Wine loader named after the program ("Steam",
 * "Left 4 Dead 2", "winedevice"), in the loader's own folder so Wine finds its libraries as before. Same file, same
 * arguments, environment and open files; a child Wine starts from such a link is renamed the same way.
 * CELL_PROCESS_NAMES=off keeps "wine64". */
static void utf8_truncate(char *text, size_t limit) {
    size_t length = strlen(text);
    if (length <= limit) return;
    length = limit;
    while (length > 0 && ((unsigned char)text[length] & 0xC0) == 0x80) length--;   /* don't cut a character */
    text[length] = 0;
}

static int process_title(char *out, size_t size, int listed) {
    out[0] = 0;
    if (listed) {
        CFStringRef name = display_name();
        if (name) { CFStringGetCString(name, out, (CFIndex)size, kCFStringEncodingUTF8); CFRelease(name); }
    } else {
        int argc = *_NSGetArgc();
        char **argv = *_NSGetArgv();
        for (int i = 1; i < argc && i < 8 && !out[0]; i++) {
            const char *arg = argv[i], *base = arg;
            size_t length = arg ? strlen(arg) : 0;
            if (length < 5 || strcasecmp(arg + length - 4, ".exe") != 0) continue;
            for (const char *p = arg; *p; p++) if (*p == '\\' || *p == '/') base = p + 1;
            snprintf(out, size, "%.*s", (int)(strlen(base) - 4), base);
        }
    }
    for (char *p = out; *p; p++) if (*p == '/' || *p == ':' || *p == '\n') *p = '-';
    if (out[0] == '.') out[0] = '_';
    utf8_truncate(out, 32);         /* the kernel keeps 32 bytes */
    return out[0] && strcmp(out, "wine") != 0 && strcmp(out, "wine64") != 0 && strcmp(out, "wineserver") != 0
        && strncmp(out, "wine-", 5) != 0 && strncmp(out, "wine64-", 7) != 0;
}

static void use_own_process_name(int listed) {
    const char *choice = getenv("CELL_PROCESS_NAMES");
    if (choice && strcasecmp(choice, "off") == 0) return;
    char executable[1024], loader[1100], named[1200], temporary[1200], title[256];
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) != 0) return;
    char *slash = strrchr(executable, '/');
    if (!slash || !process_title(title, sizeof(title), listed)) return;
    if (strcmp(slash + 1, title) == 0) return;                                   /* already named */
    struct stat self, wine;
    if (stat(executable, &self) != 0) return;
    *slash = 0;
    snprintf(loader, sizeof(loader), "%s/wine64", executable);
    if (stat(loader, &wine) != 0 || wine.st_ino != self.st_ino || wine.st_dev != self.st_dev) {
        snprintf(loader, sizeof(loader), "%s/wine", executable);
        if (stat(loader, &wine) != 0 || wine.st_ino != self.st_ino || wine.st_dev != self.st_dev) return;   /* not Wine's loader */
    }
    snprintf(named, sizeof(named), "%s/%s", executable, title);
    struct stat existing, link_info;
    int needs_link = 0;
    if (lstat(named, &link_info) == 0) {
        if (S_ISLNK(link_info.st_mode)) {
            // An overlay directory (such as Horizon5AddressWait) may contain symlinks to another
            // Wine loader's process-name hardlinks. Replace them with hardlinks to this loader.
            if (stat(named, &existing) != 0 || existing.st_size != self.st_size) return;
            needs_link = 1;
        } else if (link_info.st_ino != self.st_ino || link_info.st_dev != self.st_dev) {
            if (!S_ISREG(link_info.st_mode) || link_info.st_size != self.st_size) return;
            needs_link = 1;
        }
    } else {
        needs_link = 1;
    }
    if (needs_link) {
        snprintf(temporary, sizeof(temporary), "%s/.cell-name-%d", executable, getpid());
        unlink(temporary);
        if (link(loader, temporary) != 0) return;                               /* read-only engine: keep the name */
        if (rename(temporary, named) != 0) { unlink(temporary); return; }
        if (lstat(named, &existing) != 0 || existing.st_ino != self.st_ino) return;
    }
    execve(named, *_NSGetArgv(), *_NSGetEnviron());                             /* returns only if it failed */
}

__attribute__((constructor)) static void start(void) {
    int listed = find_program();
    use_own_process_name(listed);
    if (program[0]) _dyld_register_func_for_add_image(on_runtime_image);
    if (!listed) return;
    install_metal_texture_zero_size_guard();
    route_steam_compatibility_launch();
    prepare_paradox_launcher();
    apply_program_settings();
    start_game_hotkey();
    configure_dxvk_vsync();
    configure_metal_vsync();
    prepare_sims_fullscreen();
    present_vulkan_gpu();
    configure_d3dmetal_vram_budget();
    configure_d3dmetal_hdr_guard();
    configure_d3dmetal_sparse_small_bc_fix();
    configure_d3dmetal_frame_stats();
    configure_d3dmetal_qos_guard();
    configure_metal_dual_source_mrt_fix();
    static int observer;
    CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), &observer, cocoa_started,
                                    CFSTR("NSApplicationWillFinishLaunchingNotification"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
