#requires -Version 7
<#
.SYNOPSIS
  Git credential helper: serves a per-org GitHub token from Windows Credential Manager.

.DESCRIPTION
  Git calls this as `helper get` and writes key=value lines to stdin (protocol, host, path).
  For a github.com path under a known org it answers with username=x-access-token and the
  token read, inside a child process, by win_credential.ps1 (the sibling script in this folder).
  It answers nothing for any other host or org, so Git falls through to the next helper.
  `store` and `erase` do nothing: the token is rotated with win_credential.ps1 -Action Set,
  never by Git.

  The org-to-entry map is below. It defaults to one org; add pairs for more, in lower case:
      'kacific' = 'gh_kacific_pat'
  or set the environment variable GIT_CREDENTIAL_GITHUB_MAP to  org=entry;org=entry  to override
  the default without editing this file. The entry must be one that win_credential.ps1 accepts.

  Wire it in ~/.gitconfig per org, with useHttpPath = true so Git passes the path (see the
  README, "Windows"). The token never appears in a command-line argument, a file or the console.
#>
param([Parameter(Position = 0)][string]$Verb = 'get')

if ($Verb -ne 'get') { exit 0 }

$map = @{ 'kacific' = 'gh_kacific_pat' }
if ($env:GIT_CREDENTIAL_GITHUB_MAP) {
    $map = @{}
    foreach ($pair in $env:GIT_CREDENTIAL_GITHUB_MAP -split ';') {
        $k, $v = $pair -split '=', 2
        if ($k -and $v) { $map[$k.Trim().ToLowerInvariant()] = $v.Trim() }
    }
}

$kv = @{}
while (($line = [Console]::In.ReadLine()) -ne $null -and $line -ne '') {
    $i = $line.IndexOf('=')
    if ($i -gt 0) { $kv[$line.Substring(0, $i)] = $line.Substring($i + 1) }
}

if ($kv['host'] -ne 'github.com' -or -not $kv['path']) { exit 0 }
$org = ($kv['path'] -split '/')[0].ToLowerInvariant()
if (-not $map.ContainsKey($org)) { exit 0 }

$reader = Join-Path $PSScriptRoot 'win_credential.ps1'
$tok = & "$PSHOME\pwsh.exe" -NoProfile -File $reader -Action Get -Name $map[$org] 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrEmpty($tok)) { exit 0 }   # fail open: let Git try the next helper

[Console]::Out.Write("username=x-access-token`npassword=$tok`n")
$tok = $null
