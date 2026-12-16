<#
.SYNOPSIS
  cpanel-deploy: build on this PC, upload over FTP, and let one cron job on the server put the
  release live. No SSH needed. Works with cPanel and DirectAdmin.

.DESCRIPTION
  Reads deploy/project.json (what the app needs; in Git) and deploy/clients/<name>.json (one
  server; never in Git: it holds passwords). Builds, packs one release.tar.gz with a checksum,
  uploads it to <remote_root>/incoming/, and waits while the server's cron job
  (deploy/server/cron.sh, every minute) checks the server, backs up the database, migrates,
  switches the site to the new release and checks that it answers. Prints the server's log.

.EXAMPLE
  .\deploy\deploy.ps1 -Client acme -Setup        # once per server
  .\deploy\deploy.ps1 -Client acme -Check        # server checks, changes nothing
  .\deploy\deploy.ps1 -Client acme               # build, upload, go live
  .\deploy\deploy.ps1 -All                       # every client in deploy\clients, one after another
  .\deploy\deploy.ps1 -Client acme -Info         # releases, backups, PHP, disk
  .\deploy\deploy.ps1 -Client acme -Backup       # back up the database and download it
  .\deploy\deploy.ps1 -Client acme -Restore smartops-20261216-101500-pre-deploy.sql.gz
  .\deploy\deploy.ps1 -Client acme -Rollback     # the previous release (the database stays)
  .\deploy\deploy.ps1 -Client acme -Maintenance on
  .\deploy\deploy.ps1 -Client acme -Artisan "migrate:status"
  .\deploy\deploy.ps1 -Client acme -Cleanup           # remove the old install and leftovers
  .\deploy\deploy.ps1 -Client acme -Log
#>
[CmdletBinding()]
param(
    [string]$Client = '',
    [switch]$All,
    [switch]$Setup,
    [switch]$Check,
    [switch]$Info,
    [switch]$Log,
    [switch]$Status,
    [switch]$Rollback,
    [switch]$Backup,
    [string]$Restore = '',
    [ValidateSet('', 'on', 'off')][string]$Maintenance = '',
    [string]$Artisan = '',
    [switch]$Cleanup,
    [switch]$SkipBuild,
    [switch]$SkipPull,
    [switch]$AllowDirty,
    [switch]$DryRun,
    [switch]$Yes,
    [int]$WaitMinutes = 20
)

$ErrorActionPreference = 'Stop'
$ToolVersion = '1.3.0'
$DeployDir = $PSScriptRoot
$Project = (Resolve-Path (Join-Path $DeployDir '..')).Path
Set-Location $Project
$OnWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or ($IsWindows -eq $true)
$Curl = if ($OnWindows) { 'curl.exe' } else { 'curl' }
$Temp = [IO.Path]::GetTempPath()

function Step($text) { Write-Host "`n==> $text" -ForegroundColor Cyan }
function Note($text) { Write-Host "    $text" -ForegroundColor DarkGray }
function Good($text) { Write-Host $text -ForegroundColor Green }
function Warn($text) { Write-Host $text -ForegroundColor Yellow }
function WriteLf([string]$path, [string[]]$lines) { [IO.File]::WriteAllText($path, (($lines -join "`n") + "`n")) }
function TempFile([string]$suffix) { Join-Path $Temp ('cpd-' + [guid]::NewGuid().ToString('N') + $suffix) }
function B64([string]$s) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
function Plain([Security.SecureString]$s) { [Net.NetworkCredential]::new('', $s).Password }
function Shell([string]$command) {
    Note "> $command"
    # Out-Host: a build's output must not become part of what a function returns. No 2>&1:
    # Windows PowerShell 5.1 turns every stderr line (Composer progress) into an error.
    if ($OnWindows) { & cmd.exe /d /c $command | Out-Host } else { & bash -c $command | Out-Host }
    if ($LASTEXITCODE -ne 0) { throw "'$command' failed (exit $LASTEXITCODE)" }
}
function Val($obj, [string]$name, $default = '') {
    if ($null -ne $obj -and $obj.PSObject.Properties.Name -contains $name -and $null -ne $obj.$name -and "$($obj.$name)" -ne '') { return $obj.$name }
    $default
}
function RandomHex([int]$bytes) {
    $b = New-Object byte[] $bytes
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    ([BitConverter]::ToString($b) -replace '-', '').ToLower()
}

