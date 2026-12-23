# GitHub MultiPAT — direnv + OS credential store pattern

Canonical reference for the **direnv + OS-managed credential store** pattern that exports a per-repo `GH_TOKEN` for the `gh` CLI without ever putting a personal access token (PAT) into a tracked file or shell history.

This repository documents the pattern and ships a generic `.envrc.example` template. Each consuming repo vendors its own concrete `.envrc.example` (the keychain entry name is the only thing that varies) and points back here for full setup, rotation, and non-macOS guidance.

## Why this exists

`gh auth login` stores PATs in a system keyring under a single global identity. That works for one user with one account, but breaks down when:

- An engineer has more than one PAT (e.g. an org-scoped fine-grained PAT plus a personal PAT) and needs `gh` to pick the right one **per-repo**, not globally.
- A PAT must rotate (e.g. quarterly fine-grained PAT expiry) and the rotation must not require re-running `gh auth login` in each clone.
- A token must never appear in shell history, transcripts, process lists, or `git log -p` of any tracked file.
- Multiple machines need consistent token sourcing without copy-pasting secrets.

The pattern in this repo solves all four:

- Tokens live **only** in the OS-managed credential store (macOS Keychain, Linux `secret-tool`, Windows Credential Manager, 1Password CLI, etc.).
- `direnv` reads the token from the store at shell-load time and exports it as `GH_TOKEN`. The `gh` CLI prefers `GH_TOKEN` over its own keyring entry, so per-repo `.envrc` files give per-repo identity automatically.
- Rotation is a single `security add-generic-password ... -W` (or vault-equivalent) — no code change, no commit, no redeploy.
- The `.envrc` file itself is gitignored. The committed `.envrc.example` only references the keychain entry **name**, never the token value.

## Repository layout

