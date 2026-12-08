<# : -- Batch launcher. Everything after the closing comment marker below is PowerShell. --
@echo off
setlocal DisableDelayedExpansion
title Hadoop + Java installer for Windows
set "HI_SELF=%~f0"
set "HI_ARGS=%*"
fltmc >nul 2>&1 && goto :run
if /i "%~1"=="__elevated" (
  echo ERROR: administrator rights could not be obtained. Right-click the file and choose "Run as administrator".
  pause
  exit /b 1
)
echo Requesting administrator rights - please accept the Windows UAC prompt...
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath $env:HI_SELF -ArgumentList ('__elevated ' + $env:HI_ARGS).Trim() -Verb RunAs } catch { Write-Host 'Elevation was cancelled.' -ForegroundColor Red; exit 1 }"
if errorlevel 1 pause
exit /b
:run
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText($env:HI_SELF))"
set "HI_RC=%errorlevel%"
echo.
pause
exit /b %HI_RC%
#>

# =============================================================================
#  Hadoop + Java single-node installer for Windows 11 (PowerShell 5.1 part)
#
#  Usage:   install-hadoop.cmd              install / repair + self-test
#           install-hadoop.cmd uninstall    remove everything this script added
#
#  Follows the GeeksforGeeks "single node cluster Hadoop on Windows" guide:
#    Java in C:\Java, Hadoop in C:\hadoop-<version>, JAVA_HOME / HADOOP_HOME /
#    PATH, core/hdfs/mapred/yarn-site.xml, hadoop-env.cmd, data\namenode +
#    data\datanode folders, hdfs namenode -format, start-all.cmd, web UIs.
#  It also adds what the guide leaves out but Hadoop 3 on Windows needs
#  (winutils.exe + hadoop.dll, MapReduce classpath) and runs a self-test.
#
#  Re-running is safe: finished steps are detected and skipped, the self-test
#  runs again every time.
# =============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is 10x slower with a progress bar

# ------------------------------- settings ------------------------------------
$HadoopVersion = '3.3.6'
$JavaMajor     = 8          # Hadoop 3.3.x runs best on Java 8 under Windows
$HadoopHome    = "C:\hadoop-$HadoopVersion"     # guide: C:\hadoop-<version>
$JavaTarget    = 'C:\Java'                      # guide: JAVA_HOME = C:\Java
$WorkDir       = 'C:\hadoop-installer'          # downloads + installer logs only

$HadoopTgz     = "hadoop-$HadoopVersion.tar.gz"
$HadoopUrls    = @(
    "https://dlcdn.apache.org/hadoop/common/hadoop-$HadoopVersion/$HadoopTgz",
    "https://archive.apache.org/dist/hadoop/common/hadoop-$HadoopVersion/$HadoopTgz")
$HadoopShaUrls = @(
    "https://downloads.apache.org/hadoop/common/hadoop-$HadoopVersion/$HadoopTgz.sha512",
    "https://archive.apache.org/dist/hadoop/common/hadoop-$HadoopVersion/$HadoopTgz.sha512")

# Windows native helpers built for this exact Hadoop version (pinned by SHA-256)
$WinutilsBase  = "https://raw.githubusercontent.com/cdarlint/winutils/master/hadoop-$HadoopVersion/bin"
$WinutilsFiles = [ordered]@{
    'winutils.exe' = '496a591eb1e67df2a620f710d529ba6ddfe1c19149e6647cc4e320bb0efd8553'
    'hadoop.dll'   = 'd7ab36a68518748cef142be2da5069b4c763c2cd764c1d2e6ac48c7200405be3'
}

$JavaApiUrl    = "https://api.adoptium.net/v3/assets/latest/$JavaMajor/hotspot?architecture=x64&image_type=jdk&os=windows&vendor=eclipse"
# Used only if the Adoptium API cannot be reached
$JavaFallback  = @{
    Name   = 'OpenJDK8U-jdk_x64_windows_hotspot_8u514b01.zip'
    Url    = 'https://github.com/adoptium/temurin8-binaries/releases/download/jdk8u514-b01/OpenJDK8U-jdk_x64_windows_hotspot_8u514b01.zip'
    Sha256 = 'c26f8d03fdebd096851fd1affedf1bffea065073931caa898ea4af64d06e8a47'
}
$VcRedistUrl   = 'https://aka.ms/vs/17/release/vc_redist.x64.exe'

# ------------------------------- derived -------------------------------------
$ConfDir     = Join-Path $HadoopHome 'etc\hadoop'
$DataDir     = Join-Path $HadoopHome 'data'      # guide: data\namenode + data\datanode
$NameDir     = Join-Path $DataDir 'namenode'
$DataNodeDir = Join-Path $DataDir 'datanode'
$DownloadDir = Join-Path $WorkDir 'downloads'
$LogRoot     = Join-Path $WorkDir 'logs'
$JavaMarker  = '.installed-by-hadoop-installer'
$RunStamp    = Get-Date -Format 'yyyyMMdd-HHmmss'
$RunLogDir   = Join-Path $LogRoot "run-$RunStamp"
$ScriptDir   = if ($env:HI_SELF) { Split-Path -Parent $env:HI_SELF } else { (Get-Location).Path }
$Sys32       = Join-Path $env:SystemRoot 'System32'
$TarExe      = Join-Path $Sys32 'tar.exe'      # full path: Git's GNU tar on PATH breaks on "C:\"
$CurlExe     = Join-Path $Sys32 'curl.exe'
$FwGroup     = 'Hadoop Installer'

$Mode = 'install'
$argTokens = @(("$env:HI_ARGS" -split '\s+') | Where-Object { $_ -and $_ -ne '__elevated' })
if ($argTokens.Count -gt 0) { $Mode = $argTokens[0].TrimStart('-', '/').ToLower() }

$script:JavaHome    = $null
$script:StepNo      = 0
$script:Warnings    = New-Object System.Collections.ArrayList
$script:TestResults = New-Object System.Collections.ArrayList
$script:Ports       = [ordered]@{
    NameNodeRpc        = 9000
    NameNodeHttp       = 9870
    SecondaryNameNode  = 9868
    DataNode           = 9866
    DataNodeHttp       = 9864
    DataNodeIpc        = 9867
    RmScheduler        = 8030
    RmTracker          = 8031
    ResourceManager    = 8032
    RmAdmin            = 8033
    RmWeb              = 8088
    NmLocalizer        = 8040
    NmWeb              = 8042
    Shuffle            = 13562
}
$script:DefaultPorts = [ordered]@{}
foreach ($k in $script:Ports.Keys) { $script:DefaultPorts[$k] = $script:Ports[$k] }

# ------------------------------- known problems ------------------------------
$KnownProblems = @(
    @{ P = 'Incompatible clusterIDs';
       H = 'DataNode storage belongs to an older NameNode format. Fix: delete ' + $DataNodeDir + ' and start again (the installer does this automatically).' },
    @{ P = 'BindException|Address already in use|forbidden by its access permissions';
       H = 'A port is in use or reserved by Windows (Hyper-V / WSL / Docker reserve port ranges). Check with: netsh interface ipv4 show excludedportrange protocol=tcp . Re-running this installer picks free ports automatically.' },
    @{ P = 'UnsatisfiedLinkError|NativeIO\$Windows';
       H = 'hadoop.dll could not be loaded. Install the Microsoft Visual C++ 2015-2022 x64 runtime and make sure no other hadoop.dll (e.g. in C:\Windows\System32) from another Hadoop version shadows it.' },
    @{ P = 'Could not locate.*winutils|winutils\.exe.*(not found|cannot find)';
       H = 'winutils.exe was not found. HADOOP_HOME must be ' + $HadoopHome + ' and winutils.exe must be in its bin folder. Open a NEW terminal so the updated variables apply.' },
    @{ P = '-1073741515|0xc0000135|VCRUNTIME140|MSVCR\d+\.dll';
       H = 'A Visual C++ runtime DLL is missing. Install https://aka.ms/vs/17/release/vc_redist.x64.exe and retry.' },
    @{ P = '-1073741701|0xc000007b';
       H = 'A 32-bit/64-bit DLL mismatch (0xc000007b). Another hadoop.dll or a 32-bit Java may be on PATH ahead of this installation.' },
    @{ P = 'UnsupportedClassVersionError|has been compiled by a more recent version';
       H = 'A different Java version is being used. JAVA_HOME must be ' + $JavaTarget + ' (Java 8). Open a NEW terminal.' },
    @{ P = 'InconsistentFSStateException|NameNode is not formatted|NotFormatted';
       H = 'NameNode metadata is missing or damaged. Fix: hdfs namenode -format (the installer does this automatically if needed).' },
    @{ P = 'A required privilege is not held|CreateSymbolicLink error|error \(1314\)';
       H = 'YARN needs the right to create symbolic links. The installer granted it to your account; sign out and back in, or start YARN from an Administrator terminal.' },
    @{ P = 'OutOfMemoryError|Could not reserve enough space|Insufficient memory|Cannot allocate memory';
       H = 'Not enough free RAM. Close other programs and try again.' },
    @{ P = 'local-dirs.*(bad|full)|disks? (are |is )?(bad|full)|unhealthy';
       H = 'NodeManager reports a bad/full disk (YARN refuses to run when a disk is almost full). Free up disk space on the install drive.' },
    @{ P = 'JAVA_HOME is incorrectly set|JAVA_HOME.*not set';
       H = 'JAVA_HOME is wrong. It must be ' + $JavaTarget + ' (paths with spaces such as "C:\Program Files" do not work with Hadoop).' },
    @{ P = 'The input line is too long';
       H = 'The install path is too long for cmd.exe. Keep Hadoop in a short folder such as C:\hadoop-3.3.6.' },
    @{ P = 'Could not find or load main class|NoClassDefFoundError|ClassNotFoundException';
       H = 'Java could not find Hadoop classes. Usually a broken extraction or wrong HADOOP_HOME. Re-run the installer.' },
    @{ P = 'AccessDeniedException|Access is denied|Permission denied';
       H = 'Windows denied access to a file. Close any open Hadoop windows, check that antivirus is not locking ' + $HadoopHome + ', and re-run as Administrator.' },
    @{ P = 'SafeModeException|in safe mode';
       H = 'NameNode is in safe mode. Wait a minute or run: hdfs dfsadmin -safemode leave' },
    @{ P = 'UnknownHostException|Does not contain a valid host:port';
       H = 'A host name could not be resolved. Make sure "localhost" resolves (check C:\Windows\System32\drivers\etc\hosts).' },
    @{ P = 'Connection refused|ConnectException';
       H = 'A Hadoop service was not reachable. Check that the NameNode / ResourceManager is still running (look at their logs).' }
)

