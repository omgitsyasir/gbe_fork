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
   drop    listener closes the first connection after one line (tests reconnect and resend)
   inert   LAPIS_BRIDGE_ENDPOINT unset: nothing may connect

  Exit code 0 when every check passes. All files go to a temporary folder, removed afterwards unless -Keep.

.EXAMPLE
  pwsh -NoProfile -File tests\lapis_bridge\pipe_harness.ps1 -DllPath build\win\vs2022\release\regular\x64\steam_api64.dll
#>
param(
  [Parameter(Mandatory = $true)][string]$DllPath,
  [ValidateSet('normal', 'late', 'drop', 'inert')][string]$Scenario = 'normal',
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
$env:LAPIS_REMOTE_STORAGE_DIR = $saves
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

  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamUser_v023();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamFriends_v018();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamApps_v008();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamUserStats_v013();
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_SteamScreenshots_v003();

  [DllImport(Dll, CallingConvention = CC)] public static extern ulong SteamAPI_ISteamUser_GetSteamID(IntPtr self);
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_ISteamFriends_GetPersonaName(IntPtr self);
  [DllImport(Dll, CallingConvention = CC)] public static extern IntPtr SteamAPI_ISteamApps_GetCurrentGameLanguage(IntPtr self);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_SetAchievement(IntPtr self, string name);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_ClearAchievement(IntPtr self, string name);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_IndicateAchievementProgress(IntPtr self, string name, uint cur, uint max);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_SetStatInt32(IntPtr self, string name, int value);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_SetStatFloat(IntPtr self, string name, float value);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_UpdateAvgRateStat(IntPtr self, string name, float count, double length);
  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamUserStats_ResetAllStats(IntPtr self, [MarshalAs(UnmanagedType.I1)] bool achievementsToo);

  [DllImport(Dll, CallingConvention = CC)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamFriends_SetRichPresence(IntPtr self, [MarshalAs(UnmanagedType.LPUTF8Str)] string key, [MarshalAs(UnmanagedType.LPUTF8Str)] string value);
  [DllImport(Dll, CallingConvention = CC)] public static extern void SteamAPI_ISteamFriends_ClearRichPresence(IntPtr self);

  [DllImport(Dll, CallingConvention = CC)] public static extern uint SteamAPI_ISteamScreenshots_WriteScreenshot(IntPtr self, byte[] rgb, uint size, int width, int height);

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

  # environment overrides
  Check ([FlatSteam]::Utf8([FlatSteam]::SteamAPI_ISteamFriends_GetPersonaName($friends)) -eq $expectedName) 'LAPIS_PLAYER_NAME overrides GetPersonaName'
  Check ([FlatSteam]::SteamAPI_ISteamUser_GetSteamID($user) -eq $expectedId) 'LAPIS_STEAM_ID overrides GetSteamID'
  Check ([FlatSteam]::Utf8([FlatSteam]::SteamAPI_ISteamApps_GetCurrentGameLanguage($apps)) -eq 'german') 'LAPIS_LANGUAGE overrides GetCurrentGameLanguage (lower-cased)'

  if ($Scenario -eq 'drop') {
    # let session.start go alone, so the listener's drop loses nothing else
    $null = Wait-Lines $listener { param($s) $s.Count -ge 1 } 3000
    Start-Sleep -Milliseconds 300
  }

  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetAchievement($stats, 'ACH_WIN_ONE_GAME')
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetAchievement($stats, 'ACH_WIN_ONE_GAME') # repeat: no second event
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_IndicateAchievementProgress($stats, 'ACH_TRAVEL_FAR_ACCUM', 3, 10)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_ClearAchievement($stats, 'ACH_WIN_ONE_GAME')
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetStatInt32($stats, 'NumGames', 5)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_SetStatFloat($stats, 'FeetTraveled', 12.5)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_UpdateAvgRateStat($stats, 'AverageSpeed', 10, 2.0)
  $null = [FlatSteam]::SteamAPI_ISteamUserStats_ResetAllStats($stats, $true)
  $null = [FlatSteam]::SteamAPI_ISteamFriends_SetRichPresence($friends, 'status', "In menu $([char]0x2014) $expectedName")
  $null = [FlatSteam]::SteamAPI_ISteamFriends_SetRichPresence($friends, 'status', [NullString]::Value) # NULL removes the key
  $null = [FlatSteam]::SteamAPI_ISteamFriends_ClearRichPresence($friends)
  $rgb = New-Object byte[] (4 * 4 * 3)
  Check ([FlatSteam]::SteamAPI_ISteamScreenshots_WriteScreenshot($shots, $rgb, [uint32]$rgb.Length, 4, 4) -ne 0) 'WriteScreenshot'

  if ($Scenario -eq 'late') {
    Start-Sleep -Milliseconds 1500
    $listener.Start()
  }

  if ($Scenario -ne 'inert') {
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
    Check (@($events | Where-Object { $_.v -ne 1 -or $_.appId -ne 480 -or -not $_.ts -or -not $_.pid }).Count -eq 0) 'envelope: v=1, appId=480, ts, pid on every line'

    $types = @($events | ForEach-Object { $_.type })
    $expected = @('session.start', 'achievement.unlocked', 'achievement.progress', 'achievement.cleared',
      'stats.set', 'stats.set', 'stats.set', 'stats.reset', 'presence.set', 'presence.cleared', 'presence.cleared',
      'screenshot.saved', 'session.end')
    Check (($types -join ',') -eq ($expected -join ',')) "event order: $($expected -join ', ')"

    $start = $events | Where-Object { $_.type -eq 'session.start' } | Select-Object -First 1
    Check ($start.data.steamId -eq "$expectedId" -and $start.data.playerName -eq $expectedName -and $start.data.language -eq 'german') 'session.start carries the overridden identity (SteamID64 as a string)'

    $unlock = $events | Where-Object { $_.type -eq 'achievement.unlocked' } | Select-Object -First 1
    Check ($unlock.apiName -eq 'ACH_WIN_ONE_GAME' -and $unlock.unlockedAt -gt 1700000000 -and $unlock.data.unlocked -eq $true) 'achievement.unlocked has top-level apiName/unlockedAt for Lapis default mappings'
    Check (@($events | Where-Object { $null -ne $_.PSObject.Properties['apiName'] }).Count -eq 1) 'only the unlock line has a top-level apiName (Lapis maps every such line as an unlock)'

    $progress = $events | Where-Object { $_.type -eq 'achievement.progress' } | Select-Object -First 1
    Check ($progress.data.apiName -eq 'ACH_TRAVEL_FAR_ACCUM' -and $progress.data.current -eq 3 -and $progress.data.max -eq 10) 'achievement.progress current/max'

    $statValues = @($events | Where-Object { $_.type -eq 'stats.set' } | ForEach-Object { "$($_.data.name)=$($_.data.statType):$([double]$_.data.value)" })
    Check (($statValues -join ',') -eq 'numgames=int:5,feettraveled=float:12.5,averagespeed=avgrate:5') "stats.set values ($($statValues -join ', '))"

    $presence = $events | Where-Object { $_.type -eq 'presence.set' } | Select-Object -First 1
    Check ($presence.data.key -eq 'status' -and $presence.data.value -eq "In menu $([char]0x2014) $expectedName") 'presence.set key/value (UTF-8)'

    $shot = $events | Where-Object { $_.type -eq 'screenshot.saved' } | Select-Object -First 1
    Check ($shot.data.file -like '*.png' -and $shot.data.width -eq 4 -and $shot.data.height -eq 4) 'screenshot.saved file/width/height'

    if ($Scenario -eq 'drop') { Check ($listener.Connections -ge 2) 'reconnected after the listener dropped the pipe' }
  }

  # LAPIS_REMOTE_STORAGE_DIR moved the save root
  Check (Test-Path (Join-Path $saves '480\achievements.json')) 'LAPIS_REMOTE_STORAGE_DIR: achievements.json under the override'
  Check (@(Get-ChildItem (Join-Path $saves '480\screenshots') -Filter *.png -ErrorAction SilentlyContinue).Count -eq 1) 'LAPIS_REMOTE_STORAGE_DIR: screenshot under the override'
}
finally {
  if (-not $Keep) { Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($failures.Count -eq 0) { Write-Host "ALL CHECKS PASSED ($Scenario)" -ForegroundColor Green; exit 0 }
Write-Host "$($failures.Count) CHECK(S) FAILED ($Scenario)" -ForegroundColor Red
exit 1
