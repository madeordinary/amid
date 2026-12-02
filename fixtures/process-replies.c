/* Deterministic injected libproc replies for identity checks; no host process metadata is collected. */
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* Each BSD-info call returns the next scripted start time, so a test can replace the process between calls. */
static uint64_t bsd_seconds[4], bsd_micros[4]; static uint32_t bsd_uid[4]; static int bsd_calls, bsd_script;
static uint64_t rusage_abstime; static int rusage_fail, rusage_calls, path_calls, vnode_calls;
static uint8_t rusage_uuid[16]; static uid_t mock_euid=501;
static uid_t mock_geteuid(void) { return mock_euid; }
static int mock_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int size) {
 (void)pid; (void)arg;
 if(flavor==PROC_PIDTBSDINFO) {
  assert(size==(int)sizeof(struct proc_bsdinfo)); struct proc_bsdinfo b; memset(&b,0,sizeof(b));
  int i=bsd_calls<bsd_script?bsd_calls:bsd_script-1; bsd_calls++;
  b.pbi_start_tvsec=bsd_seconds[i]; b.pbi_start_tvusec=bsd_micros[i]; b.pbi_uid=bsd_uid[i]; b.pbi_ppid=1; strcpy(b.pbi_name,"fixture");
  memcpy(buffer,&b,sizeof(b)); return sizeof(b);
 }
 if(flavor==PROC_PIDVNODEPATHINFO) { vnode_calls++; struct proc_vnodepathinfo v; memset(&v,0,sizeof(v)); strcpy(v.pvi_cdir.vip_path,"/work"); memcpy(buffer,&v,sizeof(v)); return sizeof(v); }
 if(flavor==PROC_PIDTASKINFO) { errno=ESRCH; return 0; }
 assert(0); return 0;
}
static int mock_rusage(int pid, int flavor, rusage_info_t *buffer) {
 (void)pid; assert(flavor==RUSAGE_INFO_V2); rusage_calls++;
 if(rusage_fail) { errno=EPERM; return -1; }
 struct rusage_info_v2 r; memset(&r,0,sizeof(r)); r.ri_proc_start_abstime=rusage_abstime; memcpy(r.ri_uuid,rusage_uuid,16); r.ri_phys_footprint=4096; r.ri_user_time=1;
 memcpy(buffer,&r,sizeof(r)); return 0;
}
static int mock_pidpath(int pid, void *buffer, uint32_t size) { (void)pid; path_calls++; strlcpy(buffer,"/bin/fixture",size); return 12; }
#define proc_pidinfo mock_pidinfo
#define proc_pid_rusage mock_rusage
#define proc_pidpath mock_pidpath
#define geteuid mock_geteuid
#include "../Sources/CAmid/collectors.c"