# =============================================================================
#  output helpers
# =============================================================================
function Step([string]$m) { $script:StepNo++; Write-Host ''; Write-Host ("[{0}] {1}" -f $script:StepNo, $m) -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    OK   $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "         $m" }
function Warn([string]$m) { Write-Host "    WARN $m" -ForegroundColor Yellow; [void]$script:Warnings.Add($m) }
function Fail([string]$Message, [string[]]$Hints = @()) {
    $e = New-Object System.Exception $Message
    $e.Data['hints'] = $Hints
    throw $e
}

function Show-Diagnosis([string]$Text) {
    $found = $false
    foreach ($kp in $KnownProblems) {
        if ($Text -match $kp.P) {
            if (-not $found) { Write-Host '    Likely cause:' -ForegroundColor Yellow }
            Write-Host "      - $($kp.H)" -ForegroundColor Yellow
            $found = $true
        }
    }
    if (-not $found) { Write-Host '    No known error pattern found - read the log lines above.' -ForegroundColor Yellow }
}

function Read-Shared([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $sr = New-Object IO.StreamReader($fs); return $sr.ReadToEnd() } finally { $fs.Dispose() }
}

function Show-Tail([string]$Text, [int]$Lines = 30) {
    $all = @($Text -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    $start = [Math]::Max(0, $all.Count - $Lines)
    for ($i = $start; $i -lt $all.Count; $i++) { Write-Host "      | $($all[$i])" -ForegroundColor DarkGray }
}

# =============================================================================
#  process helpers
# =============================================================================
# Runs a command line through cmd.exe (so .cmd scripts behave as in a normal
# prompt), captures stdout+stderr into a log file and enforces a timeout.
function Invoke-Native([string]$CommandLine, [string]$Name, [int]$TimeoutSec = 600) {
    $log = Join-Path $RunLogDir "$Name.log"
    $p = Start-Process -FilePath $env:ComSpec -ArgumentList "/d /c `"$CommandLine > `"$log`" 2>&1`"" `
                       -WindowStyle Hidden -PassThru
    $null = $p.Handle   # make ExitCode available after exit (PowerShell 5.1 quirk)
    $timedOut = $false
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { $timedOut = $true; Stop-Tree $p.Id }
    $p.WaitForExit()
    New-Object psobject -Property @{
        ExitCode = $(if ($timedOut) { -999 } else { $p.ExitCode })
        TimedOut = $timedOut
        Output   = (Read-Shared $log)
        Log      = $log
    }
}

function Stop-Tree([int]$ProcessId) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & (Join-Path $Sys32 'taskkill.exe') /F /T /PID $ProcessId 2>&1 | Out-Null } catch { }
    $ErrorActionPreference = $old
}

function Stop-HadoopProcesses([switch]$Quiet) {
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction SilentlyContinue |
               Where-Object { $_.CommandLine -match 'org\.apache\.hadoop' })
    foreach ($p in $procs) {
        $cls = ''
        if ($p.CommandLine -match '(org\.apache\.hadoop\.[\w\.]*?(NameNode|DataNode|SecondaryNameNode|ResourceManager|NodeManager|JobHistoryServer|MRAppMaster|YarnChild|RunJar))') { $cls = $Matches[1] }
        if (-not $Quiet) { Info "Stopping running Hadoop process $($p.ProcessId) $cls" }
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    if ($procs.Count -gt 0) { Start-Sleep -Seconds 2 }
}

# =============================================================================
#  network helpers
# =============================================================================
function Test-PortFree([int]$Port) {
    $l = $null
    try {
        $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Any, $Port)
        $l.ExclusiveAddressUse = $true
        $l.Start()
        return $true
    } catch { return $false } finally { if ($l) { $l.Stop() } }
}

function Get-PortOwner([int]$Port) {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) {
        $proc = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        if ($proc) { return "used by $($proc.ProcessName) (PID $($c.OwningProcess))" }
        return "used by PID $($c.OwningProcess)"
    }
    return 'reserved by Windows (Hyper-V / WSL / Docker excluded port range)'
}

function Test-PortOpen([int]$Port) {
    foreach ($target in @(@('127.0.0.1', 'InterNetwork'), @('::1', 'InterNetworkV6'))) {
        $c = $null
        try {
            $c = New-Object Net.Sockets.TcpClient([Net.Sockets.AddressFamily]$target[1])
            $ar = $c.BeginConnect($target[0], $Port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(1000) -and $c.Connected) { return $true }
        } catch { } finally { if ($c) { $c.Close() } }
    }
    return $false
}

function Get-LocalJson([string]$Url) {
    $wc = New-Object Net.WebClient
    $wc.Proxy = $null    # never send localhost traffic through a corporate proxy
    try { return ($wc.DownloadString($Url) | ConvertFrom-Json) } catch { return $null } finally { $wc.Dispose() }
}

# =============================================================================
#  downloads
# =============================================================================
function Test-FileHash([string]$Path, [string]$Algorithm, [string]$Expected) {
    if (-not $Expected) { return $true }
    return ((Get-FileHash -LiteralPath $Path -Algorithm $Algorithm).Hash -eq $Expected)
}

function Get-Download([string]$FileName, [string[]]$Urls, [string]$Algorithm = 'SHA256', [string]$Hash = '') {
    $dest = Join-Path $DownloadDir $FileName
    $offline = Join-Path $ScriptDir $FileName
    if (-not (Test-Path $dest) -and (Test-Path $offline)) {
        Info "Using $FileName found next to the installer"
        Copy-Item -LiteralPath $offline -Destination $dest
    }
    if (Test-Path $dest) {
        if (Test-FileHash $dest $Algorithm $Hash) { Ok "$FileName (cached)"; return $dest }
        Warn "Cached $FileName is corrupt - downloading it again"
        Remove-Item -LiteralPath $dest -Force
    }
    $part = "$dest.part"
    foreach ($u in $Urls) {
        Info "Downloading $u"
        $done = $false
        if (Test-Path $CurlExe) {
            for ($attempt = 1; $attempt -le 2 -and -not $done; $attempt++) {
                & $CurlExe -L --fail --retry 4 --retry-delay 5 --connect-timeout 30 -C - -o $part $u
                if ($LASTEXITCODE -eq 0) { $done = $true }
                elseif (Test-Path $part) { Remove-Item -LiteralPath $part -Force }   # bad resume -> start fresh
                else { break }
            }
            if (-not $done) { Info "curl failed (exit $LASTEXITCODE), trying the Windows downloader (uses system proxy settings)..." }
        }
        if (-not $done) {
            try {
                if (Test-Path $part) { Remove-Item -LiteralPath $part -Force }
                $wp = [Net.WebRequest]::GetSystemWebProxy(); $wp.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials
                [Net.WebRequest]::DefaultWebProxy = $wp
                Invoke-WebRequest -Uri $u -OutFile $part -UseBasicParsing
                $done = $true
            } catch { Warn "Download failed from ${u}: $($_.Exception.Message)" }
        }
        if ($done) {
            Move-Item -LiteralPath $part -Destination $dest -Force
            if (Test-FileHash $dest $Algorithm $Hash) { Ok "Downloaded $FileName"; return $dest }
            Warn "Checksum mismatch for $FileName from $u - discarding"
            Remove-Item -LiteralPath $dest -Force
        }
    }
    Fail "Could not download $FileName" @(
        'Check your internet connection (try opening the URL above in a browser).',
        'Behind a proxy/firewall? Download the file manually and put it next to install-hadoop.cmd, then re-run.',
        "Files already downloaded are kept in $DownloadDir, so re-running resumes.")
}

