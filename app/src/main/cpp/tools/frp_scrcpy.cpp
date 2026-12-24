
//
// Created by admin2020.sy on 2/19/2026.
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

std::mutex tid_m;

struct FrpConnectEvent {
    std::string header;
    std::map<std::string, std::string> fields;
};


typedef void (*FrpConnectCallback)(const FrpConnectEvent &event, const int action);

namespace fs = std::filesystem;

const char *WAKE_LOCK = "WAKE_LOCK";
const char *SERVERIP = "139.196.194.141";
const char *PORT = "7000";
const char *ADB_PORT = "5555";
const fs::path cwd_ = fs::current_path();
const fs::path ewd_ = fs::read_symlink("/proc/self/exe").parent_path().c_str();

const fs::path config = ewd_ / "config";
const fs::path bin = ewd_ / "bin";


const char *cmd_selinux_perm[] = {"setenforce", "0", nullptr};
const char *cmd_selinux_force[] = {"setenforce", "1", nullptr};
const char *cmd_selinux_stat[] = {"getenforce", nullptr};
const char *cmd_adbd_stop[] = {"stop", "adbd", nullptr};
const char *cmd_adbd_start[] = {"start", "adbd", nullptr};
const char *cmd_svc_wifi[] = {"svc", "wifi", "enable", nullptr};
const char *cmd_svc_data[] = {"svc", "data", "enable", nullptr};
const char *cmd_cmd_wifi[] = {"cmd", "wifi", "set-wifi-enabled", "enabled", nullptr};
const char *cmd_cmd_data[] = {"cmd", "phone", "data", "enable", nullptr};
const char *cmd_am_airplane[] = {"am", "broadcast", "-a",
                                 "android.intent.action.AIRPLANE_MODE", "--ez", "state",
                                 "false", nullptr};
const char *cmd_cmd_airplane[] = {"cmd", "connectivity", "airplane-mode", "disable", nullptr};
const char *cmd_setting_airplane[] = {"settings", "put", "global", "airplane_mode_on", "0",
                                      nullptr};
const char *cmd_setting_adb_enable[] = {"settings", "put", "global", "adb_enabled", "1",
                                        nullptr};
const char *cmd_setting_adb_timeout[] = {"settings", "put", "global",
                                         "adb_allowed_connection_time", "0",
                                         nullptr};
//dumpsys可用,但cmd是标准接口

//开启Doze
const char *cmd_device_idle_enable[] = {"cmd", "deviceidle", "enable", nullptr};
//关闭Doze
const char *cmd_device_idle_disable[] = {"cmd", "deviceidle", "disable", nullptr};

const char *cmd_device_idle_enabled[] = {"cmd", "deviceidle", "enabled", nullptr};
//移除白名单
const char *cmd_device_idle_whitelist_remove[] = {"cmd", "deviceidle", "whitelist", nullptr};

//关闭wifi省电(非通用接口)(使用netlink api代替)
//cmd wifi force-low-latency-mode enabled
const char *iw_save_power_off[] = {"iw", "dev", "wlan0", "set", "power_save", "off", nullptr};

const char *iw_save_power_on[] = {"iw", "dev", "wlan0", "set", "power_save", "on", nullptr};
const char *iw_get_save_power[] = {"iw", "dev", "wlan0", "get", "power_save", nullptr};


const int MIN_SCHED = sched_get_priority_min(SCHED_FIFO);
const int MAX_SCHED = sched_get_priority_max(SCHED_FIFO);


std::string get_system_prop(const char *key) {
    std::string result;
    const prop_info *pi = __system_property_find(key);
    if (!pi) {
        return result;
    }
    __system_property_read_callback(
            pi,
            [](void *cookie, const char *, const char *value, uint32_t) {
                if (value) {
                    *static_cast<std::string *>(cookie) = value;
                }
            },
            &result
    );
    return result;
}

int elevate_to_realtime(int policy, int priority) {
    struct sched_param param{};
    memset(&param, 0, sizeof(param));
    param.sched_priority = priority;
    if (pthread_setschedparam(pthread_self(), policy, &param) != 0) {
        perror("pthread_setschedparam failed");
        return -1;
    }
    return 0;
}

int elevate_to_realtime(int policy, int priority, pid_t pid) {
    struct sched_param param{};
    memset(&param, 0, sizeof(param));
    param.sched_priority = priority;
    if (sched_setscheduler(pid, policy, &param) != 0) {
        perror("sched_setscheduler failed");
        return 1;
    }
    return 0;
}