static int failures, cases;
static void script(int n, uint64_t s0, uint64_t s1, uint32_t uid1) {
 bsd_calls=rusage_calls=path_calls=vnode_calls=0; rusage_fail=0; bsd_script=n; mock_euid=501; memset(rusage_uuid,0,16);
 bsd_seconds[0]=s0; bsd_micros[0]=7; bsd_uid[0]=501; bsd_seconds[1]=s1; bsd_micros[1]=7; bsd_uid[1]=uid1;
}
static void expect(const char *name, int condition) { cases++; if(!condition) { fprintf(stderr,"FAIL %s\n",name); failures++; } }
int main(void) {
 AmidCounters c;
 script(2,100,100,501); rusage_abstime=9000;
 expect("matching start, UID and Mach start skip the identity re-read",amid_counters_expect(42,501,100,7,9000,&c)==1&&bsd_calls==1&&c.start_abstime==9000);
 script(2,100,100,0); bsd_uid[0]=0; rusage_abstime=9000;
 expect("a changed UID with unchanged start times is re-read",amid_counters_expect(42,501,100,7,9000,&c)==1&&bsd_calls==2&&c.uid==0);
 script(2,100,100,0); rusage_abstime=9000;
 /* Both start times prove the same process; its counters carry the UID observed at the identity read. On a real host an
    unprivileged rusage read of a process whose UID had already changed away from the caller's fails with EPERM instead. */
 expect("a UID change after the identity read keeps the same process and the read UID",amid_counters_expect(42,501,100,7,9000,&c)==1&&bsd_calls==1&&c.uid==501);
 script(2,100,100,0); rusage_abstime=9000;
 expect("the full read still rejects a UID change between its reads",amid_counters(42,&c)==3&&bsd_calls==2);
 script(2,100,200,501); rusage_abstime=9999;
 expect("a replacement between reads reports its own Mach start and is rejected",amid_counters_expect(42,501,100,7,9000,&c)==3&&bsd_calls==2);
 script(2,150,150,501); rusage_abstime=9000;
 expect("a new start time at this pid is re-read as before",amid_counters_expect(42,501,100,7,9000,&c)==1&&bsd_calls==2&&c.seconds==150);
 script(2,100,100,501); rusage_abstime=9000;
 expect("no expectation always re-reads identity",amid_counters_expect(42,0,0,0,0,&c)==1&&bsd_calls==2);
 script(2,100,100,501); rusage_abstime=9000;
 expect("amid_counters keeps the full re-read",amid_counters(42,&c)==1&&bsd_calls==2&&c.start_abstime==9000);
 script(2,100,100,501); rusage_fail=1;
 expect("without rusage there is no Mach start; identity is re-read",amid_counters_expect(42,501,100,7,9000,&c)==1&&bsd_calls==2&&c.start_abstime==0);
 script(2,100,300,501); rusage_abstime=9000; bsd_micros[0]=8;
 expect("a different start microsecond is not the expected process",amid_counters_expect(42,501,100,7,9000,&c)==3&&bsd_calls==2);
 script(2,100,100,0); bsd_uid[0]=0; rusage_abstime=9000; mock_euid=0;
 expect("as root the fast path is never taken, even for a root process",amid_counters_expect(42,0,100,7,9000,&c)==1&&bsd_calls==2);
 script(2,100,100,501); bsd_uid[0]=0; rusage_abstime=9000; mock_euid=0;
 expect("as root a UID change between reads is rejected",amid_counters_expect(42,0,100,7,9000,&c)==3&&bsd_calls==2);
 script(2,100,100,501); rusage_abstime=9000; mock_euid=502;
 expect("another user's verified process is re-read",amid_counters_expect(42,501,100,7,9000,&c)==1&&bsd_calls==2);
 script(2,100,100,501); rusage_abstime=9000; for(int i=0;i<16;i++) rusage_uuid[i]=(uint8_t)(i+1);
 { uint64_t hi,lo; memcpy(&hi,rusage_uuid,8); memcpy(&lo,rusage_uuid+8,8);
   expect("the executable image UUID is copied from rusage",amid_counters_expect(42,501,100,7,9000,&c)==1&&c.image_hi==hi&&c.image_lo==lo&&hi!=0); }
 script(2,100,100,501); rusage_fail=1;
 expect("without rusage the image UUID is unknown",amid_counters_expect(42,501,100,7,9000,&c)==1&&c.image_hi==0&&c.image_lo==0);
 AmidProcess p; memset(&p,0,sizeof(p));
 script(1,100,100,501);
 expect("metadata for the same identity is accepted",amid_metadata(42,501,100,7,&p)==1&&path_calls==1&&vnode_calls==1&&strcmp(p.executable,"/bin/fixture")==0&&p.cwd_status==1&&rusage_calls==0);
 script(1,200,200,501);
 expect("metadata after replacement is rejected",amid_metadata(42,501,100,7,&p)==3);
 script(1,100,100,0); bsd_uid[0]=0;
 expect("metadata after a UID change is rejected",amid_metadata(42,501,100,7,&p)==3);
 if(failures) return 1;
 printf("PASS %d injected process-identity cases; no host metadata collection\n",cases); return 0;
}
