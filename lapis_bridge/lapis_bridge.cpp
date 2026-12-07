// Lapis bridge implementation. See lapis_bridge.h and CLAUDE.md ("Lapis IPC contract").
//
// Wire format: UTF-8 JSON, one object per line, '\n' terminated. Every line has the envelope
//   {"v":1,"type":"...","ts":<unix ms>,"appId":<uint>,"pid":<uint>,"data":{...}}
// "achievement.unlocked" lines also carry top-level "apiName" and "unlockedAt" (unix seconds): Lapis's default
// field mappings ($.apiName, $.unlockedAt) read every line that has a top-level "apiName" as an unlock, so no
// other event type may have one.

#include "lapis_bridge.h"

#include "common_helpers/os_detector.h"
#include "json/json.hpp"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

#if defined(__WINDOWS__)
    #ifndef WIN32_LEAN_AND_MEAN
        #define WIN32_LEAN_AND_MEAN
    #endif
    #ifndef NOMINMAX
        #define NOMINMAX
    #endif
    #include <windows.h>
#else
    #include <cerrno>
    #include <fcntl.h>
    #include <poll.h>
    #include <sys/socket.h>
    #include <sys/stat.h>
    #include <sys/un.h>
    #include <unistd.h>
#endif

namespace lapis_bridge {
namespace {

using clock = std::chrono::steady_clock;
using std::chrono::milliseconds;

constexpr int protocol_version = 1;
constexpr size_t queue_capacity = 1024;     // events; the oldest is dropped when full
constexpr size_t batch_max = 256;           // events serialized into one write
constexpr milliseconds backoff_min{100};
constexpr milliseconds backoff_max{5000};
constexpr milliseconds write_timeout{2000};
constexpr milliseconds flush_timeout{500};  // how long stop() lets the writer drain
constexpr milliseconds stop_wait{750};      // how long stop() waits for the writer to exit
constexpr milliseconds poll_slice{50};

// ------------------------------------------------------------------------------------------------
// environment

bool read_env(const char *name, std::string &out)
{
    out.clear();
#if defined(__WINDOWS__)
    std::wstring wname(name, name + std::strlen(name));
    DWORD size = GetEnvironmentVariableW(wname.c_str(), nullptr, 0);
    if (size == 0) return false;
    std::wstring value(size, L'\0');
    DWORD len = GetEnvironmentVariableW(wname.c_str(), &value[0], size);
    if (len == 0 || len >= size) return false;
    value.resize(len);
    int bytes = WideCharToMultiByte(CP_UTF8, 0, value.c_str(), (int)value.size(), nullptr, 0, nullptr, nullptr);
    if (bytes <= 0) return false;
    out.resize((size_t)bytes);
    WideCharToMultiByte(CP_UTF8, 0, value.c_str(), (int)value.size(), &out[0], bytes, nullptr, nullptr);
#else
    const char *value = std::getenv(name);
    if (!value) return false;
    out = value;
#endif
    return !out.empty();
}

std::string trim(const std::string &s)
{
    size_t b = 0, e = s.size();
    while (b < e && std::isspace((unsigned char)s[b])) ++b;
    while (e > b && std::isspace((unsigned char)s[e - 1])) --e;
    return s.substr(b, e - b);
}

bool read_env_trimmed(const char *name, std::string &out)
{
    std::string raw;
    if (!read_env(name, raw)) return false;
    out = trim(raw);
    return !out.empty();
}

int64_t now_unix_ms()
{
    const auto since_epoch = std::chrono::system_clock::now().time_since_epoch();
    return (int64_t)std::chrono::duration_cast<milliseconds>(since_epoch).count();
}

uint32_t current_pid()
{
#if defined(__WINDOWS__)
    return (uint32_t)GetCurrentProcessId();
#else
    return (uint32_t)getpid();
#endif
}

// ------------------------------------------------------------------------------------------------
// events

enum class Kind {
    session_start,
    session_end,
    achievement_unlocked,
    achievement_cleared,
    achievement_progress,
    stat_int,
    stat_float,
    stat_avg_rate,
    stats_reset,
    presence_set,
    presence_removed,
    presence_cleared,
    screenshot_saved,
    bridge_dropped,
};

struct Event {
    Kind kind{};
    int64_t ts_ms{};
    std::string a{}, b{}, c{};
    int64_t i1{}, i2{};
    double f{};
    bool flag{};
};

const char *type_name(Kind kind)
{
    switch (kind) {
    case Kind::session_start:        return "session.start";
    case Kind::session_end:          return "session.end";
    case Kind::achievement_unlocked: return "achievement.unlocked";
    case Kind::achievement_cleared:  return "achievement.cleared";
    case Kind::achievement_progress: return "achievement.progress";
    case Kind::stat_int:
    case Kind::stat_float:
    case Kind::stat_avg_rate:        return "stats.set";
    case Kind::stats_reset:          return "stats.reset";
    case Kind::presence_set:         return "presence.set";
    case Kind::presence_removed:
    case Kind::presence_cleared:     return "presence.cleared";
    case Kind::screenshot_saved:     return "screenshot.saved";
    case Kind::bridge_dropped:       return "bridge.dropped";
    }
    return "unknown";
}

void serialize(const Event &e, uint32_t appid, uint32_t pid, std::string &out)
{
    nlohmann::ordered_json j;
    j["v"] = protocol_version;
    j["type"] = type_name(e.kind);
    j["ts"] = e.ts_ms;
    j["appId"] = appid;
    j["pid"] = pid;

    nlohmann::ordered_json data = nlohmann::ordered_json::object();
    switch (e.kind) {
    case Kind::session_start:
        data["steamId"] = e.a; // SteamID64 as a string
        data["playerName"] = e.b;
        data["language"] = e.c;
        break;
    case Kind::session_end:
        data["dropped"] = e.i1;
        break;
    case Kind::achievement_unlocked: {
        int64_t unlocked_at = e.ts_ms / 1000;
        // top-level fields for Lapis's default field mappings
        j["apiName"] = e.a;
        j["unlockedAt"] = unlocked_at;
        data["apiName"] = e.a;
        data["unlocked"] = true;
        data["unlockedAt"] = unlocked_at;
        break;
    }
    case Kind::achievement_cleared:
        data["apiName"] = e.a;
        data["unlocked"] = false;
        break;
    case Kind::achievement_progress:
        data["apiName"] = e.a;
        data["unlocked"] = false;
        data["current"] = e.i1;
        data["max"] = e.i2;
        break;
    case Kind::stat_int:
        data["name"] = e.a;
        data["statType"] = "int";
        data["value"] = e.i1;
        break;
    case Kind::stat_float:
        data["name"] = e.a;
        data["statType"] = "float";
        data["value"] = e.f;
        break;
    case Kind::stat_avg_rate:
        data["name"] = e.a;
        data["statType"] = "avgrate";
        data["value"] = e.f;
        break;
    case Kind::stats_reset:
        data["achievementsToo"] = e.flag;
        break;
    case Kind::presence_set:
        data["key"] = e.a;
        data["value"] = e.b;
        break;
    case Kind::presence_removed:
        data["key"] = e.a;
        break;
    case Kind::presence_cleared:
        data["all"] = true;
        break;
    case Kind::screenshot_saved:
        data["file"] = e.a;
        data["width"] = e.i1;
        data["height"] = e.i2;
        break;
    case Kind::bridge_dropped:
        data["count"] = e.i1;
        break;
    }
    j["data"] = std::move(data);

    out += j.dump(-1, ' ', false, nlohmann::ordered_json::error_handler_t::replace);
    out += '\n';
}

// ------------------------------------------------------------------------------------------------
// transport

#if defined(__WINDOWS__)

std::wstring to_wide(const std::string &s)
{
    if (s.empty()) return std::wstring();
    int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), &w[0], n);
    return w;
}

