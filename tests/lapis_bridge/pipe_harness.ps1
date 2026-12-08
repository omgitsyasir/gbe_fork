<#
.SYNOPSIS
  End-to-end test of the Lapis bridge in a built steam_api(64).dll: listens on a named pipe the way Lapis's
  NamedPipeBridge does, drives the DLL through the flat Steam API, and checks the newline-delimited JSON received.

.DESCRIPTION
  Loads the DLL into this PowerShell process, so the process bitness must match the DLL:
   x64: pwsh (or 64-bit Windows PowerShell) with steam_api64.dll
   x86: C:\Windows\SysWOW64\WindowsPowerShell\v1.0\powershell.exe with steam_api.dll
  The DLL can only be initialised once per process: run one scenario per process.

  Scenarios:
   normal  listener up before the game starts
   late    listener starts 1.5 s after the events were queued (tests buffering and reconnect backoff)
   drop    listener closes the first connection after one line (tests reconnect, resend and the repeated
           session.start on the new connection)
   inert   LAPIS_BRIDGE_ENDPOINT unset: nothing may connect
   duplex  listener sends v2 commands (ping, state.sync, achievement.unlock, achievement.reset, overlay.state,
           screenshot.trigger, controller.primary) and checks they are applied without echo, reading callbacks through
           manual dispatch; also uses LAPIS_SAVE_DIR, LAPIS_SUPPRESS_EMULATOR_OVERLAY, LAPIS_UNLOCK_ALL_DLC=0 and
           LAPIS_PRIMARY_CONTROLLER / LAPIS_ISOLATE_CONTROLLER
  The other scenarios also check stat.update dedup and rate limit, presence dedup and cloud.file.

  Exit code 0 when every check passes. All files go to a temporary folder, removed afterwards unless -Keep.

.EXAMPLE
  pwsh -NoProfile -File tests\lapis_bridge\pipe_harness.ps1 -DllPath build\win\vs2022\release\regular\x64\steam_api64.dll
#>
param(
  [Parameter(Mandatory = $true)][string]$DllPath,
  [ValidateSet('normal', 'late', 'drop', 'inert', 'duplex')][string]$Scenario = 'normal',
  [switch]$Keep
)

$ErrorActionPreference = 'Stop'

$DllPath = (Resolve-Path $DllPath).Path
$dllName = [IO.Path]::GetFileName($DllPath)
$is64 = [IntPtr]::Size -eq 8
if (($dllName -eq 'steam_api64.dll') -ne $is64) {
  throw "$dllName can't load into a $(if ($is64) { '64' } else { '32' })-bit process"
}

# ---- sandbox: DLL + steam_settings in a temp folder ----------------------------------------------------------------

$work = Join-Path ([IO.Path]::GetTempPath()) ('lapis-bridge-test-' + [guid]::NewGuid().ToString('N'))
$settingsDir = Join-Path $work 'steam_settings'
$saves = Join-Path $work 'saves'
New-Item -ItemType Directory -Force $settingsDir | Out-Null
Copy-Item $DllPath $work

