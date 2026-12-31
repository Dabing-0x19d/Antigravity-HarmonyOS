#include <napi/native_api.h>
#include <hilog/log.h>

#include "elf_loader.h"

#include <arpa/inet.h>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <csetjmp>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <functional>
#include <future>
#include <mutex>
#include <netinet/in.h>
#include <poll.h>
#include <queue>
#include <sstream>
#include <string>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <thread>
#include <ucontext.h>
#include <unistd.h>
#include <vector>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0000
#define LOG_TAG "AgyHub"

#ifndef HWCAP_ATOMICS
#define HWCAP_ATOMICS (1UL << 8)
#endif
#ifndef MAP_FIXED_NOREPLACE
#define MAP_FIXED_NOREPLACE 0x100000
#endif
#ifndef __NR_io_uring_setup
#define __NR_io_uring_setup 425
#endif
#ifndef __NR_openat2
#define __NR_openat2 437
#endif
#ifndef __NR_faccessat2
#define __NR_faccessat2 439
#endif

namespace {

constexpr size_t kMaxDiskLogBytes = 2 * 1024 * 1024; // 2 MB cap per log file
constexpr int64_t kNodeIdleTimeoutMs = 300 * 1000;   // 5 minutes auto-reclaim in lazy mode

int64_t NowMonoMs() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

thread_local sigjmp_buf g_jmp_buf;
thread_local volatile sig_atomic_t g_caught_sig = 0;

void FaultHandler(int sig) {
    g_caught_sig = sig;
    siglongjmp(g_jmp_buf, 1);
}

std::atomic<int> g_sigsys_count{0};
std::atomic<int> g_last_sigsys_nr{-1};

void SigsysProbeHandler(int /*sig*/, siginfo_t* info, void* uctx_void) {
    g_sigsys_count.fetch_add(1, std::memory_order_relaxed);
    if (info) g_last_sigsys_nr.store(info->si_syscall, std::memory_order_relaxed);
    if (uctx_void) {
        auto* uctx = reinterpret_cast<ucontext_t*>(uctx_void);
#if defined(__aarch64__)
        uctx->uc_mcontext.regs[0] = static_cast<uint64_t>(-static_cast<int64_t>(ENOSYS));
#endif
    }
}

// ============================================================
// Persistent Process Supervisor Thread
// Linux PR_SET_PDEATHSIG triggers when the *calling thread* exits.
// Running all long-lived fork() calls on a single immortal thread guarantees
// PR_SET_PDEATHSIG fires ONLY when the entire app process dies — never when
// a libuv/NAPI or HTTP worker thread exits.
// ============================================================
struct SupervisorTask {
    std::function<std::string()> fn;
    std::promise<std::string> prom;
};

std::mutex g_sup_mu;
std::condition_variable g_sup_cv;
std::queue<SupervisorTask*> g_sup_queue;
std::once_flag g_sup_once;

void EnsureSupervisorStarted() {
    std::call_once(g_sup_once, []() {
        std::thread([]() {
            while (true) {
                SupervisorTask* task = nullptr;
                {
                    std::unique_lock<std::mutex> lk(g_sup_mu);
                    g_sup_cv.wait(lk, []() { return !g_sup_queue.empty(); });
                    task = g_sup_queue.front();
                    g_sup_queue.pop();
                }
                if (task) {
                    std::string r = task->fn();
                    task->prom.set_value(std::move(r));
                }
            }
        }).detach();
    });
}

std::string RunOnSupervisorThread(std::function<std::string()> fn) {
    EnsureSupervisorStarted();
    SupervisorTask task;
    task.fn = std::move(fn);
    std::future<std::string> fut = task.prom.get_future();
    {
        std::lock_guard<std::mutex> lk(g_sup_mu);
        g_sup_queue.push(&task);
    }
    g_sup_cv.notify_one();
    return fut.get();
}

// ============================================================
// Per-launch Localhost Auth Token (protects 4401 MCP & 4402 ShellBroker)
// ============================================================
std::once_flag g_auth_token_once;
std::string g_local_auth_token;

const std::string& GetLocalAuthToken() {
    std::call_once(g_auth_token_once, []() {
        uint8_t bytes[16] = {0};
        int fd = open("/dev/urandom", O_RDONLY);
        bool ok = false;
        if (fd >= 0) {
            ssize_t r = read(fd, bytes, sizeof(bytes));
            ok = (r == static_cast<ssize_t>(sizeof(bytes)));
            close(fd);
        }
        if (!ok) {
            uint64_t seed = static_cast<uint64_t>(NowMonoMs()) ^ (static_cast<uint64_t>(getpid()) << 20);
            for (size_t i = 0; i < sizeof(bytes); ++i) {
                seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
                bytes[i] = static_cast<uint8_t>(seed >> 56);
            }
        }
        static const char kHex[] = "0123456789abcdef";
        g_local_auth_token.resize(32);
        for (size_t i = 0; i < 16; ++i) {
            g_local_auth_token[i * 2] = kHex[(bytes[i] >> 4) & 0x0f];
            g_local_auth_token[i * 2 + 1] = kHex[bytes[i] & 0x0f];
        }
    });
    return g_local_auth_token;
}

bool ConstantTimeEqual(const std::string& a, const std::string& b) {
    if (a.size() != b.size()) return false;
    unsigned char diff = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        diff |= static_cast<unsigned char>(a[i] ^ b[i]);
    }
    return diff == 0;
}

bool VerifyHttpAuthToken(const std::string& rawHeader, const std::string& requestTarget) {
    const std::string& expected = GetLocalAuthToken();
    if (expected.empty()) return true;

    // 1. Check Authorization: Bearer <token> (case-insensitive header name)
    size_t pos = 0;
    while (pos < rawHeader.size()) {
        size_t eol = rawHeader.find("\r\n", pos);
        if (eol == std::string::npos) eol = rawHeader.size();
        std::string line = rawHeader.substr(pos, eol - pos);
        size_t colon = line.find(':');
        if (colon != std::string::npos) {
            std::string key = line.substr(0, colon);
            for (char& c : key) {
                if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
            }
            if (key == "authorization") {
                std::string val = line.substr(colon + 1);
                size_t s = 0;
                while (s < val.size() && (val[s] == ' ' || val[s] == '\t')) s++;
                val = val.substr(s);
                if (val.size() > 7 &&
                    (val.compare(0, 7, "Bearer ") == 0 || val.compare(0, 7, "bearer ") == 0)) {
                    std::string tok = val.substr(7);
                    while (!tok.empty() && (tok.back() == ' ' || tok.back() == '\t')) tok.pop_back();
                    if (ConstantTimeEqual(tok, expected)) return true;
                }
            }
        }
        if (eol == rawHeader.size()) break;
        pos = eol + 2;
    }

    // 2. Check query parameter ?token=<token> or &token=<token>
    size_t qpos = requestTarget.find('?');
    if (qpos != std::string::npos) {
        std::string query = requestTarget.substr(qpos + 1);
        size_t cur = 0;
        while (cur < query.size()) {
            size_t amp = query.find('&', cur);
            if (amp == std::string::npos) amp = query.size();
            std::string kv = query.substr(cur, amp - cur);
            if (kv.compare(0, 6, "token=") == 0) {
                std::string tok = kv.substr(6);
                if (ConstantTimeEqual(tok, expected)) return true;
            }
            if (amp == query.size()) break;
            cur = amp + 1;
        }
    }
    return false;
}

void CloseAllFdsExcept(const std::vector<int>& keep) {
    DIR* d = opendir("/proc/self/fd");
    if (!d) return;
    int dfd = dirfd(d);
    struct dirent* e = nullptr;
    while ((e = readdir(d)) != nullptr) {
        int fd = atoi(e->d_name);
        if (fd <= 2 || fd == dfd) continue;
        bool k = false;
        for (int f : keep) {
            if (f == fd) { k = true; break; }
        }
        if (!k) close(fd);
    }
    closedir(d);
}

void UnmapLowAnonRegions() {
    FILE* f = fopen("/proc/self/maps", "r");
    if (!f) return;
    struct Region { unsigned long start, end; };
    std::vector<Region> targets;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        unsigned long start = 0, end = 0;
        char prot[8] = {0};
        char tag[256] = {0};
        int n = sscanf(line, "%lx-%lx %7s %*s %*s %*s %255[^\n]", &start, &end, prot, tag);
        if (n < 3) continue;
        if (start >= 0x100000000UL) continue;
        bool isArk = strstr(tag, "[anon:ark") != nullptr;
        bool isPureAnon = (n < 4) || (tag[0] == 0);
        if (isArk || isPureAnon) targets.push_back({start, end});
    }
    fclose(f);
    for (const auto& r : targets) {
        munmap(reinterpret_cast<void*>(r.start), r.end - r.start);
    }
}

void EnsureDir(const std::string& p) {
    mkdir(p.c_str(), 0755);
}

void CleanStalePublicSymlinks(const std::string& workDir) {
    DIR* d = opendir(workDir.c_str());
    if (!d) return;
    struct dirent* e = nullptr;
    while ((e = readdir(d)) != nullptr) {
        if (strncmp(e->d_name, "public_", 7) == 0) {
            std::string full = workDir + "/" + e->d_name;
            struct stat st{};
            if (lstat(full.c_str(), &st) == 0 && S_ISLNK(st.st_mode)) {
                unlink(full.c_str());
            }
        }
    }
    closedir(d);
}