// Accepts a bare name or a full \\.\pipe\name path, like Lapis's NamedPipeBridge.NormalizeName.
bool resolve_endpoint(const std::string &endpoint, std::wstring &path)
{
    static const char prefix[] = "\\\\.\\pipe\\";
    std::string name = endpoint;
    const size_t prefix_len = sizeof(prefix) - 1;
    if (name.size() >= prefix_len && _strnicmp(name.c_str(), prefix, prefix_len) == 0) {
        name = name.substr(prefix_len);
    }
    if (name.empty() || name.size() > 200) return false;
    if (name.find_first_of("/\\") != std::string::npos) return false;

    path = L"\\\\.\\pipe\\" + to_wide(name);
    return path.size() > prefix_len;
}

class Connection {
public:
    explicit Connection(std::wstring path) : path_(std::move(path))
    {
        event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    }
    ~Connection()
    {
        close();
        if (event_) CloseHandle(event_);
    }
    Connection(const Connection &) = delete;
    Connection &operator=(const Connection &) = delete;

    bool connected() const { return pipe_ != INVALID_HANDLE_VALUE; }

    bool connect()
    {
        close();
        if (!event_) return false;
        // never WaitNamedPipe: a busy or absent server is retried by the caller's backoff
        HANDLE h = CreateFileW(path_.c_str(), GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nullptr);
        if (h == INVALID_HANDLE_VALUE) return false;
        pipe_ = h;
        return true;
    }