# ------------------------------------------------------------------ project and client files
$ProjectFile = Join-Path $DeployDir 'project.json'
if (-not (Test-Path $ProjectFile)) { throw "deploy\project.json is missing: copy it from the cpanel-deploy templates" }
$P = Get-Content $ProjectFile -Raw | ConvertFrom-Json
$AppName = Val $P 'app'
if (-not $AppName) { throw 'deploy\project.json: "app" is required' }
$ClientsDir = Join-Path $DeployDir 'clients'

function ClientFiles {
    @(Get-ChildItem -Path $ClientsDir -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.example.json' })
}
function LoadClient([string]$name) {
    if (-not $name) {
        $files = ClientFiles
        if ($files.Count -eq 1) { $name = $files[0].BaseName }
        elseif ($files.Count -eq 0) { $name = 'production' }
        else { throw "Several clients in deploy\clients: choose one with -Client ($(($files | ForEach-Object BaseName) -join ', ')) or use -All" }
    }
    $file = Join-Path $ClientsDir "$name.json"
    if (-not (Test-Path $file)) {
        New-Item -ItemType Directory -Force -Path $ClientsDir | Out-Null
        Copy-Item (Join-Path $ClientsDir 'client.example.json') $file
        Warn "Created $file - fill it in, then run this again."
        exit 1
    }
    $c = Get-Content $file -Raw | ConvertFrom-Json
    foreach ($key in @('host', 'cpanel_user', 'remote_root', 'docroot', 'app_url')) {
        $v = Val $c $key
        if (-not $v -or "$v" -like '*CHANGE*') { throw "Set '$key' in $file" }
    }
    if ("$(Val $c 'remote_root')" -match '(^/|\.\.)') { throw "remote_root in $file must be a folder under the home folder, like apps/$AppName" }
    $c | Add-Member -NotePropertyName '_name' -NotePropertyValue $name -Force
    $c | Add-Member -NotePropertyName '_file' -NotePropertyValue $file -Force
    $c
}

# ------------------------------------------------------------------ FTP (curl)
$script:C = $null
$script:CurlConfig = $null
function Use-Client($c) {
    if ($script:CurlConfig -and (Test-Path $script:CurlConfig)) { Remove-Item $script:CurlConfig }
    $script:C = $c
    $script:CurlConfig = $null
    $script:Root = (Val $c 'remote_root').TrimEnd('/')
    $prefix = "$(Val $c 'ftp_path_prefix')".Trim('/')
    $script:FtpBase = if ($prefix) { "$prefix/" } else { '' }
    $script:FtpHost = Val $c 'ftp_host' (Val $c 'host')
    $script:FtpPort = Val $c 'ftp_port' 21
    $script:FtpUser = Val $c 'ftp_user' (Val $c 'cpanel_user')
    $script:FtpTls = @(switch ("$(Val $c 'ftp_tls' 'require')".ToLower()) {
            'none' { }
            'insecure' { '--ssl-reqd'; '--insecure' }
            default { '--ssl-reqd' }
        })
}
function FtpLogin {
    if ($script:CurlConfig) { return }
    $pw = $env:CPANEL_DEPLOY_FTP_PASSWORD
    if (-not $pw) { $pw = "$(Val $script:C 'ftp_password')" }
    if (-not $pw) { $pw = Plain (Read-Host "FTP password for $script:FtpUser on $script:FtpHost" -AsSecureString) }
    $escaped = ("${script:FtpUser}:$pw") -replace '\\', '\\' -replace '"', '\"'
    $script:CurlConfig = TempFile '.cfg'
    WriteLf $script:CurlConfig @("user = ""$escaped""")
}
function FtpUrl([string]$path) { "ftp://$($script:FtpHost):$($script:FtpPort)/$($script:FtpBase)$path" }
function CurlHint([int]$code) {
    switch ($code) {
        67 { ' (wrong FTP user or password)' }
        { $_ -in 7, 28 } { ' (cannot reach the FTP server: check host, ftp_host and ftp_port)' }
        { $_ -in 35, 60, 64 } { ' (TLS problem: set "ftp_host" to the name on the server certificate, usually the server hostname from the hosting welcome email; or "ftp_tls": "insecure")' }
        9 { ' (folder refused: check ftp_path_prefix and that the FTP account can reach the home folder)' }
        default { '' }
    }
}
function FtpPut([string]$local, [string]$remote, [switch]$Resume) {
    FtpLogin
    $a = @('-sS', '--fail', '--ftp-create-dirs', '--retry', '3', '--retry-delay', '5', '-K', $script:CurlConfig) + $script:FtpTls
    if ($Resume) { $a += @('-C', '-') }
    $a += @('-T', $local, (FtpUrl $remote))
    & $Curl @a
    if ($LASTEXITCODE -ne 0) { throw "FTP upload of $(Split-Path $local -Leaf) failed (curl exit $LASTEXITCODE)$(CurlHint $LASTEXITCODE)" }
}
function FtpGet([string]$remote) {
    FtpLogin
    $a = @('-s', '--fail', '-K', $script:CurlConfig) + $script:FtpTls + @((FtpUrl $remote))
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $Curl @a 2>$null } finally { $ErrorActionPreference = $old }
    if ($LASTEXITCODE -ne 0) { return $null }
    ($out -join "`n")
}
function FtpDownload([string]$remote, [string]$local) {
    FtpLogin
    $a = @('-sS', '--fail', '-K', $script:CurlConfig) + $script:FtpTls + @('-o', $local, (FtpUrl $remote))
    & $Curl @a
    if ($LASTEXITCODE -ne 0) { throw "Download of $remote failed (curl exit $LASTEXITCODE)$(CurlHint $LASTEXITCODE)" }
}
function FtpDelete([string]$remote) {
    FtpLogin
    $dir = ($remote -replace '/[^/]*$', '')
    $name = ($remote -replace '^.*/', '')
    $a = @('-s', '-K', $script:CurlConfig) + $script:FtpTls + @('-Q', "-DELE $name", ((FtpUrl $dir) + '/'))   # '-': after curl has changed into the folder
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $Curl @a 2>$null | Out-Null } finally { $ErrorActionPreference = $old }
}
function FtpRequest([string]$name, [string]$content = '') {
    $tmp = TempFile '.req'
    if (-not $content) { $content = (Get-Date).ToString('o') }
    WriteLf $tmp @($content)
    try { FtpPut $tmp "$script:Root/incoming/$name" } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
}
# Most hosts put accounts in /home; some use /home2, /home3 and so on (cPanel > General Information > Home Directory).
function HomeDir { $h = Val $script:C 'home_dir' ''; if ($h) { $h.TrimEnd('/') } else { "/home/$(Val $script:C 'cpanel_user')" } }
function CronLine { "/bin/bash $(HomeDir)/$script:Root/bin/cron.sh >/dev/null 2>&1" }
function WaitFor([scriptblock]$done, [string]$what, [int]$minutes) {
    $deadline = (Get-Date).AddMinutes($minutes)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 8
        $r = & $done
        if ($r) { Write-Host ''; return $r }
        Write-Host '.' -NoNewline
    }
    Write-Host ''
    throw "No $what after $minutes minutes. Is the cron job set up (cPanel > Cron Jobs, every minute)?`n  $(CronLine)`nThen: deploy.ps1 -Log"
}
function AskFor([string]$requestFile, [string]$resultFile, [string]$content, [string]$what, [int]$minutes = 5) {
    FtpDelete "$script:Root/incoming/$resultFile"
    FtpRequest $requestFile $content
    Write-Host "Waiting for the server's cron job" -NoNewline
    WaitFor { FtpGet "$script:Root/incoming/$resultFile" } $what $minutes
}
function StatusChanged([string]$before) {
    $s = FtpGet "$script:Root/incoming/STATUS"
    if ($s -and $s -ne $before -and $s -notmatch '^RUNNING') { return $s }
    $null
}
function UploadRunner {
    # This copy's server scripts, so -Check and the first deploy use them.
    foreach ($f in @('cron.sh', 'preflight.sh', 'activate.sh', 'manifest.php', 'db.php')) {
        $lf = TempFile ".$f"
        [IO.File]::WriteAllText($lf, ([IO.File]::ReadAllText((Join-Path $DeployDir "server/$f")) -replace "`r`n", "`n"))
        try { FtpPut $lf "$script:Root/bin/$f" } finally { Remove-Item $lf -ErrorAction SilentlyContinue }
    }
    FtpPut $ProjectFile "$script:Root/bin/project.json"
}

