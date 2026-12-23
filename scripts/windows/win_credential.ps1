#requires -Version 7
<#
.SYNOPSIS
  Store, check and read tokens in Windows Credential Manager without ever echoing a value.

.DESCRIPTION
  Windows counterpart of the macOS Keychain entries used by the direnv pattern in this repo's README.
  The token is typed at a hidden prompt, held in memory only, written with the Win32 CredWrite API
  (never via a command-line argument, so it cannot appear in a process list or in PowerShell
  history), and cleared afterwards.

  Actions
    List      Which of the known entries exist (names only, never values).
    Set       Prompt for the token with a hidden prompt and store it.
    Test      Ask the issuer who the token is (a read-only whoami call) and print identity and
              expiry only. GitHub: GET /user, plus one repo read if -Repo owner/name is given.
              Asana: GET /users/me. NVD: a stored key against a random key (see the code comment).
    Get       Print the value, for use INSIDE a command substitution only, for example
              export GH_TOKEN="$(pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Get -Name gh_kacific_pat)"
              It refuses to print to a terminal, so a stray run cannot leak the value on screen.
              A pipe is not a terminal: the check is only "stdout is redirected", so a pipe into
              head or tee prints the full value. Do not test the refusal against a live entry.
    SelfTest  Round-trip a dummy value through CredWrite and CredRead, then delete it.

  Never run Get with the output shown, redirected to a file, piped into head, tee or a pager, or
  piped into a script that reads the script text from the same stdin. No account email addresses or host addresses are stored in
  this file by design.

  To add another entry name, add it to the ValidateSet on -Name and to $Labels below. Entry names
  match the macOS Keychain names so the same name works on both systems.
#>
param(
    [Parameter(Mandatory)][ValidateSet('List', 'Set', 'Test', 'Get', 'SelfTest')][string]$Action,
    [ValidateSet('gh_kacific_pat', 'gh_personal_pat', 'asana_sc_pat', 'asana_itsupport_pat', 'nvd_api_key')][string]$Name,
    # Test for GitHub entries only: an optional owner/name whose read proves the token can see that repo.
    [ValidatePattern('^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$')][string]$Repo
)

$ErrorActionPreference = 'Stop'

