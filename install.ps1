<#
.SYNOPSIS
  Puts cpanel-deploy into a project, or updates it there.
.EXAMPLE
  .\install.ps1 -Project C:\code\sysnav-smartops
#>
param([Parameter(Mandatory = $true)][string]$Project)
$ErrorActionPreference = 'Stop'
$Src = $PSScriptRoot
if (-not (Test-Path $Project)) { throw "no folder $Project" }
$D = Join-Path $Project 'deploy'
New-Item -ItemType Directory -Force (Join-Path $D 'server'), (Join-Path $D 'clients') | Out-Null
$version = (Get-Content (Join-Path $Src 'VERSION') -Raw).Trim()
function CopyLf([string]$from, [string]$to) {
    # Server scripts must keep Unix line endings even when Git on Windows converted them.
    $text = [IO.File]::ReadAllText($from) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($to, $text)
}
Copy-Item (Join-Path $Src 'client\deploy.ps1') (Join-Path $D 'deploy.ps1') -Force
foreach ($f in 'cron.sh', 'activate.sh', 'preflight.sh', 'manifest.php', 'db.php') { CopyLf (Join-Path $Src "server\$f") (Join-Path $D "server\$f") }
Copy-Item (Join-Path $Src 'templates\client.example.json') (Join-Path $D 'clients\client.example.json') -Force
CopyLf (Join-Path $Src 'templates\gitignore') (Join-Path $D '.gitignore')
CopyLf (Join-Path $Src 'templates\gitattributes') (Join-Path $D '.gitattributes')
Copy-Item (Join-Path $Src 'VERSION') (Join-Path $D 'VERSION') -Force
Copy-Item (Join-Path $Src 'LICENSE') (Join-Path $D 'LICENSE-cpanel-deploy.txt') -Force
if (-not (Test-Path (Join-Path $D 'project.json'))) { Copy-Item (Join-Path $Src 'templates\project.json') (Join-Path $D 'project.json'); Write-Host 'created deploy\project.json: fill it in' -ForegroundColor Yellow }
if (-not (Test-Path (Join-Path $D 'env.example'))) { Copy-Item (Join-Path $Src 'templates\env.example') (Join-Path $D 'env.example'); Write-Host 'created deploy\env.example: adjust it' -ForegroundColor Yellow }
$readme = @"
# Deploying this app

This folder is cpanel-deploy $version.
Do not edit ``deploy.ps1`` or ``server/`` here: update them with cpanel-deploy's ``install`` script.

- ``project.json``: what this app needs (in Git)
- ``clients/<name>.json``: one server each (not in Git)
- ``.\deploy\deploy.ps1 -Client <name> -Setup``, then ``-Check``, then ``.\deploy\deploy.ps1 -Client <name>``
"@
[IO.File]::WriteAllText((Join-Path $D 'README.md'), ($readme -replace "`r`n", "`n") + "`n")
# release archives and downloaded database backups (customer data) never go into Git
$gi = Join-Path $Project '.gitignore'
$have = if (Test-Path $gi) { @(Get-Content $gi) } else { @() }
foreach ($line in '/dist/', '/backups/') { if ($have -notcontains $line) { Add-Content -Path $gi -Value $line } }
Write-Host "cpanel-deploy $version installed in $D" -ForegroundColor Green