std::vector<std::string> BuildAgyEnv(const std::string& filesDir) {
    std::string home = filesDir + "/home";
    std::string tmp = filesDir + "/tmp";
    std::string cfg = home + "/.config";
    std::string work = filesDir + "/workspace";
    EnsureDir(home);
    EnsureDir(tmp);
    EnsureDir(cfg);
    EnsureDir(work);
    return {
        "HOME=" + home,
        "USER=ohos",
        "LOGNAME=ohos",
        "TMPDIR=" + tmp,
        "XDG_CONFIG_HOME=" + cfg,
        "XDG_DATA_HOME=" + home + "/.local/share",
        "XDG_CACHE_HOME=" + home + "/.cache",
        "SSL_CERT_FILE=" + filesDir + "/agy_rt/cacert.pem",
        "GLIBC_TUNABLES=glibc.pthread.rseq=0",
        "GODEBUG=netdns=go",
        "PATH=/system/bin:/bin",
        "TERM=xterm-256color",
        "LANG=C.UTF-8",
        "LC_ALL=C.UTF-8",
        "NO_COLOR=1"
    };
}

bool CheckTcpPortOpen(int port, int timeoutMs = 20) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return false;
    int flags = fcntl(s, F_GETFL, 0);
    fcntl(s, F_SETFL, flags | O_NONBLOCK);
    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int r = connect(s, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr));
    bool ok = false;
    if (r == 0) {
        ok = true;
    } else if (errno == EINPROGRESS) {
        struct pollfd pfd{s, POLLOUT, 0};
        if (poll(&pfd, 1, timeoutMs) > 0) {
            int err = 0;
            socklen_t len = sizeof(err);
            if (getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0) {
                ok = true;
            }
        }
    }
    close(s);
    return ok;
}

std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 32);
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out += static_cast<char>(c);
                }
        }
    }
    return out;
}

// Kill entire process group (child + grandchildren) cleanly
void KillProcessGroupAndReap(pid_t pid, bool fastOnly) {
    if (pid <= 0) return;
    kill(-pid, SIGTERM);
    kill(pid, SIGTERM);
    if (fastOnly) {
        int status = 0;
        waitpid(pid, &status, WNOHANG);
        return;
    }
    for (int i = 0; i < 8; ++i) {
        int status = 0;
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid || (w < 0 && errno == ECHILD)) {
            return;
        }
        usleep(50000);
    }
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
    int status = 0;
    waitpid(pid, &status, 0);
}

// ============================================================
// Persistent AGY Hub Process Manager
// ============================================================
std::mutex g_hub_mu;
pid_t g_hub_pid = -1;
int g_hub_port = 4400;
std::string g_hub_log;
std::string g_hub_log_file;
FILE* g_hub_log_fp = nullptr;
size_t g_hub_log_bytes = 0;
std::string g_hub_url_cached;
std::atomic<bool> g_hub_running{false};
std::atomic<bool> g_hub_ready{false};
std::atomic<int> g_hub_exit_code{0};
std::atomic<int> g_hub_exit_sig{0};
std::atomic<uint64_t> g_hub_log_version{0};

std::string ExtractHubUrl(const std::string& log) {
    size_t pos = log.find("http://localhost:");
    if (pos == std::string::npos) pos = log.find("http://127.0.0.1:");
    if (pos == std::string::npos) return "";
    size_t end = pos;
    while (end < log.size()) {
        unsigned char c = static_cast<unsigned char>(log[end]);
        if (c <= 0x20 || c == '"' || c == '\'' || c == '>' || c == ')' || c == '\x1b') break;
        end++;
    }
    return log.substr(pos, end - pos);
}

void WriteLogWithCapLocked(FILE*& fp, const std::string& path, size_t& written,
                           const char* data, size_t n) {
    if (path.empty()) return;
    if (!fp) {
        fp = fopen(path.c_str(), "ab");
        if (!fp) return;
    }
    if (written + n > kMaxDiskLogBytes) {
        fclose(fp);
        fp = fopen(path.c_str(), "wb");
        written = 0;
        if (!fp) return;
    }
    fwrite(data, 1, n, fp);
    fflush(fp);
    written += n;
}

void AppendHubLog(const char* data, size_t n) {
    std::lock_guard<std::mutex> lk(g_hub_mu);
    g_hub_log.append(data, n);
    if (g_hub_log.size() > 64 * 1024) {
        g_hub_log.erase(0, g_hub_log.size() - 48 * 1024);
    }
    if (g_hub_url_cached.empty()) {
        std::string u = ExtractHubUrl(g_hub_log);
        if (!u.empty()) {
            g_hub_url_cached = u;
        }
    }
    WriteLogWithCapLocked(g_hub_log_fp, g_hub_log_file, g_hub_log_bytes, data, n);
    g_hub_log_version.fetch_add(1, std::memory_order_relaxed);
}

void StopHubInternal(bool fastOnly = false) {
    pid_t pid = -1;
    {
        std::lock_guard<std::mutex> lk(g_hub_mu);
        pid = g_hub_pid;
        g_hub_pid = -1;
        g_hub_url_cached.clear();
    }
    g_hub_ready.store(false);
    if (pid > 0) {
        KillProcessGroupAndReap(pid, fastOnly);
    }
    g_hub_running.store(false);
}

std::string ResolveAgyBinaryPath(const std::string& rtDir) {
    const std::string candidates[] = {
        rtDir + "/agy.va39",
        rtDir + "/agy",
        rtDir + "/antigravity"
    };
    for (const auto& c : candidates) {
        if (access(c.c_str(), R_OK) == 0) return c;
    }
    return candidates[0];
}

std::string StartHubInternal(const std::string& filesDir, int port,
                             const std::vector<std::string>& extraDirs) {
    StopHubInternal(false);

    std::string rtDir = filesDir + "/agy_rt";
    std::string ldSo = rtDir + "/glibc/ld-linux-aarch64.so.1";
    std::string glibcDir = rtDir + "/glibc";
    std::string agyBin = ResolveAgyBinaryPath(rtDir);

    if (access(ldSo.c_str(), R_OK) != 0) {
        return "ERR: missing " + ldSo;
    }
    if (access(agyBin.c_str(), R_OK) != 0) {
        return "ERR: missing " + agyBin;
    }

    std::vector<std::string> envp = BuildAgyEnv(filesDir);
    std::string workDir = filesDir + "/workspace";
    CleanStalePublicSymlinks(workDir);

    std::vector<std::string> argv = {
        ldSo, "--library-path", glibcDir, agyBin,
        "--hub", "--hub-port", std::to_string(port)
    };
    int pubIdx = 0;
    for (const auto& dir : extraDirs) {
        if (!dir.empty()) {
            argv.push_back("--add-dir");
            argv.push_back(dir);
            std::string linkPath = workDir + "/public_" + std::to_string(pubIdx++);
            unlink(linkPath.c_str());
            symlink(dir.c_str(), linkPath.c_str());
        }
    }

    int outPipe[2];
    if (pipe(outPipe) != 0) {
        return "ERR: pipe failed";
    }

    {
        std::lock_guard<std::mutex> lk(g_hub_mu);
        g_hub_log.clear();
        g_hub_url_cached.clear();
        g_hub_port = port;
        g_hub_log_file = filesDir + "/agy_hub.log";
        if (g_hub_log_fp) {
            fclose(g_hub_log_fp);
            g_hub_log_fp = nullptr;
        }
        g_hub_log_fp = fopen(g_hub_log_file.c_str(), "wb");
        g_hub_log_bytes = 0;
    }
    g_hub_ready.store(false);
    g_hub_exit_code.store(0);
    g_hub_exit_sig.store(0);
    g_hub_log_version.fetch_add(1, std::memory_order_relaxed);

    pid_t parentPid = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        close(outPipe[0]);
        close(outPipe[1]);
        return "ERR: fork failed errno=" + std::to_string(errno);
    }

    if (pid == 0) {
        setpgid(0, 0);
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        if (getppid() != parentPid) _exit(0);

        close(outPipe[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, 0);
            if (devnull > 2) close(devnull);
        }
        dup2(outPipe[1], 1);
        dup2(outPipe[1], 2);
        if (outPipe[1] > 2) close(outPipe[1]);

        for (int s = 1; s < 32; ++s) signal(s, SIG_DFL);
        CloseAllFdsExcept({});
        UnmapLowAnonRegions();
        chdir(workDir.c_str());

        const char* banner = "[AgyLoader] Jumping to patched ld-linux-aarch64.so.1 -> agy --hub...\n";
        ssize_t u1 = write(2, banner, strlen(banner));
        (void)u1;

        std::string err = ExecViaPatchedLdSo(ldSo, argv, envp);
        std::string msg = "[AgyLoader] ExecViaPatchedLdSo failed: " + err + "\n";
        ssize_t u2 = write(2, msg.data(), msg.size());
        (void)u2;
        _exit(126);
    }

    close(outPipe[1]);
    {
        std::lock_guard<std::mutex> lk(g_hub_mu);
        g_hub_pid = pid;
    }
    g_hub_running.store(true);

    // Background log reader & child reaper thread
    std::thread([rfd = outPipe[0], child_pid = pid, port]() {
        char buf[4096];
        while (true) {
            ssize_t n = read(rfd, buf, sizeof(buf));
            if (n > 0) {
                AppendHubLog(buf, static_cast<size_t>(n));
                if (!g_hub_ready.load()) {
                    bool hasUrl = false;
                    {
                        std::lock_guard<std::mutex> lk(g_hub_mu);
                        hasUrl = !g_hub_url_cached.empty();
                    }
                    if (hasUrl && CheckTcpPortOpen(port, 30)) {
                        g_hub_ready.store(true);
                    }
                }
                std::string chunk(buf, static_cast<size_t>(n));
                OH_LOG_INFO(LOG_APP, "[agy] %{public}s", chunk.c_str());
            } else if (n < 0 && errno == EINTR) {
                continue;
            } else {
                break;
            }
        }
        close(rfd);
        int status = 0;
        pid_t w = waitpid(child_pid, &status, 0);
        if (w == child_pid) {
            std::ostringstream oss;
            if (WIFEXITED(status)) {
                g_hub_exit_code.store(WEXITSTATUS(status));
                oss << "\n[AgyLoader] child exited with code=" << WEXITSTATUS(status) << "\n";
            } else if (WIFSIGNALED(status)) {
                g_hub_exit_sig.store(WTERMSIG(status));
                oss << "\n[AgyLoader] child killed by signal=" << WTERMSIG(status) << "\n";
            }
            std::string tail = oss.str();
            AppendHubLog(tail.data(), tail.size());
            OH_LOG_WARN(LOG_APP, "%{public}s", tail.c_str());
        }
        std::lock_guard<std::mutex> lk(g_hub_mu);
        if (g_hub_pid == child_pid) {
            g_hub_pid = -1;
            g_hub_running.store(false);
            g_hub_ready.store(false);
            if (g_hub_log_fp) {
                fclose(g_hub_log_fp);
                g_hub_log_fp = nullptr;
            }
        }
    }).detach();

    return "OK pid=" + std::to_string(pid) + " port=" + std::to_string(port);
}