$utf8 = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText((Join-Path $settingsDir 'achievements.json'), @'
[
 { "name": "ACH_WIN_ONE_GAME", "displayName": "Winner", "description": "Win one game", "hidden": "0" },
 { "name": "ACH_TRAVEL_FAR_ACCUM", "displayName": "Traveller", "description": "Travel far", "hidden": "0" }
]
'@, $utf8)
[IO.File]::WriteAllText((Join-Path $settingsDir 'stats.json'), @'
[
 { "name": "NumGames", "type": "int", "default": "0", "global": "0" },
 { "name": "FeetTraveled", "type": "float", "default": "0", "global": "0" },
 { "name": "AverageSpeed", "type": "avgrate", "default": "0", "global": "0" }
]
'@, $utf8)
[IO.File]::WriteAllText((Join-Path $settingsDir 'configs.main.ini'), "[main::connectivity]`ndisable_networking=1`n", $utf8)

$endpoint = 'lapis-bridge-test-' + [guid]::NewGuid().ToString('N')
$expectedName = "Lapis T$([char]0x00E9)ster"   # non-ASCII on purpose: checks UTF-8 end to end
$expectedId = [uint64]76561197960287930

$env:SteamAppId = '480'
$env:LAPIS_PLAYER_NAME = $expectedName
$env:LAPIS_STEAM_ID = "$expectedId"
$env:LAPIS_LANGUAGE = 'German'
if ($Scenario -eq 'duplex') {
  # the newer name; it wins over LAPIS_REMOTE_STORAGE_DIR, pointed elsewhere to prove it
  $env:LAPIS_SAVE_DIR = $saves
  $env:LAPIS_REMOTE_STORAGE_DIR = Join-Path $work 'wrong-saves'
  $env:LAPIS_SUPPRESS_EMULATOR_OVERLAY = '1'
  $env:LAPIS_UNLOCK_ALL_DLC = '0'
  $env:LAPIS_PRIMARY_CONTROLLER = '045e'
  $env:LAPIS_ISOLATE_CONTROLLER = '1'
} else {
  Remove-Item Env:LAPIS_SAVE_DIR, Env:LAPIS_SUPPRESS_EMULATOR_OVERLAY, Env:LAPIS_UNLOCK_ALL_DLC, Env:LAPIS_PRIMARY_CONTROLLER, Env:LAPIS_ISOLATE_CONTROLLER -ErrorAction SilentlyContinue
  $env:LAPIS_REMOTE_STORAGE_DIR = $saves
}
if ($Scenario -eq 'inert') { Remove-Item Env:LAPIS_BRIDGE_ENDPOINT -ErrorAction SilentlyContinue }
else { $env:LAPIS_BRIDGE_ENDPOINT = $endpoint }

# ---- listener (mirrors Lapis: MaxAllowedServerInstances, byte mode, one reader per client) --------------------------

Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;

public class LapisTestListener
{
  public ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();
  public int Connections;
  private readonly string name;
  private readonly bool dropFirst;
  private readonly object sendLock = new object();
  private NamedPipeServerStream latest;

  // writes one line to the most recent connection
  public bool Send(string line)
  {
    lock (sendLock)
    {
      if (latest == null) return false;
      try
      {
        byte[] bytes = new UTF8Encoding(false).GetBytes(line + "\n");
        latest.Write(bytes, 0, bytes.Length);
        latest.Flush();
        return true;
      }
      catch (Exception) { return false; }
    }
  }

  public LapisTestListener(string name, bool dropFirst) { this.name = name; this.dropFirst = dropFirst; }

  public void Start()
  {
    var t = new Thread(Loop);
    t.IsBackground = true;
    t.Start();
  }

  private void Loop()
  {
    while (true)
    {
      NamedPipeServerStream server = null;
      try
      {
        server = new NamedPipeServerStream(name, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
          PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
        server.WaitForConnection();
        int n = Interlocked.Increment(ref Connections);
        NamedPipeServerStream connected = server;
        server = null;
        lock (sendLock) { latest = connected; }
        var reader = new Thread(delegate () { Read(connected, n); });
        reader.IsBackground = true;
        reader.Start();
      }
      catch (Exception)
      {
        if (server != null) server.Dispose();
        Thread.Sleep(50);
      }
    }
  }

  private void Read(NamedPipeServerStream stream, int connection)
  {
    try
    {
      using (stream)
      using (var reader = new StreamReader(stream, new UTF8Encoding(false)))
      {
        string line;
        while ((line = reader.ReadLine()) != null)
        {
          if (line.Trim().Length == 0) continue;
          Lines.Enqueue(line);
          if (dropFirst && connection == 1) return;
        }
      }
    }
    catch (Exception) { }
  }

  public string[] Snapshot() { return Lines.ToArray(); }
}
'@

# ---- flat Steam API ---------------------------------------------------------------------------------------------------

Add-Type -TypeDefinition (@'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class FlatSteam
{
  const string Dll = "__DLL__";
  const CallingConvention CC = CallingConvention.Cdecl;

  [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)] public static extern IntPtr LoadLibraryW(string path);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_Init();
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_Shutdown();
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_RunCallbacks();
  [DllImport(Dll, CallingConvention = CC)] public static extern int SteamAPI_GetHSteamPipe();
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_ManualDispatch_Init();
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ManualDispatch_GetNextCallback(int pipe, IntPtr msg);
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_ManualDispatch_FreeLastCallback(int pipe);

  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamUser_v023();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamFriends_v018();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamApps_v008();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamUserStats_v013();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamScreenshots_v003();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamRemoteStorage_v016();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamInput_v006();

  [DllImport(Dll, CallingConvention = CC)] public static extern ulong SteamAPI_ISteamUser_GetSteamID(IntPtr self);
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_ISteamFriends_GetPersonaName(IntPtr self);
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_ISteamApps_GetCurrentGameLanguage(IntPtr self);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_SetAchievement(IntPtr self, string name);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_ClearAchievement(IntPtr self, string name);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_GetAchievement(IntPtr self, string name, [MarshalAs(UnmanagedType.I1)] out bool achieved);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_IndicateAchievementProgress(IntPtr self, string name, uint cur, uint max);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_SetStatInt32(IntPtr self, string name, int value);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_SetStatFloat(IntPtr self, string name, float value);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_UpdateAvgRateStat(IntPtr self, string name, float count, double length);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_ResetAllStats(IntPtr self, [MarshalAs(UnmanagedType.I1)] bool achievementsToo);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamFriends_SetRichPresence(IntPtr self, [MarshalAs(UnmanagedType.LPUTF8Str)] string key, [MarshalAs(UnmanagedType.LPUTF8Str)] string value);
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_ISteamFriends_ClearRichPresence(IntPtr self);

  [DllImport(Dll, CallingConvention = CC)] public static extern uint SteamAPI_ISteamScreenshots_WriteScreenshot(IntPtr self, byte[] rgb, uint size, int width, int height);
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_ISteamScreenshots_HookScreenshots(IntPtr self, [MarshalAs(UnmanagedType.I1)] bool hook);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamRemoteStorage_FileWrite(IntPtr self, string name, byte[] data, int size);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamRemoteStorage_FileDelete(IntPtr self, string name);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamApps_BIsDlcInstalled(IntPtr self, uint appId);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamInput_Init(IntPtr self, [MarshalAs(UnmanagedType.I1)] bool explicitRunFrame);
  [DllImport(Dll, CallingConvention = CC)] public static extern int SteamAPI_ISteamInput_GetConnectedControllers(IntPtr self, ulong[] handles);

  public static string Utf8(IntPtr p)
  {
    if (p == IntPtr.Zero) return null;
    int len = 0;
    while (Marshal.ReadByte(p, len) != 0) len++;
    byte[] bytes = new byte[len];
    Marshal.Copy(p, bytes, 0, len);
    return Encoding.UTF8.GetString(bytes);
  }
}
'@).Replace('__DLL__', $dllName)

# ---- run --------------------------------------------------------------------------------------------------------------

$failures = New-Object System.Collections.Generic.List[string]
function Check([bool]$ok, [string]$what) {
  if ($ok) { Write-Host "  PASS  $what" -ForegroundColor Green }
  else { Write-Host "  FAIL  $what" -ForegroundColor Red; $failures.Add($what) }
}

function Wait-Lines([LapisTestListener]$l, [scriptblock]$done, [int]$timeoutMs) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
    if (& $done ($l.Snapshot())) { return $true }
    Start-Sleep -Milliseconds 50
  }
  return $false
}

function Get-Achieved([IntPtr]$stats, [string]$name) {
  $achieved = $false
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_GetAchievement($stats, $name, [ref]$achieved)
  return $achieved
}

# callbacks seen through manual dispatch (duplex only): "<id>" or "<id>:<first byte>"
$callbacks = New-Object System.Collections.Generic.List[string]
$manualDispatch = $false
$callbackMsg = [Runtime.InteropServices.Marshal]::AllocHGlobal(32)

# runs callbacks (which applies queued Lapis commands); under manual dispatch also records the callbacks fired
function Invoke-Callbacks {
  if (-not $manualDispatch) { [FlatSteam]::SteamAPI_RunCallbacks(); return }
  $pipe = [FlatSteam]::SteamAPI_GetHSteamPipe()
  # CallbackMsg_t: int user, int id, uint8* param, int size; the pointer sits at offset 8 on x86 and x64
  while ([FlatSteam]::SteamAPI_ManualDispatch_GetNextCallback($pipe, $callbackMsg)) {
    $id = [Runtime.InteropServices.Marshal]::ReadInt32($callbackMsg, 4)
    $param = [Runtime.InteropServices.Marshal]::ReadIntPtr($callbackMsg, 8)
    $size = [Runtime.InteropServices.Marshal]::ReadInt32($callbackMsg, 8 + [IntPtr]::Size)
    if ($size -gt 0 -and $param -ne [IntPtr]::Zero) { $callbacks.Add("${id}:$([Runtime.InteropServices.Marshal]::ReadByte($param))") }
    else { $callbacks.Add("$id") }
    [FlatSteam]::SteamAPI_ManualDispatch_FreeLastCallback($pipe)
  }
}

# pumps callbacks until $done is true
function Wait-Applied([scriptblock]$done, [int]$timeoutMs) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
    Invoke-Callbacks
    if (& $done) { return $true }
    Start-Sleep -Milliseconds 20
  }
  return $false
}