# ------------------------------------------------------------------ commands
function Do-Setup {
    $c = $script:C
    Step "Setup for $($c._name): $(Val $c 'app_url')"
    $conf = TempFile '.conf'
    $q = { param($v) "'" + ("$v" -replace "'", "'\''") + "'" }
    WriteLf $conf @(
        "# written by deploy.ps1 -Setup ($ToolVersion)",
        "DOCROOT=$(& $q (Val $c 'docroot'))",
        "PHP_BIN=$(& $q (Val $c 'php_bin'))",
        "LEGACY=$(& $q (Val $c 'legacy_path'))")
    $files = @($conf)
    try {
        UploadRunner
        FtpPut $conf "$script:Root/bin/deploy.conf"
        if (Val $c 'legacy_path') {
            Note "An existing install at ~/$(Val $c 'legacy_path') will be taken over on the first deploy:"
            Note "its .env (with APP_KEY) and its files are copied; the database is backed up and updated in place."
        }
        else {
            $db = Val $c 'db'
            $dbName = Val $db 'name'; $dbUser = Val $db 'user'; $dbPass = "$(Val $db 'password')"
            if (-not $dbName -and -not $dbUser) {
                # An install that already runs from releases/ and shared/ (an earlier deploy script):
                # its shared/.env is used as it is. -Check and the deploy refuse if there is none.
                Note "No db and no legacy_path: the server must already have ~/$script:Root/shared/.env (an install"
                Note "that already uses releases/, shared/ and current). It is used as it is; -Check confirms it."
                return Finish-Setup $c $files
            }
            if (-not $dbName -or -not $dbUser) { throw "Set db.name and db.user in $($c._file) (cPanel > MySQL Databases), or legacy_path for an existing install" }
            if (-not $dbPass) { $dbPass = Plain (Read-Host "Database password for $dbUser" -AsSecureString) }
            $example = Join-Path $Project (Val $P 'env_example' 'deploy/env.example')
            if (-not (Test-Path $example)) { throw "$example not found (project.json env_example)" }
            $bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
            $key = 'base64:' + [Convert]::ToBase64String($bytes)
            $quoted = '"' + ($dbPass -replace '\\', '\\' -replace '"', '\"') + '"'
            $set = @{ APP_KEY = $key; APP_URL = (Val $c 'app_url'); APP_ENV = 'production'; APP_DEBUG = 'false'
                DB_CONNECTION = 'mysql'; DB_HOST = (Val $db 'host' 'localhost'); DB_PORT = (Val $db 'port' '3306')
                DB_DATABASE = $dbName; DB_USERNAME = $dbUser; DB_PASSWORD = $quoted }
            $extra = Val $c 'env'
            if ($extra) { foreach ($kv in $extra.PSObject.Properties) { $set[$kv.Name] = "$($kv.Value)" } }
            $seen = @{}
            $lines = foreach ($line in (Get-Content $example)) {
                if ($line -match '^([A-Z][A-Z0-9_]*)=' -and $set.ContainsKey($Matches[1])) { $seen[$Matches[1]] = 1; "$($Matches[1])=$($set[$Matches[1]])" } else { $line }
            }
            $lines = @($lines) + @($set.Keys | Where-Object { -not $seen.ContainsKey($_) } | Sort-Object | ForEach-Object { "$_=$($set[$_])" })
            $envNew = TempFile '.env'; $files += $envNew
            WriteLf $envNew $lines
            FtpPut $envNew "$script:Root/incoming/env.new"

            $answers = Val $c 'install'
            if ($answers) {
                $inst = TempFile '.install'; $files += $inst
                WriteLf $inst @($answers.PSObject.Properties | ForEach-Object {
                        if ($_.Name -notmatch '^[A-Z][A-Z0-9_]*$') { throw "install keys must be UPPER_CASE ($($_.Name))" }
                        "$($_.Name)='$(B64 "$($_.Value)")'"
                    })
                FtpPut $inst "$script:Root/incoming/install.env"
            }
            Note "A new .env goes up (used only when the server has none: an existing one is never replaced)."
        }
    }
    finally { $files | ForEach-Object { Remove-Item $_ -ErrorAction SilentlyContinue } }
    Finish-Setup $c @()
}