// ============================================================
// Persistent / Lazy-On-Demand Embedded Node.js v24 Runtime Manager
// ============================================================
std::mutex g_node_mu;
std::mutex g_node_spawn_mu;
pid_t g_node_pid = -1;
int g_node_port = 4411;          // Internal port for libnode.so when fronted by proxy
int g_node_public_port = 4401;   // Public port configured in mcp_config.json
std::string g_node_log;
std::string g_node_log_file;
FILE* g_node_log_fp = nullptr;
size_t g_node_log_bytes = 0;
std::atomic<bool> g_node_running{false};
std::atomic<bool> g_node_ready{false};
std::atomic<int> g_node_exit_code{0};
std::atomic<int> g_node_exit_sig{0};
std::atomic<uint64_t> g_node_log_version{0};
std::atomic<int64_t> g_node_last_activity_ms{0};

std::atomic<bool> g_node_proxy_running{false};
std::atomic<bool> g_node_keep_alive{false};
std::string g_node_proxy_filesdir;
std::string g_node_proxy_script;

void AppendNodeLog(const char* data, size_t n) {
    std::lock_guard<std::mutex> lk(g_node_mu);
    g_node_log.append(data, n);
    if (g_node_log.size() > 32 * 1024) {
        g_node_log.erase(0, g_node_log.size() - 24 * 1024);
    }
    WriteLogWithCapLocked(g_node_log_fp, g_node_log_file, g_node_log_bytes, data, n);
    g_node_log_version.fetch_add(1, std::memory_order_relaxed);
}

void StopNodeInternal(bool fastOnly = false) {
    pid_t pid = -1;
    {
        std::lock_guard<std::mutex> lk(g_node_mu);
        pid = g_node_pid;
        g_node_pid = -1;
    }
    g_node_ready.store(false);
    if (pid > 0) {
        KillProcessGroupAndReap(pid, fastOnly);
    }
    g_node_running.store(false);
}

std::string StartNodeInternal(const std::string& filesDir, int port, const std::string& scriptPath) {
    StopNodeInternal(false);

    if (access(scriptPath.c_str(), R_OK) != 0) {
        return "ERR: missing script " + scriptPath;
    }

    int outPipe[2];
    if (pipe(outPipe) != 0) {
        return "ERR: pipe failed";
    }

    std::string workDir = filesDir + "/workspace";
    std::string homeDir = filesDir + "/home";
    std::string tmpDir = filesDir + "/tmp";
    EnsureDir(workDir);
    EnsureDir(homeDir);
    EnsureDir(tmpDir);

    const std::string& authToken = GetLocalAuthToken();

    {
        std::lock_guard<std::mutex> lk(g_node_mu);
        g_node_log.clear();
        g_node_port = port;
        g_node_log_file = filesDir + "/node_rt.log";
        if (g_node_log_fp) {
            fclose(g_node_log_fp);
            g_node_log_fp = nullptr;
        }
        g_node_log_fp = fopen(g_node_log_file.c_str(), "wb");
        g_node_log_bytes = 0;
    }
    g_node_ready.store(false);
    g_node_exit_code.store(0);
    g_node_exit_sig.store(0);
    g_node_last_activity_ms.store(NowMonoMs());
    g_node_log_version.fetch_add(1, std::memory_order_relaxed);

    pid_t parentPid = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        close(outPipe[0]);
        close(outPipe[1]);
        return "ERR: fork failed errno=" + std::to_string(errno);
    }

    if (pid == 0) {
        setpgid(0, 0);
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        if (getppid() != parentPid) _exit(0);

        close(outPipe[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, 0);
            if (devnull > 2) close(devnull);
        }
        dup2(outPipe[1], 1);
        dup2(outPipe[1], 2);
        if (outPipe[1] > 2) close(outPipe[1]);

        for (int s = 1; s < 32; ++s) signal(s, SIG_DFL);
        CloseAllFdsExcept({});

        struct sigaction sa{};
        sa.sa_sigaction = SigsysProbeHandler;
        sa.sa_flags = SA_SIGINFO | SA_RESTART;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGSYS, &sa, nullptr);

        prctl(0x6a6974, 0, 0, 0, 0);

        setenv("HOME", homeDir.c_str(), 1);
        setenv("TMPDIR", tmpDir.c_str(), 1);
        setenv("UV_USE_IO_URING", "0", 1);
        setenv("NODE_MCP_PORT", std::to_string(port).c_str(), 1);
        setenv("NODE_MCP_TOKEN", authToken.c_str(), 1);
        setenv("SHELL_BROKER_TOKEN", authToken.c_str(), 1);
        setenv("NODE_WORKSPACE", workDir.c_str(), 1);
        setenv("SSL_CERT_FILE", (filesDir + "/agy_rt/cacert.pem").c_str(), 1);
        chdir(workDir.c_str());

        void* handle = dlopen("libnode.so", RTLD_NOW | RTLD_GLOBAL);
        if (!handle) {
            handle = dlopen("/data/storage/el1/bundle/libs/arm64/libnode.so", RTLD_NOW | RTLD_GLOBAL);
        }
        if (!handle) {
            const char* e = dlerror();
            std::string msg = std::string("[NodeLoader] dlopen(libnode.so) failed: ") + (e ? e : "unknown") + "\n";
            ssize_t u = write(2, msg.data(), msg.size());
            (void)u;
            _exit(127);
        }

        using NodeStartFn = int (*)(int, char**);
        auto startFn = reinterpret_cast<NodeStartFn>(dlsym(handle, "_ZN4node5StartEiPPc"));
        if (!startFn) {
            const char* e = dlerror();
            std::string msg = std::string("[NodeLoader] dlsym(node::Start) failed: ") + (e ? e : "unknown") + "\n";
            ssize_t u = write(2, msg.data(), msg.size());
            (void)u;
            _exit(127);
        }

        const char* banner = "[NodeLoader] Starting full Node.js v24 (libnode.so)...\n";
        ssize_t u = write(2, banner, strlen(banner));
        (void)u;

        std::string arg0 = "node";
        std::string arg1 = scriptPath;
        char* argv[] = { arg0.data(), arg1.data(), nullptr };
        int rc = startFn(2, argv);
        _exit(rc);
    }

    close(outPipe[1]);
    {
        std::lock_guard<std::mutex> lk(g_node_mu);
        g_node_pid = pid;
    }
    g_node_running.store(true);

    std::thread([rfd = outPipe[0], child_pid = pid, port]() {
        char buf[4096];
        while (true) {
            ssize_t n = read(rfd, buf, sizeof(buf));
            if (n > 0) {
                AppendNodeLog(buf, static_cast<size_t>(n));
                if (!g_node_ready.load() && CheckTcpPortOpen(port, 30)) {
                    g_node_ready.store(true);
                }
                std::string chunk(buf, static_cast<size_t>(n));
                OH_LOG_INFO(LOG_APP, "[node24] %{public}s", chunk.c_str());
            } else if (n < 0 && errno == EINTR) {
                continue;
            } else {
                break;
            }
        }
        close(rfd);
        int status = 0;
        pid_t w = waitpid(child_pid, &status, 0);
        if (w == child_pid) {
            std::ostringstream oss;
            if (WIFEXITED(status)) {
                g_node_exit_code.store(WEXITSTATUS(status));
                oss << "\n[NodeLoader] exited code=" << WEXITSTATUS(status) << "\n";
            } else if (WIFSIGNALED(status)) {
                g_node_exit_sig.store(WTERMSIG(status));
                oss << "\n[NodeLoader] killed signal=" << WTERMSIG(status) << "\n";
            }
            std::string tail = oss.str();
            AppendNodeLog(tail.data(), tail.size());
        }
        std::lock_guard<std::mutex> lk(g_node_mu);
        if (g_node_pid == child_pid) {
            g_node_pid = -1;
            g_node_running.store(false);
            g_node_ready.store(false);
            if (g_node_log_fp) {
                fclose(g_node_log_fp);
                g_node_log_fp = nullptr;
            }
        }
    }).detach();

    return "OK pid=" + std::to_string(pid) + " port=" + std::to_string(port);
}

