#ifndef CAMID_H
#define CAMID_H
#include <stdint.h>
#define AMID_PATH 4096
typedef struct { int32_t pid,parent; uint32_t uid; uint64_t seconds,micros,cpu,memory; int cpu_known,memory_method,cwd_status; char executable[AMID_PATH],name[256],cwd[AMID_PATH]; } AmidProcess;
typedef struct { uint16_t port; int family; char address[64]; } AmidPort;
// start_abstime: the process's own start in Mach absolute time from rusage (0 when rusage was unavailable).
// image_hi/image_lo: rusage's ri_uuid, the main executable's Mach-O UUID set at exec (both 0 when rusage was unavailable).
typedef struct { int32_t pid,parent; uint32_t uid; uint64_t seconds,micros,cpu,memory,start_abstime,image_hi,image_lo; int cpu_known,memory_method; char name[256]; } AmidCounters;
// pressure: kern.memorystatus_vm_pressure_level (1 normal, 2 warning, 4 critical); 0 when unreadable.
// internal_bytes/purgeable/external: anonymous, purgeable and file-backed pages, for Activity Monitor-style "memory used";
// valid only when app_memory_known (the reply reached internal_page_count).
typedef struct { uint64_t user,system,idle,nice,active,inactive,wired,compressed,free,swap,internal_bytes,purgeable,external; int cpu_known,memory_known,swap_known,pressure,app_memory_known; } AmidSystem;
typedef struct { char name[64]; uint64_t received,sent; } AmidInterface;
int amid_pids(int32_t *pids,int capacity);
int amid_process(int32_t pid,AmidProcess *out);
int amid_counters(int32_t pid,AmidCounters *out);
// As amid_counters, but skips the closing identity re-read when this pid's start time and UID equal the expected ones and
// rusage reports the expected start_abstime (all recorded from an earlier fully verified, accepted read of the same process).
// Only for the caller's own, non-root effective UID: unprivileged rusage reads succeed only for that UID.
int amid_counters_expect(int32_t pid,uint32_t expected_uid,uint64_t expected_seconds,uint64_t expected_micros,uint64_t expected_abstime,AmidCounters *out);
// Executable path and working directory for an identity already read by amid_counters; rejects a changed identity.
int amid_metadata(int32_t pid,uint32_t uid,uint64_t seconds,uint64_t micros,AmidProcess *out);
int amid_identity_matches(int32_t pid,uint32_t uid,uint64_t seconds,uint64_t micros);
int amid_ports(int32_t pid,AmidPort *ports,int capacity,int *status);
void amid_system(AmidSystem *out);
int amid_interfaces(AmidInterface *out,int capacity);
int amid_own_wakeups(uint64_t *interrupts,uint64_t *package_idle);
int amid_boot(char *out,int capacity);
#endif