function Finish-Setup($c, $files) {
    $files | ForEach-Object { Remove-Item $_ -ErrorAction SilentlyContinue }
    Good @"

Setup files uploaded. Now, once, in cPanel:
  1. Cron Jobs > Add New Cron Job: Common Settings "Once Per Minute", Command:
       $(CronLine)
  2. MultiPHP Manager: PHP $(Val $P 'php_min' '8.3') or newer for the domain.
  3. SSL/TLS Status: run AutoSSL for the domain.
Then, after a minute:
  .\deploy\deploy.ps1 -Client $($c._name) -Check
  .\deploy\deploy.ps1 -Client $($c._name)
"@
}

function Do-Check {
    Step "Checking the server for $($script:C._name)"
    UploadRunner
    $out = AskFor 'check.request' 'check.log' '' 'check result' 3
    Write-Host $out
    if ($out -match '\[FAIL\]') { throw 'Server checks failed: fix the [FAIL] items above and run again.' }
}

function Do-Info {
    $out = AskFor 'info.request' 'info.txt' '' 'server information' 3
    Write-Host $out
}

function Do-Backup {
    Step "Backing up the database of $($script:C._name)"
    $out = AskFor 'backup.request' 'backup.log' '' 'backup result' 20
    Write-Host $out
    $last = ($out -split "`n" | Where-Object { $_ } | Select-Object -Last 1)
    if ($last -notmatch '^OK (.+)$') { throw 'Backup failed: the lines above say why.' }
    $name = $Matches[1].Trim()
    $dir = Join-Path $Project "backups/$($script:C._name)"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $local = Join-Path $dir $name
    FtpDownload "$script:Root/incoming/backup-latest.sql.gz" $local
    FtpDelete "$script:Root/incoming/backup-latest.sql.gz"
    Good "Saved $local ($([math]::Round((Get-Item $local).Length / 1MB, 2)) MB). It also stays on the server in shared/backups."
}