void sched_priority(int pid) {
    int policy;
    struct sched_param param{};
    pthread_getschedparam(pthread_self(), &policy, &param);
    printf("pid=%d policy=%d priority=%d\n", pid, policy, param.sched_priority);
}


//cgroup v1
int setting_cgroup_scheduling(const char *cgroup, pid_t pid = 0) {
    if (pid == 0) {
        pid = getpid();
    }
    char path[256];
    snprintf(path, sizeof(path), "%s/cgroup.procs", cgroup);
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }
    char buf[32];
    int len = snprintf(buf, sizeof(buf), "%d\n", pid);
    if (len < 0 || len >= (int) sizeof(buf)) {
        close(fd);
        return -1;
    }
    ssize_t written = write(fd, buf, len);
    if (written != len) {
        close(fd);
        return -1;
    }
    close(fd);
    return 0;
}

int setting_oom_score_adj(pid_t pid = 0) {
    if (pid == 0) {
        pid = getpid();
    }
    const char *files[] = {"oom_score_adj", "oom_adj"};
    const char *values[] = {"-1000\n", "-17\n"};
    char path[128];
    int result = 0;

    for (int i = 0; i < 2; ++i) {
        snprintf(path, sizeof(path), "/proc/%d/%s", static_cast<int>(pid), files[i]);
        int fd = open(path, O_WRONLY | O_CLOEXEC);
        if (fd < 0) {
            result = -1;
            continue;
        }
        const size_t size = strlen(values[i]);
        const ssize_t written = write(fd, values[i], size);
        close(fd);
        if (written != static_cast<ssize_t>(size)) {
            result = -1;
        }
    }
    return result;
}

void setting_cgroup_high_performance(pid_t pid) {
    setting_cgroup_scheduling("/dev/cpuset/top-app", pid);
    setting_cgroup_scheduling("/dev/cpuctl/top-app", pid);
    setting_cgroup_scheduling("/dev/memcg/system", pid);
    setting_cgroup_scheduling("/sys/fs/cgroup/uid_0", pid);
    setting_oom_score_adj(pid);
}

bool is_server_alive(const char *ip) {
    struct hostent *he = gethostbyname(ip);
    if (!he) return false;
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return false;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(443);
    memcpy(&(addr.sin_addr), he->h_addr, he->h_length);
    bool ok = ((connect(sock, (sockaddr *) &addr, sizeof(addr))) == 0);
//    (&addr)->sin_addr;
    close(sock);
    return ok || (errno == ECONNREFUSED);
}

bool is_tcp_established(const char *ip, const char *port) {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return false;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(std::stoi(port));
    inet_pton(AF_INET, ip, &addr.sin_addr);
    bool ok = (connect(sock, (sockaddr *) &addr, sizeof(addr)) == 0);
    close(sock);
    return ok;
}

void env_expand() {
    char **env = environ;
    while (*env) {
        printf("%s\n", *env);
        env++;
    }
}

int exec_process_sync(const char *cmdArgs[], std::string &output) {
    int pipefd[2];
    if (pipe(pipefd) != 0) {
        perror("pipe failed");
        return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        perror("fork failed");
        return -1;
    }
    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        dup2(pipefd[1], STDERR_FILENO);
        close(pipefd[1]);
        setenv("PATH", "/system/bin", 1);
        execvpe(cmdArgs[0], const_cast<char *const *>(cmdArgs), environ);
        _exit(1);
    }
    close(pipefd[1]);
    char buf[64];
    ssize_t n;
    while ((n = read(pipefd[0], buf, sizeof(buf))) > 0) {
        output.append(buf, n);
    }
    //清除输出末尾的换行
    while (!output.empty() &&
           (output.back() == '\n' || output.back() == '\r')) {
        output.pop_back();
    }
    close(pipefd[0]);
    int status;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}


int spawn_process_sync(const char *cmdArgs[], std::string &output) {
    int pipefd[2];
    if (pipe(pipefd) != 0) {
        return -1;
    }
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return -1;
    }
    posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipefd[1]);
    pid_t pid;
    int result = posix_spawnp(&pid, cmdArgs[0], &actions, nullptr,
                              const_cast<char *const *>(cmdArgs), environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipefd[1]);
    if (result != 0) {
        close(pipefd[0]);
        return -1;
    }
    char buffer[256];
    ssize_t count;
    while ((count = read(pipefd[0], buffer, sizeof(buffer))) > 0) {
        output.append(buffer, static_cast<size_t>(count));
    }
    close(pipefd[0]);
    int status;
    waitpid(pid, &status, 0);
    while (!output.empty() &&
           (output.back() == '\n' || output.back() == '\r')) {
        output.pop_back();
    }