    void close()
    {
        if (pipe_ != INVALID_HANDLE_VALUE) {
            CancelIoEx(pipe_, nullptr);
            CloseHandle(pipe_);
            pipe_ = INVALID_HANDLE_VALUE;
        }
    }

    // writes everything or fails; gives up at `deadline` or when `abort` turns true past the deadline
    bool write(const char *data, size_t len, clock::time_point deadline)
    {
        while (len > 0) {
            DWORD chunk = (DWORD)std::min<size_t>(len, 64 * 1024);
            OVERLAPPED ov{};
            ov.hEvent = event_;
            ResetEvent(event_);

            DWORD written = 0;
            if (!WriteFile(pipe_, data, chunk, nullptr, &ov)) {
                if (GetLastError() != ERROR_IO_PENDING) return false;

                bool done = false;
                while (!done) {
                    if (WaitForSingleObject(event_, (DWORD)poll_slice.count()) == WAIT_OBJECT_0) {
                        done = true;
                    } else if (clock::now() >= deadline) {
                        CancelIoEx(pipe_, &ov);
                        GetOverlappedResult(pipe_, &ov, &written, TRUE); // wait for the cancel to land
                        return false;
                    }
                }
            }
            if (!GetOverlappedResult(pipe_, &ov, &written, FALSE) || written == 0) return false;
            data += written;
            len -= written;
        }
        return true;
    }

private:
    std::wstring path_;
    HANDLE pipe_ = INVALID_HANDLE_VALUE;
    HANDLE event_ = nullptr;
};

#else // POSIX