function Do-Restore([string]$name) {
    Step "Restore $name on $($script:C._name)"
    Warn "This replaces the whole database of $(Val $script:C 'app_url') with the backup $name."
    Warn "The database as it is now is backed up first, so this can be undone."
    if (-not $Yes) {
        $typed = Read-Host "Type the client name ($($script:C._name)) to go ahead"
        if ($typed -ne $script:C._name) { throw 'Not confirmed: nothing was changed.' }
    }
    $out = AskFor 'restore.request' 'restore.log' $name 'restore result' 30
    Write-Host $out
    if (($out -split "`n" | Where-Object { $_ } | Select-Object -Last 1) -notmatch '^OK') { throw 'Restore failed: the lines above say why.' }
}

function Do-Simple([string]$request, [string]$content, [string]$what) {
    $before = FtpGet "$script:Root/incoming/STATUS"
    FtpRequest $request $content
    Write-Host "Waiting for the server's cron job" -NoNewline
    $st = WaitFor { StatusChanged $before } $what 5
    Write-Host $st
    if ($st -notmatch '^OK') { throw "$what failed: deploy.ps1 -Log shows why" }
}

function Do-Artisan([string]$line) {
    $out = AskFor 'artisan.request' 'artisan.log' $line 'command result' 10
    Write-Host $out
}

function Do-Cleanup {
    Step "Clean-up on $($script:C._name)"
    UploadRunner
    $out = AskFor 'cleanup.request' 'cleanup.log' 'list' 'clean-up list' 5
    Write-Host $out
    if ($out -notmatch '(?m)^can go') { return }
    if (-not $Yes) {
        $answer = Read-Host 'Delete these from the server? Type yes'
        if ($answer -ne 'yes') { Note 'Nothing removed.'; return }
    }
    $out = AskFor 'cleanup.request' 'cleanup.log' 'apply' 'clean-up result' 10
    Write-Host $out
    if ($out -notmatch '(?m)^OK') { throw 'clean-up failed: see above' }
}