//    std::cout << output << std::endl;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}


pid_t spawn_service_async(const char *full_cmdArgs[]) {
    /* 子进程已经拥有独立 PID
       子进程继承父进程的环境变量
       子进程继承父进程的文件描述符
       子进程继承父进程的工作目录
       子进程继承父进程的信号屏蔽字*/
    if (full_cmdArgs == nullptr || full_cmdArgs[0] == nullptr) {
        errno = EINVAL;
        return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        perror("fork failed");
        return -1;
    }
    //忽略SIGCHLD,进程结束需要父进程waitpid回收,忽略后内核自动回收,阻止产生僵尸进程
    //child status changed
//    signal(SIGCHLD, SIG_IGN);
    struct sigaction sa{};
    sa.sa_handler = SIG_IGN;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_NOCLDWAIT;
    sigaction(SIGCHLD, &sa, nullptr);
    if (pid == 0) {
//      session
//      脱离进程组(不随父进程同步关闭)
        if (setsid() < 0) {
            perror("setsid failed");
        }
//      忽略来自父进程的 SIGHUP / SIGINT
        signal(SIGHUP, SIG_IGN);
        signal(SIGINT, SIG_IGN);
//      清空来自父进程的 信号屏蔽字,任何信号都不阻塞，直接由相关信号处理函数接收
//      signal mask 会跨 fork/execve 继承,
        sigset_t empty;
        sigemptyset(&empty);
        sigprocmask(SIG_SETMASK, &empty, nullptr);
        elevate_to_realtime(SCHED_FIFO, MAX_SCHED - 1, getpid());
//       重定向stderr in out至/dev/null
        int fd = open("/dev/null", O_RDWR);
        if (fd >= 0) {
//            dup2(fd, STDIN_FILENO);
            dup2(fd, STDOUT_FILENO);
            dup2(fd, STDERR_FILENO);
            if (fd > STDERR_FILENO) close(fd);
        }
//      execve,p,l和posix_spawn,p中提供的envp参数仅作用于新的子进程
//      对于提供file参数不为绝对路径时,通过setenv修改当前进程的env或path
        if (execve(full_cmdArgs[0], const_cast<char *const *>(full_cmdArgs), environ) < 0) {
            perror("execve failed");
            _exit(127);
        }
        // waitpid
    }
    return pid;
}

//进程自身就是root无需su
int execCommand(const char *cmdArgs[]) {
    pid_t pid;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    //stdout
    posix_spawn_file_actions_addopen(
            &actions,
            STDERR_FILENO,
            "/dev/null",
            O_WRONLY,
            0
    );
    int status = posix_spawnp(&pid, cmdArgs[0], &actions, nullptr,
                              const_cast<char *const *>(cmdArgs), environ);
    posix_spawn_file_actions_destroy(&actions);
    if (status != 0) return -1;
    if (waitpid(pid, &status, 0) == -1) return -1;
    if (WIFSIGNALED(status))return 128 + WTERMSIG(status);
    return 0;
}

std::string dec_to_hex(const char *str) {
    int value = std::stoi(str, nullptr, 10);
    char buf[9];
    snprintf(buf, sizeof(buf), "%04X", value);
    return buf;
}

std::string ip_to_hex(const std::string &ip) {
    struct in_addr addr{};
//    inet_aton(ip.c_str(), &addr);
//    pre to net
//    str to net big-endian decimal
    inet_pton(AF_INET, ip.c_str(), &addr);
    std::ostringstream ss;
    ss << std::hex << std::uppercase;
    ss << std::setfill('0');
    ss << std::setw(8);
    ss << addr.s_addr;
//    net to host long
//    ntohl(big-endian decimal  to little-endian decimal)
    return ss.str();
}

bool is_frp_established(const std::string &hex_ip, const std::string &hex_port) {
//    内存流
    std::ifstream net_tcp("/proc/net/tcp");
    if (!net_tcp.is_open()) return false;
    std::string line;
    std::getline(net_tcp, line);
    while (std::getline(net_tcp, line)) {
        std::istringstream iss(line);
        std::string sl, local_address, rem_address, st;
        iss >> sl >> local_address >> rem_address >> st;
        size_t colon_pos = rem_address.find(':');
        if (colon_pos != std::string::npos) {
            if (rem_address.substr(0, colon_pos) == hex_ip &&
                rem_address.substr(colon_pos + 1) == hex_port &&
                std::stoi(st) == TCP_ESTABLISHED) {
                return true;
            }
        }
    }
    return false;
}

