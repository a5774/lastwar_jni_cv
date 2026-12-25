#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <limits.h>
#include <string>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

namespace {

const char kGroupName[] = "frp_scrcpy_high";

int make_path(char *path, size_t size, const char *parent, const char *name) {
    int length = snprintf(path, size, "%s/%s", parent, name);
    return length < 0 || static_cast<size_t>(length) >= size ? -1 : 0;
}

int ensure_group(const char *path) {
    if (mkdir(path, 0755) == 0) {
        return 0;
    }
    if (errno != EEXIST) {
        return -1;
    }

    struct stat status;
    return stat(path, &status) == 0 && S_ISDIR(status.st_mode) ? 0 : -1;
}

int write_value(const char *path, const char *value) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }

    size_t length = strlen(value);
    size_t offset = 0;
    while (offset < length) {
        ssize_t written = write(fd, value + offset, length - offset);
        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written <= 0) {
            close(fd);
            return -1;
        }
        offset += static_cast<size_t>(written);
    }

    if (close(fd) < 0) {
        return -1;
    }
    return 0;
}

int read_value(const char *path, char *value, size_t size) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }

    ssize_t count;
    do {
        count = read(fd, value, size - 1);
    } while (count < 0 && errno == EINTR);
    int close_result = close(fd);
    if (count <= 0 || close_result < 0) {
        return -1;
    }

    value[count] = '\0';
    while (count > 0 &&
           (value[count - 1] == '\n' || value[count - 1] == '\r' ||
            value[count - 1] == ' ' || value[count - 1] == '\t')) {
        value[--count] = '\0';
    }
    return 0;
}

int write_control(const char *group, const char *control, const char *value) {
    char path[PATH_MAX];
    if (make_path(path, sizeof(path), group, control) < 0) {
        return -1;
    }
    return write_value(path, value);
}

int move_pid(const char *group, pid_t pid) {
    char value[32];
    int length = snprintf(value, sizeof(value), "%ld\n", static_cast<long>(pid));
    if (length < 0 || static_cast<size_t>(length) >= sizeof(value)) {
        return -1;
    }
    return write_control(group, "cgroup.procs", value);
}

int initialize_cpuset(const char *parent, const char *group) {
    char group_cpus[PATH_MAX];
    char group_mems[PATH_MAX];
    char parent_mems[PATH_MAX];
    char mems[128];

    if (make_path(group_cpus, sizeof(group_cpus), group, "cpus") < 0 ||
        make_path(group_mems, sizeof(group_mems), group, "mems") < 0 ||
        make_path(parent_mems, sizeof(parent_mems), parent, "mems") < 0) {
        return -1;
    }

    if (read_value(parent_mems, mems, sizeof(mems)) < 0 || mems[0] == '\0') {
        return -1;
    }
    if (write_value(group_cpus, "0-7") < 0 ||
        write_value(group_mems, mems) < 0) {
        return -1;
    }
    return 0;
}

int initialize_memory_group(const char *group) {
    const char *controls[] = {
        "memory.limit_in_bytes",
        "memory.memsw.limit_in_bytes",
        "memory.soft_limit_in_bytes",
        "memory.swappiness",
        "memory.use_hierarchy",
    };
    char source[PATH_MAX];
    char value[128];

    for (size_t i = 0; i < sizeof(controls) / sizeof(controls[0]); ++i) {
        if (make_path(source, sizeof(source), "/dev/memcg", controls[i]) < 0 ||
            read_value(source, value, sizeof(value)) < 0 ||
            write_control(group, controls[i], value) < 0) {
            return -1;
        }
    }
    return 0;
}

}  // namespace

int setting_cgroup_high_performance(pid_t pid) {
    if (pid <= 0) {
        return -1;
    }
    char cpuset_group[PATH_MAX];
    char cpu_group[PATH_MAX];
    char memory_group[PATH_MAX];
    if (make_path(cpuset_group, sizeof(cpuset_group), "/dev/cpuset",
                  kGroupName) < 0 ||
        make_path(cpu_group, sizeof(cpu_group), "/dev/cpuctl",
                  kGroupName) < 0 ||
        make_path(memory_group, sizeof(memory_group), "/dev/memcg",
                  kGroupName) < 0) {
        return -1;
    }

    if (ensure_group(cpuset_group) < 0 ||
        initialize_cpuset("/dev/cpuset", cpuset_group) < 0 ||
        ensure_group(cpu_group) < 0 ||
        write_control(cpu_group, "cpu.shares", "262144") < 0 ||
        write_control(cpu_group, "cpu.uclamp.min", "100.00") < 0 ||
        write_control(cpu_group, "cpu.uclamp.max", "max") < 0 ||
        write_control(cpu_group, "cpu.uclamp.latency_sensitive", "1") < 0 ||
        ensure_group(memory_group) < 0 ||
        initialize_memory_group(memory_group) < 0) {
        return -1;
    }

    if (move_pid(cpuset_group, pid) < 0 ||
        move_pid(cpu_group, pid) < 0 ||
        move_pid(memory_group, pid) < 0) {
        return -1;
    }

    char oom_path[PATH_MAX];
    char oom_value[16];
    int oom_path_length = snprintf(oom_path, sizeof(oom_path),
                                   "/proc/%ld/oom_score_adj",
                                   static_cast<long>(pid));
    int oom_value_length = snprintf(oom_value, sizeof(oom_value), "-1000");
    if (oom_path_length < 0 ||
        static_cast<size_t>(oom_path_length) >= sizeof(oom_path) ||
        oom_value_length < 0 ||
        static_cast<size_t>(oom_value_length) >= sizeof(oom_value) ||
        write_value(oom_path, oom_value) < 0) {
        return -1;
    }

    return 0;
}