# Generic label stored beside each entry (the real identity is whatever the token authenticates as).
$Labels = @{
    gh_kacific_pat      = 'kacific-org'
    gh_personal_pat     = 'personal'
    asana_sc_pat        = 'operator'
    asana_itsupport_pat = 'it-support'
    nvd_api_key         = 'nvd'
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class WinCred {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct CREDENTIAL {
        public uint Flags; public uint Type; public string TargetName; public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize; public IntPtr CredentialBlob; public uint Persist;
        public uint AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
    }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredWrite(ref CREDENTIAL c, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredRead(string target, uint type, uint flags, out IntPtr cred);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredDelete(string target, uint type, uint flags);
    [DllImport("advapi32.dll")] static extern void CredFree(IntPtr cred);

    public static void Write(string target, string user, string secret) {
        byte[] b = Encoding.Unicode.GetBytes(secret);
        IntPtr p = Marshal.AllocHGlobal(b.Length);
        try {
            Marshal.Copy(b, 0, p, b.Length);
            CREDENTIAL c = new CREDENTIAL();
            c.Type = 1; c.TargetName = target; c.UserName = user;
            c.CredentialBlobSize = (uint)b.Length; c.CredentialBlob = p; c.Persist = 2;
            if (!CredWrite(ref c, 0)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            for (int i = 0; i < b.Length; i++) Marshal.WriteByte(p, i, 0);
            Marshal.FreeHGlobal(p);
            Array.Clear(b, 0, b.Length);
        }
    }
    public static string Read(string target) {
        IntPtr p;
        if (!CredRead(target, 1, 0, out p)) return null;
        try {
            CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
            return Marshal.PtrToStringUni(c.CredentialBlob, (int)c.CredentialBlobSize / 2);
        } finally { CredFree(p); }
    }
    public static bool Exists(string target) {
        IntPtr p;
        if (!CredRead(target, 1, 0, out p)) return false;
        CredFree(p); return true;
    }
    public static void Delete(string target) { CredDelete(target, 1, 0); }
}
'@

function Test-Shape([string]$name, [string]$value) {
    # Shape checks only (prefix and length); they never print the value.
    if ($name -like 'gh_*') { return ($value -match '^(github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9]{20,})$') }
    # NVD API keys are a UUID (8-4-4-4-12 hex).
    if ($name -eq 'nvd_api_key') { return ($value -match '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') }
    # Asana PATs: current form is version/gid/id:secret (a colon is part of the token); older forms use
    # slashes only. Accept letters, digits and / : _ - with no spaces, at least 30 characters.
    return ($value -match '^[A-Za-z0-9/:_\-]{30,}$')
}

switch ($Action) {
    'List' {
        foreach ($n in $Labels.Keys | Sort-Object) {
            '{0,-22} {1}' -f $n, $(if ([WinCred]::Exists($n)) { 'present' } else { 'absent' })
        }
    }
    'SelfTest' {
        $t = 'win_credential_selftest'
        $dummy = 'selftest-' + [guid]::NewGuid().ToString('N')
        [WinCred]::Write($t, 'selftest', $dummy)
        $back = [WinCred]::Read($t)
        [WinCred]::Delete($t)
        $gone = -not [WinCred]::Exists($t)
        if ($back -eq $dummy -and $gone) { 'SelfTest: write, read-back and delete all OK (dummy value, now removed)' }
        else { throw 'SelfTest: FAILED' }
    }
    'Set' {
        if (-not $Name) { throw 'Set needs -Name' }
        $ss = Read-Host -Prompt "Paste the token for $Name (nothing will show), then press Enter" -AsSecureString
        $plain = [System.Net.NetworkCredential]::new('', $ss).Password.Trim()
        $ss.Dispose()
        if ([string]::IsNullOrEmpty($plain)) { throw 'Nothing entered; nothing stored.' }
        if (-not (Test-Shape $Name $plain)) {
            Write-Warning "That does not look like a $Name token (wrong prefix or length). Nothing stored."
            $plain = $null; return
        }
        [WinCred]::Write($Name, $Labels[$Name], $plain)
        "{0} stored ({1} characters). Next: run with -Action Test -Name {0}" -f $Name, $plain.Length
        $plain = $null; [GC]::Collect()
    }
    'Test' {
        if (-not $Name) { throw 'Test needs -Name' }
        $tok = [WinCred]::Read($Name)
        if (-not $tok) { throw "$Name is not stored. Run -Action Set -Name $Name first." }
        $h = @{ Authorization = "Bearer $tok"; 'User-Agent' = 'win-credential-test' }
        try {
            if ($Name -like 'gh_*') {
                $r = Invoke-WebRequest -Uri 'https://api.github.com/user' -Headers $h -SkipHttpErrorCheck
                "GET /user                   HTTP $($r.StatusCode)"
                if ($r.StatusCode -eq 200) {
                    $j = $r.Content | ConvertFrom-Json
                    "login                       $($j.login)"
                    $exp = $r.Headers['github-authentication-token-expiration']
                    "token expires               $(if ($exp) { $exp } else { '(no expiry header: no expiry set)' })"
                    if ($Repo) {
                        $r2 = Invoke-WebRequest -Uri "https://api.github.com/repos/$Repo" -Headers $h -SkipHttpErrorCheck
                        "repo read ($Repo)   HTTP $($r2.StatusCode)  (200 = can see it; 404 = cannot)"
                    }
                }
            } elseif ($Name -eq 'nvd_api_key') {
                # NVD has no whoami. A MISSING key still returns 200 and a MALFORMED or unknown key returns 404,
                # so 200 alone proves nothing. Send the stored key and a random well-formed one: the key is in
                # play only when the stored key gets 200 and the random one gets 404.
                $u = 'https://services.nvd.nist.gov/rest/json/cves/2.0?cveId=CVE-2021-44228'
                $r = Invoke-WebRequest -Uri $u -Headers @{ apiKey = $tok; 'User-Agent' = 'win-credential-test' } -SkipHttpErrorCheck
                "stored key                  HTTP $($r.StatusCode)"
                Start-Sleep -Seconds 2
                $r2 = Invoke-WebRequest -Uri $u -Headers @{ apiKey = [guid]::NewGuid().ToString(); 'User-Agent' = 'win-credential-test' } -SkipHttpErrorCheck
                "random well-formed key      HTTP $($r2.StatusCode)  (404 expected: NVD rejects an unknown key)"
                if ($r.StatusCode -eq 200 -and $r2.StatusCode -eq 404) { 'RESULT: stored key accepted and an unknown key rejected, so the key is in play' }
                else { 'RESULT: inconclusive. A stored key that gets 404 is wrong; both 200 means this test cannot tell' }
            } else {
                $r = Invoke-WebRequest -Uri 'https://app.asana.com/api/1.0/users/me?opt_fields=name,gid' -Headers $h -SkipHttpErrorCheck
                "GET /users/me               HTTP $($r.StatusCode)"
                if ($r.StatusCode -eq 200) {
                    $d = ($r.Content | ConvertFrom-Json).data
                    "name / gid                  $($d.name) / $($d.gid)"
                }
            }
        } catch { Write-Warning ('Request failed: ' + $_.Exception.GetType().Name) }
        finally { $tok = $null; $h = $null; [GC]::Collect() }
    }
    'Get' {
        if (-not $Name) { throw 'Get needs -Name' }
        if (-not [Console]::IsOutputRedirected) {
            throw 'Refusing to print a token to a terminal. Use it only inside a command substitution, for example export GH_TOKEN="$(pwsh -NoProfile -File <this script> -Action Get -Name gh_kacific_pat)"'
        }
        $v = [WinCred]::Read($Name)
        if (-not $v) { [Console]::Error.WriteLine("$Name is not stored."); exit 2 }
        [Console]::Out.Write($v)
    }
}