// A rooted path stays; a bare name goes in $XDG_RUNTIME_DIR (else $TMPDIR, else /tmp), with ".sock" added when it
// has no extension. Mirrors Lapis's UnixSocketBridge.ResolvePath.
bool resolve_endpoint(const std::string &endpoint, std::string &path)
{
    if (endpoint.empty()) return false;

    if (endpoint[0] == '/') {
        path = endpoint;
    } else {
        if (endpoint.find_first_of("/\\") != std::string::npos) return false;

        std::string dir;
        struct stat st{};
        const bool runtime_dir = read_env("XDG_RUNTIME_DIR", dir) && stat(dir.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
        if (!runtime_dir && !read_env("TMPDIR", dir)) dir = "/tmp";
        while (dir.size() > 1 && dir.back() == '/') dir.pop_back();

        std::string name = endpoint;
        if (name.find('.') == std::string::npos) name += ".sock";
        path = dir + "/" + name;
    }

    return path.size() < sizeof(sockaddr_un{}.sun_path);
}

class Connection {
public:
    explicit Connection(std::string path) : path_(std::move(path)) {}
    ~Connection() { close(); }
    Connection(const Connection &) = delete;
    Connection &operator=(const Connection &) = delete;

    bool connected() const { return fd_ >= 0; }

    bool connect()
    {
        close();
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return false;
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);

        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        std::memcpy(addr.sun_path, path_.c_str(), path_.size() + 1);

        if (::connect(fd, (sockaddr *)&addr, sizeof(addr)) != 0) {
            if (errno != EINPROGRESS && errno != EAGAIN) {
                ::close(fd);
                return false;
            }
            pollfd p{fd, POLLOUT, 0};
            int err = 0;
            socklen_t err_len = sizeof(err);
            if (poll(&p, 1, (int)poll_slice.count()) != 1 ||
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &err_len) != 0 || err != 0) {
                ::close(fd);
                return false;
            }
        }
        fd_ = fd;
        return true;
    }

    void close()
    {
        if (fd_ >= 0) {
            ::close(fd_);
            fd_ = -1;
        }
    }

    bool write(const char *data, size_t len, clock::time_point deadline)
    {
        int flags = MSG_DONTWAIT;
#if defined(MSG_NOSIGNAL)
        flags |= MSG_NOSIGNAL;
#endif
        while (len > 0) {
            ssize_t n = send(fd_, data, len, flags);
            if (n > 0) {
                data += n;
                len -= (size_t)n;
                continue;
            }
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                if (clock::now() >= deadline) return false;
                pollfd p{fd_, POLLOUT, 0};
                poll(&p, 1, (int)poll_slice.count());
                continue;
            }
            return false;
        }
        return true;
    }

private:
    std::string path_;
    int fd_ = -1;
};

#endif

// ------------------------------------------------------------------------------------------------
// session: one writer thread and its queue

struct Session {
    uint32_t appid{};
    uint32_t pid{};

    std::mutex mtx{};
    std::condition_variable cv{};      // queue has items, or stop requested
    std::condition_variable exit_cv{}; // writer has exited
    std::deque<Event> queue{};
    uint64_t dropped_pending{};        // drops not yet reported
    uint64_t dropped_total{};
    bool stopping = false;
    bool exited = false;
    clock::time_point stop_deadline{};

    void push(Event &&e)
    {
        {
            std::lock_guard<std::mutex> lock(mtx);
            if (stopping) return;
            if (queue.size() >= queue_capacity) {
                queue.pop_front();
                ++dropped_pending;
                ++dropped_total;
            }
            queue.push_back(std::move(e));
        }
        cv.notify_one();
    }
};

#if defined(__WINDOWS__)
using endpoint_path_t = std::wstring;
#else
using endpoint_path_t = std::string;
#endif

void writer_main(std::shared_ptr<Session> s, endpoint_path_t path)
{
    try {
        Connection conn(std::move(path));
        std::string pending{};
        milliseconds backoff = backoff_min;
        clock::time_point next_attempt = clock::now();

        for (;;) {
            bool stopping = false;
            clock::time_point deadline{};

            {
                std::unique_lock<std::mutex> lock(s->mtx);

                // wait for work: new events when idle, or the next connect attempt when holding a batch
                if (pending.empty()) {
                    s->cv.wait(lock, [&] { return s->stopping || !s->queue.empty(); });
                } else if (!conn.connected() && !s->stopping) {
                    s->cv.wait_until(lock, next_attempt, [&] { return s->stopping; });
                }

                stopping = s->stopping;
                deadline = s->stop_deadline;

                if (pending.empty()) {
                    if (s->dropped_pending) {
                        Event d{};
                        d.kind = Kind::bridge_dropped;
                        d.ts_ms = now_unix_ms();
                        d.i1 = (int64_t)s->dropped_pending;
                        s->dropped_pending = 0;
                        serialize(d, s->appid, s->pid, pending);
                    }
                    for (size_t i = 0; i < batch_max && !s->queue.empty(); ++i) {
                        serialize(s->queue.front(), s->appid, s->pid, pending);
                        s->queue.pop_front();
                    }
                }

                if (stopping && (pending.empty() || clock::now() >= deadline)) break;
            }

            if (pending.empty()) continue;

            const auto now = clock::now();
            if (!conn.connected()) {
                // while stopping, one more attempt is allowed regardless of the backoff
                if (now < next_attempt && !stopping) continue;
                if (!conn.connect()) {
                    next_attempt = now + backoff;
                    backoff = std::min(backoff * 2, backoff_max);
                    if (stopping) break; // nobody listening; don't hold up shutdown
                    continue;
                }
            }

            auto write_deadline = now + write_timeout;
            if (stopping && deadline < write_deadline) write_deadline = deadline;

            if (conn.write(pending.data(), pending.size(), write_deadline)) {
                pending.clear();
                backoff = backoff_min;
            } else {
                // keep the batch and resend it after reconnecting
                conn.close();
                next_attempt = clock::now() + backoff;
                backoff = std::min(backoff * 2, backoff_max);
                if (stopping) break;
            }
        }
    } catch (...) {
    }

    {
        std::lock_guard<std::mutex> lock(s->mtx);
        s->exited = true;
    }
    s->exit_cv.notify_all();
}