function Get-RemoteText([string[]]$Urls) {
    foreach ($u in $Urls) {
        try { return (Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 30).Content } catch { }
    }
    return $null
}

# =============================================================================
#  install steps
# =============================================================================
function Test-Prerequisites {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Fail 'This installer must run as Administrator.' @('Right-click install-hadoop.cmd and choose "Run as administrator".')
    }
    if (-not [Environment]::Is64BitOperatingSystem) { Fail 'A 64-bit Windows is required.' }
    $build = [Environment]::OSVersion.Version.Build
    if ($build -lt 22000) { Warn "This is not Windows 11 (build $build). Continuing - Windows 10 usually works too." }
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { Warn 'ARM64 Windows detected: x64 Java/Hadoop will run under emulation (slower).' }
    if (-not (Test-Path $TarExe)) { Fail 'tar.exe is missing from Windows.' @('Windows 10 1803+ / Windows 11 include it. Run Windows Update.') }
    if ($PSVersionTable.PSVersion.Major -lt 5) { Fail 'PowerShell 5.1 or newer is required.' }

    if ($Mode -ne 'install') { Ok 'Administrator'; return }
    $drive = Get-PSDrive -Name $HadoopHome.Substring(0, 1)
    $freeGb = [Math]::Round($drive.Free / 1GB, 1)
    if ($freeGb -lt 4) { Fail "Only $freeGb GB free on $($drive.Name):. At least 4 GB is needed." @('Free some disk space on C: and re-run.') }
    if ($freeGb -lt 15) { Warn "Only $freeGb GB free on $($drive.Name): - YARN marks a disk unhealthy when it is almost full." }

    $ramMb = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
    if ($ramMb -lt 4000) { Warn "Only $ramMb MB RAM. Hadoop needs about 4 GB to run the self-test comfortably." }
    $script:RamMb = $ramMb

    # TLS 1.2 for old .NET defaults
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Ok "Administrator, Windows build $build, $freeGb GB free, $ramMb MB RAM"
}

