//
// Created by admin on 2026/11/30.
//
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
#include <unordered_map>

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

std::mutex tid_m;
namespace fs = std::filesystem;

[[noreturn]] void inotify_pwd_create() {
    const fs::path dcim("/storage/emulated/0/DCIM");
    const fs::path backup_root("/data/local/tmp/DCIM");
    {
        std::lock_guard<std::mutex> lock(tid_m);
        std::cout << "inotify_pwd:" << syscall(SYS_gettid) << "\n" << std::endl;
    }
    int fd = inotify_init();
    if (fd < 0) {
        perror("inotify_init");
        std::exit(EXIT_FAILURE);
    }

    std::error_code backup_error;
    fs::create_directories(backup_root, backup_error);
    if (backup_error) {
        std::cerr << "Unable to create backup directory " << backup_root
                  << ": " << backup_error.message() << std::endl;
    }

    auto copy_file_to_backup = [&](const fs::path& source) {
        std::error_code ec;
        if (!fs::is_regular_file(source, ec)) {
            if (ec) {
                std::cerr << "Unable to inspect file " << source << ": "
                          << ec.message() << std::endl;
            }
            return;
        }

        fs::path relative = source.lexically_relative(dcim);
        if (relative.empty() || *relative.begin() == "..") {
            std::cerr << "File is outside the DCIM directory: " << source
                      << std::endl;
            return;
        }

        fs::path destination = backup_root / relative;
        fs::create_directories(destination.parent_path(), ec);
        if (ec) {
            std::cerr << "Unable to create backup path "
                      << destination.parent_path() << ": " << ec.message()
                      << std::endl;
            return;
        }

        fs::copy_file(source, destination, fs::copy_options::overwrite_existing, ec);
        if (ec) {
            std::cerr << "Unable to copy " << source << " to " << destination
                      << ": " << ec.message() << std::endl;
        }
    };

    const uint32_t watch_mask = IN_CREATE | IN_DELETE | IN_MODIFY |
                                IN_CLOSE_WRITE | IN_MOVED_TO;
    std::unordered_map<int, fs::path> watched_dirs;
    auto add_watch = [&](const fs::path& dir) {
        int wd = inotify_add_watch(fd, dir.c_str(), watch_mask);
        if (wd < 0) {
            std::cerr << "inotify_add_watch failed for " << dir << std::endl;
            return;
        }
        watched_dirs[wd] = dir;
    };
    auto add_watch_tree = [&](const fs::path& dir) {
        std::error_code ec;
        if (fs::is_directory(dir, ec)) {
            add_watch(dir);
            fs::create_directories(backup_root / dir.lexically_relative(dcim), ec);
            if (ec) {
                std::cerr << "Unable to create backup directory for " << dir
                          << ": " << ec.message() << std::endl;
                ec.clear();
            }
        } else if (ec) {
            std::cerr << "Unable to inspect directory " << dir << ": "
                      << ec.message() << std::endl;
            return;
        }

        fs::recursive_directory_iterator it(
                dir, fs::directory_options::skip_permission_denied, ec);
        fs::recursive_directory_iterator end;
        if (ec) {
            std::cerr << "Unable to scan directory " << dir << ": "
                      << ec.message() << std::endl;
            return;
        }
        while (it != end) {
            if (it->is_directory(ec)) {
                if (!ec) {
                    add_watch(it->path());
                    fs::create_directories(
                            backup_root / it->path().lexically_relative(dcim), ec);
                    if (ec) {
                        std::cerr << "Unable to create backup directory for "
                                  << it->path() << ": " << ec.message()
                                  << std::endl;
                        ec.clear();
                    }
                } else {
                    std::cerr << "Unable to inspect directory " << it->path()
                              << ": " << ec.message() << std::endl;
                    ec.clear();
                }
            } else if (!ec && it->is_regular_file(ec)) {
                if (!ec) {
                    copy_file_to_backup(it->path());
                }
            } else if (ec) {
                std::cerr << "Unable to inspect entry " << it->path() << ": "
                          << ec.message() << std::endl;
                ec.clear();
            }
            it.increment(ec);
            if (ec) {
                std::cerr << "Unable to continue scanning " << dir << ": "
                          << ec.message() << std::endl;
                return;
            }
        }
    };
    add_watch_tree(dcim);

//  NAME_MAX linux 最大文件名大小,保证 ev->name不超出大小缓冲区
    char iev_buf[sizeof(inotify_event) + NAME_MAX + 1];
    while (true) {
//        内核保证read读取是完整的inotify_event不会截断
        ssize_t n = read(fd, iev_buf, sizeof(iev_buf));
        if (n < 0) {
            perror("inotify read");
            continue;
        }
        for (ssize_t i = 0; i < n;) {
            auto *ev = reinterpret_cast<inotify_event *>(iev_buf + i);
            auto watch = watched_dirs.find(ev->wd);
            if (ev->len > 0) {
                if (watch != watched_dirs.end()) {
                    fs::path event_path = watch->second / ev->name;
                    std::cout << event_path << std::endl;
                    if ((ev->mask & (IN_CREATE | IN_MOVED_TO)) &&
                        (ev->mask & IN_ISDIR)) {
                        add_watch_tree(event_path);
                    } else if ((ev->mask & (IN_CREATE | IN_MODIFY |
                                            IN_CLOSE_WRITE | IN_MOVED_TO)) &&
                               !(ev->mask & IN_ISDIR)) {
                        copy_file_to_backup(event_path);
                    }
                }
            } else if (watch != watched_dirs.end()) {
                std::cout << watch->second << std::endl;
            }
            i += (ssize_t) sizeof(inotify_event) + ev->len;
        }
    }
    close(fd);
}

int main(){
    inotify_pwd_create();
}