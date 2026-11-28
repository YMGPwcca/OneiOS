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
        r=xhqs_setup_poll(s);
        if(r==-EAGAIN)nanosleep(&(struct timespec){.tv_nsec=10000000L},NULL);
    }
    CHECK(!r&&s->pending&&s->stage==stage);
}
int main(void)
{
    alarm(12);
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
    nanosleep(&(struct timespec){.tv_nsec=200000000L},NULL);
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
    printf("STOCK_SETUP_IPC=PASS parent_checks=%u DEVICE_ACCESS=NONE\n",checks);
    return 0;
}