function Get-JavaVersionText([string]$Home_) {
    $r = Invoke-Native "`"$Home_\bin\java.exe`" -version" 'java-detect' 60
    return $r.Output
}

function Install-Java {
    # Guide: the JDK lives in C:\Java and JAVA_HOME = C:\Java
    $target = $JavaTarget
    if (Test-Path (Join-Path $JavaTarget 'bin\java.exe')) {
        $v = Get-JavaVersionText $JavaTarget
        if ($v -match 'version "(1\.8|11)[."]') {
            $script:JavaHome = $JavaTarget
            Ok "Java already installed in $JavaTarget ($((($v -split "`r?`n")[0]).Trim()))"
            if (-not (Test-Path (Join-Path $JavaTarget 'bin\javac.exe'))) { Warn "$JavaTarget is a JRE (no javac). Hadoop runs, but the guide expects a JDK." }
            return
        }
        $target = Join-Path $JavaTarget 'jdk8'
        Warn "$JavaTarget holds a Java version Hadoop 3.3 does not support ($((($v -split "`r?`n")[0]).Trim())) - installing JDK 8 into $target instead"
    } elseif ((Test-Path $JavaTarget) -and @(Get-ChildItem -LiteralPath $JavaTarget -Force).Count -gt 0) {
        $target = Join-Path $JavaTarget 'jdk8'
        Warn "$JavaTarget is not empty - installing JDK 8 into $target so nothing there is overwritten"
    }
    if (Test-Path (Join-Path $target 'bin\java.exe')) { $script:JavaHome = $target; Ok "Java already installed in $target"; return }

    $pkg = $null
    try {
        $meta = @(Invoke-RestMethod -Uri $JavaApiUrl -UseBasicParsing -TimeoutSec 30)[0]
        $pkg = @{ Name = $meta.binary.package.name; Url = $meta.binary.package.link; Sha256 = $meta.binary.package.checksum }
        Info "Latest Eclipse Temurin $JavaMajor JDK: $($meta.release_name)"
    } catch {
        Warn "Adoptium API not reachable ($($_.Exception.Message)) - using pinned JDK build"
        $pkg = $JavaFallback
    }
    $zip = Get-Download $pkg.Name @($pkg.Url) 'SHA256' $pkg.Sha256
    $staging = Join-Path $WorkDir '_staging_java'
    if (Test-Path $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    New-Item -ItemType Directory -Path $staging | Out-Null
    Info 'Extracting JDK...'
    $r = Invoke-Native "`"$TarExe`" -xf `"$zip`" -C `"$staging`"" 'extract-java' 600
    $jdkDir = Get-ChildItem -LiteralPath $staging -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'bin\java.exe') } | Select-Object -First 1
    if (-not $jdkDir) {
        Show-Tail $r.Output
        Fail 'JDK extraction failed.' @("Delete $zip and re-run (the download may be damaged).", 'Antivirus may be blocking extraction.')
    }
    if (Test-Path $target) { Remove-Item -LiteralPath $target -Recurse -Force }   # only reached when empty / ours
    $parent = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }   # parent may be the drive root C:\
    Move-Item -LiteralPath $jdkDir.FullName -Destination $target
    Remove-Item -LiteralPath $staging -Recurse -Force
    Set-Content -LiteralPath (Join-Path $target $JavaMarker) -Value (Get-Date -Format s)
    $script:JavaHome = $target
    Ok "Java $JavaMajor JDK installed in $target"
}

function Install-Hadoop {
    $marker = Join-Path $HadoopHome '.installed-by-script'
    if ((Test-Path $marker) -and (Test-Path (Join-Path $HadoopHome 'bin\hadoop.cmd'))) { Ok "Hadoop $HadoopVersion already extracted at $HadoopHome"; return }

    $sha = $null
    $shaText = Get-RemoteText $HadoopShaUrls
    if ($shaText -match '([0-9a-fA-F]{128})') { $sha = $Matches[1] }
    else { Warn 'Could not fetch the official SHA-512 checksum - the archive will not be verified.' }

    Info 'Hadoop is about 700 MB - this can take a while.'
    $tgz = Get-Download $HadoopTgz $HadoopUrls 'SHA512' $sha

    $staging = Join-Path $WorkDir '_staging_hadoop'
    if (Test-Path $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    New-Item -ItemType Directory -Path $staging | Out-Null
    Info 'Extracting Hadoop (2-10 minutes; antivirus scanning slows this down)...'
    # docs are skipped: they are thousands of files with very long paths
    $r = Invoke-Native "`"$TarExe`" -xzf `"$tgz`" -C `"$staging`" --exclude hadoop-$HadoopVersion/share/doc" 'extract-hadoop' 1800
    $src = Join-Path $staging "hadoop-$HadoopVersion"
    $required = @('bin\hadoop.cmd', 'bin\hdfs.cmd', 'bin\yarn.cmd', 'sbin\start-all.cmd', 'sbin\stop-all.cmd',
                  'sbin\start-dfs.cmd', 'sbin\start-yarn.cmd',
                  'etc\hadoop\hadoop-env.cmd', "share\hadoop\mapreduce\hadoop-mapreduce-examples-$HadoopVersion.jar")
    $missing = @($required | Where-Object { -not (Test-Path (Join-Path $src $_)) })
    if ($missing.Count -gt 0) {
        Show-Tail $r.Output
        Fail "Hadoop extraction is incomplete (missing: $($missing -join ', '))." @(
            "Delete $tgz and re-run (the download may be damaged).",
            "Antivirus may have blocked files - add an exclusion for $HadoopHome and re-run.")
    }
    if ($r.ExitCode -ne 0) { Warn 'tar reported errors (usually harmless Linux symlinks under lib\native) - all required files are present.' }

    if (Test-Path $HadoopHome) {
        Stop-HadoopProcesses
        # keep HDFS data from an earlier attempt, replace everything else
        if (Test-Path $DataDir) { Move-Item -LiteralPath $DataDir -Destination (Join-Path $staging 'data-keep') }
        Remove-Item -LiteralPath $HadoopHome -Recurse -Force
    }
    Move-Item -LiteralPath $src -Destination $HadoopHome
    $keep = Join-Path $staging 'data-keep'
    if (Test-Path $keep) { Move-Item -LiteralPath $keep -Destination $DataDir }
    Remove-Item -LiteralPath $staging -Recurse -Force
    Set-Content -LiteralPath $marker -Value (Get-Date -Format s)
    Ok "Hadoop $HadoopVersion installed at $HadoopHome"
}

function Install-VcRedist {
    Info 'Installing Microsoft Visual C++ 2015-2022 x64 runtime...'
    $exe = Get-Download 'vc_redist.x64.exe' @($VcRedistUrl)
    $sig = Get-AuthenticodeSignature -LiteralPath $exe
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft') {
        Remove-Item -LiteralPath $exe -Force
        Fail 'The VC++ runtime installer is not signed by Microsoft - refusing to run it.' @("Install it manually from $VcRedistUrl")
    }
    $p = Start-Process -FilePath $exe -ArgumentList '/install /quiet /norestart' -Wait -PassThru
    if (@(0, 1638, 3010) -notcontains $p.ExitCode) {
        Fail "VC++ runtime installation failed (exit code $($p.ExitCode))." @("Install it manually from $VcRedistUrl and re-run.")
    }
    if ($p.ExitCode -eq 3010) { Warn 'The VC++ runtime asks for a reboot. If Hadoop fails later, reboot and re-run.' }
    Ok 'VC++ runtime installed'
}

function Install-Winutils {
    $bin = Join-Path $HadoopHome 'bin'
    foreach ($name in $WinutilsFiles.Keys) {
        $target = Join-Path $bin $name
        if ((Test-Path $target) -and (Test-FileHash $target 'SHA256' $WinutilsFiles[$name])) { Ok "$name present"; continue }
        $f = Get-Download $name @("$WinutilsBase/$name") 'SHA256' $WinutilsFiles[$name]
        Copy-Item -LiteralPath $f -Destination $target -Force
        Ok "$name copied to $bin"
    }
    # A hadoop.dll from another version in System32 wins over ours and causes UnsatisfiedLinkError
    $sysDll = Join-Path $Sys32 'hadoop.dll'
    if ((Test-Path $sysDll) -and -not (Test-FileHash $sysDll 'SHA256' $WinutilsFiles['hadoop.dll'])) {
        $bak = "$sysDll.bak-$RunStamp"
        Move-Item -LiteralPath $sysDll -Destination $bak -Force
        Warn "Moved a different hadoop.dll out of System32 (backup: $bak)"
    }

    if (-not ((Test-Path (Join-Path $Sys32 'vcruntime140.dll')) -and (Test-Path (Join-Path $Sys32 'vcruntime140_1.dll')))) {
        Install-VcRedist
    }
    $wu = Join-Path $bin 'winutils.exe'
    $r = Invoke-Native "`"$wu`" systeminfo" 'winutils-check' 60
    if ($r.ExitCode -ne 0) {
        Info "winutils failed (exit code $($r.ExitCode)) - repairing the VC++ runtime and retrying"
        Install-VcRedist
        $r = Invoke-Native "`"$wu`" systeminfo" 'winutils-check-2' 60
        if ($r.ExitCode -ne 0) {
            Show-Tail $r.Output
            Show-Diagnosis ("$($r.Output) $($r.ExitCode)")
            Fail "winutils.exe does not run (exit code $($r.ExitCode))." @('Reboot and re-run the installer (a pending runtime update may need it).')
        }
    }
    Ok 'winutils.exe runs correctly'
}

function Resolve-Ports {
    Stop-HadoopCluster
    foreach ($k in @($script:Ports.Keys)) {
        $p = $script:Ports[$k]
        if (Test-PortFree $p) { continue }
        $owner = Get-PortOwner $p
        $alt = $null
        foreach ($c in @(($p + 10000), ($p + 20000), ($p + 30000), ($p + 1000))) {
            if ($c -lt 65535 -and -not (@($script:Ports.Values) -contains $c) -and (Test-PortFree $c)) { $alt = $c; break }
        }
        if (-not $alt) { Fail "Port $p ($k) is $owner and no alternative port is free." @('Close the program using it or reboot, then re-run.') }
        Warn "Port $p ($k) is $owner - using $alt instead"
        $script:Ports[$k] = $alt
    }
    Ok 'All Hadoop ports are available'
}

function ConvertTo-HadoopXml($Props) {
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
    [void]$sb.AppendLine('<?xml-stylesheet type="text/xsl" href="configuration.xsl"?>')
    [void]$sb.AppendLine('<!-- Generated by install-hadoop.cmd. Re-running the installer overwrites this file. -->')
    [void]$sb.AppendLine('<configuration>')
    foreach ($k in $Props.Keys) {
        [void]$sb.AppendLine('  <property>')
        [void]$sb.AppendLine("    <name>$([Security.SecurityElement]::Escape($k))</name>")
        [void]$sb.AppendLine("    <value>$([Security.SecurityElement]::Escape([string]$Props[$k]))</value>")
        [void]$sb.AppendLine('  </property>')
    }
    [void]$sb.AppendLine('</configuration>')
    return $sb.ToString()
}

function Write-TextFile([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
}

function Write-HadoopConfig {
    $backup = Join-Path $ConfDir 'original-backup'
    if (-not (Test-Path $backup)) {
        New-Item -ItemType Directory -Path $backup | Out-Null
        foreach ($f in @('core-site.xml', 'hdfs-site.xml', 'mapred-site.xml', 'yarn-site.xml', 'hadoop-env.cmd')) {
            $src = Join-Path $ConfDir $f
            if (Test-Path $src) { Copy-Item -LiteralPath $src -Destination $backup }
        }
    }
    # Guide step 6.6: data, data\namenode, data\datanode
    foreach ($d in @($DataDir, $NameDir, $DataNodeDir, (Join-Path $DataDir 'tmp'))) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
    $P = $script:Ports
    $home_ = $HadoopHome -replace '\\', '/'

    # ---- exactly the properties from the guide ----
    $core   = [ordered]@{ 'fs.defaultFS' = "hdfs://localhost:$($P.NameNodeRpc)" }
    $mapred = [ordered]@{ 'mapreduce.framework.name' = 'yarn' }
    $hdfs   = [ordered]@{
        'dfs.replication'       = '1'
        'dfs.namenode.name.dir' = $NameDir
        'dfs.datanode.data.dir' = $DataNodeDir
    }
    $yarn   = [ordered]@{
        'yarn.nodemanager.aux-services'                         = 'mapreduce_shuffle'
        # the guide misspells this name; this is the correct Hadoop property
        'yarn.nodemanager.aux-services.mapreduce_shuffle.class' = 'org.apache.hadoop.mapred.ShuffleHandler'
    }

    # ---- needed by Hadoop 3 on Windows (not in the guide, which is for 2.8) ----
    # temp files away from C:\tmp\hadoop-<user name> (breaks on names with spaces)
    $core['hadoop.tmp.dir'] = ($DataDir -replace '\\', '/') + '/tmp'
    # without these MapReduce jobs fail with "Could not find or load main class ...MRAppMaster"
    $mapred['mapreduce.application.classpath'] = "$home_/share/hadoop/mapreduce/*,$home_/share/hadoop/mapreduce/lib/*"
    $mapred['yarn.app.mapreduce.am.env']       = "HADOOP_MAPRED_HOME=$HadoopHome"
    $mapred['mapreduce.map.env']               = "HADOOP_MAPRED_HOME=$HadoopHome"
    $mapred['mapreduce.reduce.env']            = "HADOOP_MAPRED_HOME=$HadoopHome"
    $yarn['yarn.nodemanager.env-whitelist']    = 'JAVA_HOME,HADOOP_COMMON_HOME,HADOOP_HDFS_HOME,HADOOP_CONF_DIR,CLASSPATH_PREPEND_DISTCACHE,HADOOP_YARN_HOME,HADOOP_HOME,PATH,LANG,TZ,HADOOP_MAPRED_HOME'
    # Windows reports large virtual memory for Java; stops YARN killing containers for it
    $yarn['yarn.nodemanager.vmem-check-enabled'] = 'false'
    # YARN refuses to run when the disk is over 90 % full - allow up to 98.5 %
    $yarn['yarn.nodemanager.disk-health-checker.max-disk-utilization-per-disk-percentage'] = '98.5'

    # ---- only when a default port was busy on this PC ----
    $D = $script:DefaultPorts
    if ($P.NameNodeHttp      -ne $D.NameNodeHttp)      { $hdfs['dfs.namenode.http-address']           = "0.0.0.0:$($P.NameNodeHttp)" }
    if ($P.SecondaryNameNode -ne $D.SecondaryNameNode) { $hdfs['dfs.namenode.secondary.http-address'] = "0.0.0.0:$($P.SecondaryNameNode)" }
    if ($P.DataNode          -ne $D.DataNode)          { $hdfs['dfs.datanode.address']                = "0.0.0.0:$($P.DataNode)" }
    if ($P.DataNodeHttp      -ne $D.DataNodeHttp)      { $hdfs['dfs.datanode.http.address']           = "0.0.0.0:$($P.DataNodeHttp)" }
    if ($P.DataNodeIpc       -ne $D.DataNodeIpc)       { $hdfs['dfs.datanode.ipc.address']            = "0.0.0.0:$($P.DataNodeIpc)" }
    if ($P.ResourceManager   -ne $D.ResourceManager)   { $yarn['yarn.resourcemanager.address']        = "localhost:$($P.ResourceManager)" }
    if ($P.RmScheduler       -ne $D.RmScheduler)       { $yarn['yarn.resourcemanager.scheduler.address'] = "localhost:$($P.RmScheduler)" }
    if ($P.RmTracker         -ne $D.RmTracker)         { $yarn['yarn.resourcemanager.resource-tracker.address'] = "localhost:$($P.RmTracker)" }
    if ($P.RmAdmin           -ne $D.RmAdmin)           { $yarn['yarn.resourcemanager.admin.address']  = "localhost:$($P.RmAdmin)" }
    if ($P.RmWeb             -ne $D.RmWeb)             { $yarn['yarn.resourcemanager.webapp.address'] = "0.0.0.0:$($P.RmWeb)" }
    if ($P.NmLocalizer       -ne $D.NmLocalizer)       { $yarn['yarn.nodemanager.localizer.address']  = "0.0.0.0:$($P.NmLocalizer)" }
    if ($P.NmWeb             -ne $D.NmWeb)             { $yarn['yarn.nodemanager.webapp.address']     = "0.0.0.0:$($P.NmWeb)" }
    if ($P.Shuffle           -ne $D.Shuffle)           { $mapred['mapreduce.shuffle.port']            = "$($P.Shuffle)" }

    Write-TextFile (Join-Path $ConfDir 'core-site.xml')   (ConvertTo-HadoopXml $core)
    Write-TextFile (Join-Path $ConfDir 'hdfs-site.xml')   (ConvertTo-HadoopXml $hdfs)
    Write-TextFile (Join-Path $ConfDir 'mapred-site.xml') (ConvertTo-HadoopXml $mapred)
    Write-TextFile (Join-Path $ConfDir 'yarn-site.xml')   (ConvertTo-HadoopXml $yarn)

    # Guide: hadoop-env.cmd -> set JAVA_HOME
    $envCmd = Join-Path $ConfDir 'hadoop-env.cmd'
    $text = [IO.File]::ReadAllText($envCmd)
    $line = "set JAVA_HOME=$($script:JavaHome)"
    if ($text -match '(?m)^[ \t]*set JAVA_HOME=') { $text = $text -replace '(?m)^[ \t]*set JAVA_HOME=[^\r\n]*', $line.Replace('$', '$$') }
    else { $text = "$line`r`n$text" }
    [IO.File]::WriteAllText($envCmd, $text, [Text.Encoding]::ASCII)

    Ok "Created $NameDir and $DataNodeDir"
    Ok "core-site.xml, hdfs-site.xml, mapred-site.xml, yarn-site.xml written (originals in $backup)"
    Ok "hadoop-env.cmd: set JAVA_HOME=$($script:JavaHome)"
}

function Send-EnvironmentChanged {
    try {
        if (-not ('HadoopInstaller.Native' -as [type])) {
            Add-Type -Namespace HadoopInstaller -Name Native -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
        }
        $r = [UIntPtr]::Zero
        [void][HadoopInstaller.Native]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$r)
    } catch { }
}

function Test-OtherHadoopDir([string]$Dir) {
    if (-not $Dir) { return $false }
    foreach ($f in @('winutils.exe', 'hadoop.cmd', 'start-dfs.cmd')) {
        if (Test-Path -LiteralPath (Join-Path $Dir $f) -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

function Set-SystemEnvironment {
    $envKey = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($envKey, $true)
    try {
        $oldPath = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $backupFile = Join-Path $RunLogDir 'environment-backup.txt'
        @(
            "Machine PATH  = $oldPath",
            "Machine JAVA_HOME = $([Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine'))",
            "Machine HADOOP_HOME = $([Environment]::GetEnvironmentVariable('HADOOP_HOME', 'Machine'))",
            "Machine HADOOP_CONF_DIR = $([Environment]::GetEnvironmentVariable('HADOOP_CONF_DIR', 'Machine'))",
            "User PATH = $([Environment]::GetEnvironmentVariable('Path', 'User'))",
            "User JAVA_HOME = $([Environment]::GetEnvironmentVariable('JAVA_HOME', 'User'))",
            "User HADOOP_HOME = $([Environment]::GetEnvironmentVariable('HADOOP_HOME', 'User'))",
            "User HADOOP_CONF_DIR = $([Environment]::GetEnvironmentVariable('HADOOP_CONF_DIR', 'User'))"
        ) | Set-Content -LiteralPath $backupFile

        $ours = @((Join-Path $script:JavaHome 'bin'), (Join-Path $HadoopHome 'bin'), (Join-Path $HadoopHome 'sbin'))
        $keep = New-Object System.Collections.ArrayList
        foreach ($e in ($oldPath -split ';')) {
            if ($e.Trim() -eq '') { continue }
            if ($e -match '%(JAVA|HADOOP)_HOME%') { continue }
            $exp = [Environment]::ExpandEnvironmentVariables($e).Trim().TrimEnd('\')
            if ($ours -contains $exp) { continue }
            if ($exp.StartsWith($HadoopHome + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
            if (Test-OtherHadoopDir $exp) { Warn "Removed other Hadoop install from system PATH: $exp"; continue }
            if ($keep -notcontains $e) { [void]$keep.Add($e) }
        }
        $newPath = (@($ours) + @($keep)) -join ';'
        $key.SetValue('Path', $newPath, [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally { $key.Close() }

    [Environment]::SetEnvironmentVariable('JAVA_HOME', $script:JavaHome, 'Machine')
    [Environment]::SetEnvironmentVariable('HADOOP_HOME', $HadoopHome, 'Machine')
    $mc = [Environment]::GetEnvironmentVariable('HADOOP_CONF_DIR', 'Machine')
    if ($mc -and $mc.TrimEnd('\') -ne $ConfDir) {
        [Environment]::SetEnvironmentVariable('HADOOP_CONF_DIR', $null, 'Machine')
        Warn "Removed system HADOOP_CONF_DIR ($mc) which pointed to another configuration"
    }
    # User variables override system ones - remove conflicting copies
    foreach ($v in @('JAVA_HOME', 'HADOOP_HOME', 'HADOOP_CONF_DIR')) {
        $uv = [Environment]::GetEnvironmentVariable($v, 'User')
        if ($uv) {
            [Environment]::SetEnvironmentVariable($v, $null, 'User')
            Warn "Removed user-level $v ($uv) - it would override the system setting"
        }
    }
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($userPath) {
        $cleaned = @($userPath -split ';' | Where-Object { $_ -and -not (Test-OtherHadoopDir ([Environment]::ExpandEnvironmentVariables($_).TrimEnd('\'))) })
        if ($cleaned.Count -ne @($userPath -split ';' | Where-Object { $_ }).Count) {
            [Environment]::SetEnvironmentVariable('Path', ($cleaned -join ';'), 'User')
            Warn 'Removed another Hadoop installation from your user PATH'
        }
    }
    Send-EnvironmentChanged

    # Same environment for this process (used by the self-test)
    $env:JAVA_HOME   = $script:JavaHome
    $env:HADOOP_HOME = $HadoopHome
    Remove-Item Env:\HADOOP_CONF_DIR -ErrorAction SilentlyContinue
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')

    Ok "JAVA_HOME   = $($script:JavaHome)"
    Ok "HADOOP_HOME = $HadoopHome"
    Ok 'PATH        += JAVA_HOME\bin, HADOOP_HOME\bin, HADOOP_HOME\sbin'
    Info 'Backup of the previous values: environment-backup.txt in the run log folder'
}

function Grant-SymlinkPrivilege {
    # YARN localizes job files with symbolic links; normal (non-admin) users lack that right on Windows.
    try {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $tmp = Join-Path $RunLogDir 'secpol'
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $exportInf = Join-Path $tmp 'export.inf'
        $r = Invoke-Native "secedit /export /cfg `"$exportInf`" /areas USER_RIGHTS" 'secedit-export' 120
        if (-not (Test-Path $exportInf)) { throw "secedit export failed: $($r.Output)" }
        $line = Get-Content -LiteralPath $exportInf | Where-Object { $_ -match '^\s*SeCreateSymbolicLinkPrivilege\s*=' } | Select-Object -First 1
        $current = if ($line) { ($line -split '=', 2)[1].Trim() } else { '*S-1-5-32-544' }
        if ($current -match [regex]::Escape("*$sid")) { Ok 'Your account can already create symbolic links (needed by YARN)'; return }
        $inf = Join-Path $tmp 'grant.inf'
        $content = @'
[Unicode]
Unicode=yes
[Version]
signature="$CHICAGO$"
Revision=1
[Privilege Rights]
'@
        $content += "`r`nSeCreateSymbolicLinkPrivilege = $current,*$sid`r`n"
        Set-Content -LiteralPath $inf -Value $content -Encoding Unicode
        $db = Join-Path $tmp 'grant.sdb'
        $r = Invoke-Native "secedit /configure /db `"$db`" /cfg `"$inf`" /areas USER_RIGHTS /quiet" 'secedit-configure' 120
        if ($r.ExitCode -ne 0) { throw "secedit exit code $($r.ExitCode)" }
        Ok 'Granted "Create symbolic links" to your account (active after the next sign-in)'
    } catch {
        Warn "Could not grant the symbolic-link right ($($_.Exception.Message)). Run start-all.cmd from an Administrator command prompt."
    }
}