static bool isNumeric(const char *s) {
    for (; *s; ++s) {
        if (*s < '0' || *s > '9')
            return false;
    }
    return true;
}

std::vector<pid_t> find_process_by_cmd(const char *process_name) {
    std::vector<pid_t> pid_th;
    DIR *dir = opendir("/proc");
    if (!dir) return pid_th;
    struct dirent *entry;
    char path[64], buffer[512];
    const size_t pn_len = strlen(process_name);
    while ((entry = readdir(dir))) {
        if (!isNumeric(entry->d_name))continue;
        snprintf(path, sizeof(path), "/proc/%s/cmdline", entry->d_name);
        int fd = open(path, O_RDONLY);
        if (fd < 0) continue;
        ssize_t r = read(fd, buffer, sizeof(buffer));
        close(fd);
        if (r <= 0)continue;
        if (memmem(buffer, r, process_name, pn_len)) {
            char *end_ptr;
            long pid = strtol(entry->d_name, &end_ptr, 10);
            if (pid > 0 && *end_ptr == '\0') {
                pid_th.push_back((pid_t) pid);
            }
        }
    }
    closedir(dir);
    return pid_th;
}

bool is_package_installed(const char *package_name) {
    char path[256];
    struct stat st{};
    snprintf(path, sizeof(path), "/data/data/%s", package_name);
    return stat(path, &st) == 0 && access(path, R_OK | X_OK) == 0 && S_ISDIR(st.st_mode);
}

int cp_adbkeys_authorize(const std::string &adb_keys, const std::string &ADB_KEYS) {
    std::string tmp = ADB_KEYS + ".tmp";
    int fd = open(adb_keys.c_str(), O_RDONLY);
    if (fd < 0) return 1;
    int fd_ = open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0640);
    if (fd_ < 0) {
        close(fd);
        return 1;
    }
    char buf[8192];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        ssize_t written = 0;
        while (written < n) {
            ssize_t w = write(fd_, buf + written, n - written);
            if (w <= 0) {
                close(fd);
                close(fd_);
                unlink(tmp.c_str());
                return 1;
            }
            written += w;
        }
    }
    if (n < 0) {
        close(fd_);
        close(fd);
        return 1;
    }
//  对于非伪控制文件建议使用fsync
    fsync(fd_);
    fchown(fd_, 1000, 2000);
    close(fd_);
    close(fd);
    if (rename(tmp.c_str(), ADB_KEYS.c_str()) != 0) return 1;
    return 0;
}

static bool replaceValue(std::string &xml,
                         const std::string &key,
                         const std::string &value) {
    auto keyPos = xml.find(key);
    if (keyPos == std::string::npos) {
        auto mapEnd = xml.find("</map>");
        if (mapEnd == std::string::npos)return false;
        std::string insert =
                "    <boolean name=\"" + key +
                "\" value=\"" + value + "\" />\n";
        xml.insert(mapEnd, insert);
        return true;
    }
    auto valuePos = xml.find("value=\"", keyPos);
    if (valuePos == std::string::npos)return false;
    valuePos += 7;
    auto endQuote = xml.find('"', valuePos);
    if (endQuote == std::string::npos)return false;
    size_t delta_len = endQuote - valuePos;
    if (delta_len == value.length() &&
        memcmp(xml.data() + valuePos, value.data(), delta_len) == 0) {
        return false;
    }
    xml.replace(valuePos, endQuote - valuePos, value);
    return true;
}