function Get-EarnedOnDisk([string]$name) {
  $file = Join-Path $saves '480\achievements.json'
  if (-not (Test-Path $file)) { return $null }
  $json = Get-Content -Raw $file | ConvertFrom-Json
  $entry = $json.PSObject.Properties[$name]
  if ($null -eq $entry) { return $false }
  return [bool]$entry.Value.earned
}

Write-Host "Lapis bridge pipe test: $dllName ($(if ($is64) { 'x64' } else { 'x86' })), scenario '$Scenario'"
Write-Host "  endpoint \\.\pipe\$endpoint, sandbox $work"

$listener = New-Object LapisTestListener($endpoint, ($Scenario -eq 'drop'))
if ($Scenario -ne 'late') { $listener.Start() }

try {
  if ([FlatSteam]::LoadLibraryW((Join-Path $work $dllName)) -eq [IntPtr]::Zero) { throw "LoadLibrary failed" }
  Check ([FlatSteam]::SteamAPI_Init()) 'SteamAPI_Init'

  $user = [FlatSteam]::SteamAPI_SteamUser_v023()
  $friends = [FlatSteam]::SteamAPI_SteamFriends_v018()
  $apps = [FlatSteam]::SteamAPI_SteamApps_v008()
  $stats = [FlatSteam]::SteamAPI_SteamUserStats_v013()
  $shots = [FlatSteam]::SteamAPI_SteamScreenshots_v003()
  $remote = [FlatSteam]::SteamAPI_SteamRemoteStorage_v016()
  $steamInput = [FlatSteam]::SteamAPI_SteamInput_v006()

  # environment overrides
  Check ([FlatSteam]::Utf8([FlatSteam]::SteamAPI_ISteamFriends_GetPersonaName($friends)) -eq $expectedName) 'LAPIS_PLAYER_NAME overrides GetPersonaName'
  Check ([FlatSteam]::SteamAPI_ISteamUser_GetSteamID($user) -eq $expectedId) 'LAPIS_STEAM_ID overrides GetSteamID'
  Check ([FlatSteam]::Utf8([FlatSteam]::SteamAPI_ISteamApps_GetCurrentGameLanguage($apps)) -eq 'german') 'LAPIS_LANGUAGE overrides GetCurrentGameLanguage (lower-cased)'
  if ($Scenario -eq 'duplex') {
    Check (-not [FlatSteam]::SteamAPI_ISteamApps_BIsDlcInstalled($apps, 12345)) 'LAPIS_UNLOCK_ALL_DLC=0 locks DLC'
  } else {
    Check ([FlatSteam]::SteamAPI_ISteamApps_BIsDlcInstalled($apps, 12345)) 'without LAPIS_UNLOCK_ALL_DLC every DLC stays unlocked'
  }

  if ($Scenario -eq 'drop') {
    # let session.start go alone, so the listener's drop loses nothing else
    $null = Wait-Lines $listener { param($s) $s.Count -ge 1 } 3000
    Start-Sleep -Milliseconds 300
  }

  if ($Scenario -eq 'duplex') {
    [FlatSteam]::SteamAPI_ManualDispatch_Init()
    $manualDispatch = $true
    Check (Wait-Lines $listener { param($s) $s.Count -ge 1 } 5000) 'session.start arrives'

    $sw = [Diagnostics.Stopwatch]::StartNew()
    Check ($listener.Send('{"v":2,"type":"ping"}')) 'listener sends ping'
    Check (Wait-Lines $listener { param($s) @($s | Where-Object { $_ -like '*"pong"*' }).Count -ge 1 } 2000) "pong answers ping without RunCallbacks ($($sw.ElapsedMilliseconds) ms)"

    # garbage, wrong version and unknown types are ignored
    $null = $listener.Send('not json')
    $null = $listener.Send('{"v":1,"type":"achievement.unlock","apiName":"ACH_WIN_ONE_GAME"}')
    $null = $listener.Send('{"v":2,"type":"something.else","apiName":"ACH_WIN_ONE_GAME"}')
    $null = $listener.Send('{"v":2,"type":"state.sync","unlocked":["ACH_WIN_ONE_GAME", 5, "", "NOT_DEFINED"]}')
    Check (Wait-Applied { Get-Achieved $stats 'ACH_WIN_ONE_GAME' } 3000) 'state.sync unlocks ACH_WIN_ONE_GAME'
    Check (-not (Get-Achieved $stats 'ACH_TRAVEL_FAR_ACCUM')) 'state.sync leaves unlisted achievements alone'
    Check ((Get-EarnedOnDisk 'ACH_WIN_ONE_GAME') -eq $true) 'state.sync persisted to achievements.json'

    $null = $listener.Send('{"v":2,"type":"achievement.unlock","apiName":"ACH_TRAVEL_FAR_ACCUM"}')
    Check (Wait-Applied { Get-Achieved $stats 'ACH_TRAVEL_FAR_ACCUM' } 3000) 'achievement.unlock unlocks ACH_TRAVEL_FAR_ACCUM'
    Check ((Get-EarnedOnDisk 'ACH_TRAVEL_FAR_ACCUM') -eq $true) 'achievement.unlock persisted to achievements.json'

    $null = $listener.Send('{"v":2,"type":"achievement.reset","apiName":"ACH_WIN_ONE_GAME"}')
    Check (Wait-Applied { -not (Get-Achieved $stats 'ACH_WIN_ONE_GAME') } 3000) 'achievement.reset clears ACH_WIN_ONE_GAME'
    Check ((Get-Achieved $stats 'ACH_TRAVEL_FAR_ACCUM')) 'achievement.reset leaves the other achievement'
    Check ((Get-EarnedOnDisk 'ACH_WIN_ONE_GAME') -eq $false) 'achievement.reset persisted to achievements.json'

    $null = $listener.Send('{"v":2,"type":"achievement.unlock","apiName":"ACH_WIN_ONE_GAME"}')
    $null = $listener.Send('{"v":2,"type":"achievement.reset","apiName":"*"}')
    Check (Wait-Applied { -not (Get-Achieved $stats 'ACH_WIN_ONE_GAME') -and -not (Get-Achieved $stats 'ACH_TRAVEL_FAR_ACCUM') } 3000) 'achievement.reset "*" clears every achievement'
    Check ((Get-EarnedOnDisk 'ACH_WIN_ONE_GAME') -eq $false -and (Get-EarnedOnDisk 'ACH_TRAVEL_FAR_ACCUM') -eq $false) 'achievement.reset "*" persisted to achievements.json'

    # overlay.state fires GameOverlayActivated_t (k_iCallback 331, first byte m_bActive); a non-boolean is ignored
    $null = $listener.Send('{"v":2,"type":"overlay.state","active":"yes"}')
    $null = $listener.Send('{"v":2,"type":"overlay.state","active":true}')
    $null = $listener.Send('{"v":2,"type":"overlay.state","active":false}')
    Check (Wait-Applied { @($callbacks | Where-Object { $_ -like '331:*' }).Count -ge 2 } 3000) 'overlay.state fires GameOverlayActivated_t'
    Invoke-Callbacks
    $overlay = @($callbacks | Where-Object { $_ -like '331:*' })
    Check (($overlay -join ',') -eq '331:1,331:0') "GameOverlayActivated_t m_bActive follows the commands ($($overlay -join ', '))"

    # screenshot.trigger with screenshots hooked by the game fires ScreenshotRequested_t (2302)
    [FlatSteam]::SteamAPI_ISteamScreenshots_HookScreenshots($shots, $true)
    $null = $listener.Send('{"v":2,"type":"screenshot.trigger"}')
    Check (Wait-Applied { @($callbacks | Where-Object { $_ -like '2302*' }).Count -ge 1 } 3000) 'screenshot.trigger fires ScreenshotRequested_t'

    # controller.primary: bad fields are ignored; with no pad matching (or none at all) isolation hides every pad
    $null = [FlatSteam]::SteamAPI_ISteamInput_Init($steamInput, $false)
    $handles = New-Object UInt64[] 16
    $null = $listener.Send('{"v":2,"type":"controller.primary","index":"x","isolate":1}')
    $null = $listener.Send('{"v":2,"type":"controller.primary","match":"no-such-pad-zzzz","isolate":true}')
    $null = $listener.Send('{"v":2,"type":"ping"}')
    $null = Wait-Lines $listener { param($s) @($s | Where-Object { $_ -like '*"pong"*' }).Count -ge 2 } 2000
    Check ([FlatSteam]::SteamAPI_ISteamInput_GetConnectedControllers($steamInput, $handles) -eq 0) 'controller.primary isolation with no matching pad hides every controller'
    $null = $listener.Send('{"v":2,"type":"controller.primary","index":null,"isolate":false}')
    $null = $listener.Send('{"v":2,"type":"ping"}')
    $null = Wait-Lines $listener { param($s) @($s | Where-Object { $_ -like '*"pong"*' }).Count -ge 3 } 2000
    $count = [FlatSteam]::SteamAPI_ISteamInput_GetConnectedControllers($steamInput, $handles)
    Write-Host "  info  $count physical XInput controller(s) visible after clearing the pin"

    # the game's own unlock is still reported: muting is limited to applying commands
    $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetAchievement($stats, 'ACH_TRAVEL_FAR_ACCUM')
    Check (Wait-Lines $listener { param($s) @($s | Where-Object { $_ -like '*"achievement.unlocked"*' }).Count -ge 1 } 3000) "the game's own unlock is still reported"
  } else {
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetAchievement($stats, 'ACH_WIN_ONE_GAME')
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetAchievement($stats, 'ACH_WIN_ONE_GAME') # repeat: no second event
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_IndicateAchievementProgress($stats, 'ACH_TRAVEL_FAR_ACCUM', 3, 10)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_ClearAchievement($stats, 'ACH_WIN_ONE_GAME')
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetStatInt32($stats, 'NumGames', 5)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetStatInt32($stats, 'NumGames', 5) # unchanged: no event
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetStatFloat($stats, 'FeetTraveled', 12.5)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_UpdateAvgRateStat($stats, 'AverageSpeed', 10, 2.0)
  foreach ($n in 6..40) { $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetStatInt32($stats, 'NumGames', $n) } # per-frame spam: only 40 goes out
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_ResetAllStats($stats, $true)
  $null = [FlatSteam]::SteamAPI_ISteamFriends_SetRichPresence($friends, 'status', "In menu $([char]0x2014) $expectedName")
  $null = [FlatSteam]::SteamAPI_ISteamFriends_SetRichPresence($friends, 'status', [NullString]::Value) # NULL removes the key
  $null = [FlatSteam]::SteamAPI_ISteamFriends_ClearRichPresence($friends)
  $null = [FlatSteam]::SteamAPI_ISteamFriends_ClearRichPresence($friends) # repeat: no event
  $save = [Text.Encoding]::UTF8.GetBytes('lapis save data')
  Check ([FlatSteam]::SteamAPI_ISteamRemoteStorage_FileWrite($remote, 'slot1.sav', $save, $save.Length)) 'FileWrite'
  Check ([FlatSteam]::SteamAPI_ISteamRemoteStorage_FileDelete($remote, 'slot1.sav')) 'FileDelete'
  $null = [FlatSteam]::SteamAPI_ISteamRemoteStorage_FileDelete($remote, 'never-written.sav') # fails: no event
  $rgb = New-Object byte[] (4 * 4 * 3)
  Check ([FlatSteam]::SteamAPI_ISteamScreenshots_WriteScreenshot($shots, $rgb, [uint32]$rgb.Length, 4, 4) -ne 0) 'WriteScreenshot'
  }

  if ($Scenario -eq 'late') {
    Start-Sleep -Milliseconds 1500
    $listener.Start()
  }

  if ($Scenario -eq 'duplex') {
    # nothing more to wait for
  } elseif ($Scenario -ne 'inert') {
    $arrived = Wait-Lines $listener { param($s) @($s | Where-Object { $_ -like '*"screenshot.saved"*' }).Count -ge 1 } 10000
    Check $arrived 'events arrive before SteamAPI_Shutdown'
  } else {
    Start-Sleep -Milliseconds 500
  }

  [FlatSteam]::SteamAPI_Shutdown()
  if ($Scenario -ne 'inert') {
    Check (Wait-Lines $listener { param($s) @($s | Where-Object { $_ -like '*"session.end"*' }).Count -ge 1 } 3000) 'session.end flushed by SteamAPI_Shutdown'
  }

  # ---- checks on the wire -------------------------------------------------------------------------------------------

  $lines = $listener.Snapshot()
  Write-Host ''
  Write-Host "Received $($lines.Count) line(s) over $($listener.Connections) connection(s):"
  $lines | ForEach-Object { Write-Host "  $_" }
  Write-Host ''

  if ($Scenario -eq 'inert') {
    Check ($listener.Connections -eq 0 -and $lines.Count -eq 0) 'no endpoint: the bridge stays inert'
  } else {
    $events = @()
    $parsed = $true
    foreach ($line in $lines) {
      try { $events += ($line | ConvertFrom-Json) } catch { $parsed = $false }
    }
    Check $parsed 'every line is a JSON object'
    Check (@($events | Where-Object { $_.v -ne 2 -or $_.appId -ne 480 -or -not $_.ts -or -not $_.pid }).Count -eq 0) 'envelope: v=2, appId=480, ts, pid on every line'

    $types = @($events | ForEach-Object { $_.type })
    if ($Scenario -eq 'duplex') {
      $expected = @('session.start', 'pong', 'pong', 'pong', 'achievement.unlocked', 'session.end')
    } else {
      $expected = @('session.start', 'achievement.unlocked', 'achievement.progress', 'achievement.cleared',
        'stat.update', 'stat.update', 'stat.update', 'stat.update', 'stats.reset', 'presence.update', 'presence.clear',
        'presence.clear', 'cloud.file', 'cloud.file', 'screenshot.saved', 'session.end')
      # a new connection starts with session.start again
      if ($Scenario -eq 'drop') { $expected = @('session.start') + $expected }
    }
    Check (($types -join ',') -eq ($expected -join ',')) "event order: $($expected -join ', ')"

    $start = $events | Where-Object { $_.type -eq 'session.start' } | Select-Object -First 1
    Check ($start.data.steamId -eq "$expectedId" -and $start.data.playerName -eq $expectedName -and $start.data.language -eq 'german') 'session.start carries the overridden identity (SteamID64 as a string)'

    if ($Scenario -eq 'duplex') {
      $unlock = $events | Where-Object { $_.type -eq 'achievement.unlocked' } | Select-Object -First 1
      Check ($unlock.apiName -eq 'ACH_TRAVEL_FAR_ACCUM') 'only the game''s own unlock went up the pipe (no echo of Lapis commands)'
    } else {
    $unlock = $events | Where-Object { $_.type -eq 'achievement.unlocked' } | Select-Object -First 1
    Check ($unlock.apiName -eq 'ACH_WIN_ONE_GAME' -and $unlock.unlockedAt -gt 1700000000 -and $unlock.data.unlocked -eq $true) 'achievement.unlocked has top-level apiName/unlockedAt for Lapis default mappings'
    Check (@($events | Where-Object { $null -ne $_.PSObject.Properties['apiName'] }).Count -eq 1) 'only the unlock line has a top-level apiName (Lapis maps every such line as an unlock)'

    $progress = $events | Where-Object { $_.type -eq 'achievement.progress' } | Select-Object -First 1
    Check ($progress.data.apiName -eq 'ACH_TRAVEL_FAR_ACCUM' -and $progress.data.current -eq 3 -and $progress.data.max -eq 10) 'achievement.progress current/max'

    $statValues = @($events | Where-Object { $_.type -eq 'stat.update' } | ForEach-Object { "$($_.data.name)=$($_.data.statType):$([double]$_.data.value)" })
    Check (($statValues -join ',') -eq 'numgames=int:5,feettraveled=float:12.5,averagespeed=avgrate:5,numgames=int:40') "stat.update deduplicated and rate-limited ($($statValues -join ', '))"

    $presence = $events | Where-Object { $_.type -eq 'presence.update' } | Select-Object -First 1
    Check ($presence.data.key -eq 'status' -and $presence.data.value -eq "In menu $([char]0x2014) $expectedName") 'presence.update key/value (UTF-8)'
    $clears = @($events | Where-Object { $_.type -eq 'presence.clear' })
    Check ($clears.Count -eq 2 -and $clears[0].data.key -eq 'status' -and $null -eq $clears[1].data.PSObject.Properties['key']) 'presence.clear: one key, then everything once'

    $cloud = @($events | Where-Object { $_.type -eq 'cloud.file' } | ForEach-Object { "$($_.data.op):$($_.data.path):$($_.data.bytes)" })
    Check (($cloud -join ',') -eq "write:slot1.sav:$($save.Length),delete:slot1.sav:") "cloud.file write/delete ($($cloud -join ', '))"

    $shot = $events | Where-Object { $_.type -eq 'screenshot.saved' } | Select-Object -First 1
    Check ($shot.data.file -like '*.png' -and $shot.data.width -eq 4 -and $shot.data.height -eq 4) 'screenshot.saved file/width/height'

    if ($Scenario -eq 'drop') { Check ($listener.Connections -ge 2) 'reconnected after the listener dropped the pipe' }
    }
  }

  # the save root override moved the save root
  $saveVar = if ($Scenario -eq 'duplex') { 'LAPIS_SAVE_DIR' } else { 'LAPIS_REMOTE_STORAGE_DIR' }
  Check (Test-Path (Join-Path $saves '480\achievements.json')) "${saveVar}: achievements.json under the override"
  if ($Scenario -eq 'duplex') {
    Check (-not (Test-Path (Join-Path $work 'wrong-saves'))) 'LAPIS_SAVE_DIR wins over LAPIS_REMOTE_STORAGE_DIR'
  } else {
    Check (@(Get-ChildItem (Join-Path $saves '480\screenshots') -Filter *.png -ErrorAction SilentlyContinue).Count -eq 1) "${saveVar}: screenshot under the override"
  }
}
finally {
  [Runtime.InteropServices.Marshal]::FreeHGlobal($callbackMsg)
  if (-not $Keep) { Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($failures.Count -eq 0) { Write-Host "ALL CHECKS PASSED ($Scenario)" -ForegroundColor Green; exit 0 }
Write-Host "$($failures.Count) CHECK(S) FAILED ($Scenario)" -ForegroundColor Red
exit 1
