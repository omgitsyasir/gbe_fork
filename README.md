## :large_orange_diamond: **This is a fork**
Fork of https://gitlab.com/Mr_Goldberg/goldberg_emulator

### Feel free to make a PR.

---

:red_circle:

**This fork is not a takeover, not a resurrection of the original project, and not a replacement.**
**This is just a fork, don't take it seriously.**
**You are highly encouraged to fork/clone it and do whatever you want with it.**

:red_circle:

---

## **Compatibility**
This fork is incompatible with the original repo, lots of things has changed and might be even broken.
If something doesn't work, feel free to create a pull request with the appropriate fix, otherwise ignore this fork and use the original emu.

---

## **Credits**
Thanks to everyone contributing to this project in any way possible, we try to keep the [CHANGELOG.md](./CHANGELOG.md) updated with all the changes and their authors.

This project depends on many third-party libraries and tools, credits to them for their amazing work, you can find their listing here in [CREDITS.md](./CREDITS.md).

---

<!-- LAPIS-BEGIN: Lapis bridge reference -->
# Lapis v2 IPC Bridge & Environment Reference

This fork adds a **Lapis bridge** (`lapis_bridge/`): the emulator reports game events to an external Lapis process
over local IPC and accepts commands back on the same connection. Everything is driven by environment variables
and JSON lines, so launcher and overlay features need no C++ rebuild. Without `LAPIS_BRIDGE_ENDPOINT` the bridge
starts no thread and opens nothing; the environment overrides below work either way.

## Transport

Lapis is the server, the emulator the client. `LAPIS_BRIDGE_ENDPOINT` holds the endpoint name; Lapis's default is
`lapis-bridge-{gameId}`, built from its own game id (the emulator itself reads only `LAPIS_BRIDGE_ENDPOINT`).

| OS | Endpoint |
| --- | --- |
| Windows | Named pipe `\\.\pipe\<endpoint>` (a full `\\.\pipe\name` value is accepted). Create it `PipeDirection.InOut` to send commands |
| Linux | Unix domain stream socket. A path starting with `/` is used as is; otherwise `$XDG_RUNTIME_DIR/<endpoint>` (else `$TMPDIR`, else `/tmp`), with `.sock` added when the name has no extension |