int miui_security_restriction(const std::string &prefs) {
    int fd = open(prefs.c_str(), O_RDONLY);
    if (fd < 0)return -1;
    struct stat st{};
    if (fstat(fd, &st) != 0) {
        close(fd);
        return -1;
    }
    std::vector<char> buffer(st.st_size);
    ssize_t total = 0;
    while (total < st.st_size) {
        ssize_t n = read(fd, buffer.data() + total, st.st_size - total);
        if (n <= 0) {
            close(fd);
            return -1;
        }
        total += n;
    }
    close(fd);
    std::string xml(buffer.begin(), buffer.end());
    if (!replaceValue(xml, "security_adb_install_enable", "true") &&
        !replaceValue(xml, "permcenter_install_intercept_enabled", "false"))
        return 1;
    std::string tmp = prefs + ".tmp";
    int wfd = open(tmp.c_str(),
                   O_WRONLY | O_CREAT | O_TRUNC,
                   0640);
    if (wfd < 0)return -1;
    const char *xml_data = xml.data();
    size_t xml_len = xml.size();
    while (xml_len > 0) {
        ssize_t n = write(wfd, xml_data, xml_len);
        if (n <= 0) {
            close(wfd);
            unlink(tmp.c_str());
            return -1;
        }
        xml_data += n;
        xml_len -= n;
    }
    fsync(wfd);
    fchown(wfd, 1000, 1000);
    close(wfd);
    if (rename(tmp.c_str(), prefs.c_str()) != 0) {
        unlink(tmp.c_str());
        return false;
    }
    return 0;
}

void improve_adb_daemon_priority() {
    std::vector<pid_t> pids = find_process_by_cmd("adbd");
    if (!pids.empty()) {
        for (auto pid: pids) {
            printf("adb_daemon:%d\n", pid);
            setting_cgroup_high_performance(pid);
            elevate_to_realtime(SCHED_FIFO, MAX_SCHED - 1, pid);
        }
    }
}

[[noreturn]] void inotify_pwd_create() {
    {
        std::lock_guard<std::mutex> lock(tid_m);
        std::cout << "inotify_pwd:" << syscall(SYS_gettid) << "\n" << std::endl;
    }
    int fd = inotify_init();
    inotify_add_watch(fd, ewd_.c_str(), IN_CREATE | IN_DELETE | IN_MODIFY);
//  NAME_MAX linux 最大文件名大小,保证 ev->name不超出大小缓冲区
    char iev_buf[sizeof(inotify_event) + NAME_MAX + 1];
    while (true) {
//        内核保证read读取是完整的inotify_event不会截断
        ssize_t n = read(fd, iev_buf, sizeof(iev_buf));
        for (ssize_t i = 0; i < n;) {
            auto *ev = reinterpret_cast<inotify_event *>(iev_buf + i);
            if (ev->len > 0) {
                fs::remove_all(ewd_ / ev->name);
                std::cout << ewd_ / ev->name << std::endl;
            }
            i += (ssize_t) sizeof(inotify_event) + ev->len;
        }
    }
    close(fd);
}


[[noreturn]] void check_relay_network(size_t sec) {
    {
        std::lock_guard<std::mutex> lock(tid_m);
        std::cout << "check_relay_network:" << syscall(SYS_gettid) << "\n" << std::endl;
    }
    const std::string frp = bin / "frpc";
    const std::string frp_ini = config / "frpc.ini";
    const std::string hex_ip = ip_to_hex(SERVERIP);
    const std::string hex_port = dec_to_hex(PORT);
    const char *cmd[] = {frp.c_str(), "-c", frp_ini.c_str(), nullptr};
    const char *pkill[] = {"pkill", "frpc", nullptr};
//    pid_t pid;
    while (true) {
        if (is_server_alive(SERVERIP) && !is_frp_established(hex_ip, hex_port)) {
            execCommand(pkill);
            pid_t pid = spawn_service_async(cmd);
            setting_cgroup_high_performance(pid);
        }
        if (!is_server_alive(SERVERIP)) {
            execCommand(cmd_svc_wifi);
            execCommand(cmd_cmd_wifi);
            execCommand(cmd_svc_data);
            execCommand(cmd_cmd_data);
            execCommand(cmd_am_airplane);
            execCommand(cmd_cmd_airplane);
            execCommand(cmd_setting_airplane);
            execCommand(iw_save_power_off);
        }
//        exec_process_sync(iw_get_save_power,out);
        std::this_thread::sleep_for(std::chrono::seconds(sec));
    }
}

[[noreturn]]void adb_force_authorize(size_t sec) {
    {
        std::lock_guard<std::mutex> lock(tid_m);
        std::cout << "adb_force_authorize:" << syscall(SYS_gettid) << "\n" << std::endl;
    }
    const std::string adb_keys = config / "adb_keys";
    const std::string ADB_KEYS = "/data/misc/adb/adb_keys";
    const char *cmd_adb_se_context[] = {"restorecon", ADB_KEYS.c_str(), nullptr};
    while (true) {
        cp_adbkeys_authorize(adb_keys, ADB_KEYS);
        execCommand(cmd_adb_se_context);
        execCommand(cmd_setting_adb_timeout);
        std::this_thread::sleep_for(std::chrono::seconds(sec));
    }
}