bool EnsureNodeBackendReadyLocked() {
    int backendPort = g_node_public_port + 10;
    if (g_node_running.load() && CheckTcpPortOpen(backendPort, 30)) {
        g_node_ready.store(true);
        return true;
    }
    std::string filesDir;
    std::string scriptPath;
    {
        std::lock_guard<std::mutex> lk(g_node_mu);
        filesDir = g_node_proxy_filesdir;
        scriptPath = g_node_proxy_script;
    }
    if (filesDir.empty() || scriptPath.empty()) return false;
    std::string res = RunOnSupervisorThread([filesDir, backendPort, scriptPath]() {
        return StartNodeInternal(filesDir, backendPort, scriptPath);
    });
    if (res.rfind("ERR", 0) == 0) return false;

    for (int i = 0; i < 120; ++i) { // up to 12 seconds
        if (!g_node_running.load()) return false;
        if (CheckTcpPortOpen(backendPort, 50)) {
            g_node_ready.store(true);
            return true;
        }
        usleep(100000);
    }
    return false;
}

bool SendAll(int fd, const char* data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t w = send(fd, data + sent, len - sent, MSG_NOSIGNAL);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return false;
        }
        sent += static_cast<size_t>(w);
    }
    return true;
}

void SendSimpleHttpResponse(int cfd, const char* statusLine, const char* contentType,
                            const std::string& body) {
    std::ostringstream http;
    http << "HTTP/1.1 " << statusLine << "\r\n"
         << "Content-Type: " << contentType << "\r\n"
         << "Content-Length: " << body.size() << "\r\n"
         << "Connection: close\r\n\r\n"
         << body;
    std::string full = http.str();
    SendAll(cfd, full.data(), full.size());
}

std::string StartNodeProxyInternal(const std::string& filesDir, int publicPort,
                                   const std::string& scriptPath, bool keepAlive) {
    {
        std::lock_guard<std::mutex> lk(g_node_mu);
        g_node_proxy_filesdir = filesDir;
        g_node_proxy_script = scriptPath;
        g_node_public_port = publicPort;
        g_node_port = publicPort + 10;
    }
    g_node_keep_alive.store(keepAlive);

    bool expected = false;
    if (!g_node_proxy_running.compare_exchange_strong(expected, true)) {
        if (keepAlive && !g_node_running.load()) {
            std::thread([]() {
                std::lock_guard<std::mutex> slk(g_node_spawn_mu);
                EnsureNodeBackendReadyLocked();
            }).detach();
        }
        return "OK already_running";
    }

    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) {
        g_node_proxy_running.store(false);
        return "ERR: proxy socket failed";
    }
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(publicPort));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(srv, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0 ||
        listen(srv, 16) != 0) {
        int e = errno;
        close(srv);
        g_node_proxy_running.store(false);
        return "ERR: proxy bind/listen failed errno=" + std::to_string(e);
    }

    // Idle reaper thread: automatically releases ~120MB libnode.so RAM after 5min idle when lazy mode is active
    std::thread([]() {
        while (g_node_proxy_running.load()) {
            sleep(30);
            if (!g_node_keep_alive.load() && g_node_running.load()) {
                int64_t idleMs = NowMonoMs() - g_node_last_activity_ms.load();
                if (idleMs > kNodeIdleTimeoutMs) {
                    std::lock_guard<std::mutex> slk(g_node_spawn_mu);
                    if (!g_node_keep_alive.load() && g_node_running.load() &&
                        (NowMonoMs() - g_node_last_activity_ms.load()) > kNodeIdleTimeoutMs) {
                        const char* note = "[NodeProxy] Idle >5m in lazy mode, reclaiming libnode.so RAM...\n";
                        AppendNodeLog(note, strlen(note));
                        StopNodeInternal(false);
                    }
                }
            }
        }
    }).detach();

    // Proxy accept loop
    std::thread([srv, publicPort]() {
        int backendPort = publicPort + 10;
        while (g_node_proxy_running.load()) {
            int cfd = accept(srv, nullptr, nullptr);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }
            std::thread([cfd, publicPort, backendPort]() {
                struct timeval tv{10, 0};
                setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                std::string req;
                char buf[4096];
                size_t headerEnd = std::string::npos;
                size_t contentLen = 0;
                bool isChunked = false;
                while (req.size() < 4 * 1024 * 1024) {
                    ssize_t n = recv(cfd, buf, sizeof(buf), 0);
                    if (n <= 0) break;
                    req.append(buf, static_cast<size_t>(n));
                    if (headerEnd == std::string::npos) {
                        headerEnd = req.find("\r\n\r\n");
                        if (headerEnd != std::string::npos) {
                            std::string hdr = req.substr(0, headerEnd);
                            std::string hdrLow = hdr;
                            for (char& c : hdrLow) {
                                if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
                            }
                            size_t clPos = hdrLow.find("content-length:");
                            if (clPos != std::string::npos) {
                                contentLen = static_cast<size_t>(strtoul(hdrLow.c_str() + clPos + 15, nullptr, 10));
                            }
                            if (hdrLow.find("transfer-encoding:") != std::string::npos &&
                                hdrLow.find("chunked") != std::string::npos) {
                                isChunked = true;
                            }
                        }
                    }
                    if (headerEnd != std::string::npos) {
                        if (isChunked) {
                            if (req.find("\r\n0\r\n\r\n", headerEnd) != std::string::npos ||
                                req.find("0\r\n\r\n", headerEnd + 4) == headerEnd + 4) {
                                break;
                            }
                        } else if (req.size() >= headerEnd + 4 + contentLen) {
                            break;
                        }
                    }
                }
                if (headerEnd == std::string::npos) {
                    close(cfd);
                    return;
                }
                std::string rawHdr = req.substr(0, headerEnd);
                size_t firstEol = rawHdr.find("\r\n");
                std::string reqLine = (firstEol == std::string::npos) ? rawHdr : rawHdr.substr(0, firstEol);
                size_t sp1 = reqLine.find(' ');
                size_t sp2 = (sp1 != std::string::npos) ? reqLine.find(' ', sp1 + 1) : std::string::npos;
                std::string method = (sp1 != std::string::npos) ? reqLine.substr(0, sp1) : "";
                std::string target = (sp1 != std::string::npos && sp2 != std::string::npos)
                    ? reqLine.substr(sp1 + 1, sp2 - sp1 - 1) : "/";

                // Decode chunked body if present
                std::string body = req.substr(headerEnd + 4);
                if (isChunked) {
                    std::string decoded;
                    size_t pos = 0;
                    while (pos < body.size()) {
                        size_t crlf = body.find("\r\n", pos);
                        if (crlf == std::string::npos) break;
                        size_t chunkSz = static_cast<size_t>(strtoul(body.substr(pos, crlf - pos).c_str(), nullptr, 16));
                        pos = crlf + 2;
                        if (chunkSz == 0) break;
                        if (pos + chunkSz > body.size()) {
                            decoded.append(body.data() + pos, body.size() - pos);
                            break;
                        }
                        decoded.append(body.data() + pos, chunkSz);
                        pos += chunkSz + 2;
                    }
                    body.swap(decoded);
                }

                // Lightweight health endpoint without waking libnode.so
                if (method == "GET" && (target == "/health" || target.rfind("/health?", 0) == 0)) {
                    std::ostringstream js;
                    js << "{\"ok\":true,\"mode\":\"" << (g_node_keep_alive.load() ? "keepalive" : "lazy")
                       << "\",\"nodeRunning\":" << (g_node_running.load() ? "true" : "false")
                       << ",\"port\":" << publicPort << "}";
                    SendSimpleHttpResponse(cfd, "200 OK", "application/json", js.str());
                    close(cfd);
                    return;
                }

                if (!VerifyHttpAuthToken(rawHdr, target)) {
                    SendSimpleHttpResponse(cfd, "401 Unauthorized", "application/json",
                                           "{\"error\":\"unauthorized\"}");
                    close(cfd);
                    return;
                }

                g_node_last_activity_ms.store(NowMonoMs());

                bool ready = g_node_running.load() && g_node_ready.load() && CheckTcpPortOpen(backendPort, 30);
                if (!ready) {
                    std::lock_guard<std::mutex> slk(g_node_spawn_mu);
                    ready = EnsureNodeBackendReadyLocked();
                }
                if (!ready) {
                    SendSimpleHttpResponse(cfd, "503 Service Unavailable", "application/json",
                                           "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32000,\"message\":\"Failed to start embedded Node.js runtime\"}}");
                    close(cfd);
                    return;
                }

                // Forward request to internal Node server (force Connection: close for clean EOF framing)
                int bfd = socket(AF_INET, SOCK_STREAM, 0);
                if (bfd < 0) {
                    SendSimpleHttpResponse(cfd, "502 Bad Gateway", "text/plain", "backend socket failed");
                    close(cfd);
                    return;
                }
                struct timeval btv{90, 0};
                setsockopt(bfd, SOL_SOCKET, SO_RCVTIMEO, &btv, sizeof(btv));
                setsockopt(bfd, SOL_SOCKET, SO_SNDTIMEO, &btv, sizeof(btv));
                struct sockaddr_in baddr{};
                baddr.sin_family = AF_INET;
                baddr.sin_port = htons(static_cast<uint16_t>(backendPort));
                baddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (connect(bfd, reinterpret_cast<struct sockaddr*>(&baddr), sizeof(baddr)) != 0) {
                    close(bfd);
                    SendSimpleHttpResponse(cfd, "502 Bad Gateway", "text/plain", "backend connect failed");
                    close(cfd);
                    return;
                }

                // Rewrite Connection header to close so backend finishes response cleanly
                std::ostringstream fwd;
                fwd << reqLine << "\r\n"
                    << "Host: 127.0.0.1:" << backendPort << "\r\n"
                    << "Authorization: Bearer " << GetLocalAuthToken() << "\r\n"
                    << "Accept: application/json, text/event-stream\r\n"
                    << "Content-Type: application/json\r\n"
                    << "Content-Length: " << body.size() << "\r\n"
                    << "Connection: close\r\n\r\n"
                    << body;
                std::string fwdStr = fwd.str();
                if (!SendAll(bfd, fwdStr.data(), fwdStr.size())) {
                    close(bfd);
                    close(cfd);
                    return;
                }

                while (true) {
                    ssize_t n = recv(bfd, buf, sizeof(buf), 0);
                    if (n > 0) {
                        if (!SendAll(cfd, buf, static_cast<size_t>(n))) break;
                    } else if (n < 0 && errno == EINTR) {
                        continue;
                    } else {
                        break;
                    }
                }
                g_node_last_activity_ms.store(NowMonoMs());
                close(bfd);
                close(cfd);
            }).detach();
        }
        close(srv);
    }).detach();

    if (keepAlive) {
        std::thread([]() {
            std::lock_guard<std::mutex> slk(g_node_spawn_mu);
            EnsureNodeBackendReadyLocked();
        }).detach();
    }

    return "OK proxy_port=" + std::to_string(publicPort) + " mode=" + (keepAlive ? "keepalive" : "lazy");
}

