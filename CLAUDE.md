# CLAUDE.md

Fork of [`Detanup01/gbe_fork`](https://github.com/Detanup01/gbe_fork) (a Steam API emulator) that adds a **Lapis
bridge**: the emulator reports game events to an external Lapis process over local IPC.

- `origin` = `omgitsyasir/gbe_fork`, `upstream` = `Detanup01/gbe_fork`
- Default branch: `dev`
- `lapis_bridge/` (IPC v2) reports achievements, stats, rich presence, cloud files and screenshots, applies commands
  sent back by Lapis on the same connection (achievements, overlay state, screenshot trigger, primary controller), and
  applies the `LAPIS_*` environment overrides. Public reference: the Lapis section of `README.md`. End-to-end test:
  `tests/lapis_bridge/pipe_harness.ps1` (usage and scenarios in its header; run every scenario on x64 and x86).

## Repository layout

| Path | Contents |
| --- | --- |
| `dll/` | Emulator core, one `steam_*.cpp` per Steam interface. Headers are in `dll/dll/` |
| `overlay_experimental/` | ImGui in-game overlay (experimental builds only) |
| `sdk/` | Steamworks SDK headers, all interface versions. Do not edit |
| `libs/` | Vendored: nlohmann json, simpleini, detours, stb, utfcpp, gamepad |
| `helpers/`, `crash_printer/` | Shared utilities (`common_helpers::KillableWorker`), crash handler |
| `tools/` | `generate_interfaces`, `lobby_connect`, `steamclient_loader`, `migrate_gse` |
| `steamclient/`, `steam_old_lib/`, `game_overlay_renderer_lib/`, `networking_sockets_lib/` | Extra DLL targets |
| `post_build/` | Files shipped with releases. `steam_settings.EXAMPLE/` documents every config key |
| `third-party/` | Submodules pointing at orphan branches of the repo (premake, vswhere, signing tools, cmake, dep sources) |
| `dev.notes/` | Upstream developer notes (cross compiling, interface dispatch) |
| `z_original_repo_files/` | Legacy Goldberg build files. Unused, ignore |
| `build/`, `proto_gen/` | Generated, git-ignored |

There are no checked-in `.sln`, `.vcxproj`, CMake or Make files. **Premake** (`premake5.lua`) generates projects into
`build/project/<action>/<os>/`; `premake5-deps.lua` builds third-party deps into `build/deps/<os>/<action>/`.

There is no unit test suite (only `tests/gamepad` and crash printer test programs).

### Main targets

| Project | Windows output | Linux output | Overlay |
| --- | --- | --- | --- |
| `api_regular` | `steam_api64.dll` / `steam_api.dll` | `libsteam_api.so` | no |
| `api_experimental` | same names | same | yes (`EMU_OVERLAY`) |
| `steamclient_experimental` | `steamclient64.dll` / `steamclient.dll` | `steamclient.so` | yes |
| `steamclient_regular` (Linux) | | `steamclient.so` | no |

Output path: `build/<win|linux>/<action>/<debug|release>/<regular|experimental|...>/<x64|x86>/`

## Toolchain on the dev machine (checked 2026-12-07)

| Tool | State |
| --- | --- |
| Visual Studio Build Tools 2022 | 17.14.45, `C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools` |
| MSBuild / MSVC | 17.14 / 14.44.35207, x64 and x86. **No ARM64 compiler** |
| Windows SDK | 10.0.26100.0 |
| Premake | 5.0.0-beta8, bundled: `third-party\common\win\premake\premake5.exe` |
| CMake | Bundled in `third-party\deps\win\cmake` (also shipped with Build Tools). Not on PATH |
| Python | 3.13 (only needed for `tools/migrate_gse`) |
| Git | Installed, `core.autocrlf=true` (CI sets it to `false`) |
| Docker, WSL, gcc, clang, make, `gh` | **Not installed** |

`msbuild`, `cl`, `cmake` are not on PATH.

## Building on Windows

**Verified on this machine (2026-12-07):** the dependency, generate and `api_regular` release commands below all
succeeded (dependencies took about 17 minutes; each DLL built with 0 errors and 20 warnings). `api_experimental`,
steamclient and debug builds have not been tried. The built DLLs have not been tested in a game.

Do **not** use `build_win_premake.bat` here: it hardcodes `vs2026` and ARM64, neither of which is installed.

Run from the repository root in PowerShell.

Submodules (once per clone):

```powershell
git submodule update --init --recursive
```

Dependencies (once; slow; `--clean` wipes previous dep builds):

```powershell
$env:CMAKE_GENERATOR = "Visual Studio 17 2022"; .\third-party\common\win\premake\premake5.exe --file=premake5-deps.lua --64-build --32-build --all-ext --all-build --j=4 --verbose --clean --os=windows vs2022
```

Generate the solution (again after adding or removing source files, or editing `.proto` or `premake5.lua`):

```powershell
.\third-party\common\win\premake\premake5.exe --file=premake5.lua --genproto --dosstub --winrsrc --winsign --os=windows vs2022
```

`steam_api64.dll`:

```powershell
& "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\MSBuild.exe" build\project\vs2022\win\gbe.sln /nologo /m /target:api_regular /p:Configuration=release /p:Platform=x64
```

`steam_api.dll` (the MSBuild platform name is `Win32`):

```powershell
& "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\MSBuild.exe" build\project\vs2022\win\gbe.sln /nologo /m /target:api_regular /p:Configuration=release /p:Platform=Win32
```

Use `/target:api_experimental` for the overlay build, and `Configuration=debug` for builds with `PRINT_DEBUG` logging.

## Building Linux `libsteam_api.so`

**CI:** run the "Build emu (Linux)" workflow (`emu-build-all-linux.yml`, `workflow_dispatch`).

**Docker** (untested; Docker is not installed here and the repo has no Dockerfile). This mirrors CI:

```powershell
docker run --rm -v "${PWD}:/src" -w /src ubuntu:24.04 bash -c "dpkg --add-architecture i386 && apt-get update && apt-get install -y build-essential gcc-multilib g++-multilib libglx-dev libgl-dev libx11-dev:i386 libgl1-mesa-dev libxrandr-dev libxinerama-dev libxcursor-dev libxi-dev libxcb1-dev libxcb-keysyms1-dev libxcb-xinput-dev libxcb-xkb-dev && chmod +x third-party/common/linux/premake/premake5 && CMAKE_GENERATOR='Unix Makefiles' third-party/common/linux/premake/premake5 --file=premake5-deps.lua --64-build --32-build --all-ext --all-build --j=4 --clean --os=linux gmake && third-party/common/linux/premake/premake5 --file=premake5.lua --genproto --os=linux gmake && make -C build/project/gmake/linux -j4 config=release_x64 api_regular"
```

Use `config=release_x86` for 32-bit.

## CI

- `emu-pull-request.yml`: PRs targeting `dev` build Windows (vs2026 and vs2022), Linux, Linux ARM.
- `emu-build-all-*.yml` / `emu-deps-*.yml`: reusable matrices and cached dependency builds.
- `release.yml`: triggers on `release-*` tags only.
- **Fork guard:** the root jobs of the upstream workflows with automatic triggers (`emu-pull-request.yml`,
  `migrate_gse-pull-request.yml`, `release.yml`) carry
  `if: ${{ !cancelled() && (github.repository == 'Detanup01/gbe_fork' || github.event_name == 'workflow_dispatch') }}`
  marked `# LAPIS:`. On this fork they show as skipped instead of failing; a manual run still works. So PRs into
  `dev` here get no upstream CI. Re-check the guards after each upstream merge (`git grep -n "LAPIS" .github`).
- **`third-party/*` branches** (orphan branches the submodules point at) were mirrored from upstream to `origin` on
  2026-12-07. The `lapis-gbe-*` workflows check them out from this repo (`THIRD_PARTY_REPO`) at the commits the
  submodules pin, not at the branch tips. After an upstream merge that moves a submodule pointer, mirror them again:
  ```powershell
  git fetch upstream '+refs/heads/third-party/*:refs/remotes/upstream/third-party/*'
  ```
  ```powershell
  git push origin 'refs/remotes/upstream/third-party/*:refs/heads/third-party/*'
  ```
- `lapis-gbe-deps.yml`: builds and caches `build/deps/{win/vs2022,linux/gmake}`. The key includes the pinned
  third-party commits and `hashFiles('premake5-deps.lua')`. Runs on pushes to `dev` touching deps, weekly (keeps the
  cache from 7-day eviction), on demand, and as a reusable step of the release. Tag runs restore caches made on `dev`;
  a cache made by a tag run serves only that tag, so a cold release takes about 20 minutes longer.
- `lapis-gbe-release.yml`: see [Releases](#releases).

## Extension points

Find code by function name; line numbers drift with upstream merges. Most entry points hold
`std::lock_guard<std::recursive_mutex> lock(global_mutex)`, so **a hook must never block**.

### Startup and shutdown

- `SteamAPI_Init` / `SteamAPI_Shutdown`: `dll/dll.cpp`
- `Steam_Client::Steam_Client` / `~Steam_Client`: `dll/steam_client.cpp`. Creates settings, networking, overlay and
  every interface. Best place for bridge start and stop
- `DllMain`: `dll/base.cpp`, experimental Windows builds only. Never start or join threads there

### ISteamUserStats (`Steam_User_Stats`, `dll/dll/steam_user_stats.h`)

| API | Implementation | Where the state change happens |
| --- | --- | --- |
| `SetAchievement` | `steam_user_stats_achievements.cpp` | `set_achievement_internal`, in the "not yet earned" branch after `save_achievements()` |
| `ClearAchievement` | same | `clear_achievement_internal`, after `save_achievements()` |
| `IndicateAchievementProgress` | same | inside `old_progress != nCurProgress` |
| `SetStat` (int, float) | `steam_user_stats_stats.cpp` | `set_stat_internal` (two overloads), after `store_data` succeeds |
| `UpdateAvgRateStat` | same | `update_avg_rate_stat_internal` |
| `ResetAllStats` | same | Clears achievements itself, **bypassing** `clear_achievement_internal` |
| `StoreStats` | same | Only queues callbacks. Stats are already on disk |
| `RequestCurrentStats` | same | Only queues `UserStatsReceived_t` |

- Hook the `*_internal` functions, not the public methods: they also cover stat-triggered achievements and updates
  pushed by a game server (`network_stats_updated`). The public methods return `true` for repeat unlocks.
- `steam_user_stats.cpp` holds the old `CGameID` overloads, which forward to the methods above.
- With `achievements_bypass=1`, `set_achievement_internal` returns early, before the state change.
- Persisted to `<save dir>/<appid>/achievements.json` and `<save dir>/<appid>/stats/`.
- `steam_gameserverstats.cpp` is the game server side and is a separate path.

### ISteamUser and settings

- `Steam_User` (`dll/steam_user.cpp`, `GetSteamID`); player name: `Steam_Friends::GetPersonaName`; language:
  `Steam_Apps::GetCurrentGameLanguage`
- `dll/settings_parser.cpp`: `create_localstorage_settings` is the entry point, `load_all_config_settings` merges inis
  - `parse_account_name`: `configs.user.ini` `[user::general] account_name`
  - `parse_user_steam_id`: `[user::general] account_steamid` (SteamID64)
  - `parse_current_language`: `[user::general] language`
  - `parse_steam_app_id`: env `SteamAppId` and related, then `steam_appid.txt`
  - `configs.app.ini` (branch, DLC, app paths, cloud save dirs) is parsed here and in `settings_parser_ufs.cpp`
- Values are stored in `Settings` (`dll/dll/settings.h`, `dll/settings.cpp`)
- Precedence: the game's `steam_settings/` wins over the global `<save dir>/settings/`. With a local save path
  (`GseSavePath` or `[user::saves] local_save_path`), that folder's `settings/` **overrides** the game's and the global
  folder is ignored. A launcher that wants to force name, SteamID or language must account for this.

### ISteamRemoteStorage and save paths

- `Steam_Remote_Storage`: `dll/steam_remote_storage.cpp`
  - Writes: `FileWrite`, `FileWriteAsync`, `FileWriteStreamClose`
  - Reads: `FileRead`, `FileReadAsync` + `FileReadAsyncComplete`; also `FileDelete`
- `Local_Storage`: `dll/local_storage.cpp`. The file has a no-op stub implementation first and the real one below it;
  edit the right one
  - `get_user_appdata_path`: `%APPDATA%` on Windows, `$XDG_DATA_HOME` or `~/.local/share` on Linux
  - Root folder `GSE Saves`, changeable with `saves_folder_name`; `parse_local_save` handles overrides
  - Remote files: `<save dir>/<appid>/remote/`
- `Local_Storage::store_data` is shared with stats, so hook the `Steam_Remote_Storage` write sites instead

### ISteamFriends rich presence and ISteamScreenshots

- `Steam_Friends::SetRichPresence` / `ClearRichPresence`: `dll/steam_friends.cpp`. `SetRichPresence` only acts when a
  value changes; a `NULL` value removes the key
- `Steam_Screenshots` (`dll/steam_screenshots.cpp`): `WriteScreenshot`, `AddScreenshotToLibrary`, `TriggerScreenshot`,
  `HookScreenshots`
- Overlay hotkey captures go through `Steam_Overlay::process_captured_screenshots`, not `Steam_Screenshots`
- All saved screenshots pass through `Local_Storage::save_screenshot` (`<save dir>/<appid>/screenshots/`)

### Overlay

- `overlay_experimental/steam_overlay.cpp`, header `overlay_experimental/overlay/steam_overlay.h` (which has an empty
  stub class for non-`EMU_OVERLAY` builds)
- Toasts: `AddAchievementNotification` → `post_achievement_notification` → `submit_notification`; drawn by
  `build_notifications`
- Renderer hooking: constructor, `SetupOverlay`, `renderer_hook_proc` (`InGameOverlay::DetectRenderer`, `StartHook`),
  `UnSetupOverlay`
- Suppression, `configs.overlay.ini` `[overlay::general]`:
  - `enable_experimental_overlay=0` (the default) sets `disable_overlay`; no renderer hooks at all
  - `disable_achievement_notification`, `disable_achievement_progress`, `disable_friend_notification` mute toasts only
- Report events from `Steam_User_Stats`, never from the overlay: it returns early when disabled or not ready

### Networking, matchmaking, relay

- `dll/network.cpp`: `Networking` ctor, `send_announce_broadcasts`, `send_broadcasts`, `Run`. `DEFAULT_PORT` 47584
- `dll/steam_networking.cpp` (`Steam_Networking`; `AllowP2PPacketRelay` is a no-op), `steam_networking_sockets.cpp`,
  `steam_networking_messages.cpp`, `dll/steam_matchmaking.cpp` (`CreateLobby`, `JoinLobby`, `Callback`)
- `configs.main.ini` `[main::connectivity]`: `listen_port`, `disable_networking`, `disable_lan_only`, `offline`,
  `disable_lobby_creation`, `share_leaderboards_over_network`
- `custom_broadcasts.txt` (global settings and `steam_settings/`) adds unicast/broadcast peers
- There is no internet relay. Experimental Windows builds also detour `connect`/`sendto`/WinHTTP to stay LAN-only
  unless `disable_lan_only=1` (`dll/base.cpp`)

## Lapis code isolation rules

1. All Lapis logic lives in `lapis_bridge/`: transport, queue, JSON, config. Nothing Lapis-specific elsewhere.
2. Upstream files get only small hook calls, each marked:
   ```cpp
   lapis_bridge::on_achievement_unlocked(internal_name); // LAPIS: report unlock
   ```
   Multi-line edits use `// LAPIS-BEGIN: reason` and `// LAPIS-END`. Includes are marked too.
3. A hook is one call with already-available values. No branching, formatting or state added to upstream code.
4. Do not reformat, rename or refactor upstream code. Do not add members to upstream classes if a free function in
   `lapis_bridge` can do it.
5. The `lapis_bridge/` public header exposes plain types only (no Steam classes, no OS headers) and every function is
   `noexcept`. The bridge never takes `global_mutex`, and its I/O thread never calls into the emulator. Inbound
   commands are pulled by the emulator: `Steam_User_Stats::steam_run_callback` calls `lapis_bridge::apply_inbound`
   with lambdas (a `LAPIS-BEGIN`/`LAPIS-END` block), which run on the game's RunCallbacks thread.
6. Build integration, marked `-- LAPIS:` in `premake5.lua`: add `"lapis_bridge/**"` to `common_files` and
   `"lapis_bridge"` to `common_include`. `common_files` is used by both API builds, both steamclient builds and
   `tool_lobby_connect`. Regenerate the solution afterwards.
7. Add new workflow files (`lapis-*.yml`) instead of editing upstream workflows.
8. `git grep -n "LAPIS"` must list every touch point in upstream files. Check it after each upstream merge.

## Lapis IPC contract

**Endpoint.** `LAPIS_BRIDGE_ENDPOINT` holds a bare name (Lapis default `lapis-bridge-{gameId}`). Resolution mirrors
Lapis's `NamedPipeBridge.NormalizeName` and `UnixSocketBridge.ResolvePath`:

| OS | Transport |
| --- | --- |
| Windows | Named pipe `\\.\pipe\<endpoint>`; a full `\\.\pipe\name` value is accepted |
| Linux | Unix domain stream socket. A rooted path is used as is; otherwise `$XDG_RUNTIME_DIR` (then `$TMPDIR`, then `/tmp`) + name, with `.sock` added when the name has no extension |

- Lapis is the server; the emulator is the client.
- Unset or empty variable: the bridge is a no-op (no thread, no handles). Behaviour matches upstream.
- Reject bare names containing `/` or `\`, and paths that overflow `sun_path` on Linux.

**Framing.** UTF-8 JSON, one object per line, terminated by `\n`. Serialize with
`nlohmann::json::dump(-1, ' ', false, nlohmann::json::error_handler_t::replace)` so game-supplied bytes cannot throw.

The connection is full duplex: the client opens the pipe for read and write, so Lapis must create it
`PipeDirection.InOut`. A server that refuses read access (`PipeDirection.In`) gets a write-only connection and no
commands.

**Message shape** (v2, implemented in `lapis_bridge.cpp`). Envelope on every outbound line:
`{"v":2,"type":"...","ts":<unix ms>,"appId":<uint>,"pid":<uint>,"data":{...}}`. Since 2026-12-08 stats go out as
`stat.update` (was `stats.set`) and presence as `presence.update` / `presence.clear` (were `presence.set` /
`presence.cleared`); Lapis consumed neither, so the version stayed 2.

Lapis's launcher (`BridgePayloadMapper`) reads each line through the profile's `fieldMappings`, defaulting to
`$.apiName` and `$.unlockedAt` (unix s or ms, or ISO 8601), and treats **every line with a top-level `apiName` as an
unlock**. So only `achievement.unlocked` has top-level `apiName`/`unlockedAt`; everything else lives under `data`.
Lapis consumes unlocks only for now; it ignores the other types until it maps them.

```json
{"v":2,"type":"achievement.unlocked","ts":1796668119729,"appId":480,"pid":22968,"apiName":"ACH_WIN_ONE_GAME","unlockedAt":1796668119,"data":{"apiName":"ACH_WIN_ONE_GAME","unlocked":true,"unlockedAt":1796668119}}
```

| `type` | `data` |
| --- | --- |
| `session.start` | `steamId` (string), `playerName`, `language`. Sent again first on every reconnection |
| `session.end` | `dropped` (events lost to a full queue this session) |
| `achievement.unlocked` | `apiName`, `unlocked: true`, `unlockedAt` |
| `achievement.cleared` | `apiName`, `unlocked: false` |
| `achievement.progress` | `apiName`, `unlocked: false`, `current`, `max` |
| `stat.update` | `name` (lower-cased), `value`, `statType` (`int`, `float`, `avgrate`). Deduplicated and rate-limited per name (500 ms; the latest held-back value goes out when the window ends, before `stats.reset` and `session.end`) |
| `stats.reset` | `achievementsToo` (the achievements it clears send no `achievement.cleared`) |
| `presence.update` | `key`, `value`. A key set to its current value sends nothing |
| `presence.clear` | `key` (one key removed), or empty (`ClearRichPresence`; a repeat sends nothing) |
| `cloud.file` | `op` (`write` with `bytes`, or `delete`), `path` (name the game passed). Successful `FileWrite`, `FileWriteAsync`, `FileWriteStreamClose`, `FileDelete` |
| `screenshot.saved` | `file` (name only), `width`, `height` |
| `bridge.dropped` | `count` (sent before the next batch after drops) |
| `pong` | empty; answers `ping` |

Send 64-bit IDs (SteamID64) as strings. Send file names and sizes, never file contents. Not sent yet:
`stats.stored`.

**Inbound commands** (Lapis to emulator, same framing). Lines without `"v":2`, unparsable lines, unknown types and
lines over 1 MiB are ignored.

| Command | Effect |
| --- | --- |
| `{"v":2,"type":"ping"}` | The I/O thread answers `pong` at once (no RunCallbacks needed) |
| `{"v":2,"type":"state.sync","unlocked":["ACH",...]}` | Unlocks each listed achievement (non-strings skipped) |
| `{"v":2,"type":"achievement.unlock","apiName":"ACH"}` | Unlocks one achievement |
| `{"v":2,"type":"achievement.reset","apiName":"ACH"}` | Clears one achievement; `"*"` clears every defined one |
| `{"v":2,"type":"overlay.state","active":true}` | Fires `GameOverlayActivated_t` (`m_bActive`, `m_bUserInitiated` true, `m_nAppID`) |
| `{"v":2,"type":"screenshot.trigger"}` | `Steam_Screenshots::TriggerScreenshot()`: `ScreenshotRequested_t` if hooked, else the overlay capture |
| `{"v":2,"type":"controller.primary","index":0,"match":"...","isolate":true}` | Updates the primary-controller settings; omitted fields keep their value. `index` 0..3, `null`/-1 clears; `match` wins over `index`. Applied by the I/O thread (bridge state only) |

- Commands other than `ping` and `controller.primary` are queued (16384 max, oldest dropped) and applied in order on
  the next `SteamAPI_RunCallbacks` (lambdas in `Steam_User_Stats::steam_run_callback`).
- Achievement commands go through `set_achievement_internal` / `clear_achievement_internal`, so `achievements.json`
  is saved, unknown names are ignored, `achievements_bypass=1` makes unlocks no-ops, and the emulator overlay may
  show a toast. A thread-local flag mutes `achievement.unlocked` / `achievement.cleared` while they run: nothing
  echoes back.
- A game that never calls `SteamAPI_RunCallbacks` never applies commands. Unapplied commands are dropped at `stop()`.

**Environment overrides** (independent of `LAPIS_BRIDGE_ENDPOINT`; applied in `create_localstorage_settings`, so
they win over every ini; blank values are ignored):

| Variable | Effect |
| --- | --- |
| `LAPIS_PLAYER_NAME` | Persona name |
| `LAPIS_STEAM_ID` | Decimal SteamID64 of an individual account; anything else keeps the ini / generated ID |
| `LAPIS_LANGUAGE` | Game language, lower-cased |
| `LAPIS_SAVE_DIR` | Replaces the whole save root: `remote/`, achievements, stats and screenshots go under `<dir>/<appid>/` |
| `LAPIS_REMOTE_STORAGE_DIR` | Older name for `LAPIS_SAVE_DIR`, used only when that is unset |
| `LAPIS_SUPPRESS_EMULATOR_OVERLAY` | `1` sets `disable_overlay`: no renderer hooks, no emulator toasts (experimental builds) |
| `LAPIS_UNLOCK_ALL_DLC` | `0` / `1` replaces `configs.app.ini` `[app::dlcs] unlock_all` (in `parse_dlc`) |
| `LAPIS_PRIMARY_CONTROLLER` | Slot `0`..`3`, or a lower-cased substring of `vvvv:pppp vendor type` (Windows: `XInputGetCapabilitiesEx`, ordinal 108 of `xinput1_4.dll`; Linux: slots only, the gamepad lib hides its device mapping). Read lazily by `arrange_controllers` |
| `LAPIS_ISOLATE_CONTROLLER` | `1`: `GetConnectedControllers` returns only the primary (0 while it is absent) |

Lapis does not set these by default; add them to the Bridge Profile's environment variables.

**Threading.**

- Hooks only copy data into a bounded in-memory queue and return. No IO, connect or wait on the game thread.
- One background I/O thread owns the connection, serialization, writes and reads. While connected it polls for
  inbound data every 25 ms; while disconnected it reconnects with backoff (100 ms to 5 s) even when idle.
- Full queue: drop the oldest entry and count drops. Never block the producer.
- Disconnected pipe: reconnect with backoff; the game is unaffected.
- Writes must be cancellable (overlapped IO on Windows; non-blocking socket with `MSG_NOSIGNAL` on Linux, so no
  `SIGPIPE`).
- Shutdown flushes for a short bounded time only. `SteamAPI_Shutdown` may never be called, so do not depend on it.
- No exception may escape the bridge.

## Git workflow and releases

- `dev`: integration branch and default. Work on `feature/*` or `lapis/*` branches and PR into `dev`.
- `main`: release-ready only; updated by merging `dev`.
- Upstream sync goes into `dev` through a branch, with a merge commit (no rebase, no squash):
  ```powershell
  git fetch upstream
  ```
  ```powershell
  git switch -c sync/upstream dev
  ```
  ```powershell
  git merge upstream/dev
  ```
- PRs go to `origin`, never to `upstream`, unless explicitly asked.
- Release tags: `lapis-gbe-vMAJOR.MINOR.PATCH` (annotated, on `main`). Bump MAJOR for a breaking IPC change.
  An optional suffix (`-rc.1`) marks the GitHub Release as a pre-release. `release.yml` does not match these tags.

## Releases

Release from a clean `dev` with `Scripts/release.ps1`. Always dry-run first:

```powershell
.\Scripts\release.ps1 -Version 0.1.0 -DryRun
```

```powershell
.\Scripts\release.ps1 -Version 0.1.0
```

The script checks that `dev` is checked out, the tree is clean (untracked files count), `dev` is not behind
`origin/dev`, `main` (local and `origin`) fast-forwards to `dev`, and the tag exists neither locally nor on `origin`.
Then it fast-forwards `main` to `dev` without switching branches (`git fetch . dev:main`), pushes `main` and `dev`
atomically, creates the annotated tag `lapis-gbe-v<Version>` and pushes it in a **separate** `git push` so GitHub
starts the workflow. `-DryRun` fetches and runs every check, then prints the changing commands instead of running
them. `-Remote` defaults to `origin`.

`.github/workflows/lapis-gbe-release.yml` runs on that tag push, or manually with a `lapis-gbe-v*` tag picked in
"Use workflow from" (a branch is rejected):

1. `verify`: the ref is a tag matching `lapis-gbe-vX.Y.Z[-suffix]`, it points at the commit being built, and that
   commit is on `origin/main`.
2. `deps`: calls `lapis-gbe-deps.yml` (cache hit or build).
3. `build-win` (`windows-2022`, vs2022, `Win32`/`x64`) and `build-linux` (`ubuntu-24.04`, gmake, `x86`/`x64`):
   `api_regular`, release config, no overlay.
4. `package`: checks each binary's format with `file`, then builds the archives with sorted entries, the tagged
   commit's timestamp, fixed modes (0644 DLLs, 0755 `.so`) and no owner or extra fields (`zip -X -D`,
   `tar --sort=name --owner=0 --group=0`, `gzip -n`).
5. `publish` (the only job with `contents: write`): creates the GitHub Release `Lapis GBE <tag>` with `gh`. A rerun
   replaces the assets of an existing release.

Release assets (fixed names, for LapisPacker):

| Asset | Contents |
| --- | --- |
| `lapis-gbe-win-x64.zip` | `steam_api64.dll` |
| `lapis-gbe-win-x86.zip` | `steam_api.dll` |
| `lapis-gbe-linux-x64.tar.gz` | `libsteam_api.so` |
| `lapis-gbe-linux-x86.tar.gz` | `libsteam_api.so` |
| `lapis-gbe-all.zip` | `win/x64/steam_api64.dll`, `win/x86/steam_api.dll`, `linux/x64/libsteam_api.so`, `linux/x86/libsteam_api.so` |
| `SHA256SUMS.txt` | `sha256sum` lines for the five archives |

A failed run leaves the tag in place. Rerun the workflow for a transient failure; for a code fix, release a new patch
version rather than moving a published tag.

## Coding conventions

- C++17, static runtime (`/MT`), `/permissive-`; must compile with MSVC and GCC/Clang.
- `.editorconfig`: LF, UTF-8, 4 spaces for `.cpp`/`.h`, 2 elsewhere, 120 columns. `.bat` and `.sln` are CRLF.
- `snake_case` for internal functions and members; Steam API methods keep SDK names and signatures exactly.
- Log with `PRINT_DEBUG` (compiled out of release builds).
- Guard overlay code with `EMU_OVERLAY`; Windows code with `__WINDOWS__`.
