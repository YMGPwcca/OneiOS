/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include "quiesce_supervisor.h"
#include "stock_setup_reconcile.h"
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static unsigned checks;
#define CHECK(x) do{++checks;if(!(x)){fprintf(stderr,"setup check line %d failed: %s\n",__LINE__,#x);exit(1);}}while(0)
static uint64_t now(void){uint64_t n;CHECK(!xhqs_now(&n));return n;}
static void pending(struct xhqs_setup *s,unsigned stage)
{
    int r=-EAGAIN;
    for(unsigned n=0;n<200&&r==-EAGAIN;n++){
        CHECK(!xhqs_setup_wait(s));
        r=xhqs_setup_poll(s);
    }
    CHECK(!r&&s->pending&&s->stage==stage);
}
/* Exact credentialed protocol with many small RAM checkpoints. Compare
 * the old 100 ms cadence to the production readiness wait. This measures
 * protocol scheduling only, not mlock, sensors or a physical guest. */
static uint64_t batch(bool event_driven)
{
    enum { N=32 };
    int fd[2];CHECK(!xhqs_pair(fd));
    uint64_t deadline=now()+8000000000ULL, start=now();
    pid_t parent=getpid(),child=fork();CHECK(child>=0);
    if(!child){
        close(fd[0]);struct xhqs_setup s={0};
        CHECK(!xhqs_setup_init(&s,fd[1],parent,getuid(),getgid(),43,deadline));
        for(unsigned i=0;i<N;i++)CHECK(!xhqs_setup_checkpoint(&s,XHQS_SETUP_RAM));
        CHECK(!xhqs_setup_checkpoint(&s,XHQS_SETUP_HANDOFF));
        xhqs_setup_detach(&s);close(fd[1]);_exit(0);
    }
    close(fd[1]);struct xhqs_setup s={0};
    CHECK(!xhqs_setup_init(&s,fd[0],child,getuid(),getgid(),43,deadline));
    for(unsigned i=0;i<=N;i++){
        if(!event_driven)nanosleep(&(struct timespec){.tv_nsec=100000000L},NULL);
        // Readiness must not consume a message or manufacture a grant.
        CHECK(!s.pending&&s.seq==i);
        pending(&s,i==N?XHQS_SETUP_HANDOFF:XHQS_SETUP_RAM);
        CHECK(!xhqs_setup_grant(&s,i==N?deadline:now()+1000000000ULL));
    }
    CHECK(s.finished);xhqs_setup_detach(&s);
    int status;
    CHECK(waitpid(child,&status,0)==child&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    close(fd[0]);return now()-start;
}
int main(void)
{
    alarm(30);
    struct xh_stock_reconcile tree={0};
    uint64_t end=UINT64_C(9000000000);
    CHECK(xh_stock_setup_reconcile(&tree,-EAGAIN,100,end)==-EAGAIN&&tree.active);
    CHECK(xh_stock_setup_reconcile(&tree,-EAGAIN,100+XH_STOCK_RECONCILE_NS-1,end)==-EAGAIN);
    CHECK(xh_stock_setup_reconcile(&tree,-EAGAIN,100+XH_STOCK_RECONCILE_NS,end)==-ESTALE);
    CHECK(!xh_stock_setup_reconcile(&tree,0,100+XH_STOCK_RECONCILE_NS,end)&&!tree.active);
    CHECK(xh_stock_setup_reconcile(&tree,-ESRCH,4000000000ULL,end)==-ESRCH);
    CHECK(xh_stock_setup_reconcile(&tree,-EPERM,4000000000ULL,end)==-EPERM);
    CHECK(xh_stock_setup_reconcile(&tree,-EAGAIN,end-1,end)==-EAGAIN);
    CHECK(xh_stock_setup_reconcile(&tree,0,end,end)==-ETIMEDOUT);
    int fd[2];CHECK(!xhqs_pair(fd));
    uint64_t deadline=now()+8000000000ULL;
    pid_t parent=getpid(),child=fork();CHECK(child>=0);
    if(!child){
        close(fd[0]);
        struct xhqs_setup s={0};
        CHECK(!xhqs_setup_init(&s,fd[1],parent,getuid(),getgid(),42,deadline));
        CHECK(!xhqs_setup_checkpoint(&s,XHQS_SETUP_RAM));
        CHECK(!xhqs_setup_checkpoint(&s,XHQS_SETUP_READ));
        CHECK(!xhqs_setup_checkpoint(&s,XHQS_SETUP_HANDOFF));
        CHECK(s.finished);
        xhqs_setup_detach(&s);
        CHECK(!s.initialized);
        close(fd[1]);_exit(0);
    }
    close(fd[1]);
    struct xhqs_setup s={0};
    CHECK(!xhqs_setup_init(&s,fd[0],child,getuid(),getgid(),42,deadline));
    pending(&s,XHQS_SETUP_RAM);
    tree=(struct xh_stock_reconcile){0};
    CHECK(xh_stock_setup_reconcile(&tree,-EAGAIN,now(),deadline)==-EAGAIN);
    CHECK(s.pending&&!s.finished);
    // No grant is sent while the process observation is inconclusive.
    CHECK(!xh_stock_setup_reconcile(&tree,0,now(),deadline));
    // Valid heat: do not grant. The worker remains blocked while the
    // owner is free to monitor and there is no terminal fault.
    uint64_t held=now();
    CHECK(!xhqs_setup_wait(&s)&&s.pending&&s.seq==1);
    CHECK(now()-held>=50000000ULL); // no spin or accidental grant while held
    int status;
    CHECK(waitpid(child,&status,WNOHANG)==0);
    CHECK(!xhqs_setup_poll(&s)&&!s.fault);
    CHECK(xhqs_setup_grant(&s,now()-1)==-EAGAIN&&s.pending);
    CHECK(!xhqs_setup_grant(&s,now()+1000000000ULL));
    pending(&s,XHQS_SETUP_READ);
    CHECK(!xhqs_setup_grant(&s,now()+1000000000ULL));
    pending(&s,XHQS_SETUP_HANDOFF);
    CHECK(xhqs_setup_grant(&s,now()+1000000000ULL)==-EINVAL);
    CHECK(!xhqs_setup_grant(&s,deadline)&&s.finished);
    xhqs_setup_detach(&s);
    CHECK(!s.initialized);
    CHECK(waitpid(child,&status,0)==child&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    close(fd[0]);
    uint64_t old=batch(false), fast=batch(true);
    printf("STOCK_SETUP_CADENCE=PASS legacy_ms=%llu event_ms=%llu checkpoints=32\n",
        (unsigned long long)(old/1000000u),(unsigned long long)(fast/1000000u));
    // Timing is evidence, not a flaky throughput assertion on loaded CI.
    printf("STOCK_SETUP_IPC=PASS parent_checks=%u DEVICE_ACCESS=NONE\n",checks);
    return 0;
}