// ============================================================
// BusyBox Standalone+NOFORK Shell Runner & Main-Process Broker
// ============================================================
struct ShellExecResult {
    int exitCode = -1;
    std::string output;
};

ShellExecResult RunBusyboxShellInternal(const std::string& filesDir,
                                        const std::string& cmd,
                                        const std::string& cwd,
                                        int timeoutMs) {
    ShellExecResult res;
    if (timeoutMs <= 0) timeoutMs = 30000;
    if (timeoutMs > 120000) timeoutMs = 120000;

    std::string workDir = cwd.empty() ? (filesDir + "/workspace") : cwd;
    std::string homeDir = filesDir + "/home";
    std::string tmpDir = filesDir + "/tmp";
    EnsureDir(filesDir + "/workspace");
    EnsureDir(homeDir);
    EnsureDir(tmpDir);

    int outPipe[2];
    if (pipe(outPipe) != 0) {
        res.output = "ERR: pipe failed";
        return res;
    }

    pid_t parentPid = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        close(outPipe[0]);
        close(outPipe[1]);
        res.output = "ERR: fork failed errno=" + std::to_string(errno);
        return res;
    }

    if (pid == 0) {
        setpgid(0, 0);
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parentPid) _exit(127);

        close(outPipe[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, 0);
            if (devnull > 2) close(devnull);
        }
        dup2(outPipe[1], 1);
        dup2(outPipe[1], 2);
        if (outPipe[1] > 2) close(outPipe[1]);

        for (int s = 1; s < 32; ++s) signal(s, SIG_DFL);
        CloseAllFdsExcept({});

        struct sigaction sa{};
        sa.sa_sigaction = SigsysProbeHandler;
        sa.sa_flags = SA_SIGINFO | SA_RESTART;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGSYS, &sa, nullptr);

        setenv("HOME", homeDir.c_str(), 1);
        setenv("TMPDIR", tmpDir.c_str(), 1);
        setenv("PATH", "/bin:/usr/bin:/system/bin", 1);
        setenv("TERM", "dumb", 1);
        if (chdir(workDir.c_str()) != 0) {
            chdir((filesDir + "/workspace").c_str());
        }

        void* handle = dlopen("libbusybox.so", RTLD_NOW);
        if (!handle) {
            handle = dlopen("/data/storage/el1/bundle/libs/arm64/libbusybox.so", RTLD_NOW);
        }
        if (!handle) {
            const char* e = dlerror();
            std::string msg = std::string("[BusyBox] dlopen failed: ") + (e ? e : "unknown") + "\n";
            ssize_t u = write(2, msg.data(), msg.size());
            (void)u;
            _exit(127);
        }

        using BbMainFn = int (*)(int, char**);
        auto bbMain = reinterpret_cast<BbMainFn>(dlsym(handle, "busybox_so_main"));
        if (!bbMain) {
            bbMain = reinterpret_cast<BbMainFn>(dlsym(handle, "main"));
        }
        if (!bbMain) {
            const char* msg = "[BusyBox] dlsym(busybox_so_main) failed\n";
            ssize_t u = write(2, msg, strlen(msg));
            (void)u;
            _exit(127);
        }

        std::string a0 = "sh";
        std::string a1 = "-c";
        std::string a2 = cmd;
        char* argv[] = { a0.data(), a1.data(), a2.data(), nullptr };
        int rc = bbMain(3, argv);
        fflush(stdout);
        fflush(stderr);
        _exit(rc);
    }

    close(outPipe[1]);
    char buf[4096];
    int elapsed = 0;
    bool childDone = false;
    bool pipeEof = false;
    int status = 0;
    while (elapsed < timeoutMs) {
        struct pollfd pfd{outPipe[0], POLLIN, 0};
        int pr = poll(&pfd, 1, 100);
        if (pr > 0) {
            ssize_t n = read(outPipe[0], buf, sizeof(buf));
            if (n > 0) {
                if (res.output.size() < 256 * 1024) {
                    res.output.append(buf, static_cast<size_t>(n));
                }
            } else {
                pipeEof = true;
                break;
            }
        } else if (pr == 0) {
            elapsed += 100;
            if (waitpid(pid, &status, WNOHANG) == pid) {
                childDone = true;
                while (true) {
                    ssize_t n = read(outPipe[0], buf, sizeof(buf));
                    if (n <= 0) break;
                    if (res.output.size() < 256 * 1024) {
                        res.output.append(buf, static_cast<size_t>(n));
                    }
                }
                break;
            }
        } else if (errno != EINTR) {
            break;
        }
    }
    close(outPipe[0]);
    if (!childDone) {
        if (pipeEof) {
            for (int i = 0; i < 100; ++i) {
                if (waitpid(pid, &status, WNOHANG) == pid) {
                    childDone = true;
                    break;
                }
                usleep(10000);
            }
        }
        if (!childDone) {
            if (waitpid(pid, &status, WNOHANG) == pid) {
                childDone = true;
            } else {
                kill(-pid, SIGKILL);
                kill(pid, SIGKILL);
                waitpid(pid, &status, 0);
                res.output += "\n[TIMEOUT]";
                res.exitCode = 124;
                return res;
            }
        }
    }
    if (WIFEXITED(status)) {
        res.exitCode = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        res.exitCode = 128 + WTERMSIG(status);
        res.output += "\n[signal=" + std::to_string(WTERMSIG(status)) + "]";
    }
    return res;
}

std::atomic<bool> g_shell_broker_running{false};
std::string g_shell_broker_filesdir;

// Strict lightweight JSON top-level object parser (handles \uXXXX UTF-8 escapes & nested strings safely)
void AppendUtf8Codepoint(std::string& out, uint32_t cp) {
    if (cp <= 0x7F) {
        out += static_cast<char>(cp);
    } else if (cp <= 0x7FF) {
        out += static_cast<char>(0xC0 | ((cp >> 6) & 0x1F));
        out += static_cast<char>(0x80 | (cp & 0x3F));
    } else if (cp <= 0xFFFF) {
        out += static_cast<char>(0xE0 | ((cp >> 12) & 0x0F));
        out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
        out += static_cast<char>(0x80 | (cp & 0x3F));
    } else if (cp <= 0x10FFFF) {
        out += static_cast<char>(0xF0 | ((cp >> 18) & 0x07));
        out += static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
        out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
        out += static_cast<char>(0x80 | (cp & 0x3F));
    }
}

bool ParseHex4(const std::string& s, size_t pos, uint32_t& out) {
    if (pos + 4 > s.size()) return false;
    uint32_t v = 0;
    for (size_t i = 0; i < 4; ++i) {
        char c = s[pos + i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
        else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(c - 'A' + 10);
        else return false;
    }
    out = v;
    return true;
}

void SkipWs(const std::string& s, size_t& i) {
    while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
}

bool ParseJsonString(const std::string& s, size_t& i, std::string& out) {
    if (i >= s.size() || s[i] != '"') return false;
    i++;
    out.clear();
    while (i < s.size()) {
        char c = s[i++];
        if (c == '"') return true;
        if (c == '\\') {
            if (i >= s.size()) return false;
            char esc = s[i++];
            switch (esc) {
                case '"': out += '"'; break;
                case '\\': out += '\\'; break;
                case '/': out += '/'; break;
                case 'b': out += '\b'; break;
                case 'f': out += '\f'; break;
                case 'n': out += '\n'; break;
                case 'r': out += '\r'; break;
                case 't': out += '\t'; break;
                case 'u': {
                    uint32_t cp = 0;
                    if (!ParseHex4(s, i, cp)) return false;
                    i += 4;
                    if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= s.size() &&
                        s[i] == '\\' && s[i + 1] == 'u') {
                        uint32_t low = 0;
                        if (ParseHex4(s, i + 2, low) && low >= 0xDC00 && low <= 0xDFFF) {
                            i += 6;
                            cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                        }
                    }
                    AppendUtf8Codepoint(out, cp);
                    break;
                }
                default: out += esc; break;
            }
        } else {
            out += c;
        }
    }
    return false;
}