// The registry outlives static destruction on purpose (leaked): hooks may run late during process exit.
std::mutex &registry_mutex()
{
    static std::mutex *m = new std::mutex();
    return *m;
}

struct Registry {
    std::shared_ptr<Session> session{};
    std::thread thread{};
};

Registry &registry()
{
    static Registry *r = new Registry();
    return *r;
}

std::shared_ptr<Session> current()
{
    std::lock_guard<std::mutex> lock(registry_mutex());
    return registry().session;
}

void enqueue(Event &&e) noexcept
{
    try {
        auto s = current();
        if (!s) return;
        e.ts_ms = now_unix_ms();
        s->push(std::move(e));
    } catch (...) {
    }
}

} // namespace

// ------------------------------------------------------------------------------------------------
// public API

void start(uint32_t appid, uint64_t steam_id, const char *player_name, const char *language) noexcept
{
    try {
        std::string endpoint;
        if (!read_env_trimmed("LAPIS_BRIDGE_ENDPOINT", endpoint)) return;

        endpoint_path_t path{};
        if (!resolve_endpoint(endpoint, path)) return;

        std::lock_guard<std::mutex> lock(registry_mutex());
        auto &reg = registry();
        if (reg.session) return; // already running

        auto s = std::make_shared<Session>();
        s->appid = appid;
        s->pid = current_pid();

        Event e{};
        e.kind = Kind::session_start;
        e.ts_ms = now_unix_ms();
        e.a = std::to_string(steam_id);
        e.b = player_name ? player_name : "";
        e.c = language ? language : "";
        s->queue.push_back(std::move(e));

        reg.thread = std::thread(writer_main, s, std::move(path));
        reg.session = std::move(s);
    } catch (...) {
    }
}

void stop() noexcept
{
    try {
        std::shared_ptr<Session> s;
        std::thread t;
        {
            std::lock_guard<std::mutex> lock(registry_mutex());
            auto &reg = registry();
            s = std::move(reg.session);
            t = std::move(reg.thread);
            reg.session.reset();
        }
        if (!s) return;

        {
            std::lock_guard<std::mutex> lock(s->mtx);
            Event e{};
            e.kind = Kind::session_end;
            e.ts_ms = now_unix_ms();
            e.i1 = (int64_t)s->dropped_total;
            s->queue.push_back(std::move(e));
            s->stopping = true;
            s->stop_deadline = clock::now() + flush_timeout;
        }
        s->cv.notify_all();

        bool exited = false;
        {
            std::unique_lock<std::mutex> lock(s->mtx);
            exited = s->exit_cv.wait_for(lock, stop_wait, [&] { return s->exited; });
        }
        if (t.joinable()) {
            if (exited) t.join();
            else t.detach(); // the writer owns its own reference to the session
        }
    } catch (...) {
    }
}

