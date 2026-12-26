#ifndef CAMID_H
#define CAMID_H
#include <stdint.h>
#include <stddef.h>
#define AMID_PATH 4096
typedef struct { int32_t pid,parent; uint32_t uid; uint64_t seconds,micros,cpu,memory; int cpu_known,memory_method,cwd_status; char executable[AMID_PATH],name[256],cwd[AMID_PATH]; } AmidProcess;
typedef struct { uint16_t port; int family; char address[64]; } AmidPort;
// start_abstime: the process's own start in Mach absolute time from rusage (0 when rusage was unavailable).
// child_cpu: CPU of children that ended and were collected, with all they had collected (0 when rusage was unavailable).
// image_hi/image_lo: rusage's ri_uuid, the main executable's Mach-O UUID set at exec (both 0 when rusage was unavailable).
typedef struct { int32_t pid,parent; uint32_t uid; uint64_t seconds,micros,cpu,memory,start_abstime,image_hi,image_lo,child_cpu; int cpu_known,memory_method; char name[256]; } AmidCounters;
// pressure: kern.memorystatus_vm_pressure_level (1 normal, 2 warning, 4 critical); 0 when unreadable.
// internal_bytes/purgeable/external: anonymous, purgeable and file-backed pages, for Activity Monitor-style "memory used";
// valid only when app_memory_known (the reply reached internal_page_count).
typedef struct { uint64_t user,system,idle,nice,active,inactive,wired,compressed,free,swap,internal_bytes,purgeable,external; int cpu_known,memory_known,swap_known,pressure,app_memory_known; } AmidSystem;
typedef struct { char name[64]; uint64_t received,sent; } AmidInterface;
// One row of the kernel's process list. comm_hi/comm_lo: the short name (p_comm, set at exec), zero-padded.
// zombie: ended, but its parent has not collected it. no_wait: ignores its children's exits (P_NOCLDWAIT); macOS then adds
// each child's CPU to child_cpu twice.
typedef struct { int32_t pid,parent; uint32_t uid; uint64_t seconds,micros,comm_hi,comm_lo; int zombie,no_wait; } AmidRow;
typedef struct { uint64_t cpu,memory,image_hi,image_lo,child_cpu; } AmidUsage;
int amid_pids(int32_t *pids,int capacity);
// Identity of every process of every user, from one call. `scratch` holds the kernel's rows. Returns the row count,
// -2 when either buffer is too small, or -1 when unavailable.
int amid_table(void *scratch,size_t size,AmidRow *rows,int capacity);
size_t amid_table_row(void);
// Now, in the units of start_abstime.
uint64_t amid_now(void);
// Counters of a process whose Mach start was recorded by an earlier verified read, from one rusage read. Returns 1 only when
// the same process is still there; otherwise read it in full. Only for the caller's own, non-root effective UID.
int amid_usage(int32_t pid,uint32_t caller,uint64_t expected_abstime,AmidUsage *out);
int amid_process(int32_t pid,AmidProcess *out);
int amid_counters(int32_t pid,AmidCounters *out);
// Executable path and working directory for an identity already read by amid_counters; rejects a changed identity.
int amid_metadata(int32_t pid,uint32_t uid,uint64_t seconds,uint64_t micros,AmidProcess *out);
int amid_identity_matches(int32_t pid,uint32_t uid,uint64_t seconds,uint64_t micros);
// As above, but also 1 for a process that has ended and that its parent has not yet collected.
int amid_present(int32_t pid,uint32_t uid,uint64_t seconds,uint64_t micros);
// 1 while the process's working directory is `folder`; "" stands for one that can't be read.
int amid_in_folder(int32_t pid,const char *folder);
int amid_ports(int32_t pid,AmidPort *ports,int capacity,int *status);
void amid_system(AmidSystem *out);
int amid_interfaces(AmidInterface *out,int capacity);
int amid_own_wakeups(uint64_t *interrupts,uint64_t *package_idle);
int amid_boot(char *out,int capacity);
#endif