void SkipJsonValue(const std::string& s, size_t& i) {
    SkipWs(s, i);
    if (i >= s.size()) return;
    if (s[i] == '"') {
        std::string dummy;
        ParseJsonString(s, i, dummy);
        return;
    }
    if (s[i] == '{' || s[i] == '[') {
        int depth = 0;
        while (i < s.size()) {
            if (s[i] == '"') {
                std::string dummy;
                ParseJsonString(s, i, dummy);
                continue;
            }
            if (s[i] == '{' || s[i] == '[') depth++;
            else if (s[i] == '}' || s[i] == ']') {
                depth--;
                i++;
                if (depth <= 0) return;
                continue;
            }
            i++;
        }
        return;
    }
    while (i < s.size() && s[i] != ',' && s[i] != '}' && s[i] != ']') i++;
}

struct ShellRequestParams {
    std::string cmd;
    std::string cwd;
    int timeoutMs = 30000;
};

ShellRequestParams ParseShellRequestJson(const std::string& body) {
    ShellRequestParams p;
    size_t i = 0;
    SkipWs(body, i);
    if (i >= body.size() || body[i] != '{') return p;
    i++;
    while (i < body.size()) {
        SkipWs(body, i);
        if (i >= body.size() || body[i] == '}') break;
        std::string key;
        if (!ParseJsonString(body, i, key)) break;
        SkipWs(body, i);
        if (i >= body.size() || body[i] != ':') break;
        i++;
        SkipWs(body, i);
        if (i >= body.size()) break;
        if (key == "cmd" && body[i] == '"') {
            ParseJsonString(body, i, p.cmd);
        } else if (key == "cwd" && body[i] == '"') {
            ParseJsonString(body, i, p.cwd);
        } else if (key == "timeoutMs" && (body[i] == '-' || (body[i] >= '0' && body[i] <= '9'))) {
            char* endPtr = nullptr;
            long v = strtol(body.c_str() + i, &endPtr, 10);
            if (endPtr && endPtr > body.c_str() + i) {
                i = static_cast<size_t>(endPtr - body.c_str());
                if (v >= 1000 && v <= 120000) p.timeoutMs = static_cast<int>(v);
            } else {
                SkipJsonValue(body, i);
            }
        } else {
            SkipJsonValue(body, i);
        }
        SkipWs(body, i);
        if (i < body.size() && body[i] == ',') i++;
    }
    return p;
}

std::string StartShellBrokerInternal(const std::string& filesDir, int port) {
    g_shell_broker_filesdir = filesDir;
    bool expected = false;
    if (!g_shell_broker_running.compare_exchange_strong(expected, true)) {
        return "OK already_running";
    }

    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) {
        g_shell_broker_running.store(false);
        return "ERR: socket failed";
    }
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(srv, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0 ||
        listen(srv, 16) != 0) {
        int e = errno;
        close(srv);
        g_shell_broker_running.store(false);
        return "ERR: bind/listen failed errno=" + std::to_string(e);
    }

    std::thread([srv]() {
        while (g_shell_broker_running.load()) {
            int cfd = accept(srv, nullptr, nullptr);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }
            std::thread([cfd]() {
                struct timeval tv{5, 0};
                setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                std::string req;
                char buf[4096];
                size_t headerEnd = std::string::npos;
                size_t contentLen = 0;
                while (req.size() < 256 * 1024) {
                    ssize_t n = recv(cfd, buf, sizeof(buf), 0);
                    if (n <= 0) break;
                    req.append(buf, static_cast<size_t>(n));
                    if (headerEnd == std::string::npos) {
                        headerEnd = req.find("\r\n\r\n");
                        if (headerEnd != std::string::npos) {
                            std::string hdr = req.substr(0, headerEnd);
                            size_t clPos = hdr.find("Content-Length:");
                            if (clPos == std::string::npos) clPos = hdr.find("content-length:");
                            if (clPos != std::string::npos) {
                                contentLen = static_cast<size_t>(strtoul(hdr.c_str() + clPos + 15, nullptr, 10));
                            }
                        }
                    }
                    if (headerEnd != std::string::npos && req.size() >= headerEnd + 4 + contentLen) {
                        break;
                    }
                }
                if (headerEnd == std::string::npos) {
                    close(cfd);
                    return;
                }
                std::string rawHdr = req.substr(0, headerEnd);
                size_t firstEol = rawHdr.find("\r\n");
                std::string reqLine = (firstEol == std::string::npos) ? rawHdr : rawHdr.substr(0, firstEol);
                size_t sp1 = reqLine.find(' ');
                size_t sp2 = (sp1 != std::string::npos) ? reqLine.find(' ', sp1 + 1) : std::string::npos;
                std::string target = (sp1 != std::string::npos && sp2 != std::string::npos)
                    ? reqLine.substr(sp1 + 1, sp2 - sp1 - 1) : "/";

                if (!VerifyHttpAuthToken(rawHdr, target)) {
                    SendSimpleHttpResponse(cfd, "401 Unauthorized", "application/json",
                                           "{\"exitCode\":1,\"output\":\"ERR: unauthorized\"}");
                    close(cfd);
                    return;
                }

                std::string body = req.substr(headerEnd + 4);
                ShellRequestParams params = ParseShellRequestJson(body);
                ShellExecResult r;
                if (params.cmd.empty()) {
                    r.exitCode = 1;
                    r.output = "ERR: missing cmd";
                } else {
                    r = RunBusyboxShellInternal(g_shell_broker_filesdir, params.cmd, params.cwd, params.timeoutMs);
                }
                std::ostringstream js;
                js << "{\"exitCode\":" << r.exitCode
                   << ",\"output\":\"" << JsonEscape(r.output) << "\"}";
                SendSimpleHttpResponse(cfd, "200 OK", "application/json", js.str());
                close(cfd);
            }).detach();
        }
        close(srv);
    }).detach();

    return "OK port=" + std::to_string(port);
}

std::string RunAgyOnceInternal(const std::string& filesDir, const std::vector<std::string>& extraArgs) {
    std::string rtDir = filesDir + "/agy_rt";
    std::string ldSo = rtDir + "/glibc/ld-linux-aarch64.so.1";
    std::string glibcDir = rtDir + "/glibc";
    std::string agyBin = ResolveAgyBinaryPath(rtDir);

    if (access(ldSo.c_str(), R_OK) != 0) return "ERR: missing " + ldSo;
    if (access(agyBin.c_str(), R_OK) != 0) return "ERR: missing " + agyBin;

    std::vector<std::string> envp = BuildAgyEnv(filesDir);
    std::vector<std::string> argv = { ldSo, "--library-path", glibcDir, agyBin };
    for (const auto& a : extraArgs) argv.push_back(a);

    int outPipe[2];
    if (pipe(outPipe) != 0) return "ERR: pipe failed";

    pid_t parentPid = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        close(outPipe[0]); close(outPipe[1]);
        return "ERR: fork failed";
    }
    if (pid == 0) {
        setpgid(0, 0);
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parentPid) _exit(127);

        close(outPipe[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) { dup2(devnull, 0); if (devnull > 2) close(devnull); }
        dup2(outPipe[1], 1);
        dup2(outPipe[1], 2);
        if (outPipe[1] > 2) close(outPipe[1]);

        for (int s = 1; s < 32; ++s) signal(s, SIG_DFL);
        CloseAllFdsExcept({});
        UnmapLowAnonRegions();
        chdir((filesDir + "/workspace").c_str());

        std::string err = ExecViaPatchedLdSo(ldSo, argv, envp);
        std::string msg = "[AgyOnce] ExecViaPatchedLdSo failed: " + err + "\n";
        ssize_t u = write(2, msg.data(), msg.size());
        (void)u;
        _exit(126);
    }

    close(outPipe[1]);
    std::string output;
    char buf[4096];
    int elapsed_ms = 0;
    while (elapsed_ms < 15000) {
        struct pollfd pfd{outPipe[0], POLLIN, 0};
        int pr = poll(&pfd, 1, 200);
        if (pr > 0) {
            ssize_t n = read(outPipe[0], buf, sizeof(buf));
            if (n > 0) {
                output.append(buf, static_cast<size_t>(n));
            } else {
                break;
            }
        } else if (pr == 0) {
            elapsed_ms += 200;
            int st = 0;
            if (waitpid(pid, &st, WNOHANG) == pid) {
                while (true) {
                    ssize_t n = read(outPipe[0], buf, sizeof(buf));
                    if (n <= 0) break;
                    output.append(buf, static_cast<size_t>(n));
                }
                close(outPipe[0]);
                std::ostringstream oss;
                oss << output << "\n[exit=" << (WIFEXITED(st) ? WEXITSTATUS(st) : -1)
                    << " sig=" << (WIFSIGNALED(st) ? WTERMSIG(st) : 0) << "]";
                return oss.str();
            }
        } else if (errno != EINTR) {
            break;
        }
    }
    close(outPipe[0]);
    int status = 0;
    if (waitpid(pid, &status, WNOHANG) == 0) {
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
        waitpid(pid, &status, 0);
        output += "\n[TIMEOUT 15s -> SIGKILL]";
    } else {
        std::ostringstream oss;
        oss << "\n[exit=" << (WIFEXITED(status) ? WEXITSTATUS(status) : -1)
            << " sig=" << (WIFSIGNALED(status) ? WTERMSIG(status) : 0) << "]";
        output += oss.str();
    }
    return output;
}

