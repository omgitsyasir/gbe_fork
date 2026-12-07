// Lapis bridge: reports emulator events to a Lapis launcher over local IPC, and applies the LAPIS_* environment
// overrides Lapis injects into the game process.
//
// Public surface rules (see CLAUDE.md, "Lapis code isolation rules"):
// - plain types only (no Steam classes, no OS headers)
// - every function is noexcept and never blocks the caller on IO
// - the bridge never takes global_mutex and never calls back into the emulator
//
// Without LAPIS_BRIDGE_ENDPOINT, start() does nothing and every on_*() returns at once: no thread, no handles.

#ifndef LAPIS_BRIDGE_H
#define LAPIS_BRIDGE_H

#include <cstdint>
#include <string>

namespace lapis_bridge {

// ---- lifetime ----

// Reads LAPIS_BRIDGE_ENDPOINT and, when set, starts the background writer and queues "session.start".
// Safe to call again after stop().
void start(uint32_t appid, uint64_t steam_id, const char *player_name, const char *language) noexcept;

// Queues "session.end", flushes for a short bounded time and stops the writer.
void stop() noexcept;

// ---- ISteamUserStats ----

void on_achievement_unlocked(const std::string &api_name) noexcept;
void on_achievement_cleared(const std::string &api_name) noexcept;
void on_achievement_progress(const std::string &api_name, uint32_t current, uint32_t max) noexcept;
void on_stat_int(const std::string &name, int32_t value) noexcept;
void on_stat_float(const std::string &name, float value) noexcept;
void on_stat_avg_rate(const std::string &name, float average) noexcept;
void on_stats_reset(bool achievements_too) noexcept;

// ---- ISteamFriends rich presence ----

void on_presence_set(const char *key, const char *value) noexcept;
void on_presence_removed(const char *key) noexcept;
void on_presence_cleared() noexcept;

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

// LAPIS_REMOTE_STORAGE_DIR: replaces the save root (the folder holding <appid>/remote/, achievements and stats)
// when set and not blank. A path separator is appended.
void override_save_root(std::string &save_path) noexcept;

}

#endif // LAPIS_BRIDGE_H