void on_achievement_unlocked(const std::string &api_name) noexcept
{
    try {
        Event e{};
        e.kind = Kind::achievement_unlocked;
        e.a = api_name;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_achievement_cleared(const std::string &api_name) noexcept
{
    try {
        Event e{};
        e.kind = Kind::achievement_cleared;
        e.a = api_name;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_achievement_progress(const std::string &api_name, uint32_t current, uint32_t max) noexcept
{
    try {
        Event e{};
        e.kind = Kind::achievement_progress;
        e.a = api_name;
        e.i1 = current;
        e.i2 = max;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_stat_int(const std::string &name, int32_t value) noexcept
{
    try {
        Event e{};
        e.kind = Kind::stat_int;
        e.a = name;
        e.i1 = value;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_stat_float(const std::string &name, float value) noexcept
{
    try {
        Event e{};
        e.kind = Kind::stat_float;
        e.a = name;
        e.f = value;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_stat_avg_rate(const std::string &name, float average) noexcept
{
    try {
        Event e{};
        e.kind = Kind::stat_avg_rate;
        e.a = name;
        e.f = average;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_stats_reset(bool achievements_too) noexcept
{
    try {
        Event e{};
        e.kind = Kind::stats_reset;
        e.flag = achievements_too;
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_presence_set(const char *key, const char *value) noexcept
{
    try {
        Event e{};
        e.kind = Kind::presence_set;
        e.a = key ? key : "";
        e.b = value ? value : "";
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_presence_removed(const char *key) noexcept
{
    try {
        Event e{};
        e.kind = Kind::presence_removed;
        e.a = key ? key : "";
        enqueue(std::move(e));
    } catch (...) {
    }
}

void on_presence_cleared() noexcept
{
    try {
        Event e{};
        e.kind = Kind::presence_cleared;
        enqueue(std::move(e));
    } catch (...) {
    }
}

bool on_screenshot_saved(const std::string &file_name, int32_t width, int32_t height, bool saved) noexcept
{
    if (!saved) return saved;
    try {
        Event e{};
        e.kind = Kind::screenshot_saved;
        e.a = file_name;
        e.i1 = width;
        e.i2 = height;
        enqueue(std::move(e));
    } catch (...) {
    }
    return saved;
}

void override_player_name(std::string &name) noexcept
{
    try {
        std::string value;
        if (read_env_trimmed("LAPIS_PLAYER_NAME", value)) name = std::move(value);
    } catch (...) {
    }
}

uint64_t override_steam_id(uint64_t steam_id) noexcept
{
    try {
        std::string value;
        if (!read_env_trimmed("LAPIS_STEAM_ID", value)) return steam_id;
        const auto is_digit = [](char c) { return c >= '0' && c <= '9'; };
        if (value.size() > 20 || !std::all_of(value.begin(), value.end(), is_digit)) {
            return steam_id;
        }

        uint64_t id = std::strtoull(value.c_str(), nullptr, 10);
        const uint32_t account_id = (uint32_t)(id & 0xFFFFFFFFull);
        const uint32_t account_type = (uint32_t)((id >> 52) & 0xF);
        const uint32_t universe = (uint32_t)((id >> 56) & 0xFF);
        // individual account (type 1) in a real universe (public .. dev)
        if (account_id == 0 || account_type != 1 || universe < 1 || universe > 4) return steam_id;
        return id;
    } catch (...) {
    }
    return steam_id;
}

void override_language(std::string &language) noexcept
{
    try {
        std::string value;
        if (!read_env_trimmed("LAPIS_LANGUAGE", value)) return;
        const auto lower = [](unsigned char c) { return (char)std::tolower(c); };
        std::transform(value.begin(), value.end(), value.begin(), lower);
        language = std::move(value);
    } catch (...) {
    }
}

void override_save_root(std::string &save_path) noexcept
{
    try {
        std::string value;
        if (!read_env_trimmed("LAPIS_REMOTE_STORAGE_DIR", value)) return;
        while (!value.empty() && (value.back() == '/' || value.back() == '\\')) value.pop_back();
        if (value.empty()) return; // refuse the filesystem root
#if defined(__WINDOWS__)
        value.push_back('\\');
#else
        value.push_back('/');
#endif
        save_path = std::move(value);
    } catch (...) {
    }
}

}