// ============================================================
// Hardware/OS Probe (retained)
// ============================================================
struct ExecResult { bool ok = false; std::string detail; };

ExecResult RunAnonCodeTest(bool rwx_direct) {
    ExecResult res;
    int init_prot = rwx_direct ? (PROT_READ | PROT_WRITE | PROT_EXEC) : (PROT_READ | PROT_WRITE);
    void* mem = mmap(nullptr, 4096, init_prot, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) {
        res.detail = "FAIL (mmap errno=" + std::to_string(errno) + ")";
        return res;
    }
    auto* code = reinterpret_cast<uint32_t*>(mem);
    code[0] = 0x52800540u;
    code[1] = 0xd65f03c0u;
    if (!rwx_direct && mprotect(mem, 4096, PROT_READ | PROT_EXEC) != 0) {
        int e = errno;
        munmap(mem, 4096);
        res.detail = "FAIL (mprotect errno=" + std::to_string(e) + ")";
        return res;
    }
    __builtin___clear_cache(reinterpret_cast<char*>(mem), reinterpret_cast<char*>(mem) + 16);
    struct sigaction sa{}, old_segv{}, old_trap{}, old_bus{}, old_ill{};
    sa.sa_handler = FaultHandler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, &old_segv);
    sigaction(SIGTRAP, &sa, &old_trap);
    sigaction(SIGBUS, &sa, &old_bus);
    sigaction(SIGILL, &sa, &old_ill);
    g_caught_sig = 0;
    int ret = -1;
    if (sigsetjmp(g_jmp_buf, 1) == 0) {
        ret = reinterpret_cast<int(*)()>(mem)();
    }
    sigaction(SIGSEGV, &old_segv, nullptr);
    sigaction(SIGTRAP, &old_trap, nullptr);
    sigaction(SIGBUS, &old_bus, nullptr);
    sigaction(SIGILL, &old_ill, nullptr);
    munmap(mem, 4096);
    res.ok = (g_caught_sig == 0 && ret == 42);
    res.detail = res.ok ? "PASS (42)" : ("FAIL (sig=" + std::to_string(g_caught_sig) + " ret=" + std::to_string(ret) + ")");
    return res;
}

std::string RunQuickProbe(const std::string& filesDir) {
    std::ostringstream oss;
    struct utsname u{};
    uname(&u);
    oss << "Kernel: " << u.sysname << " " << u.release << " " << u.machine << "\n";
    oss << "prctl(0x6a6974,0)=" << prctl(0x6a6974, 0, 0, 0, 0) << "\n";
    oss << "anon RW->RX: " << RunAnonCodeTest(false).detail << "\n";
    oss << "agy.va39 exists: " << (access((filesDir + "/agy_rt/agy.va39").c_str(), R_OK) == 0 ? "YES" : "NO") << "\n";
    oss << "ld.so exists: " << (access((filesDir + "/agy_rt/glibc/ld-linux-aarch64.so.1").c_str(), R_OK) == 0 ? "YES" : "NO") << "\n";
    return oss.str();
}

// ============================================================
// NAPI Bindings (Sync + Non-blocking Async)
// ============================================================
std::string GetStringArg(napi_env env, napi_value val) {
    size_t len = 0;
    napi_get_value_string_utf8(env, val, nullptr, 0, &len);
    std::string out(len, '\0');
    if (len > 0) napi_get_value_string_utf8(env, val, &out[0], len + 1, &len);
    return out;
}

enum class AsyncOp {
    PROBE,
    AGY_ONCE,
    START_HUB,
    STOP_HUB,
    START_NODE,
    STOP_NODE
};

struct AsyncStrWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    AsyncOp op = AsyncOp::PROBE;
    std::string filesDir;
    std::string scriptPath;
    int port = 4400;
    std::vector<std::string> args;
    std::string result;
};

void ExecAsyncStr(napi_env /*env*/, void* data) {
    auto* ctx = reinterpret_cast<AsyncStrWork*>(data);
    switch (ctx->op) {
        case AsyncOp::PROBE:
            ctx->result = RunQuickProbe(ctx->filesDir);
            break;
        case AsyncOp::AGY_ONCE:
            ctx->result = RunAgyOnceInternal(ctx->filesDir, ctx->args);
            break;
        case AsyncOp::START_HUB:
            ctx->result = RunOnSupervisorThread([ctx]() {
                return StartHubInternal(ctx->filesDir, ctx->port, ctx->args);
            });
            break;
        case AsyncOp::STOP_HUB:
            StopHubInternal(false);
            ctx->result = "OK";
            break;
        case AsyncOp::START_NODE: {
            std::lock_guard<std::mutex> slk(g_node_spawn_mu);
            ctx->result = RunOnSupervisorThread([ctx]() {
                return StartNodeInternal(ctx->filesDir, ctx->port, ctx->scriptPath);
            });
            break;
        }
        case AsyncOp::STOP_NODE: {
            std::lock_guard<std::mutex> slk(g_node_spawn_mu);
            StopNodeInternal(false);
            ctx->result = "OK";
            break;
        }
    }
}

void DoneAsyncStr(napi_env env, napi_status /*status*/, void* data) {
    auto* ctx = reinterpret_cast<AsyncStrWork*>(data);
    napi_value jsStr = nullptr;
    napi_create_string_utf8(env, ctx->result.c_str(), ctx->result.size(), &jsStr);
    napi_resolve_deferred(env, ctx->deferred, jsStr);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

napi_value QueueAsyncWork(napi_env env, AsyncStrWork* ctx, const char* name) {
    napi_value promise = nullptr;
    napi_create_promise(env, &ctx->deferred, &promise);
    napi_value wn = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &wn);
    napi_create_async_work(env, nullptr, wn, ExecAsyncStr, DoneAsyncStr, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

napi_value RunProbeNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto* ctx = new AsyncStrWork();
    ctx->op = AsyncOp::PROBE;
    ctx->filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    return QueueAsyncWork(env, ctx, "AgyProbeWork");
}

napi_value RunAgyOnceNapi(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto* ctx = new AsyncStrWork();
    ctx->op = AsyncOp::AGY_ONCE;
    ctx->filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    if (argc >= 2) {
        uint32_t arrLen = 0;
        napi_get_array_length(env, args[1], &arrLen);
        for (uint32_t i = 0; i < arrLen; ++i) {
            napi_value elem = nullptr;
            napi_get_element(env, args[1], i, &elem);
            ctx->args.push_back(GetStringArg(env, elem));
        }
    }
    return QueueAsyncWork(env, ctx, "AgyOnceWork");
}

void ParseStartHubArgs(napi_env env, napi_callback_info info,
                       std::string& filesDir, int32_t& port, std::vector<std::string>& extraDirs) {
    size_t argc = 3;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    port = 4400;
    if (argc >= 2) napi_get_value_int32(env, args[1], &port);
    if (argc >= 3) {
        bool isArr = false;
        napi_is_array(env, args[2], &isArr);
        if (isArr) {
            uint32_t len = 0;
            napi_get_array_length(env, args[2], &len);
            for (uint32_t i = 0; i < len; ++i) {
                napi_value elem = nullptr;
                napi_get_element(env, args[2], i, &elem);
                std::string d = GetStringArg(env, elem);
                if (!d.empty()) extraDirs.push_back(d);
            }
        }
    }
}

napi_value StartAgyHubNapi(napi_env env, napi_callback_info info) {
    std::string filesDir;
    int32_t port = 4400;
    std::vector<std::string> extraDirs;
    ParseStartHubArgs(env, info, filesDir, port, extraDirs);
    std::string res = RunOnSupervisorThread([filesDir, port, extraDirs]() {
        return StartHubInternal(filesDir, port, extraDirs);
    });
    napi_value out = nullptr;
    napi_create_string_utf8(env, res.c_str(), res.size(), &out);
    return out;
}

napi_value StartAgyHubAsyncNapi(napi_env env, napi_callback_info info) {
    auto* ctx = new AsyncStrWork();
    ctx->op = AsyncOp::START_HUB;
    int32_t port = 4400;
    ParseStartHubArgs(env, info, ctx->filesDir, port, ctx->args);
    ctx->port = port;
    return QueueAsyncWork(env, ctx, "StartAgyHubWork");
}

napi_value StopAgyHubNapi(napi_env env, napi_callback_info /*info*/) {
    StopHubInternal(false);
    napi_value out = nullptr;
    napi_create_string_utf8(env, "OK", 2, &out);
    return out;
}

napi_value StopAgyHubAsyncNapi(napi_env env, napi_callback_info /*info*/) {
    auto* ctx = new AsyncStrWork();
    ctx->op = AsyncOp::STOP_HUB;
    return QueueAsyncWork(env, ctx, "StopAgyHubWork");
}

napi_value GetAgyHubStatusNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool includeLog = true;
    if (argc >= 1) {
        napi_valuetype vt = napi_undefined;
        napi_typeof(env, args[0], &vt);
        if (vt == napi_boolean) {
            napi_get_value_bool(env, args[0], &includeLog);
        }
    }

    pid_t pid = -1;
    int port = 4400;
    std::string hubUrl;
    std::string logCopy;
    {
        std::lock_guard<std::mutex> lk(g_hub_mu);
        pid = g_hub_pid;
        port = g_hub_port;
        hubUrl = g_hub_url_cached;
        if (includeLog) {
            logCopy = g_hub_log;
        }
    }
    bool running = g_hub_running.load();
    bool ready = g_hub_ready.load();
    if (running && !ready && !hubUrl.empty()) {
        // Fast loopback check only until first ready (avoids repeated socket connect while idle)
        if (CheckTcpPortOpen(port, 15)) {
            g_hub_ready.store(true);
            ready = true;
        }
    } else if (!running) {
        ready = false;
    }

    std::ostringstream oss;
    oss << "{\"running\":" << (running ? "true" : "false")
        << ",\"pid\":" << pid
        << ",\"port\":" << port
        << ",\"ready\":" << (ready ? "true" : "false")
        << ",\"hubUrl\":\"" << JsonEscape(hubUrl) << "\""
        << ",\"exitCode\":" << g_hub_exit_code.load()
        << ",\"exitSig\":" << g_hub_exit_sig.load()
        << ",\"logVersion\":" << g_hub_log_version.load()
        << ",\"log\":\"" << (includeLog ? JsonEscape(logCopy) : "") << "\"}";
    std::string json = oss.str();
    napi_value out = nullptr;
    napi_create_string_utf8(env, json.c_str(), json.size(), &out);
    return out;
}

