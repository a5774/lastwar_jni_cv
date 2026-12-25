//
// Created by admin on 2026/12/25.
//
//终端流
#include <iostream>
#include <filesystem>
#include <unistd.h>
#include <thread>
#include <string>
#include <cstdlib>
#include <unistd.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/ip.h>


#include <netinet/tcp.h>


#include <spawn.h>
//内存流
#include <sstream>
//文件流
#include <fstream>
//线程同步
#include <syncstream>

#include <dirent.h>
#include <fcntl.h>
#include <csignal>
#include <sys/inotify.h>
#include <sys/system_properties.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/syscall.h>
#include <sys/socket.h>
#include <pthread.h>
#include <sched.h>

#include <linux/netlink.h>
#include <linux/connector.h>
#include <linux/cn_proc.h>
#include <linux/nl80211.h>

void *proc_listener_thread() {
    int nl_sock = socket(PF_NETLINK, SOCK_DGRAM, NETLINK_CONNECTOR);
    if (nl_sock < 0) {
        perror("sockaddr_nl create error");
        if (errno == EPROTONOSUPPORT) {
            std::cout << (errno == EPROTONOSUPPORT) << std::endl;
            perror("sockaddr_nl not support");
        }
        return nullptr;
    }
    struct sockaddr_nl sa{};
    memset(&sa, 0, sizeof(sa));
    sa.nl_family = AF_NETLINK;
    sa.nl_pid = getpid();
    sa.nl_groups = CN_IDX_PROC;
    if (bind(nl_sock, (struct sockaddr *) &sa, sizeof(sa)) < 0) {
        perror("sockaddr_nl bind error");
        close(nl_sock);
        return nullptr;
    }
    struct {
        struct nlmsghdr nl_hdr;
        enum proc_cn_mcast_op cn_mcast;
        struct cn_msg cn_hdr;
    } msg{};
//    sizeof仅计算固定字段大小,不包括可变字段  __u8 data[],将cn_hdr放在class或struct末尾手动填充
    memset(&msg, 0, sizeof(msg));
    msg.nl_hdr.nlmsg_len = sizeof(msg);
    msg.nl_hdr.nlmsg_type = NLMSG_DONE;
    msg.nl_hdr.nlmsg_flags = 0;
    msg.nl_hdr.nlmsg_seq = 0;
    msg.nl_hdr.nlmsg_pid = getpid();
    msg.cn_hdr.id.idx = CN_IDX_PROC;
    msg.cn_hdr.id.val = CN_VAL_PROC;
    msg.cn_hdr.len = sizeof(enum proc_cn_mcast_op);
    msg.cn_mcast = PROC_CN_MCAST_LISTEN;
    if (send(nl_sock, &msg, sizeof(msg), 0) < 0) {
        perror("sockaddr_nl send error");
        close(nl_sock);
        return nullptr;
    }
    pid_t last_pid = 0;
    while (true) {
        char buf[1024];
        ssize_t n = recv(nl_sock, buf, sizeof(buf), 0);
        if (n <= 0) continue;
        auto *cn_hdr = (struct cn_msg *) buf;
        auto *ev = (struct proc_event *) cn_hdr->data;
        pid_t pid = ev->event_data.exec.process_pid;
        if (ev->what == PROC_EVENT_EXEC) {
            if (pid != last_pid) {
                printf("exec_pid:%d", pid);
            }
        } else if (ev->what == PROC_EVENT_EXIT) {
            if (pid == last_pid) last_pid = 0;
        }
    }
    close(nl_sock);
    return nullptr;
}



[[noreturn]] void raw_socket_listen(uint16_t port) {
//    raw socket
//    内核将ip层数据包复制到SOCK_RAW
    int sock = socket(AF_INET, SOCK_RAW, IPPROTO_TCP);
    unsigned char buf[65536];
    while (true) {
        ssize_t n = recv(sock, buf, sizeof(buf), 0);
        if (n < 0) continue;
        auto *iph = (struct iphdr *) buf;
        if (iph->protocol != IPPROTO_TCP) continue;
//      标准 sizeof(iphdr) ==  32bit(对齐) * 5
//      此处 iph->ihl是指有多少个32bit对齐单位  * 4是指(32bit == 4 byte)转化为字节偏移量
        auto *tcph = (struct tcphdr *) (buf + iph->ihl * 4);
        uint16_t source_ = ntohs(tcph->source);
        uint16_t dest_ = ntohs(tcph->dest);
        if (source_ == port) {
            printf("TCP  data detected: %ld bytes\n", n);
        }
    }
}

int create_realtime_thread(
        pthread_t *thread,
        void *(*start_routine)(void *),
        void *arg,
        int policy,
        int priority) {
    pthread_attr_t attr;
    struct sched_param param{};
    if (pthread_attr_init(&attr) != 0)
        return -1;
    if (pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED) != 0)
        return -1;
    if (pthread_attr_setschedpolicy(&attr, policy) != 0)
        return -1;
    memset(&param, 0, sizeof(param));
    param.sched_priority = priority;
    if (pthread_attr_setschedparam(&attr, &param) != 0)
        return -1;
    int ret = pthread_create(thread, &attr, start_routine, arg);
    pthread_attr_destroy(&attr);
    return ret;
}