| File | Purpose |
|---|---|
| `.envrc.example` | Generic placeholder template (`<KEYCHAIN_ENTRY>`). Copy and substitute when adopting in a new repo, or extending to a different vault. |
| `.gitignore` | Standard exclusions: `.envrc`, `.direnv/`, `.DS_Store`. `.envrc.example*` is allow-listed. |
| `scripts/windows/win_credential.ps1` | Opt-in Windows helper: store, test and read a token in Windows Credential Manager. See [Windows](#windows-credential-manager-opt-in-helpers). |
| `scripts/windows/git_credential_github.ps1` | Opt-in Windows helper: a git credential helper that serves the per-org GitHub token. |
| `AGENTS.md` | Contract for AI agents working in this repo. |
| `README.md` | This file. |

## Setup (macOS)

One-time per machine:

```bash
brew install direnv
echo 'eval "$(direnv hook zsh)"' >> ~/.zshrc   # or ~/.bashrc
gh auth setup-git                              # so `git push` over HTTPS uses GH_TOKEN via gh
```

For each scope (one keychain entry per PAT, e.g. one for org-scoped, one for personal):

```bash
security add-generic-password -s 'my_pat_name' -a "$USER" -W
# `-W` reads the PAT from a TTY prompt — never enters shell history, transcripts, or process lists.
```

For each consuming repo:

```bash
cd <repo>
cp .envrc.example .envrc       # then substitute <KEYCHAIN_ENTRY> with the keychain name
direnv allow .
gh auth status                 # should report `Logged in to github.com (GH_TOKEN)`
```

## Required PAT scopes (fine-grained)

When generating a fine-grained PAT for this pattern, grant **at least** the following repository permissions. Fine-grained PATs decouple the PAT's scope from your underlying repo permissions: even a repo admin gets HTTP 403 from any API endpoint whose scope wasn't explicitly granted at PAT-creation time. Missing scopes are silent at `git push` time but bite later when `gh` tries to query the affected endpoint.

| Permission (UI label) | Access | Why |
|---|---|---|
| Contents | Read & Write | `git push`, `git clone` of private repos. Without this, nothing works. |
| Pull requests | Read & Write | `gh pr create`, `gh pr merge`, `gh pr view`. |
| Metadata | Read | Mandatory for any fine-grained PAT (auto-granted). |
| Actions | Read & Write | Two uses bundled: (1) `git push` of any commit touching `.github/workflows/*.yml` is rejected without it (`refusing to allow a Personal Access Token to create or update workflow ...`), even when Contents is granted; (2) `gh run list` and `gh run view` for CI history — the practical substitute for `gh pr checks`, see the gap below. |
| Workflows | Read & Write | Same underlying scope as Actions on some GitHub UI screens; older screenshots show "Workflows" instead. Grant whichever the UI presents. |
| Issues | Read & Write | Optional. Needed for `gh issue create`, automated triage, etc. |

**Commit statuses is deliberately not on this list.** An earlier version of the table carried a
`Commit statuses: Read` row for the legacy Status API (`/repos/.../commits/.../statuses`). The scope was
removed on 2026-09-01 rather than granted, and its absence is a decision rather than an oversight. Probed
twice on separate occasions against a private repo, `GET /repos/{owner}/{repo}/commits/HEAD/statuses`
returns **HTTP 403** with the response header `x-accepted-github-permissions: statuses=read`. The service
names the missing scope itself, so this is not inferred from a bare failure, and a deliberately malformed
token returned 401 in the same run, so the probe does discriminate. It stays ungranted because nothing
using this pattern calls the legacy Status API, and `gh run list` under `Actions: Read` already covers CI
history. **Grant it only if you adopt a legacy CI integration that writes commit statuses instead of
check-runs**, and correct this note in the same change. Do not re-add the row as an obvious omission.

### Gap: the Checks API is not callable from fine-grained PATs

GitHub explicitly documents this as a known limitation of fine-grained PATs. From [Managing your personal access tokens — Fine-grained personal access tokens limitations](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens):

> The major gaps in fine-grained personal access tokens are:
> - ...
> - **Using fine-grained personal access token to call the Checks API.**
> - ...

Consequence: `gh pr checks` and `gh pr view --json statusCheckRollup` (both backed by `/repos/.../commits/.../check-runs`) return HTTP 403 with `Resource not accessible by personal access token` and the header `x-accepted-github-permissions: checks=read`. The header names an internal permission that the current PAT creation UI does not expose as a selectable scope. **Older PATs created before this limitation took effect may show `Checks` granted (grandfathered from a prior UI), but the option is not selectable on new tokens.**

**Workaround that works with what fine-grained PATs do support today:**

```bash
# Instead of: gh pr checks NN
gh run list --branch <branch> --limit 20 \
  --json status,conclusion,name,headSha,databaseId

# Instead of: gh pr view NN --json statusCheckRollup
gh run view <run-id> --json jobs \
  --jq '.jobs[] | {name, conclusion}'

# Failed-step log for a run
gh run view <run-id> --log-failed
```

Both work with `Actions: Read` (which the table above already includes). They return per-workflow conclusions, which is usually what you actually want when checking "did CI pass". This same workaround is also documented inline at the consumer-repo level — see `Kacific/Kacific-HR-Process` `AGENTS.md` § "Tooling quirks" for an example.

For tooling that absolutely must call the check-runs API directly: use a classic PAT with `repo` scope, or a GitHub App. Reserve that fallback for the one piece of tooling that needs it; keep fine-grained PATs for everything else.

For **org-scoped** PATs (targeting repos under an organisation), the org owner must additionally approve the new fine-grained PAT before it can read private org repos. The approval step is org-side, not user-side; check your org admin if the PAT seems to work on public repos but fails on private ones.

## Rotation (macOS)

When a PAT expires or you want to roll it:

```bash
security delete-generic-password -s 'my_pat_name'
security add-generic-password    -s 'my_pat_name' -a "$USER" -W
# Same `-W` as above. Open a new shell or run `direnv reload` for the change to take effect.
```

No commit. No push. No `.envrc` change.

## Windows (Credential Manager, opt-in helpers)

**Opt-in.** This repo is otherwise documentation only. The two PowerShell 7 scripts in `scripts/windows/` are the one exception, and this section is the explicit opt-in that the repo's contract requires for any script. Nothing in the macOS or Linux pattern uses them. They hold no token, no email address and no host name, and they never print a secret.

**`direnv` is not used on Windows.** There is no `.envrc` step and no shell hook. The same idea applies with different plumbing: tokens live only in Windows Credential Manager, under the same entry names as the macOS Keychain (`gh_kacific_pat`, `gh_personal_pat`, `asana_sc_pat`, `asana_itsupport_pat`, plus `nvd_api_key`), and a command reads the one it needs at the moment it runs.

You need PowerShell 7 (`pwsh`; the bare `powershell` command is version 5.1 and cannot run the scripts) and Git for Windows. Paths below are relative to a clone of this repo; use the full path to the script from other directories.

**1. Store a token (hidden prompt).** Nothing you type is shown, echoed or put in history, and the token is never a command-line argument:

```powershell
pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Set -Name gh_kacific_pat
```

`-Action List` shows which entries exist (names only). `-Action SelfTest` round-trips a dummy value and deletes it, to prove the store works.

**2. Test it (who the token is, never the token).** `Test` asks the issuer a read-only whoami question and prints the identity and expiry only. For GitHub it calls `GET /user`; add `-Repo owner/name` to also prove the token can see one private repo. For Asana it calls `GET /users/me`.

```powershell
pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Test -Name gh_kacific_pat -Repo <owner>/<private-repo>
```

**3. Read a token only inside a command substitution.** Use `Get` only as the first statement of a call, so the value goes straight into an environment variable and nowhere else:

```bash
# Git Bash
export GH_TOKEN="$(pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Get -Name gh_kacific_pat)"
```

```powershell
# PowerShell
$env:GH_TOKEN = & pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Get -Name gh_kacific_pat
```

`Get` refuses to print to a terminal, which stops an accidental run from showing the value. That guard only checks that standard output is *redirected*, and a pipe or a file redirect counts as redirected. So `Get | head`, `Get | tee` and `Get > file` all print or save the real value. Never do any of those; a command substitution is the only safe use.

**4. Git over HTTPS, one token per org.** `git_credential_github.ps1` is a git credential helper that answers with the token for the org in the URL path, and answers nothing for any other org or host, so git falls through to its next helper (for example Git Credential Manager, which keeps your personal login). Wire it in `~/.gitconfig` for one org:

```ini
[credential "https://github.com/<Org>"]
	useHttpPath = true
	helper =
	helper = !\"C:/Program Files/PowerShell/7/pwsh.exe\" -NoProfile -File C:/path/to/scripts/windows/git_credential_github.ps1
```

- `useHttpPath = true` makes git pass the repo path, which is how the helper sees the org. Without it git sends only the host and the helper cannot choose.
- The blank `helper =` resets the helper list for this URL, so the org's token is the only source tried for it.
- The helper maps `kacific` to `gh_kacific_pat` by default. For other orgs, set the environment variable `GIT_CREDENTIAL_GITHUB_MAP` to `org=entry;org=entry` (lower-case org names), or edit the `$map` line at the top of the script. Add one `[credential "https://github.com/<Org>"]` block per org.
- It fails open: if the entry is missing, it answers nothing and git tries the next helper.

Prove it by effect, not by reading the config: `git ls-remote https://github.com/<Org>/<private-repo>` succeeds with no login prompt. To see what the helper alone answers without printing the secret, mask the output:

```bash
printf 'protocol=https\nhost=github.com\npath=<Org>/x.git\n\n' | pwsh -NoProfile -File scripts/windows/git_credential_github.ps1 get | sed 's/=.*/=<hidden>/'
```

**Trap: `git -c credential.helper=` also clears the URL-specific helpers.** A command-line `-c credential.helper=` (an empty value) resets the whole helper list, including the `[credential "https://github.com/<Org>"]` helper above, not only the global one. A test written as `git -c credential.helper= ls-remote ...` therefore fails for the wrong reason: the per-org helper never ran. To test the per-org rule, run git with no `-c` override, and to prove which helper answered, watch for the prompt (or use `GIT_TRACE=1`) rather than clearing the list.

**5. `gh`.** Set `GH_TOKEN` as in step 3 before the `gh` call, per org. Do not run `gh auth login`: it stores one token per host, which defeats the per-org split.

**Rotation.** Run step 1 again for the same entry name, then `-Action Test`. No commit, no push and no config change.

## Extending to non-macOS / non-Keychain vaults

The template assumes macOS `security` CLI, but the pattern is generic: any command that prints a secret to stdout works. The full `.envrc.example` includes commented examples; the table below summarises:

| OS / Vault | Read command (replaces `security find-generic-password`) | Write command (replaces `security add-generic-password`) |
|---|---|---|
| **macOS Keychain** | `security find-generic-password -s NAME -w` | `security add-generic-password -s NAME -a "$USER" -W` |
| **Linux** (libsecret / GNOME Keyring) | `secret-tool lookup service NAME account "$USER"` | `secret-tool store --label='NAME' service NAME account "$USER"` |
| **Linux** (`pass`) | `pass NAME` | `pass insert NAME` |
| **Windows** (PowerShell 7 + Credential Manager) | `pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Get -Name NAME`, inside a command substitution only | `pwsh -NoProfile -File scripts/windows/win_credential.ps1 -Action Set -Name NAME` (hidden prompt). See [Windows](#windows-credential-manager-opt-in-helpers) |
| **1Password CLI** (cross-platform) | `op read "op://Private/<vault-item>/credential"` | `op item edit ...` |
| **Bitwarden CLI** (cross-platform) | `bw get password NAME` (after `bw unlock`) | `bw create item ...` |

When adopting in a new repo on a non-macOS machine, copy `.envrc.example` to `.envrc` and substitute the read command on the export line with the vault-equivalent. The pattern (read at shell-load, export as `GH_TOKEN`, gitignored) stays the same.

## Adopting in a new consuming repo

In the consuming repo:

1. Copy this repo's `.envrc.example` to your repo's `.envrc.example`.
2. Replace `<KEYCHAIN_ENTRY>` with your concrete keychain entry name (e.g. `my_org_pat`).
3. Slim the comment block to a header pointer back to this canonical repo (no need to duplicate the full setup / rotation / non-mac docs in every consumer). Suggested template:

   ```
   # .envrc.example — direnv + OS Keychain GH_TOKEN.
   # Standard: https://github.com/<owner>/<this-repo>
   # See the canonical README for full setup, rotation, and non-macOS variants.
   #
   # Keychain entry: my_org_pat
   #
   # Setup (macOS):
   #   security add-generic-password -s 'my_org_pat' -a "$USER" -W
   #   cp .envrc.example .envrc && direnv allow .

   _gh_tok="$(security find-generic-password -s 'my_org_pat' -a "$USER" -w 2>/dev/null)"
   if [ -n "$_gh_tok" ]; then
     export GH_TOKEN="$_gh_tok"
     export GITHUB_TOKEN="$_gh_tok"
   fi
   unset _gh_tok
   ```

   The guard (`if [ -n "$_gh_tok" ]`) ensures a missing or wrong Keychain entry leaves `GH_TOKEN` unset rather than setting it to an empty string. `gh` treats both the same way (reports "not logged in"), but other tools that distinguish `[ -z "$x" ]` from "unset" can behave inconsistently when the var is exported empty. See the rationale block at the bottom of `.envrc.example`.

4. Add `.envrc` (and optionally `.direnv/`) to your repo's `.gitignore`. Allow-list `.envrc.example` if your gitignore uses globs that would catch it.

## License

[MIT](./LICENSE).