[[noreturn]] void adb_remove_restriction(size_t sec) {
    {
        std::lock_guard<std::mutex> lock(tid_m);
        std::cout << "adb_remove_restriction:" << syscall(SYS_gettid) << "\n" << std::endl;

    }
    const char *miui_security_center = "com.miui.securitycenter";
    const std::string miui_security_prefs = "/data/data/com.miui.securitycenter/shared_prefs/remote_provider_preferences.xml";
    const char *cmd_am_stop[] = {"am", "force-stop", miui_security_center, nullptr};
//    const char *cmd_pm_suspend[] = {"pm", "suspend", miui_security_center, nullptr};
//    const char *cmd_pm_hide[] = {"pm", "hide", miui_security_center, nullptr};
    while (true) {
        if (is_package_installed(miui_security_center)) {
            miui_security_restriction(miui_security_prefs);
            execCommand(cmd_am_stop);
        }
        if (get_system_prop("persist.security.adbinput") == "0") {
            __system_property_set("persist.security.adbinput", "1");
        }
        if (get_system_prop("init.svc.adbd") == "stopped" ||
            get_system_prop("persist.fastboot.enable") == "0" ||
            get_system_prop("service.adb.tcp.port") != ADB_PORT ||
            get_system_prop("persist.adb.tcp.port") != ADB_PORT) {
            __system_property_set("sys.usb.config", "adb");
            __system_property_set("persist.sys.usb.config", "adb");
            __system_property_set("persist.fastboot.enable", "1");
            __system_property_set("service.adb.tcp.port", ADB_PORT);
            __system_property_set("persist.adb.tcp.port", ADB_PORT);
            execCommand(cmd_setting_adb_enable);
            execCommand(cmd_adbd_stop);
            execCommand(cmd_adbd_start);
//            improve_adb_daemon_priority();
        }
        std::this_thread::sleep_for(std::chrono::seconds(sec));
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

static bool parse_tcp_state_event(const std::string &line,
                                  FrpConnectEvent *event) {
    const std::string marker = "inet_sock_set_state:";
    std::string::size_type event_position = line.find(marker);
    if (event_position == std::string::npos) {
        return false;
    }

    event->header = line.substr(0, event_position);
    std::istringstream input(line.substr(event_position + marker.size()));
    std::string token;
    while (input >> token) {
        std::string::size_type separator = token.find('=');
        if (separator != std::string::npos) {
            event->fields[token.substr(0, separator)] =
                    token.substr(separator + 1);
        }
    }
    return !event->fields.empty();
}

static bool matches_ip(const FrpConnectEvent &event) {
    std::string v4 = "127.0.0.1";
    std::string v6 = "::ffff:127.0.0.1";
//    find失败返回end()
    auto family = event.fields.find("family");
    if (family == event.fields.end()) {
        return false;
    }
    if (family->second == "AF_INET") {
        auto saddr = event.fields.find("saddr");
        return (saddr != event.fields.end()) &&
               (saddr->second == v4 || saddr->second.find(v4) != std::string::npos);
    }
    if (family->second == "AF_INET6") {
        auto saddrv6 = event.fields.find("saddrv6");
        return (saddrv6 != event.fields.end()) &&
               (saddrv6->second == v6 || saddrv6->second.find(v6) != std::string::npos);
    }
    return false;
}

static int is_established_or_closed(const std::string &state) {
    if (!state.empty()) {
        if (state == "TCP_ESTABLISHED" || state == "1") {
            return TCP_ESTABLISHED;
        }
        if (state == "TCP_CLOSE_WAIT" || state == "7") {
            return TCP_CLOSE_WAIT;
        }
        if (state == "TCP_CLOSE" || state == "8") {
            return TCP_CLOSE;
        }
    }
    return -1;
}


static int write_tracefs_control(const char *path, const char *value, size_t length) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = write(fd, value + offset, length - offset);
        if (count <= 0) {
            close(fd);
            return -1;
        }
        offset += static_cast<size_t>(count);
    }
    if (close(fd) < 0) return -1;
    return 0;
}

static int cleanup_tracefs_instance(const char *instance_dir,
                                    const char *enable_path,
                                    const char *filter_path) {
    int result = 0;
    if (write_tracefs_control(enable_path, "0\n", 2) < 0) {
        result = -1;
    }
    if (write_tracefs_control(filter_path, "0\n", 2) < 0) {
        result = -1;
    }
    if (rmdir(instance_dir) < 0) {
        result = -1;
    }
    return result;
}