function Do-Log {
    $l = FtpGet "$script:Root/incoming/deploy.log"
    if ($l) { Write-Host (($l -split "`n" | Select-Object -Last 100) -join "`n") } else { Write-Host 'No deploy log yet.' }
    $s = FtpGet "$script:Root/incoming/STATUS"
    if ($s) { Write-Host "`nSTATUS: $s" }
}

# ------------------------------------------------------------------ build and pack (once per run)
$script:Release = $null
function Build-Release {
    if ($script:Release) { return $script:Release }
    foreach ($tool in @('git', 'tar', $Curl)) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "'$tool' is not installed or not on PATH" }
    }
    $dirty = (& git status --porcelain --untracked-files=no) -join "`n"
    if ($dirty -and -not $AllowDirty) { throw "There are uncommitted changes. Commit them first (or -AllowDirty):`n$dirty" }
    $branch = (& git rev-parse --abbrev-ref HEAD).Trim()
    if (-not $SkipBuild) {
        if (-not $SkipPull) { Step 'git pull'; & git pull --ff-only | Out-Host; if ($LASTEXITCODE -ne 0) { throw 'git pull failed (resolve it, or use -SkipPull)' } }
        Step 'Building'
        foreach ($cmd in @(Val $P 'build' @())) { Shell $cmd }
    }
    foreach ($f in @(Val $P 'require_files' @())) {
        if (-not (Test-Path (Join-Path $Project $f))) { throw "$f is missing: build first (run without -SkipBuild)" }
    }

    Step 'Packing the release'
    $rev = "$((& git rev-parse --short HEAD).Trim()) $branch $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
    if ($dirty) { $rev += ' with uncommitted changes' }
    $dist = Join-Path $Project 'dist'
    New-Item -ItemType Directory -Force $dist | Out-Null
    Remove-Item (Join-Path $Project 'bootstrap/cache/*.php'), (Join-Path $Project 'public/hot') -ErrorAction SilentlyContinue
    WriteLf (Join-Path $Project 'REVISION') @($rev)
    # Exclusions are anchored at the project root: Windows' tar matches --exclude at any depth,
    # which once dropped vendor/*/dist folders. The file list is built here instead.
    $skip = @('.git', 'node_modules', 'dist', 'backups', '.env', 'deploy/clients', 'public/hot', 'public/storage') + @(Val $P 'exclude' @())
    $skip = $skip | ForEach-Object { $_.Trim('/').Replace('\', '/') } | Where-Object { $_ -and $_ -notlike 'deploy/server*' -and $_ -ne 'deploy' }
    $root = $Project.TrimEnd('\', '/')
    $list = New-Object Collections.Generic.List[string]
    $stack = New-Object Collections.Generic.Stack[string]
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($item in (Get-ChildItem -Force -LiteralPath $dir)) {
            $rel = $item.FullName.Substring($root.Length + 1).Replace('\', '/')
            $excluded = $false
            foreach ($s in $skip) { if ($rel -eq $s -or $rel.StartsWith("$s/") -or ($s.Contains('*') -and $rel -like $s)) { $excluded = $true; break } }
            # Git folders inside packages (Composer installs from source when a download fails)
            if ($item.Name -eq '.git' -or $item.Name -eq '.github') { $excluded = $true }
            if ($excluded -or $rel -like 'bootstrap/cache/*.php') { continue }
            $list.Add("./$rel")
            if ($item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($item.FullName) }
        }
    }
    foreach ($f in @('cron.sh', 'activate.sh', 'preflight.sh')) {
        if ([IO.File]::ReadAllText((Join-Path $DeployDir "server/$f")).Contains("`r")) {
            throw "deploy/server/$f has Windows line endings: run  git add --renormalize deploy  (deploy/.gitattributes keeps them as LF)"
        }
    }
    foreach ($f in @('deploy/project.json', 'deploy/server/cron.sh', 'deploy/server/activate.sh', 'REVISION')) {
        if (-not $list.Contains("./$f")) { throw "$f would not be in the release: check exclude in project.json" }
    }
    $archive = Join-Path $dist 'release.tar.gz'
    $fileList = TempFile '.txt'
    Remove-Item $archive -ErrorAction SilentlyContinue
    WriteLf $fileList ($list | Sort-Object)
    try {
        & tar -czf $archive --no-recursion -T $fileList
        if ($LASTEXITCODE -ne 0) { throw "tar failed (exit $LASTEXITCODE)" }
    }
    finally { Remove-Item $fileList, (Join-Path $Project 'REVISION') -ErrorAction SilentlyContinue }
    $hash = (Get-FileHash $archive -Algorithm SHA256).Hash.ToLower()
    WriteLf "$archive.sha256" @("$hash  release.tar.gz")
    Note ('{0} files, {1:N1} MB, {2}' -f $list.Count, ((Get-Item $archive).Length / 1MB), $rev)
    $script:Release = $archive
    $archive
}

function Do-Deploy {
    $c = $script:C
    $archive = Build-Release
    if ($DryRun) { Good "Dry run: $archive is ready and nothing was uploaded."; return }
    Step "Uploading to $($c._name) ($(Val $c 'app_url'))"
    $before = FtpGet "$script:Root/incoming/STATUS"
    if (-not (FtpGet "$script:Root/bin/deploy.conf")) { throw "This server has not been set up: run deploy.ps1 -Client $($c._name) -Setup" }
    FtpDelete "$script:Root/incoming/release.tar.gz.sha256"
    FtpPut $archive "$script:Root/incoming/release.tar.gz" -Resume
    FtpPut "$archive.sha256" "$script:Root/incoming/release.tar.gz.sha256"   # last: it marks the upload complete
    Step 'Waiting for the server (the cron job runs every minute)'
    $st = WaitFor { StatusChanged $before } 'deploy result' $WaitMinutes
    $l = FtpGet "$script:Root/incoming/deploy.log"
    if ($l) {
        $lines = $l -split "`n"
        $start = [Array]::FindLastIndex($lines, [Predicate[string]] { param($x) $x -match '=== deploy' })
        Write-Host (($lines | Select-Object -Skip ([Math]::Max(0, $start))) -join "`n")
    }
    if ($st -match '^OK') { Good "`nLive: $(Val $c 'app_url')  ($st)" }
    else { throw "Deploy to $($c._name) failed ($st). The log above says why; the previous version is still live." }
}

# ------------------------------------------------------------------ main
try {
    if (-not (Get-Command $Curl -ErrorAction SilentlyContinue)) { throw "$Curl is not available (Windows 10 and newer include it)" }
    $targets = if ($All) { @(ClientFiles | ForEach-Object { LoadClient $_.BaseName }) } else { @(LoadClient $Client) }
    if ($targets.Count -eq 0) { throw 'No client files in deploy\clients' }
    $failed = @()
    foreach ($t in $targets) {
        Use-Client $t
        try {
            if ($Setup) { Do-Setup }
            elseif ($Check) { Do-Check }
            elseif ($Info) { Do-Info }
            elseif ($Log) { Do-Log }
            elseif ($Status) { Write-Host "$($t._name): $(FtpGet "$script:Root/incoming/STATUS")" }
            elseif ($Backup) { Do-Backup }
            elseif ($Restore) { Do-Restore $Restore }
            elseif ($Rollback) { Step "Rolling back $($t._name)"; Do-Simple 'rollback.request' '' 'rollback' }
            elseif ($Maintenance) { Do-Simple 'maintenance.request' $Maintenance "maintenance $Maintenance" }
            elseif ($Artisan) { Do-Artisan $Artisan }
            elseif ($Cleanup) { Do-Cleanup }
            else { Do-Deploy }
        }
        catch {
            if (-not $All) { throw }
            Write-Host $_.Exception.Message -ForegroundColor Red
            $failed += $t._name
        }
    }
    if ($failed.Count -gt 0) { throw "Failed for: $($failed -join ', ')" }
}
finally {
    if ($script:CurlConfig -and (Test-Path $script:CurlConfig)) { Remove-Item $script:CurlConfig }
}