function Set-FirewallRule {
    try {
        Get-NetFirewallRule -Group $FwGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        New-NetFirewallRule -DisplayName 'Hadoop (Java) - local subnet only' -Group $FwGroup -Direction Inbound -Action Allow `
            -Program (Join-Path $script:JavaHome 'bin\java.exe') -RemoteAddress LocalSubnet -Profile Any | Out-Null
        Ok 'Firewall rule added for Hadoop Java (local subnet only) - no firewall pop-ups'
    } catch { Warn "Could not add a firewall rule ($($_.Exception.Message)). If Windows asks about Java, click Allow." }
}

# =============================================================================
#  daemons + self-test
#  Hadoop is started exactly like the guide: sbin\start-all.cmd opens the
#  usual "Apache Hadoop Distribution" windows; stop-all.cmd closes them.
# =============================================================================
$DaemonClass = [ordered]@{
    NameNode        = 'server\.namenode\.NameNode(\s|"|$)'
    DataNode        = 'server\.datanode\.DataNode(\s|"|$)'
    ResourceManager = 'resourcemanager\.ResourceManager(\s|"|$)'
    NodeManager     = 'nodemanager\.NodeManager(\s|"|$)'
}
$DaemonCommand = @{
    NameNode        = 'hdfs.cmd namenode'
    DataNode        = 'hdfs.cmd datanode'
    ResourceManager = 'yarn.cmd resourcemanager'
    NodeManager     = 'yarn.cmd nodemanager'
}

function Test-DaemonRunning([string]$Name) {
    $pattern = $DaemonClass[$Name]
    $hit = Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction SilentlyContinue |
           Where-Object { $_.CommandLine -match $pattern } | Select-Object -First 1
    return [bool]$hit
}

function Invoke-HadoopScript([string]$Script) {
    # Same as typing the script name in a terminal
    $path = Join-Path $HadoopHome "sbin\$Script"
    Info "Running $Script"
    Start-Process -FilePath $env:ComSpec -ArgumentList "/c `"$path`"" -WorkingDirectory $HadoopHome -Wait
}

function Stop-HadoopCluster {
    if (Test-Path (Join-Path $HadoopHome 'sbin\stop-all.cmd')) {
        $running = @($DaemonClass.Keys | Where-Object { Test-DaemonRunning $_ })
        if ($running.Count -gt 0) {
            Info "Stopping running Hadoop ($($running -join ', '))"
            Invoke-HadoopScript 'stop-all.cmd'
            Start-Sleep -Seconds 3
        }
    }
    Stop-HadoopProcesses -Quiet
}

# Waits for $Condition; fails early if one of the watched daemons is not running
function Wait-Until([scriptblock]$Condition, [int]$TimeoutSec, [string[]]$Watch = @()) {
    $begin = Get-Date
    $deadline = $begin.AddSeconds($TimeoutSec)
    $seen = @{}
    while ((Get-Date) -lt $deadline) {
        if (& $Condition) { return 'ok' }
        foreach ($n in $Watch) {
            if (Test-DaemonRunning $n) { $seen[$n] = $true }
            elseif ($seen[$n] -or ((Get-Date) - $begin).TotalSeconds -gt 90) { return "$n is not running (its window closed or shows an error)" }
        }
        Start-Sleep -Seconds 2
    }
    return "timed out after $TimeoutSec s"
}

# The daemon windows print to the console only, so to find out WHY a daemon
# died it is run once more in the background and its output captured.
function Get-DaemonErrorOutput([string]$Name) {
    Info "Collecting the error output of $Name..."
    $r = Invoke-Native "`"$HadoopHome\bin\$($DaemonCommand[$Name] -replace ' .*$', '')`" $($DaemonCommand[$Name] -replace '^\S+ ', '')" "diagnose-$Name" 90
    Stop-HadoopProcesses -Quiet
    return $r.Output
}

function Show-DaemonFailure([string]$Name, [string]$Reason, [string]$LogText) {
    Write-Host "    FAIL $Name : $Reason" -ForegroundColor Red
    Show-Tail $LogText 25
    Show-Diagnosis $LogText
    Info "Full output: $(Join-Path $RunLogDir "diagnose-$Name.log")"
}

function Add-Result([string]$Name, [bool]$Passed, [string]$Detail = '') {
    [void]$script:TestResults.Add((New-Object psobject -Property ([ordered]@{ Test = $Name; Result = $(if ($Passed) { 'PASS' } else { 'FAIL' }); Detail = $Detail })))
    if ($Passed) { Ok "$Name $Detail" } else { Write-Host "    FAIL $Name $Detail" -ForegroundColor Red }
}

function Invoke-Checked([string]$TestName, [string]$CommandLine, [string]$LogName, [int]$TimeoutSec = 300) {
    $r = Invoke-Native $CommandLine $LogName $TimeoutSec
    if ($r.ExitCode -ne 0) {
        $why = if ($r.TimedOut) { "timed out after $TimeoutSec s" } else { "exit code $($r.ExitCode)" }
        Add-Result $TestName $false $why
        Show-Tail $r.Output
        Show-Diagnosis $r.Output
        Info "Full log: $($r.Log)"
    }
    return $r
}

function Format-NameNode {
    $nn = $NameDir; $dn = $DataNodeDir
    foreach ($d in @($nn, $dn)) {
        if (Test-Path $d) { Remove-Item -LiteralPath $d -Recurse -Force }
        New-Item -ItemType Directory -Path $d | Out-Null
    }
    Info 'hdfs namenode -format   (guide step 7)'
    $r = Invoke-Native "`"$HadoopHome\bin\hdfs.cmd`" namenode -format -force" 'namenode-format' 300
    $ok = ($r.ExitCode -eq 0) -and (Test-Path (Join-Path $nn 'current\VERSION'))
    Add-Result 'Format NameNode' $ok
    if (-not $ok) { Show-Tail $r.Output; Show-Diagnosis $r.Output }
    return $ok
}

function Get-NameNodeBean([string]$Bean) {
    $j = Get-LocalJson "http://localhost:$($script:Ports.NameNodeHttp)/jmx?qry=Hadoop:service=NameNode,name=$Bean"
    if ($j -and $j.beans -and @($j.beans).Count -gt 0) { return @($j.beans)[0] }
    return $null
}

function Start-Hdfs {
    if (-not (Test-Path (Join-Path $NameDir 'current\VERSION'))) {
        if (-not (Format-NameNode)) { return $false }
    } else { Info 'HDFS already formatted - keeping existing data' }

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Invoke-HadoopScript 'start-all.cmd'     # guide step 8 (starts HDFS + YARN)
        $r = Wait-Until { (Test-PortOpen $script:Ports.NameNodeRpc) -and (Test-PortOpen $script:Ports.NameNodeHttp) } 180 @('NameNode')
        if ($r -ne 'ok') {
            Invoke-HadoopScript 'stop-all.cmd'; Stop-HadoopProcesses -Quiet
            $log = Get-DaemonErrorOutput 'NameNode'
            if ($attempt -lt 3 -and $log -match 'InconsistentFSStateException|NameNode is not formatted|NotFormatted') {
                Warn 'NameNode metadata is damaged - reformatting HDFS and starting again'
                if (Format-NameNode) { continue }
            }
            Add-Result 'start-all.cmd: NameNode' $false $r
            Show-DaemonFailure 'NameNode' $r $log
            return $false
        }
        $r = Wait-Until { $b = Get-NameNodeBean 'FSNamesystemState'; ($b -and $b.NumLiveDataNodes -ge 1) } 180 @('DataNode', 'NameNode')
        if ($r -eq 'ok') {
            Add-Result 'start-all.cmd: NameNode' $true "(hdfs://localhost:$($script:Ports.NameNodeRpc))"
            Add-Result 'start-all.cmd: DataNode' $true '(1 live DataNode)'
            break
        }
        Invoke-HadoopScript 'stop-all.cmd'; Stop-HadoopProcesses -Quiet
        $log = Get-DaemonErrorOutput 'DataNode'
        if ($attempt -lt 3 -and $log -match 'Incompatible clusterIDs|DiskErrorException|Invalid dfs\.datanode\.data\.dir') {
            Warn 'DataNode storage does not match the NameNode - wiping the DataNode folder and starting again'
            $dn = $DataNodeDir
            Remove-Item -LiteralPath $dn -Recurse -Force -ErrorAction SilentlyContinue
            New-Item -ItemType Directory -Path $dn -Force | Out-Null
            continue
        }
        Add-Result 'start-all.cmd: DataNode' $false $r
        Show-DaemonFailure 'DataNode' $r $log
        return $false
    }

    $r = Wait-Until { $b = Get-NameNodeBean 'NameNodeInfo'; ($b -and -not $b.Safemode) } 90 @('NameNode', 'DataNode')
    if ($r -ne 'ok') {
        Info 'NameNode still in safe mode - forcing it to leave'
        [void](Invoke-Native "`"$HadoopHome\bin\hdfs.cmd`" dfsadmin -safemode leave" 'safemode-leave' 120)
    }
    return $true
}

function Test-Hdfs([string]$LocalInput) {
    $hdfs = "`"$HadoopHome\bin\hdfs.cmd`""
    [void](Invoke-Native "$hdfs dfs -rm -r -f -skipTrash /installer-selftest" 'hdfs-cleanup' 120)
    $r = Invoke-Checked 'HDFS mkdir' "$hdfs dfs -mkdir -p /installer-selftest/input" 'hdfs-mkdir' 120
    if ($r.ExitCode -ne 0) { return $false }
    $r = Invoke-Checked 'HDFS put' "$hdfs dfs -put -f `"$($LocalInput -replace '\\', '/')`" /installer-selftest/input/words.txt" 'hdfs-put' 180
    if ($r.ExitCode -ne 0) { return $false }
    $r = Invoke-Checked 'HDFS cat' "$hdfs dfs -cat /installer-selftest/input/words.txt" 'hdfs-cat' 120
    if ($r.ExitCode -ne 0) { return $false }
    $expected = ([IO.File]::ReadAllText($LocalInput) -replace "`r", '').Trim()
    $got = ($r.Output -replace "`r", '').Trim()
    $same = $got.EndsWith($expected)   # tolerate log lines printed before the content
    Add-Result 'HDFS write/read round-trip' $same $(if ($same) { '(content matches)' } else { '(content differs)' })
    if (-not $same) { Show-Tail $r.Output }
    return $same
}

function Start-Yarn {
    $rmUrl = "http://localhost:$($script:Ports.RmWeb)/ws/v1/cluster/metrics"
    # already started by start-all.cmd
    $r = Wait-Until { (Test-PortOpen $script:Ports.ResourceManager) -and (Get-LocalJson $rmUrl) } 180 @('ResourceManager')
    if ($r -ne 'ok') {
        Invoke-HadoopScript 'stop-yarn.cmd'; Start-Sleep -Seconds 2
        $log = Get-DaemonErrorOutput 'ResourceManager'
        Add-Result 'start-all.cmd: ResourceManager' $false $r
        Show-DaemonFailure 'ResourceManager' $r $log
        return $false
    }
    Add-Result 'start-all.cmd: ResourceManager' $true "(http://localhost:$($script:Ports.RmWeb))"

    $r = Wait-Until { $m = Get-LocalJson $rmUrl; ($m -and ($m.clusterMetrics.activeNodes -ge 1 -or $m.clusterMetrics.unhealthyNodes -ge 1)) } 180 @('NodeManager', 'ResourceManager')
    $m = Get-LocalJson $rmUrl
    if ($r -eq 'ok' -and $m.clusterMetrics.activeNodes -ge 1) { Add-Result 'start-all.cmd: NodeManager' $true '(1 healthy node)'; return $true }

    if ($m -and $m.clusterMetrics.unhealthyNodes -ge 1) {
        $nodes = Get-LocalJson "http://localhost:$($script:Ports.RmWeb)/ws/v1/cluster/nodes?states=UNHEALTHY"
        $report = ''
        if ($nodes) { $report = (@($nodes.nodes.node) | ForEach-Object { $_.healthReport }) -join '; ' }
        Add-Result 'start-all.cmd: NodeManager' $false "(node unhealthy: $report)"
        Show-Diagnosis "unhealthy $report"
        return $false
    }
    Invoke-HadoopScript 'stop-yarn.cmd'; Start-Sleep -Seconds 2
    $log = Get-DaemonErrorOutput 'NodeManager'
    Add-Result 'start-all.cmd: NodeManager' $false $r
    Show-DaemonFailure 'NodeManager' $r $log
    return $false
}

function Test-WebUi {
    foreach ($ui in @(@('NameNode web UI', $script:Ports.NameNodeHttp), @('ResourceManager web UI', $script:Ports.RmWeb))) {
        $url = "http://localhost:$($ui[1])"
        $code = 0
        try {
            $req = [Net.WebRequest]::Create($url); $req.Proxy = $null; $req.Timeout = 15000
            $resp = $req.GetResponse(); $code = [int]$resp.StatusCode; $resp.Close()
        } catch { }
        Add-Result $ui[0] ($code -eq 200) "($url)"
    }
}

function Test-Jps {
    $r = Invoke-Native "`"$($script:JavaHome)\bin\jps.exe`"" 'jps' 60
    $missing = @($DaemonClass.Keys | Where-Object { $r.Output -notmatch "\b$_\b" })
    Add-Result 'jps shows all 4 daemons' ($missing.Count -eq 0) $(if ($missing.Count) { "(missing: $($missing -join ', '))" } else { '(NameNode DataNode ResourceManager NodeManager)' })
}

function Test-MapReduce {
    $jar = Join-Path $HadoopHome "share\hadoop\mapreduce\hadoop-mapreduce-examples-$HadoopVersion.jar"
    Info 'Running the WordCount MapReduce example on YARN (1-3 minutes)...'
    $r = Invoke-Native "`"$HadoopHome\bin\hadoop.cmd`" jar `"$jar`" wordcount /installer-selftest/input /installer-selftest/output" 'mapreduce-wordcount' 900
    if ($r.ExitCode -ne 0) {
        $why = if ($r.TimedOut) { 'timed out after 15 min' } else { "exit code $($r.ExitCode)" }
        Add-Result 'MapReduce WordCount job' $false $why
        Show-Tail $r.Output 35
        # container logs often hold the real reason
        $containerText = ''
        $ylogs = Join-Path $HadoopHome 'logs\userlogs'
        if (Test-Path $ylogs) {
            Get-ChildItem -LiteralPath $ylogs -Recurse -File -Include 'stderr', 'syslog' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -First 4 |
                ForEach-Object { $containerText += "`n" + (Read-Shared $_.FullName) }
        }
        Show-Diagnosis ($r.Output + $containerText)
        Info "Full log: $($r.Log)"
        return $false
    }
    $c = Invoke-Checked 'Read WordCount output' "`"$HadoopHome\bin\hdfs.cmd`" dfs -cat /installer-selftest/output/part-r-00000" 'mapreduce-output' 120
    if ($c.ExitCode -ne 0) { return $false }
    $counts = @{}
    foreach ($l in ($c.Output -split "`r?`n")) { if ($l -match '^(\S+)\t(\d+)$') { $counts[$Matches[1]] = [int]$Matches[2] } }
    $ok = ($counts['hadoop'] -eq 3) -and ($counts['hello'] -eq 2) -and ($counts['windows'] -eq 2) -and ($counts['works'] -eq 1)
    Add-Result 'MapReduce WordCount job' $ok $(if ($ok) { '(hadoop=3 hello=2 windows=2 - correct)' } else { '(unexpected result)' })
    if (-not $ok) { Show-Tail $c.Output }
    return $ok
}

function Invoke-SelfTest {
    $r = Invoke-Native "`"$($script:JavaHome)\bin\java.exe`" -version" 'java-version' 60
    $javaOk = ($r.ExitCode -eq 0) -and ($r.Output -match 'version "(1\.8|11)[."]')
    Add-Result 'java -version' $javaOk ("(" + (($r.Output -split "`r?`n")[0]).Trim() + ")")
    $r = Invoke-Native "`"$($script:JavaHome)\bin\javac.exe`" -version" 'javac-version' 60
    Add-Result 'javac -version' ($r.ExitCode -eq 0) ("(" + (($r.Output -split "`r?`n")[0]).Trim() + ")")

    $r = Invoke-Native "`"$HadoopHome\bin\hadoop.cmd`" version" 'hadoop-version' 120
    $hOk = ($r.ExitCode -eq 0) -and ($r.Output -match "Hadoop $([regex]::Escape($HadoopVersion))")
    Add-Result 'hadoop version' $hOk "(Hadoop $HadoopVersion)"
    if (-not $hOk) { Show-Tail $r.Output; Show-Diagnosis $r.Output; return }

    $r = Invoke-Native "`"$HadoopHome\bin\hadoop.cmd`" checknative" 'hadoop-checknative' 120
    if ($r.Output -match 'hadoop:\s+true') { Add-Result 'Native Windows library (hadoop.dll)' $true '(loaded)' }
    else { Warn 'hadoop checknative did not report the native library as loaded (see hadoop-checknative.log). HDFS usually still works.' }

    $inputFile = Join-Path $RunLogDir 'selftest-words.txt'
    [IO.File]::WriteAllText($inputFile, "hello hadoop`nhello windows`nhadoop on windows works`nhadoop`n")

    if (-not (Start-Hdfs)) { Add-Result 'YARN / MapReduce' $false '(skipped - HDFS failed)'; return }
    if (-not (Test-Hdfs $inputFile)) { Add-Result 'YARN / MapReduce' $false '(skipped - HDFS failed)'; return }
    if (Start-Yarn) {
        Test-Jps
        Test-WebUi
        [void](Test-MapReduce)
    }
    [void](Invoke-Native "`"$HadoopHome\bin\hdfs.cmd`" dfs -rm -r -f -skipTrash /installer-selftest" 'hdfs-cleanup-final' 120)
}

function Show-Summary {
    Write-Host ''
    Write-Host '==================================== RESULTS ====================================' -ForegroundColor Cyan
    $script:TestResults | Format-Table -AutoSize Test, Result, Detail | Out-String -Width 200 | Write-Host
    $failed = @($script:TestResults | Where-Object { $_.Result -eq 'FAIL' })
    if ($script:Warnings.Count -gt 0) {
        Write-Host 'Warnings:' -ForegroundColor Yellow
        foreach ($w in $script:Warnings) { Write-Host "  - $w" -ForegroundColor Yellow }
        Write-Host ''
    }
    if ($failed.Count -eq 0) {
        Write-Host 'SUCCESS - Hadoop and Java are installed, configured and tested.' -ForegroundColor Green
    } else {
        Write-Host "$($failed.Count) test(s) FAILED - see the messages above. Fix the cause and simply run install-hadoop.cmd again." -ForegroundColor Red
    }
    Write-Host @"

  JAVA_HOME    $($script:JavaHome)
  HADOOP_HOME  $HadoopHome
  Config       $ConfDir
  NameNode     $NameDir
  DataNode     $DataNodeDir
  Installer    $RunLogDir

  Hadoop is RUNNING now (started with start-all.cmd - the 4 "Apache Hadoop
  Distribution" windows: namenode, datanode, resourcemanager, nodemanager).
  In a NEW command prompt (so the new PATH applies):
    jps                      list running Hadoop daemons
    hdfs dfs -ls /           use HDFS
    stop-all.cmd             stop Hadoop
    start-all.cmd            start Hadoop again

  Web UIs:  HDFS  http://localhost:$($script:Ports.NameNodeHttp)
            YARN  http://localhost:$($script:Ports.RmWeb)
"@
}

# =============================================================================
#  uninstall
# =============================================================================
function Invoke-Uninstall {
    $javaOurs = (Test-Path (Join-Path $JavaTarget $JavaMarker)) -or (Test-Path (Join-Path $JavaTarget "jdk8\$JavaMarker"))
    $what = "$HadoopHome (including ALL HDFS data), $WorkDir"
    if ($javaOurs) { $what += ", the JDK this installer put in $JavaTarget" }
    Write-Host "This removes $what, the environment variables and the firewall rule." -ForegroundColor Yellow
    $answer = Read-Host 'Type YES to continue'
    if ($answer -ne 'YES') { Write-Host 'Cancelled.'; return }

    Step 'Stopping Hadoop (stop-all.cmd)'
    Stop-HadoopCluster

    $javaDirs = @()
    if (Test-Path (Join-Path $JavaTarget $JavaMarker)) { $javaDirs += $JavaTarget }
    elseif (Test-Path (Join-Path $JavaTarget "jdk8\$JavaMarker")) { $javaDirs += (Join-Path $JavaTarget 'jdk8') }
    $ourDirs = @($HadoopHome) + $javaDirs

    Step 'Removing environment variables'
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
    try {
        $p = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kept = @($p -split ';' | Where-Object {
            $e = [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\')
            $_ -and -not ($ourDirs | Where-Object { $e.StartsWith($_ + '\', [StringComparison]::OrdinalIgnoreCase) })
        })
        $key.SetValue('Path', ($kept -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally { $key.Close() }
    if ([Environment]::GetEnvironmentVariable('HADOOP_HOME', 'Machine') -eq $HadoopHome) {
        [Environment]::SetEnvironmentVariable('HADOOP_HOME', $null, 'Machine'); Ok 'Removed HADOOP_HOME'
    }
    if ($javaDirs.Count -and ($javaDirs -contains [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine'))) {
        [Environment]::SetEnvironmentVariable('JAVA_HOME', $null, 'Machine'); Ok 'Removed JAVA_HOME'
    }
    Send-EnvironmentChanged
    Ok 'PATH cleaned'

    Step 'Removing firewall rule'
    Get-NetFirewallRule -Group $FwGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    Ok 'Done'

    Step 'Deleting files'
    try { Stop-Transcript | Out-Null } catch { }
    foreach ($d in ($ourDirs + @($WorkDir))) {
        Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $d) { Warn "Some files in $d are locked - delete it manually after a reboot." } else { Ok "Deleted $d" }
    }
    if (-not $javaOurs) { Info "$JavaTarget was not installed by this script - left untouched." }
    Write-Host ''
    Write-Host 'Uninstall finished. (The "Create symbolic links" right granted to your account was left in place.)' -ForegroundColor Green
}

# =============================================================================
#  main
# =============================================================================
$exitCode = 0
$transcript = $false
try {
    Write-Host "Hadoop $HadoopVersion + Java $JavaMajor installer for Windows" -ForegroundColor Cyan
    Write-Host "Hadoop: $HadoopHome    Java: $JavaTarget    Mode: $Mode"

    if (@('help', 'h', '?') -contains $Mode) {
        Write-Host 'Usage: install-hadoop.cmd [uninstall]'
        Write-Host '  (no argument)  install or repair Hadoop + Java, then run the self-test'
        Write-Host '  uninstall      remove everything this installer added'
        exit 0
    }

    Step 'Checking this PC'
    Test-Prerequisites
    foreach ($d in @($WorkDir, $DownloadDir, $RunLogDir)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    try { Start-Transcript -LiteralPath (Join-Path $RunLogDir 'installer.log') | Out-Null; $transcript = $true } catch { }

    if ($Mode -eq 'uninstall') {
        Invoke-Uninstall
        $transcript = $false
    } elseif ($Mode -eq 'install') {
        Step "Java $JavaMajor (Eclipse Temurin JDK)"
        Install-Java
        Step "Apache Hadoop $HadoopVersion"
        Install-Hadoop
        Step 'Windows native helpers (winutils.exe, hadoop.dll, VC++ runtime)'
        Install-Winutils
        Step 'Checking network ports'
        Resolve-Ports
        Step 'Writing Hadoop configuration (single-node / pseudo-distributed)'
        Write-HadoopConfig
        Step 'Setting system environment variables'
        Set-SystemEnvironment
        Step 'Windows permissions and firewall'
        Grant-SymlinkPrivilege
        Set-FirewallRule
        Step 'Self-test: Java, Hadoop, HDFS, YARN, MapReduce'
        Invoke-SelfTest
        Show-Summary
        if (@($script:TestResults | Where-Object { $_.Result -eq 'FAIL' }).Count -gt 0) { $exitCode = 1 }
    } else {
        Fail "Unknown option '$Mode'." @('Run install-hadoop.cmd help for usage.')
    }
} catch {
    $exitCode = 1
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    $hints = $_.Exception.Data['hints']
    if ($hints) { foreach ($h in $hints) { Write-Host "  -> $h" -ForegroundColor Yellow } }
    else {
        if ($_.InvocationInfo) { Write-Host "  (at line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim()))" -ForegroundColor DarkGray }
        Show-Diagnosis $_.Exception.Message
    }
    Write-Host ''
    Write-Host 'Nothing is lost - fix the problem and run install-hadoop.cmd again; finished steps are skipped.' -ForegroundColor Yellow
    if (Test-Path $RunLogDir) { Write-Host "Logs: $RunLogDir" -ForegroundColor Yellow }
} finally {
    if ($transcript) { try { Stop-Transcript | Out-Null } catch { } }
}
exit $exitCode