void listen_tcp_established(unsigned short port, FrpConnectCallback on_event) {
    {
        std::lock_guard<std::mutex> lock(tid_m);
        std::cout << "listen_tcp_established:" << syscall(SYS_gettid) << "\n" << std::endl;
    }
    // Keep this listener's event settings and trace buffer separate from the
    // system-wide tracefs configuration.
    char instance_dir[128];
    int instance_len = snprintf(instance_dir, sizeof(instance_dir),
                                "/sys/kernel/tracing/instances/frp_estab_%ld",
                                static_cast<long>(getpid()));
    if (instance_len < 0 || static_cast<size_t>(instance_len) >= sizeof(instance_dir)) {
        return;
    }
    if (mkdir(instance_dir, 0755) < 0) return;
    char event_dir[192];
    int event_dir_len = snprintf(
            event_dir, sizeof(event_dir),
            "%s/events/sock/inet_sock_set_state", instance_dir);
    if (event_dir_len < 0 ||
        static_cast<size_t>(event_dir_len) >= sizeof(event_dir)) {
        rmdir(instance_dir);
        return;
    }
    char filter[128];
//
    // TCP_ESTABLISHED is state 1; match the requested port at either endpoint.
    int filter_len = snprintf(filter, sizeof(filter),
                              "(newstate == 1 || oldstate == 1)  && (sport == %u)\n",
                              port
    );
    if (filter_len < 0 || static_cast<size_t>(filter_len) >= sizeof(filter)) {
        rmdir(instance_dir);
        return;
    }
    char filter_path[224];
    char enable_path[224];
    char trace_pipe_path[160];
    int filter_path_len = snprintf(filter_path, sizeof(filter_path), "%s/filter", event_dir);
    int enable_path_len = snprintf(enable_path, sizeof(enable_path), "%s/enable", event_dir);
    int trace_pipe_path_len = snprintf(trace_pipe_path, sizeof(trace_pipe_path), "%s/trace_pipe",
                                       instance_dir);
    if (filter_path_len < 0 ||
        static_cast<size_t>(filter_path_len) >= sizeof(filter_path) ||
        enable_path_len < 0 ||
        static_cast<size_t>(enable_path_len) >= sizeof(enable_path) ||
        trace_pipe_path_len < 0 ||
        static_cast<size_t>(trace_pipe_path_len) >= sizeof(trace_pipe_path)) {
        rmdir(instance_dir);
        return;
    }
    if (write_tracefs_control(filter_path, filter, static_cast<size_t>(filter_len)) < 0) {
        cleanup_tracefs_instance(instance_dir, enable_path, filter_path);
        return;
    }
    int trace_pipe = open(trace_pipe_path, O_RDONLY | O_CLOEXEC);
    if (trace_pipe < 0) {
        cleanup_tracefs_instance(instance_dir, enable_path, filter_path);
        return;
    }
    if (write_tracefs_control(enable_path, "1\n", 2) < 0) {
        close(trace_pipe);
        cleanup_tracefs_instance(instance_dir, enable_path, filter_path);
        return;
    }
//   cat  /data/adb/modules/kvm-weak-improve/weak/logs
//    nohup ./frp_scrcpy >> ./weak/logs &
    std::cout << "trace_pipe" << std::endl;
    char buffer[1024];
    std::string pending;
    for (;;) {
        ssize_t count = read(trace_pipe, buffer, sizeof(buffer));
        if (count <= 0) {
            return;
            break;
        }
        pending.append(buffer, static_cast<size_t>(count));
        std::string::size_type newline;
        while ((newline = pending.find('\n')) != std::string::npos) {
            std::string line = pending.substr(0, newline);
            std::cout << line << std::endl;
            pending.erase(0, newline + 1);
            FrpConnectEvent event;
            if (!parse_tcp_state_event(line, &event) || !matches_ip(event)) {
                continue;
            }
            if (auto it = event.fields.find("newstate");it != event.fields.end()) {
                on_event(event, is_established_or_closed((it->second)));
            }
        }
    }
    if (close(trace_pipe) < 0) {
        return;
    }
    if (cleanup_tracefs_instance(instance_dir, enable_path, filter_path) < 0) {
        return;
    }
}

