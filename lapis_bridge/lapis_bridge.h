// Lapis bridge: reports emulator events to a Lapis launcher over local IPC, receives commands from it on the same
// connection, and applies the LAPIS_* environment overrides Lapis injects into the game process.
//
// Public surface rules (see CLAUDE.md, "Lapis code isolation rules"):
// - plain types only (no Steam classes, no OS headers)
// - every function is noexcept and never blocks the caller on IO
// - the bridge never takes global_mutex, and its own thread never calls into the emulator: inbound commands are
//   only applied when the emulator calls apply_inbound() on its own thread
//
// Without LAPIS_BRIDGE_ENDPOINT, start() does nothing and every on_*() and apply_inbound() returns at once: no
// thread, no handles.

#ifndef LAPIS_BRIDGE_H
#define LAPIS_BRIDGE_H

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace lapis_bridge {

// ---- lifetime ----

// Reads LAPIS_BRIDGE_ENDPOINT and, when set, starts the background I/O thread and queues "session.start".
// Safe to call again after stop().
void start(uint32_t appid, uint64_t steam_id, const char *player_name, const char *language) noexcept;

// Queues "session.end", flushes for a short bounded time and stops the I/O thread. Unapplied commands are dropped.
void stop() noexcept;

// ---- inbound commands ----

// Applies the commands received from Lapis since the last call, in order, on the caller's thread:
// - `unlock` / `clear` per achievement, and `clear` for each of `all_names()` on a reset of "*"; the
//   on_achievement_unlocked / on_achievement_cleared hooks they trigger on this thread send nothing back to Lapis
// - `overlay_state(active)` for "overlay.state"
// - `screenshot()` for "screenshot.trigger"
// Cheap when nothing is queued.
void apply_inbound(const std::function<void(const std::string &)> &unlock,
    const std::function<void(const std::string &)> &clear,
    const std::function<std::vector<std::string>()> &all_names,
    const std::function<void(bool)> &overlay_state,
    const std::function<void()> &screenshot) noexcept;

// ---- ISteamUserStats ----

void on_achievement_unlocked(const std::string &api_name) noexcept;
void on_achievement_cleared(const std::string &api_name) noexcept;
void on_achievement_progress(const std::string &api_name, uint32_t current, uint32_t max) noexcept;
void on_stat_int(const std::string &name, int32_t value) noexcept;
void on_stat_float(const std::string &name, float value) noexcept;
void on_stat_avg_rate(const std::string &name, float average) noexcept;
void on_stats_reset(bool achievements_too) noexcept;
// Stat updates are deduplicated and rate-limited per stat name: an unchanged value sends nothing, and within
// the rate window only the latest value is kept and sent when the window ends.

// ---- ISteamFriends rich presence ----

// Deduplicated: a key set to its current value, or a clear right after a clear, sends nothing.
void on_presence_set(const char *key, const char *value) noexcept;
void on_presence_removed(const char *key) noexcept;
void on_presence_cleared() noexcept;

// ---- ISteamRemoteStorage ----

// Report a file written to / deleted from the remote storage folder when `written` / `deleted` is true, and return
// it unchanged, so they can wrap the result of the operation.
bool on_cloud_file_written(const char *file_name, uint64_t bytes, bool written) noexcept;
bool on_cloud_file_deleted(const char *file_name, bool deleted) noexcept;

// ---- ISteamController / ISteamInput ----

// Applies LAPIS_PRIMARY_CONTROLLER / LAPIS_ISOLATE_CONTROLLER (or the latest "controller.primary" command) to the
// `count` handles in `handles` (each one a gamepad slot + 1, as GetConnectedControllers writes them): the primary
// controller is moved first; with isolation only it is kept, and none while it is not connected. Returns the new
// count. Without a primary controller configured, returns `count` and leaves `handles` alone.
int arrange_controllers(unsigned long long *handles, int count) noexcept;

// ---- screenshots ----

// Reports a screenshot written to the screenshots folder when `saved` is true. Returns `saved` unchanged, so it
// can wrap the result of the write.
bool on_screenshot_saved(const std::string &file_name, int32_t width, int32_t height, bool saved) noexcept;

// ---- environment overrides (independent of LAPIS_BRIDGE_ENDPOINT) ----

// LAPIS_PLAYER_NAME: replaces `name` when set and not blank.
void override_player_name(std::string &name) noexcept;

// LAPIS_STEAM_ID: a decimal SteamID64 of an individual account. Returns it when valid, else `steam_id`.
uint64_t override_steam_id(uint64_t steam_id) noexcept;

// LAPIS_LANGUAGE: replaces `language` (lower-cased) when set and not blank.
void override_language(std::string &language) noexcept;

// LAPIS_SAVE_DIR (else the older LAPIS_REMOTE_STORAGE_DIR): replaces the save root (the folder holding
// <appid>/remote/, achievements, stats and screenshots) when set and not blank. A path separator is appended.
void override_save_root(std::string &save_path) noexcept;

// LAPIS_SUPPRESS_EMULATOR_OVERLAY=1: returns true (overlay disabled), else `disabled`.
bool override_disable_overlay(bool disabled) noexcept;

// LAPIS_UNLOCK_ALL_DLC: "0" returns false, "1" returns true, anything else returns `unlock_all`.
bool override_unlock_all_dlc(bool unlock_all) noexcept;

}

#endif // LAPIS_BRIDGE_H