Names containing `/` or `\` are rejected. The emulator reconnects with backoff (100 ms to 5 s) and repeats
`session.start` on every new connection; events wait in a bounded queue (1024, oldest dropped) meanwhile.

**Framing:** UTF-8 JSON, one object per line, `\n` terminated, in both directions.

## Environment overrides

Applied at startup over every `steam_settings` ini. Blank values are ignored.

| Variable | Effect |
| --- | --- |
| `LAPIS_BRIDGE_ENDPOINT` | Enables the bridge (see Transport) |
| `LAPIS_PLAYER_NAME` | Persona name |
| `LAPIS_STEAM_ID` | Decimal SteamID64 of an individual account; anything else keeps the configured ID |
| `LAPIS_LANGUAGE` | Game language (lower-cased) |
| `LAPIS_SAVE_DIR` | Save root: `remote/`, achievements, stats and screenshots go under `<dir>/<appid>/`. `LAPIS_REMOTE_STORAGE_DIR` is an older name, used only when this is unset |
| `LAPIS_SUPPRESS_EMULATOR_OVERLAY` | `1` disables the emulator's own overlay (experimental builds): no renderer hooks, no toasts |
| `LAPIS_PRIMARY_CONTROLLER` | Pins Player 1: a slot `0`..`3`, or a case-insensitive substring of a controller identity such as `045e:02ea microsoft xbox gamepad` (`vid:pid vendor type`; Windows only, needs `xinput1_4.dll`). `GetConnectedControllers` lists it first |
| `LAPIS_ISOLATE_CONTROLLER` | `1` lists only the primary controller (none while it is unplugged), so virtual pads (Moonlight, ViGEm) cannot take Player 1 |
| `LAPIS_UNLOCK_ALL_DLC` | `0` locks DLCs not listed in `configs.app.ini` (`unlock_all=0`); `1` unlocks all |

Notes: ViGEm virtual pads report the Xbox 360 IDs `045e:028e`, so match a real pad by its own IDs (for example
`045e:0b12` for an Xbox Series pad) or pin a slot. On Linux only slot numbers can be pinned.

## Outbound events (emulator → Lapis)

Every line carries the envelope `{"v":2,"type":"...","ts":<unix ms>,"appId":<uint>,"pid":<uint>,"data":{...}}`.
Only `achievement.unlocked` has the top-level `apiName` / `unlockedAt` that Lapis's default field mappings read.

```jsonc
{"v":2,"type":"session.start","ts":1796668119729,"appId":480,"pid":22968,"data":{"steamId":"76561197960287930","playerName":"Player","language":"english"}}
{"v":2,"type":"session.end","ts":1796668119729,"appId":480,"pid":22968,"data":{"dropped":0}}
{"v":2,"type":"achievement.unlocked","ts":1796668119729,"appId":480,"pid":22968,"apiName":"ACH_WIN","unlockedAt":1796668119,"data":{"apiName":"ACH_WIN","unlocked":true,"unlockedAt":1796668119}}
{"v":2,"type":"achievement.cleared","ts":1796668119729,"appId":480,"pid":22968,"data":{"apiName":"ACH_WIN","unlocked":false}}
{"v":2,"type":"achievement.progress","ts":1796668119729,"appId":480,"pid":22968,"data":{"apiName":"ACH_TRAVEL","unlocked":false,"current":3,"max":10}}
{"v":2,"type":"stat.update","ts":1796668119729,"appId":480,"pid":22968,"data":{"name":"numgames","value":5,"statType":"int"}}
{"v":2,"type":"stats.reset","ts":1796668119729,"appId":480,"pid":22968,"data":{"achievementsToo":true}}
{"v":2,"type":"presence.update","ts":1796668119729,"appId":480,"pid":22968,"data":{"key":"status","value":"In menu"}}
{"v":2,"type":"presence.clear","ts":1796668119729,"appId":480,"pid":22968,"data":{"key":"status"}}
{"v":2,"type":"presence.clear","ts":1796668119729,"appId":480,"pid":22968,"data":{}}
{"v":2,"type":"cloud.file","ts":1796668119729,"appId":480,"pid":22968,"data":{"op":"write","path":"slot1.sav","bytes":15}}
{"v":2,"type":"cloud.file","ts":1796668119729,"appId":480,"pid":22968,"data":{"op":"delete","path":"slot1.sav"}}
{"v":2,"type":"screenshot.saved","ts":1796668119729,"appId":480,"pid":22968,"data":{"file":"20261208_101500_1.png","width":1920,"height":1080}}
{"v":2,"type":"bridge.dropped","ts":1796668119729,"appId":480,"pid":22968,"data":{"count":12}}
{"v":2,"type":"pong","ts":1796668119729,"appId":480,"pid":22968,"data":{}}
```

| `type` | When |
| --- | --- |
| `session.start` / `session.end` | Startup and every reconnection / shutdown (`dropped`: events lost to a full queue) |
| `achievement.unlocked` / `.cleared` / `.progress` | The game unlocks, clears or reports progress (not when applying a Lapis command) |
| `stat.update` | `SetStat` (int, float) and `UpdateAvgRateStat`. Stat names are lower-cased. An unchanged value sends nothing; at most one line per stat every 500 ms, the latest value is sent when the window ends |
| `stats.reset` | `ResetAllStats`; the achievements it clears send no `achievement.cleared` |
| `presence.update` | `SetRichPresence` with a new value; repeats of the current value send nothing |
| `presence.clear` | `data.key`: one key removed (`SetRichPresence` with `NULL`). `data: {}`: `ClearRichPresence` (a repeat sends nothing) |
| `cloud.file` | Successful `FileWrite`, `FileWriteAsync`, `FileWriteStreamClose` (`op: write`, `bytes`) and `FileDelete` (`op: delete`). Names and sizes only, never contents |
| `screenshot.saved` | A screenshot file was written (name only) |
| `bridge.dropped` | Sent before the next batch after queue overflow |
| `pong` | Answers `ping` |

64-bit IDs are strings.

## Inbound commands (Lapis → emulator)

Lines must carry `"v":2`. Unparsable lines, unknown types, invalid fields and lines over 1 MiB are ignored.

```jsonc
{"v":2,"type":"ping"}
{"v":2,"type":"state.sync","unlocked":["ACH_WIN","ACH_TRAVEL"]}
{"v":2,"type":"achievement.unlock","apiName":"ACH_WIN"}
{"v":2,"type":"achievement.reset","apiName":"ACH_WIN"}
{"v":2,"type":"achievement.reset","apiName":"*"}
{"v":2,"type":"overlay.state","active":true}
{"v":2,"type":"screenshot.trigger"}
{"v":2,"type":"controller.primary","index":0,"isolate":true}
{"v":2,"type":"controller.primary","match":"045e:0b12"}
{"v":2,"type":"controller.primary","index":null,"isolate":false}
```

| Command | Effect |
| --- | --- |
| `ping` | Answered with `pong` at once by the bridge's I/O thread |
| `state.sync` | Unlocks every listed achievement |
| `achievement.unlock` | Unlocks one achievement |
| `achievement.reset` | Clears one achievement; `"*"` clears all of them |
| `overlay.state` | Fires `GameOverlayActivated_t` with `m_bActive = active`, so games pause and release the cursor while an external overlay is open |
| `screenshot.trigger` | Calls `ISteamScreenshots::TriggerScreenshot()`: `ScreenshotRequested_t` when the game hooks screenshots, else the emulator overlay's capture (experimental builds) |
| `controller.primary` | Live change of `LAPIS_PRIMARY_CONTROLLER` / `LAPIS_ISOLATE_CONTROLLER`: `index` (0..3, `null` or `-1` clears the pin), `match` (identity substring), `isolate` (bool). Omitted fields keep their value; applied at once |

Achievement, overlay and screenshot commands are queued (16384 max) and applied in order on the game's next
`SteamAPI_RunCallbacks`, through the emulator's own code paths: unlocks are saved to `achievements.json`, unknown
names are ignored, and nothing is echoed back. A game that never calls `SteamAPI_RunCallbacks` never applies them.
<!-- LAPIS-END -->

---

# How to use the emu
* **Always generate the interfaces file using the `generate_interfaces` tool.**
* **If things don't work, try the `ColdClientLoader` setup.**

You can find helper guides, scripts, and tools here:

**(These guides, scripts, and tools are maintained by their authors.)**

* **[gbe_fork_tools](https://github.com/Detanup01/gbe_fork_tools)**
* **[gen.emu.sharp](https://github.com/otavepto/gen.emu.sharp)**
* **[gse_fork_tools](https://github.com/alex47exe/gse_fork_tools)**
* **[Semuexec](https://gitlab.com/detiam/Semuexec)**
* **[Steam Emu Utility](https://github.com/turusudiro/SteamEmuUtility)**
* **[How to use Goldberg Emulator](https://rentry.co/goldberg_emulator)**
* **[GSE-Generator](https://github.com/brunolee-GIT/GSE-Generator)**
* **If you created a generator tool create a Feature PR**

You can also find instructions here in [README.release.md](./post_build/README.release.md)

---
---

<br/>

# **Compiling**
## One time setup
### **Cloning the repo**

 Clone the repo and its submodules **recursively**
 ```shell
 git clone --recurse-submodules -j8 https://github.com/Detanup01/gbe_fork.git
 ```
 The switch `-j8` is optional, it allows Git to fetch up to 8 submodules

 It is adviseable to always checkout submodules every now and then, to make sure they're up to date
 ```shell
 git submodule update --init --recursive --remote
 ```

### For Windows:
* You need Windows 10 or 8.1 + WDK
* Using Visual Studio, install `Visual Studio 2022 Community`: https://visualstudio.microsoft.com/vs/community/
   * Select the Workload `Desktop development with C++`
   * In the `Individual componenets` scroll to the buttom and select the **latest** version of `Windows XX SDK (XX.X...)`
      For example `Windows 11 SDK (10.0.22621.0)`
* Using `MSYS2` **this is currently experimental and will not work due to ABI differences**: https://www.msys2.org/
  <details>
    <summary>steps</summary>

    * To build 64-bit binaries use either the [environment](https://www.msys2.org/docs/environments/) `UCRT64` or `MINGW64` then install the GCC toolchain
      `UCRT64`
      ```shell
      pacman -S mingw-w64-ucrt-x86_64-gcc
      ```
      `MINGW64`
      ```shell
      pacman -S mingw-w64-i686-gcc
      ```
    * To build 32-bit binaries use the environment `MINGW32` then install the GCC toolchain
      ```shell
      pacman -S mingw-w64-i686-gcc
      ```

  </details>
* Python 3.10 or above: https://www.python.org/downloads/windows/
   After installation, make sure it works
   ```batch
   python --version
   ```
* *(Optional)* Install a GUI for Git like [GitHub Desktop](https://desktop.github.com/), or [Sourcetree](https://www.sourcetreeapp.com/)

### For Linux:

* Ubuntu 22.04 LTS: https://ubuntu.com/download/desktop
* Ubuntu required packages:
  ```shell
  sudo apt update -y
  sudo apt install -y coreutils # echo, printf, etc...
  sudo apt install -y build-essential
  sudo apt install -y gcc-multilib # needed for 32-bit builds
  sudo apt install -y g++-multilib
  sudo apt install -y libglx-dev # needed for overlay build (header files   such as GL/glx.h)
  sudo apt install -y libgl-dev # needed for overlay build (header files   such as GL/gl.h)
  ```
  *(Optional)* Additional packages
  ```shell
  sudo apt install -y clang # clang compiler
  sudo apt install -y binutils # contains the tool 'readelf' mainly, and   other usefull binary stuff
  ```
* Python 3.10 or above
   ```shell
   sudo apt update -y
   sudo apt install -y software-properties-common
   sudo add-apt-repository ppa:deadsnakes/ppa -y
   sudo apt update -y
   sudo apt install -y "python3.12"
   sudo apt install -y "python3.12-dev"
   sudo apt install -y "python3.12-venv"
   sudo apt install -y python3-dev

   # make sure it works
   python3.12 --version
   ```

### For cross compiling see [the docs](./dev.notes)

### **Building dependencies**

These are third party libraries needed to build the emu later, they are linked with the emu during its build process.
You don't need to build these dependencies every time, they rarely get updated.
The only times you'll need to rebuild them is either when their separete build folder was accedentally deleted, or when the dependencies were updated.

<br/>

#### On Windows:
Open CMD in the repo folder, then run the following
* To build using `Visual Studio`
  ```batch
  set "CMAKE_GENERATOR=Visual Studio 18 2026"
  third-party\common\win\premake\premake5.exe --file=premake5-deps.lua --64-build --32-build   --all-ext --all-build --verbose --os=windows vs2026
  ```
* To build using `MSYS2` **this is currently experimental and will not work due to ABI differences**
  <details>
    <summary>steps</summary>

    *(Optional)* In both cases below, you can use `Clang` compiler instead of `GCC` by running these 2 commands in the same terminal instance
    ```shell
    export CC="clang"
    export CXX="clang++"
    ```
    * To build 64-bit binaries (`UCRT64` or `MINGW64`)
    ```shell
    export CMAKE_GENERATOR="MSYS Makefiles"
    ./third-party/common/win/premake/premake5.exe --file=premake5-deps.lua --64-build --all-ext --all-build --verbose   --os=windows gmake2
    ```
    * To build 32-bit binaries (`MINGW32`)
    ```shell
    export CMAKE_GENERATOR="MSYS Makefiles"
    ./third-party/common/win/premake/premake5.exe --file=premake5-deps.lua --32-build --all-ext --all-build --verbose   --os=windows gmake2
    ```

  </details>

This will:
* Extract all third party dependencies from the folder `third-party` into the folder `build\deps\win`
* Build all dependencies

#### On Linux:
Open a terminal in the repo folder
*(Optional)* You can use `Clang` compiler instead of `GCC` by running these 2 commands in the current terminal instance
```shell
export CC="clang"
export CXX="clang++"
```
Then run the following
```shell
export CMAKE_GENERATOR="Unix Makefiles"
./third-party/common/linux/premake/premake5 --file=premake5-deps.lua --64-build --32-build --all-ext --all-build --verbose --os=linux gmake2
```
This will:
* Extract all third party dependencies from the folder `third-party` into the folder `build/deps/linux`
* Build all dependencies (32-bit and 64-bit)

---

## **Building the emu**
### On Windows:
Open CMD in the repo folder, then run the following
* For `Visual Studio 2022`
  ```batch
  third-party\common\win\premake\premake5.exe --file=premake5.lua --genproto --os=windows vs2026
  ```
  You can then go to the folder `build\project\vs2026\win` and open the produced `.sln` file in Visual Studio.
  Or, if you prefer to do it from command line, open the `Developer Command Prompt for VS 2026` inside the above folder, then:
  ```batch
  msbuild /nologo /v:n /p:Configuration=release,Platform=Win32 gbe.slnx

  msbuild /nologo /v:n /p:Configuration=release,Platform=x64 gbe.slnx
  ```

* For `MSYS2` **this is currently experimental and will not work due to ABI differences**
  <details>
    <summary>steps</summary>

    ```shell
    ./third-party/common/win/premake/premake5.exe --file=premake5.lua --genproto --os=windows gmake2

    cd ./build/project/gmake2/win
    ```
    *(Optional)* You can use `Clang` compiler instead of `GCC` by running these 2 commands in the current terminal instance
    ```shell
    export CC="clang"
    export CXX="clang++"
    ```
    * 64-bit build (`UCRT64` or `MINGW64`)
      ```shell
      make config=release_x64 -j 8 all
      ```
    * 32-bit build (`MINGW32`)
      ```shell
      make config=release_x86 -j 8 all
      ```
    To see all possible build targets
    ```shell
    make help
    ```

  </details>

This will build a release version of the emu in the folder `build\win\<toolchain>\release`
An example script `build_win_premake.bat` is available, check it out

<br/>

### On Linux:
Open a terminal in the repo folder, then run the following
```shell
./third-party/common/linux/premake/premake5 --file=premake5.lua --genproto --os=linux gmake2
cd ./build/project/gmake2/linux
```
*(Optional)* You can use `Clang` compiler instead of `GCC` by running these 2 commands in the current terminal instance
```shell
export CC="clang"
export CXX="clang++"
```
Then run the following
```shell
make config=release_x86 -j 8 all
make config=release_x64 -j 8 all
```

To see all possible build targets
```shell
make help
```

This will build a release version of the emu in the folder `build/linux/<toolchain>/release`
An example script `build_linux_premake.sh` is available, check it out

---

## **Using Github CI as a builder**

This is really slow and mainly intended for the CI Workflow scripts, but you can use it as another outlet if you can't build locally.
**You have to fork the repo first**.

### Initial setup
In your fork, open the `Settings` tab from the top, then:
* From the left side panel select `Actions` -> `General`
* In the section `Actions permissions` select `Allow all actions and reusable workflows`
* Scroll down, and in the section `Workflow permissions` select `Read and write permissions`
* *(Optional)* In the section `Artifact and log retention`, you can specify the amount of days to keep the build artifacts/archives.
  It is recommended to set a reasonable number like 3-4 days, otherwise you may consume your packages storage if you use Github as a builder frequently, more details here: https://docs.github.com/en/get-started/learning-about-github/githubs-plans

### Manual trigger
1. Go to the `Actions` tab in your fork
2. Select the emu dependencies Workflow (ex: `Emu third-party dependencies (Windows) `) and run it on the **main** branch (ex: `dev`).
   Dependencies not created on the main branch won't be recognized by other branches or subsequent runs
3. Select one of the Workflow scripts from the left side panel, for example `Build all emu variants (Windows)`
3. On the top-right, select `Run workflow` -> select the desired branch (for example `dev`) -> press the button `Run workflow`
4. When it's done, many packages (called build artifacts) will be created for that workflow.
   Make sure to select the workflow again to view its history, then select the last run at the very top to view its artifacts

<br/>

Important note:
---

When you build the dependencies workflows, they will be cached to decrease the build times of the next triggers and avoid unnecessary/wasteful build process.
This will cause a problem if at any time the third-party dependencies were updated, in that case you need to manually delete the cache, in your fork:
1. Go to the `Actions` tab at the top
2. Select `Caches` from the left side panel
3. Delete the corresponding cache

<br/>

---

## ***(Optional)* Packaging**
This step is intended for Github CI/Workflow, but you can create a package locally.

### On Windows:
Open CMD in the repos's directory, then run this script
```batch
package_win.bat <build_folder>
```
`build_folder` is any folder inside `build\win`, for example: `vs2026\release`
The above example will create a `.7z` archive inside `build\package\win\`

### On Linux:
Open bash terminal in the repos's directory, then run this script
```shell
package_linux.sh <build_folder>
```
`build_folder` is any folder inside `build/linux`, for example: `gmake2/release`
The above example will create a compressed `.tar` archive inside `build/package/linux/`