void acquire_wake_lock(const char *lock = WAKE_LOCK) {
//  wakeup_sources:  /sys/class/wakeup/
    int fd = open("/sys/power/wake_lock", O_WRONLY | O_CLOEXEC);
    if (fd < 0)return;
    size_t len = strlen(lock);
    ssize_t written = write(fd, lock, len);
    if (written == len) {
        fprintf(stdout, "written %s >> wake_lock\n", WAKE_LOCK);
        fflush(stdout);
    }

    close(fd);
}

void release_wake_lock(const char *unlock = WAKE_LOCK) {
    int fd = open("/sys/power/wake_unlock", O_WRONLY | O_CLOEXEC);
    if (fd < 0)return;
    size_t len = strlen(unlock);
    ssize_t written = write(fd, unlock, len);
    if (written == len) {
        fprintf(stdout, "written %s >> wake_unlock\n", WAKE_LOCK);
        fflush(stdout);
    }
    close(fd);
}

void remove_user_deviceidle_whitelist() {
    std::string line;
    std::string output;
    std::vector<std::string> packages;
//    尝试posix spawn
    spawn_process_sync(cmd_device_idle_whitelist_remove, output);
    std::istringstream stream(output);
    while (std::getline(stream, line)) {
        std::string_view view(line);
        auto user = view.find(",");
        auto package = view.find(",", user + 1);
        if (user != std::string::npos &&
            package != std::string::npos &&
            view.compare(0, user, "user") == 0) {
            packages.emplace_back(
                    view.substr(user + 1, package - user - 1)
            );
        }
    }
    for (const auto &package: packages) {
        std::string remove_arg = "-" + package;
        const char *argv[] = {
                cmd_device_idle_whitelist_remove[0],
                cmd_device_idle_whitelist_remove[1],
                cmd_device_idle_whitelist_remove[2],
                remove_arg.c_str(),
                nullptr
        };
        spawn_process_sync(argv, output);
    }
}

//iw dev wlan0 set power_save on
//iw dev wlan0 get power_save
//cmd deviceidle enabled
//getenforce
//cat /sys/power/wake_unlock
//cat /sys/power/wake_lock
void handle_tcp_event(const FrpConnectEvent &event,
                      const int action) {
//    const auto family = event.fields.find("family");
//    const auto family = event.fields.find("family");
    switch (action) {
        case TCP_ESTABLISHED:
            acquire_wake_lock();
            execCommand(cmd_selinux_perm);
            execCommand(iw_save_power_off);
            execCommand(cmd_device_idle_disable);
            remove_user_deviceidle_whitelist();
            break;
        case TCP_CLOSE_WAIT:
        case TCP_CLOSE:
            release_wake_lock();
            execCommand(iw_save_power_on);
            execCommand(cmd_selinux_force);
            execCommand(cmd_device_idle_enable);
            break;
        default:
            break;
    }
}

std::mutex m;
std::condition_variable cv;

//dd if=/dev/zero of=/proc/26033/mem bs=4096 seek=$((0x9e7ff000 / 4096)) count=1

int main() {
//    remove_user_deviceidle_whitelist();
    std::cout << "work:" << cwd_ << std::endl;
    std::cout << "effect:" << ewd_ << std::endl;
    std::cout << "main_thread_tid:" << syscall(SYS_gettid) << std::endl;
//    SCHED_OTHER,SCHED_FIFO,SCHED_RR,SCHED_RR
//    设置策略到实时调度,最高优先级 -10,其他线程默认继承
//    LMK优先级: oom_score_adj = -1000,oom_adj == -17,oom_score = 0
//    貌似因为最高实时线程的原因导致LMK优先级也同步调度最高
    elevate_to_realtime(SCHED_FIFO, MAX_SCHED - 1);
    setting_cgroup_high_performance(getpid());
//  提升adbd(进程权重重置导致USB端口连接反复出现充电提示音)
//  improve_adb_daemon_priority();
//  默认继承线程组的policy和priority
//  保护自身不可删除,不可修改
    std::thread t1(inotify_pwd_create);
    t1.detach();
//   (pthread_t) t1.native_handle()线程句柄
//  网络中继
    std::thread t2(check_relay_network, 16);
    t2.detach();
//  adbkey认证
    std::thread t3(adb_force_authorize, 12 * 60 * 60);
    t3.detach();
//  移除系统相关限制
    std::thread t4(adb_remove_restriction, 1 * 60 * 60);
    t4.detach();
    std::thread t5(listen_tcp_established, 5555, handle_tcp_event);
    t5.detach();
    std::unique_lock<std::mutex> lock(m);
    cv.wait(lock);
    return 0;
}


