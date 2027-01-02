/* Single-upstream relay for standard WireGuard UDP, Linux x86_64.
   Each remote IPv4:port has a dedicated connected UDP socket. The exit
   validates WireGuard authentication. No keys or packet logs on the relay.
   Rebuild: gcc -std=c11 -O2 -Wall -Wextra -Werror -fstack-protector-strong
            -D_FORTIFY_SOURCE=2 -static -s relay.c -o zen-relay */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

enum { CAP=2048, HASH=4096, TIMEOUT=180, BATCH=64 };
struct entry {
    struct sockaddr_in client;
    int fd, next;
    time_t active;
    unsigned generation;
};
static struct entry entries[CAP];
static int heads[HASH], spare[CAP], nfree, ep;
static struct sockaddr_in target;
static unsigned char buf[65536];

static void die(const char *msg) { perror(msg); exit(1); }
static time_t clock_sec(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)<0) die("clock");
    return t.tv_sec;
}
static unsigned bucket(const struct sockaddr_in *p) {
    unsigned v=ntohl(p->sin_addr.s_addr) ^ (ntohs(p->sin_port)*2654435761u);
    v ^= v >> 16;
    return v & (HASH-1);
}
static int watch(int fd, uint64_t tag) {
    struct epoll_event ev={.events=EPOLLIN, .data.u64=tag};
    return epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev);
}
static void release(int idx) {
    struct entry *e=&entries[idx];
    int *p=&heads[bucket(&e->client)];
    while (*p>=0 && *p!=idx) p=&entries[*p].next;
    if (*p==idx) *p=e->next;
    close(e->fd);
    e->fd=-1;
    spare[nfree++]=idx;
}
static int peer(const struct sockaddr_in *client, time_t now) {
    unsigned h=bucket(client);
    for (int i=heads[h]; i>=0; i=entries[i].next) {
        struct entry *e=&entries[i];
        if (e->client.sin_addr.s_addr==client->sin_addr.s_addr &&
            e->client.sin_port==client->sin_port) return i;
    }
    if (!nfree) return -1;
    int idx=spare[nfree-1];
    struct entry *e=&entries[idx];
    int fd=socket(AF_INET, SOCK_DGRAM|SOCK_NONBLOCK|SOCK_CLOEXEC,0);
    if (fd<0) return -1;
    uint64_t tag=((uint64_t)++e->generation<<32) | (unsigned)(idx+1);
    if (connect(fd,(struct sockaddr *)&target,sizeof target)<0 || watch(fd,tag)<0) {
        close(fd); return -1;
    }
    --nfree;
    e->fd=fd; e->active=now; e->client=*client;
    e->next=heads[h]; heads[h]=idx;
    return idx;
}
static int wg_frame(ssize_t n) {
    if (n<4 || buf[1] || buf[2] || buf[3]) return 0;
    switch(buf[0]) {
        case 1: return n==148;
        case 2: return n==92;
        case 3: return n==64;
        case 4: return n>=32;
        default: return 0;
    }
}
static unsigned short parse_port(const char *s) {
    char *end=NULL;
    long port=strtol(s,&end,10);
    if (!s[0] || *end || port<1 || port>65535) exit(2);
    return htons((unsigned short)port);
}
int main(int argc, char **argv) {
    if (argc!=4) return 2;
    struct sockaddr_in local={.sin_family=AF_INET,.sin_port=parse_port(argv[2])};
    target.sin_family=AF_INET;
    target.sin_port=parse_port(argv[3]);
    if (inet_pton(AF_INET,argv[1],&target.sin_addr)!=1) return 2;
    for (int i=0;i<HASH;i++) heads[i]=-1;
    for (int i=0;i<CAP;i++) {entries[i].fd=-1; spare[nfree++]=i;}
    ep=epoll_create1(EPOLL_CLOEXEC);
    if (ep<0) die("epoll");
    int in=socket(AF_INET,SOCK_DGRAM|SOCK_NONBLOCK|SOCK_CLOEXEC,0);
    if (in<0) die("socket");
    if (bind(in,(struct sockaddr *)&local,sizeof local)<0) die("bind");
    if (watch(in,0)<0) die("watch");
    time_t last=clock_sec();
    struct epoll_event events[128];
    for (;;) {
        int count=epoll_wait(ep,events,128,1000);
        if (count<0) { if (errno==EINTR) continue; die("epoll_wait"); }
        time_t now=clock_sec();
        for (int j=0;j<count;j++) {
            uint64_t tag=events[j].data.u64;
            if (tag==0) {
                for (int k=0;k<BATCH;k++) {
                    struct sockaddr_in a={0};
                    socklen_t len=sizeof a;
                    ssize_t n=recvfrom(in,buf,sizeof buf,0,(struct sockaddr *)&a,&len);
                    if (n<0) break;
                    if (!wg_frame(n) || !a.sin_port || (a.sin_addr.s_addr==target.sin_addr.s_addr && a.sin_port==target.sin_port)) continue;
                    int i=peer(&a,now);
                    if (i<0) continue;
                    struct entry *e=&entries[i];
                    if (send(e->fd,buf,(size_t)n,0)==n) e->active=now;
                }
            } else {
                int i=(int)(uint32_t)tag-1;
                struct entry *e=&entries[i];
                if (e->fd<0 || e->generation!=(unsigned)(tag>>32)) continue;
                for (int k=0;k<BATCH;k++) {
                    ssize_t n=recv(e->fd,buf,sizeof buf,0);
                    if (n<0) break;
                    if (!wg_frame(n)) continue;
                    if (sendto(in,buf,(size_t)n,0,(struct sockaddr *)&e->client,sizeof e->client)==n)
                        e->active=now;
                }
            }
        }
        if (now!=last) {
            for (int i=0;i<CAP;i++)
                if (entries[i].fd>=0 && now-entries[i].active>=TIMEOUT) release(i);
            last=now;
        }
    }
}
