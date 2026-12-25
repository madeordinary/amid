/* Deterministic injected libproc replies for identity checks; no host process metadata is collected. */
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* Each BSD-info call returns the next scripted start time, so a test can replace the process between calls. */
static uint64_t bsd_seconds[4], bsd_micros[4]; static uint32_t bsd_uid[4]; static int bsd_calls, bsd_script;
static uint64_t rusage_abstime; static int rusage_fail, rusage_calls, path_calls, vnode_calls;
static uint8_t rusage_uuid[16];
static int table_rows, table_error; static size_t table_extra;
static int mock_sysctl(int *mib, u_int depth, void *buffer, size_t *size, void *next, size_t next_size) {
 (void)next; (void)next_size; assert(depth==3&&mib[0]==CTL_KERN&&mib[1]==KERN_PROC&&mib[2]==KERN_PROC_ALL);
 if(table_error) { errno=table_error; return -1; }
 struct kinfo_proc *rows=buffer; assert(*size>=(size_t)table_rows*sizeof(*rows)+table_extra);
 for(int i=0;i<table_rows;i++) {
  memset(&rows[i],0,sizeof(rows[i])); rows[i].kp_proc.p_pid=100+i; rows[i].kp_eproc.e_ppid=1; rows[i].kp_eproc.e_ucred.cr_uid=501;
  rows[i].kp_proc.p_starttime.tv_sec=1000+i; rows[i].kp_proc.p_starttime.tv_usec=7; strcpy(rows[i].kp_proc.p_comm,"sixteen-letters!");
  rows[i].kp_proc.p_stat=i==1?SZOMB:SRUN; rows[i].kp_proc.p_flag=i==0?P_NOCLDWAIT:0;
 }
 *size=(size_t)table_rows*sizeof(*rows)+table_extra; return 0;
}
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
 struct rusage_info_v2 r; memset(&r,0,sizeof(r)); r.ri_proc_start_abstime=rusage_abstime; memcpy(r.ri_uuid,rusage_uuid,16); r.ri_phys_footprint=4096; r.ri_user_time=1; r.ri_child_user_time=24000; r.ri_child_system_time=24000;
 memcpy(buffer,&r,sizeof(r)); return 0;
}
static int mock_pidpath(int pid, void *buffer, uint32_t size) { (void)pid; path_calls++; strlcpy(buffer,"/bin/fixture",size); return 12; }
#define proc_pidinfo mock_pidinfo
#define proc_pid_rusage mock_rusage
#define proc_pidpath mock_pidpath
#define sysctl mock_sysctl
#include "../Sources/CAmid/collectors.c"

static int failures, cases;
static void script(int n, uint64_t s0, uint64_t s1, uint32_t uid1) {
 bsd_calls=rusage_calls=path_calls=vnode_calls=0; rusage_fail=0; bsd_script=n; memset(rusage_uuid,0,16);
 bsd_seconds[0]=s0; bsd_micros[0]=7; bsd_uid[0]=501; bsd_seconds[1]=s1; bsd_micros[1]=7; bsd_uid[1]=uid1;
}
static void expect(const char *name, int condition) { cases++; if(!condition) { fprintf(stderr,"FAIL %s\n",name); failures++; } }
int main(void) {
 AmidCounters c;
 /* The full read brackets the counters with two identity reads. */
 script(2,100,100,501); rusage_abstime=9000;
 expect("amid_counters re-reads identity",amid_counters(42,&c)==1&&bsd_calls==2&&c.start_abstime==9000);
 script(2,100,100,0); rusage_abstime=9000;
 expect("a UID change between its reads is rejected",amid_counters(42,&c)==3&&bsd_calls==2);
 script(2,100,200,501); rusage_abstime=9999;
 expect("a replacement between its reads is rejected",amid_counters(42,&c)==3&&bsd_calls==2);
 script(2,100,100,501); rusage_abstime=9000; for(int i=0;i<16;i++) rusage_uuid[i]=(uint8_t)(i+1);
 uint64_t hi,lo; memcpy(&hi,rusage_uuid,8); memcpy(&lo,rusage_uuid+8,8);
 expect("the executable image UUID is copied from rusage",amid_counters(42,&c)==1&&c.image_hi==hi&&c.image_lo==lo&&hi!=0);
 script(2,100,100,501); rusage_fail=1;
 expect("without rusage the Mach start and image UUID are unknown",amid_counters(42,&c)==1&&c.start_abstime==0&&c.image_hi==0&&c.image_lo==0);
 /* The single read is trusted only when it proves the process is the one verified before. */
 AmidUsage u;
 script(1,100,100,501); rusage_abstime=9000; memcpy(rusage_uuid,&hi,8); memcpy(rusage_uuid+8,&lo,8);
 expect("the recorded Mach start is accepted with one read",amid_usage(42,501,9000,&u)==1&&rusage_calls==1&&bsd_calls==0&&u.memory==4096&&u.child_cpu>=48000&&u.image_hi==hi&&u.image_lo==lo);
 script(1,100,100,501); rusage_abstime=9999;
 expect("a replacement at this pid reports its own Mach start and is refused",amid_usage(42,501,9000,&u)==0);
 script(1,100,100,501); rusage_abstime=9000; rusage_fail=1;
 expect("a process whose UID changed away fails the unprivileged read and is refused",amid_usage(42,501,9000,&u)==0);
 script(1,100,100,501); rusage_abstime=0;
 expect("an unknown Mach start proves nothing",amid_usage(42,501,0,&u)==0&&rusage_calls==0);
 script(1,100,100,501); rusage_abstime=9000;
 expect("as root the single read is never trusted",amid_usage(42,0,9000,&u)==0&&rusage_calls==0);
 /* The process list. */
 static struct kinfo_proc scratch[4]; AmidRow rows[4];
 table_rows=2; table_error=0;
 int n=amid_table(scratch,sizeof(scratch),rows,4); char comm[17]={0}; memcpy(comm,&rows[1].comm_hi,8); memcpy(comm+8,&rows[1].comm_lo,8);
 expect("every row's identity, parent and short name are copied",n==2&&rows[0].pid==100&&rows[1].pid==101&&rows[1].parent==1&&rows[1].uid==501&&rows[1].seconds==1001&&rows[1].micros==7&&strcmp(comm,"sixteen-letters!")==0);
 expect("an ended process and one that ignores its children are marked",rows[0].zombie==0&&rows[0].no_wait==1&&rows[1].zombie==1&&rows[1].no_wait==0);
 table_error=ENOMEM; expect("a full buffer asks for a larger one",amid_table(scratch,sizeof(scratch),rows,4)==-2);
 table_error=0; expect("too few rows asks for a larger buffer",amid_table(scratch,sizeof(scratch),rows,1)==-2);
 table_error=EPERM; expect("another failure is unavailable",amid_table(scratch,sizeof(scratch),rows,4)==-1);
 table_error=0; table_rows=0; expect("an empty list is unavailable, not zero processes",amid_table(scratch,sizeof(scratch),rows,4)==-1);
 table_rows=1; table_extra=5; expect("a partial row is refused",amid_table(scratch,sizeof(scratch),rows,4)==-1); table_extra=0;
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