napi_value StartNodeRuntimeNapi(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    int32_t port = g_node_proxy_running.load() ? (g_node_public_port + 10) : 4401;
    if (argc >= 2) {
        int32_t p = 0;
        napi_get_value_int32(env, args[1], &p);
        if (p > 0) port = g_node_proxy_running.load() && p == g_node_public_port ? (p + 10) : p;
    }
    std::string scriptPath = (argc >= 3) ? GetStringArg(env, args[2]) : (filesDir + "/node_rt/node_mcp_server.mjs");
    std::string res = RunOnSupervisorThread([filesDir, port, scriptPath]() {
        return StartNodeInternal(filesDir, port, scriptPath);
    });
    napi_value out = nullptr;
    napi_create_string_utf8(env, res.c_str(), res.size(), &out);
    return out;
}

napi_value StartNodeRuntimeAsyncNapi(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto* ctx = new AsyncStrWork();
    ctx->op = AsyncOp::START_NODE;
    ctx->filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    int32_t port = g_node_proxy_running.load() ? (g_node_public_port + 10) : 4401;
    if (argc >= 2) {
        int32_t p = 0;
        napi_get_value_int32(env, args[1], &p);
        if (p > 0) port = (g_node_proxy_running.load() && p == g_node_public_port) ? (p + 10) : p;
    }
    ctx->port = port;
    ctx->scriptPath = (argc >= 3) ? GetStringArg(env, args[2]) : (ctx->filesDir + "/node_rt/node_mcp_server.mjs");
    return QueueAsyncWork(env, ctx, "StartNodeWork");
}

napi_value StopNodeRuntimeNapi(napi_env env, napi_callback_info /*info*/) {
    StopNodeInternal(false);
    napi_value out = nullptr;
    napi_create_string_utf8(env, "OK", 2, &out);
    return out;
}

napi_value StopNodeRuntimeAsyncNapi(napi_env env, napi_callback_info /*info*/) {
    auto* ctx = new AsyncStrWork();
    ctx->op = AsyncOp::STOP_NODE;
    return QueueAsyncWork(env, ctx, "StopNodeWork");
}

napi_value StartNodeProxyNapi(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    int32_t port = 4401;
    if (argc >= 2) napi_get_value_int32(env, args[1], &port);
    std::string scriptPath = (argc >= 3) ? GetStringArg(env, args[2]) : (filesDir + "/node_rt/node_mcp_server.mjs");
    bool keepAlive = false;
    if (argc >= 4) {
        napi_valuetype vt = napi_undefined;
        napi_typeof(env, args[3], &vt);
        if (vt == napi_boolean) napi_get_value_bool(env, args[3], &keepAlive);
    }
    std::string res = StartNodeProxyInternal(filesDir, port, scriptPath, keepAlive);
    napi_value out = nullptr;
    napi_create_string_utf8(env, res.c_str(), res.size(), &out);
    return out;
}

napi_value SetNodeKeepAliveNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool keepAlive = false;
    if (argc >= 1) napi_get_value_bool(env, args[0], &keepAlive);
    g_node_keep_alive.store(keepAlive);
    if (keepAlive && g_node_proxy_running.load() && !g_node_running.load()) {
        std::thread([]() {
            std::lock_guard<std::mutex> slk(g_node_spawn_mu);
            EnsureNodeBackendReadyLocked();
        }).detach();
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, keepAlive ? "keepalive" : "lazy", keepAlive ? 9 : 4, &out);
    return out;
}

napi_value GetNodeRuntimeStatusNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool includeLog = true;
    if (argc >= 1) {
        napi_valuetype vt = napi_undefined;
        napi_typeof(env, args[0], &vt);
        if (vt == napi_boolean) {
            napi_get_value_bool(env, args[0], &includeLog);
        }
    }

    pid_t pid = -1;
    int port = 4401;
    std::string logCopy;
    {
        std::lock_guard<std::mutex> lk(g_node_mu);
        pid = g_node_pid;
        port = g_node_proxy_running.load() ? g_node_public_port : g_node_port;
        if (includeLog) {
            logCopy = g_node_log;
        }
    }
    bool running = g_node_running.load();
    bool ready = g_node_ready.load();
    bool proxyRunning = g_node_proxy_running.load();
    if (running && !ready) {
        int checkPort = proxyRunning ? (g_node_public_port + 10) : port;
        if (CheckTcpPortOpen(checkPort, 15)) {
            g_node_ready.store(true);
            ready = true;
        }
    } else if (!running) {
        ready = false;
    }

    std::ostringstream oss;
    oss << "{\"running\":" << (running ? "true" : "false")
        << ",\"pid\":" << pid
        << ",\"port\":" << port
        << ",\"ready\":" << (ready ? "true" : "false")
        << ",\"proxyRunning\":" << (proxyRunning ? "true" : "false")
        << ",\"keepAlive\":" << (g_node_keep_alive.load() ? "true" : "false")
        << ",\"exitCode\":" << g_node_exit_code.load()
        << ",\"exitSig\":" << g_node_exit_sig.load()
        << ",\"logVersion\":" << g_node_log_version.load()
        << ",\"log\":\"" << (includeLog ? JsonEscape(logCopy) : "") << "\"}";
    std::string json = oss.str();
    napi_value out = nullptr;
    napi_create_string_utf8(env, json.c_str(), json.size(), &out);
    return out;
}

napi_value StartShellBrokerNapi(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string filesDir = (argc >= 1) ? GetStringArg(env, args[0]) : "/data/storage/el2/base/haps/entry/files";
    int32_t port = 4402;
    if (argc >= 2) napi_get_value_int32(env, args[1], &port);
    std::string res = StartShellBrokerInternal(filesDir, port);
    napi_value out = nullptr;
    napi_create_string_utf8(env, res.c_str(), res.size(), &out);
    return out;
}

napi_value GetLocalAuthTokenNapi(napi_env env, napi_callback_info /*info*/) {
    const std::string& tok = GetLocalAuthToken();
    napi_value out = nullptr;
    napi_create_string_utf8(env, tok.c_str(), tok.size(), &out);
    return out;
}

napi_value StopAllRuntimesNapi(napi_env env, napi_callback_info /*info*/) {
    // Fast signal to both process groups so EntryAbility.onDestroy never hangs
    StopHubInternal(true);
    StopNodeInternal(true);
    napi_value out = nullptr;
    napi_create_string_utf8(env, "OK", 2, &out);
    return out;
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"runProbe", nullptr, RunProbeNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"runAgyOnce", nullptr, RunAgyOnceNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startAgyHub", nullptr, StartAgyHubNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startAgyHubAsync", nullptr, StartAgyHubAsyncNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopAgyHub", nullptr, StopAgyHubNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopAgyHubAsync", nullptr, StopAgyHubAsyncNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getAgyHubStatus", nullptr, GetAgyHubStatusNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startNodeRuntime", nullptr, StartNodeRuntimeNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startNodeRuntimeAsync", nullptr, StartNodeRuntimeAsyncNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopNodeRuntime", nullptr, StopNodeRuntimeNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopNodeRuntimeAsync", nullptr, StopNodeRuntimeAsyncNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getNodeRuntimeStatus", nullptr, GetNodeRuntimeStatusNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startNodeProxy", nullptr, StartNodeProxyNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setNodeKeepAlive", nullptr, SetNodeKeepAliveNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startShellBroker", nullptr, StartShellBrokerNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getLocalAuthToken", nullptr, GetLocalAuthTokenNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopAllRuntimes", nullptr, StopAllRuntimesNapi, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterEntryModule(void) {
    napi_module_register(&g_module);
}
