#Requires -Version 7.3
<#
.SYNOPSIS
  devgit - state-aware Git/GitHub workflow for the current directory.
.EXAMPLE
  devgit
  devgit -m "Implemented Roe solver"
  devgit -WhatIf
#>
[CmdletBinding()]
param(
    [Alias('m')][string]$Message,
    [switch]$WhatIf,         # preview only, changes nothing
    [switch]$AllowSecrets    # commit files the secret-name check flags
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false   # exit codes are checked by hand

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Stop-DevGit([string]$Text) { Say "[STOP] $Text" Red; exit 1 }

# ---------- 1. Dependencies (no process is started) ----------
foreach ($dep in @(
        @('git', 'https://git-scm.com/downloads'),
        @('gh', 'https://cli.github.com/'))) {
    if (-not (Get-Command $dep[0] -CommandType Application -ErrorAction Ignore)) {
        Stop-DevGit "'$($dep[0])' was not found in PATH. Install it: $($dep[1])"
    }
}
if ($PWD.Provider.Name -ne 'FileSystem') { Stop-DevGit 'Run devgit inside a normal folder.' }

# Follows symlinks and junctions in every part of a path.
function Resolve-RealPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $real = [IO.Path]::GetPathRoot($full)
    foreach ($part in $full.Substring($real.Length).Split([char[]]'\/', [StringSplitOptions]::RemoveEmptyEntries)) {
        $real = [IO.Path]::Combine($real, $part)
        try { $target = [IO.Directory]::ResolveLinkTarget($real, $true) }
        catch { Stop-DevGit "Cannot verify this folder's real location ($real): $($_.Exception.Message)" }
        if ($target) { $real = $target.FullName }
    }
    [IO.Path]::TrimEndingDirectorySeparator($real)
}

# Home, drive roots and system folders must never become a repository.
function Assert-SafeRoot([string]$Dir) {
    $full = Resolve-RealPath $Dir
    $exact = @(
        [Environment]::GetFolderPath('UserProfile')
        [Environment]::GetFolderPath('Desktop')
        [Environment]::GetFolderPath('MyDocuments')
        $env:APPDATA, $env:LOCALAPPDATA
    ) | Where-Object { $_ }
    $trees = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) | Where-Object { $_ }

    $unsafe = $full -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetPathRoot($full)) -or $exact -contains $full
    foreach ($t in $trees) {
        $t = [IO.Path]::TrimEndingDirectorySeparator($t)
        if ($full -eq $t -or $full.StartsWith($t + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $unsafe = $true }
    }
    if ($unsafe) { Stop-DevGit "Refusing to use '$full' as a repository (home, system or drive root)." }
}

# Writes a file only if it does not exist.
function New-FileOnce([string]$Path, [string]$Content) {
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($WhatIf) { Say "Would create $([IO.Path]::GetRelativePath($PWD.ProviderPath, $Path))"; return }
        try {   # CreateNew fails instead of overwriting if the file appeared meanwhile
            $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        } catch [IO.IOException] {
            if (Test-Path -LiteralPath $Path) { return }
            throw
        }
        try { $bytes = [Text.Encoding]::UTF8.GetBytes($Content); $stream.Write($bytes, 0, $bytes.Length) }
        finally { $stream.Dispose() }
        Say "[NEW] $([IO.Path]::GetRelativePath($PWD.ProviderPath, $Path))" DarkGray
    }
}

$GitIgnore = @'
# Secrets
.env
.env.*
!.env.example
!.env.sample
!.env.template
# Python
__pycache__/
*.py[cod]
.venv/
venv/
.pytest_cache/
.mypy_cache/
.ipynb_checkpoints/
*.egg-info/
# C / C++ / Rust / Java
*.o
*.a
*.so
*.dll
*.dylib
*.exe
*.pdb
*.class
/target/
CMakeCache.txt
CMakeFiles/
cmake-build-*/
# JavaScript / TypeScript
node_modules/
*.tsbuildinfo
# Build output (repository root only)
/build/
/dist/
# Editors and OS
.vscode/*
!.vscode/settings.json
!.vscode/tasks.json
!.vscode/launch.json
.idea/
.DS_Store
Thumbs.db
desktop.ini
*.swp
*~
~$*
# Logs and temporary files
*.log
*.tmp
'@

# Finds empty folders by walking ONLY the folders Git reports as untracked.
# After the first commit that list is normally empty, so this costs one Git call.
function Add-GitKeep {
    $skip = [Collections.Generic.HashSet[string]]::new(
        [string[]]('.git', 'node_modules', '.venv', 'venv', '__pycache__'),
        [StringComparer]::OrdinalIgnoreCase)

    $raw = (git ls-files -z --others --exclude-standard --directory) -join "`n"
    if ($LASTEXITCODE) { Stop-DevGit 'git ls-files failed.' }

    $stack = [Collections.Generic.Stack[string]]::new()
    foreach ($rel in $raw.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($rel.EndsWith('/')) { $stack.Push([IO.Path]::Combine($PWD.ProviderPath, $rel.TrimEnd('/'))) }
    }
    while ($stack.Count) {
        $dir = [IO.DirectoryInfo]::new($stack.Pop())
        if ($skip.Contains($dir.Name) -or $dir.LinkTarget) { continue }
        try { $items = $dir.GetFileSystemInfos() } catch { continue }   # no permission
        # Ignored OS files do not make a folder non-empty.
        if (-not $items.Where({ $_.Name -notin 'desktop.ini', 'Thumbs.db', '.DS_Store' }, 'First')) { New-FileOnce ([IO.Path]::Combine($dir.FullName, '.gitkeep')) ''; continue }
        if ($items.Name -contains '.git') { continue }                  # nested repository
        foreach ($i in $items) { if ($i -is [IO.DirectoryInfo]) { $stack.Push($i.FullName) } }
    }
}

# Checks only what is about to be committed. Unstages and stops on a problem.
# Not a full secret scanner: binary files and unfamiliar key formats get through.
function Test-Staged($Files) {
    $pattern = '-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{60}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|sk-(ant|proj)-[A-Za-z0-9_-]{20}|xox[bp]-[0-9]{8}'
    $leaks = @()
    if (-not $AllowSecrets) {
        $hits = (git diff --cached --no-textconv --name-only -z --diff-filter=AMRCT -G $pattern) -join "`n"
        if ($LASTEXITCODE) { Stop-DevGit 'Secret check failed. Nothing was committed.' }
        foreach ($path in $hits.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            # Only added lines count, so removing a key is not blocked.
            $diff = @(git diff --cached --no-textconv -U0 --no-color --no-ext-diff -- ":(literal)$path")
            if ($LASTEXITCODE) { Stop-DevGit 'Secret check failed. Nothing was committed.' }
            if ($diff -cmatch "^\+(?!\+\+ ).*($pattern)") {
                $leaks += @{ Path = $path; Why = 'contains what looks like an API key or private key' }
            }
        }
    }
    $bad = @(foreach ($f in $Files) {
        if ($f.Status -eq 'D') { continue }
        if ($f.Mode -eq '160000') {
            $declared = (Test-Path -LiteralPath .gitmodules) -and
                (@(git config -f .gitmodules --get-regexp '\.path$') -match " $([regex]::Escape($f.Path))$")
            if ($f.Status -eq 'A' -and -not $declared) { @{ Path = $f.Path; Why = 'nested Git repository' } }
            continue
        }
        if (-not $AllowSecrets -and
            $f.Path -match '(^|/)(\.env(\.(?!example$|sample$|template$)[^/]*)?|id_rsa|id_ed25519|credentials\.json|secrets\.json|[^/]+\.(pem|key|pfx|p12))$') {
            $why = if ($f.Status -in 'A', 'R', 'C') { 'looks like a secret' } else {
                'tracked secret changed. Untrack it: git rm --cached -- <file>, add it to .gitignore, and rotate the secret (history keeps it)' }
            @{ Path = $f.Path; Why = $why }
            continue
        }
        $item = [IO.FileInfo]::new([IO.Path]::Combine($PWD.ProviderPath, $f.Path))
        if ($item.Exists -and $item.Length -gt 100MB -and
            -not ((git check-attr filter -- $f.Path) -like '*: lfs')) {
            @{ Path = $f.Path; Why = 'over 100 MB (GitHub rejects it; use Git LFS)' }
        }
    }) + $leaks
    if ($bad) {
        foreach ($b in $bad) {
            git reset -q -- ":(literal)$($b.Path)"
            Say "  $($b.Path): $($b.Why)" Yellow
        }
        Stop-DevGit 'Nothing was committed. Fix the files above and run devgit again.'
    }
}

# File names can hold control characters; never send those to the terminal.
function Format-Name([string]$Name) { $Name -replace '\p{Cc}', '?' }

# Up to 10 of the files about to be committed.
function Show-Files($Files) {
    foreach ($f in $Files | Select-Object -First 10) {
        $name = if ($f.Old) { "$($f.Old) -> $($f.Path)" } else { $f.Path }
        Say "  $($f.Status) $(Format-Name $name)"
    }
    if ($Files.Count -gt 10) { Say "  +$($Files.Count - 10) more" }
}

# "Update a.py, b.py (+3 more)". Placeholder files are named only if nothing else changed.
function Get-AutoMessage($Files) {
    $real = @($Files | Where-Object { (Split-Path -Leaf $_.Path) -ne '.gitkeep' })
    if (-not $real) { $real = @($Files) }
    $names = @($real | Select-Object -First 2 | ForEach-Object { Split-Path -Leaf $_.Path })
    if ($names.Count -eq 2 -and $names[0] -ceq $names[1]) { $names = @($real[0].Path, $real[1].Path) }
    $more = if ($real.Count -gt 2) { " (+$($real.Count - 2) more)" }
    Format-Name "Update $($names -join ', ')$more"
}

# First-time GitHub connection. This is the only path that calls the GitHub API.
function Connect-GitHub {
    Say '[GitHub] No remote repository detected.' Cyan
    $login = (gh api user --jq .login 2>&1) -join ' '
    if ($LASTEXITCODE) { Stop-DevGit "GitHub check failed: $login`nCheck your internet, or run: gh auth login. Your commit is safe." }

    $default = ([IO.Path]::GetFileName($PWD.ProviderPath) -replace '[^A-Za-z0-9_-]+', '-').Trim('-')
    if (-not $default) { $default = 'project' }
    while ($true) {
        $name = (Read-Host "Repository name [$default] (q = keep local only)").Trim()
        if ($name -eq 'q') { return $false }
        if (-not $name) { $name = $default }
        if ($name -notmatch '^[A-Za-z0-9._-]{1,100}$' -or $name -in '.', '..' -or $name -like '*.git') {
            Say 'Use only letters, digits, . _ - (no spaces).' Yellow; continue
        }
        $full = "$login/$name"
        $view = (gh repo view $full --json 'nameWithOwner,isEmpty,url,sshUrl,visibility' 2>&1) -join "`n"
        if ($LASTEXITCODE) {
            if ($view -notmatch 'Could not resolve to a Repository') { Stop-DevGit "Could not check the name: $view" }
            $repo = $null
        } else {
            $repo = $view | ConvertFrom-Json
            if ($repo.nameWithOwner -ne $full) { $repo = $null }   # redirect left by a renamed repo
        }
        if ($repo) {
            if (-not $repo.isEmpty) { Say "Repository '$name' already exists and has history. Choose another." Yellow; continue }
            if ((Read-Host "'$name' exists, is empty and is $($repo.visibility). Use it? [y/N]") -ne 'y') { continue }
        } else {
            do { $choice = (Read-Host 'Visibility: [1] Private (default)  [2] Public').Trim() }
            until ($choice -in '', '1', '2')
            $visibility = if ($choice -eq '2') { '--public' } else { '--private' }
            $out = (gh repo create $full $visibility 2>&1) -join "`n"
            if ($LASTEXITCODE) {
                if ($out -match 'Name already exists') { Say "'$name' is taken. Choose another." Yellow; continue }
                Stop-DevGit "GitHub could not create the repository. Your commit is safe.`n$out"
            }
            $view = (gh repo view $full --json 'url,sshUrl') -join "`n"
            if ($LASTEXITCODE) { Stop-DevGit "Created $full but could not read its URL. Run devgit again." }
            $repo = $view | ConvertFrom-Json
        }
        $protocol = gh config get git_protocol --host github.com 2>$null
        $url = if ($protocol -eq 'ssh') { $repo.sshUrl } else { "$($repo.url).git" }
        git remote add origin $url
        if ($LASTEXITCODE) { Stop-DevGit 'Could not add origin.' }
        return $true
    }
}

# Asks once before pushing anywhere other than github.com.
function Confirm-Remote([string]$Remote) {
    if ($Remote -eq '.') { return }
    $urls = @(git remote get-url --push --all $Remote)
    if ($LASTEXITCODE) { Stop-DevGit "Cannot read the URL of remote '$Remote'." }
    foreach ($url in $urls) {
        $hostName = if ($url -match '^(?:https?|ssh|git)://(?:[^@/]*@)?([^/:]+)') { $Matches[1] }
        elseif ($url -match '^(?:[^@/\\]+@)?([^/\\:]{2,}):') { $Matches[1] }   # git@host:owner/repo
        if ($hostName -in 'github.com', 'ssh.github.com') { continue }
        if (@(git config --get-all devgit.allowedRemote) -ccontains $url) { continue }
        $shown = $url -replace '//[^@/]+@', '//'                      # hide embedded tokens
        if ((Read-Host "'$Remote' is not github.com ($shown). Push there? [y/N]") -ne 'y') {
            Say '[OK] Commit kept locally. Not pushed.' Yellow; exit 0
        }
        if ($shown -ceq $url) { git config --add devgit.allowedRemote $url }
    }
}

# Returns $true when pushed. Returns $false only when -CanPull is set and the
# remote has commits you do not have.
function Invoke-Push([string[]]$PushArgs, [switch]$CanPull) {
    Say '[Git] Pushing...' Cyan
    $out = (git push @PushArgs 2>&1 | ForEach-Object { "$_" -replace '^System\.Management\.Automation\.RemoteException$' }) -join "`n"
    if (-not $LASTEXITCODE) {
        Say '[OK] Pushed.' Green
        # GitHub sends this link when a push creates a branch.
        if ($out -match 'remote:\s+(https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/new/[^\s\p{Cc}]+)') { Say "[PR] $($Matches[1])" Cyan }
        if ($committed -and -not $initial) { Say 'To undo the last commit: git revert HEAD, then devgit' DarkGray }
        return $true
    }
    Say $out DarkGray
    if ($CanPull -and $out -match 'non-fast-forward|fetch first') { return $false }
    $hint = switch -Regex ($out) {
        'GH001|exceeds GitHub' { 'A committed file is too large for GitHub. Remove it from the unpushed commits.'; break }
        'GH007' { 'GitHub blocked your private email. Use your noreply address in git config user.email.'; break }
        'Authentication failed|Permission denied|could not read Username|error: 403' { 'Authentication problem. HTTPS: run gh auth login, then gh auth setup-git. SSH: check your SSH key and agent.'; break }
        'non-fast-forward|fetch first|\[rejected\]' { 'The remote has commits you do not have. Run: git pull --rebase, then devgit.'; break }
        'Could not resolve host|unable to access|timed out|Could not read from remote' { 'Cannot reach the remote. Run devgit again when online.'; break }
        default { 'See the Git message above.' }
    }
    Stop-DevGit "Push failed. Your commits are safe locally. $hint"
}

# Asks, then rebases your commits onto the remote branch. A conflict is undone.
# Returns $false if you decline.
function Invoke-Pull([string]$Remote, [string]$Ref) {
    if ((Read-Host 'The remote has new commits. Pull and continue? [y/N]') -ne 'y') { return $false }
    $old = git rev-parse -q --verify '@{upstream}' 2>$null
    $out = (git fetch --no-tags $Remote $Ref 2>&1) -join "`n"
    if ($LASTEXITCODE) { Stop-DevGit "Fetch failed. Your commits are safe.`n$out" }
    # A rebase after a force-push could bring back commits someone removed.
    if ($old) {
        git merge-base --is-ancestor $old FETCH_HEAD
        if ($LASTEXITCODE) { Stop-DevGit 'The remote history was rewritten. Your commits are safe. Sort this one out by hand.' }
    }
    $out = (git -c rebase.autoStash=false -c rebase.updateRefs=false rebase --rebase-merges FETCH_HEAD 2>&1) -join "`n"
    if ($LASTEXITCODE) {
        Say $out DarkGray
        if ((Test-Path -LiteralPath (Join-Path $gitDir 'rebase-merge')) -or (Test-Path -LiteralPath (Join-Path $gitDir 'rebase-apply'))) {
            git rebase --abort
            if ($LASTEXITCODE) { Stop-DevGit 'Could not undo the rebase. Run: git rebase --abort' }
        }
        Stop-DevGit 'Could not rebase. Your commits are as they were. Run: git pull --rebase, fix what it reports, then devgit.'
    }
    Say '[OK] Pulled.' Green
    return $true
}

# ---------- The three phases ----------
# Phase 1: find the repository and make sure it is safe to work in.
function Invoke-Preflight {
    # ---------- 2. Locate or create the repository ----------
    $all = @(git rev-parse --is-inside-work-tree --absolute-git-dir --show-cdup 2>&1)
    $probeCode = $LASTEXITCODE
    # Warnings on stderr must not shift the positions of the answers.
    $probe = @($all | Where-Object { $_ -is [string] })
    $problem = @($all | Where-Object { $_ -isnot [string] } | ForEach-Object { "$_" }) -join "`n"

    if ($probeCode) {
        # "Not a repository" is the only error that justifies git init.
        # A dubious-ownership or permission error shows Git's own advice.
        if ($problem -notmatch 'not a git repository') { Stop-DevGit $problem }
        Assert-SafeRoot $PWD.ProviderPath
        if ($WhatIf) {
            Say 'Would run git init here.'
            if (-not [Linq.Enumerable]::Any([IO.Directory]::EnumerateFileSystemEntries($PWD.ProviderPath))) { Say 'Would create README.md' }
            if (-not (Test-Path -LiteralPath .gitignore)) { Say 'Would create .gitignore' }
            Say "Would add .gitkeep to empty folders, commit as 'Initial commit' and offer GitHub setup."
            exit 0
        }
        git -c init.defaultBranch=main init -q
        if ($LASTEXITCODE) { Stop-DevGit 'git init failed.' }
        Say '[Git] Repository initialized.' Cyan
        $script:gitDir = Join-Path $PWD.ProviderPath '.git'
    } else {
        if ($probe[0] -ne 'true') { Stop-DevGit 'You are inside a .git folder or a bare repository.' }
        $script:gitDir = $probe[1]
        if ($probe.Count -gt 2 -and $probe[2]) {
            Set-Location -LiteralPath ([IO.Path]::GetFullPath($probe[2], $PWD.ProviderPath))
            Say "[Git] Using repository root: $($PWD.ProviderPath)" Yellow
        }
        Assert-SafeRoot $PWD.ProviderPath
    }

    # One devgit per repository at a time (no lock file is left behind).
    $key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($script:gitDir).ToLowerInvariant())))
    $script:mutex = [Threading.Mutex]::new($false, "devgit-$key")
    try { $script:owned = $script:mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $script:owned = $true }
    if (-not $script:owned) { Stop-DevGit 'devgit is already running in this repository.' }
    foreach ($marker in 'MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply', 'sequencer', 'BISECT_LOG') {
        if (Test-Path -LiteralPath (Join-Path $script:gitDir $marker)) {
            Stop-DevGit "A merge, rebase, cherry-pick, revert or bisect is in progress ($marker). Finish or abort it first."
        }
    }
}

# Phase 2: project files, checks, staging and commit. No network.
function Invoke-LocalWork {
    # ---------- 3. Project files (never overwritten) ----------
    # "Empty" = nothing at the repository root except .git, and no commits yet.
    $entries = [IO.Directory]::EnumerateFileSystemEntries($PWD.ProviderPath).Where({ (Split-Path -Leaf $_) -ne '.git' }, 'First')
    if (-not $entries -and -not $(git rev-parse -q --verify HEAD)) { New-FileOnce (Join-Path $PWD.ProviderPath 'README.md') "# $([IO.Path]::GetFileName($PWD.ProviderPath))`n" }
    # Only during first setup, so that deleting it later sticks.
    if (-not (Test-Path -LiteralPath .gitignore) -and -not $(git rev-parse -q --verify HEAD)) {
        New-FileOnce (Join-Path $PWD.ProviderPath '.gitignore') $GitIgnore
    }
    Add-GitKeep
    if ($WhatIf) {
        Say 'Would commit the changes below (plus files listed above), then push if needed:'
        git --no-optional-locks status --short --branch
        exit 0
    }

    # ---------- 4. One status call gives branch, upstream, ahead and changes ----------
    $status = @(git status --porcelain=v2 --branch --ahead-behind --untracked-files=normal)
    if ($LASTEXITCODE) { Stop-DevGit 'git status failed.' }

    $script:branch = ''; $script:upstream = ''; $script:ahead = $null; $script:behind = 0
    $script:initial = $false; $dirty = $false
    foreach ($line in $status) {
        if ($line -eq '# branch.oid (initial)') { $script:initial = $true }
        elseif ($line -match '^# branch\.head (.+)$') { $script:branch = $Matches[1] }
        elseif ($line -match '^# branch\.upstream (.+)$') { $script:upstream = $Matches[1] }
        elseif ($line -match '^# branch\.ab \+(\d+) -(\d+)') { $script:ahead = [int]$Matches[1]; $script:behind = [int]$Matches[2] }
        elseif ($line.StartsWith('u ')) { Stop-DevGit 'Unresolved conflicts. Fix them first.' }
        elseif (-not $line.StartsWith('#')) { $dirty = $true }
    }
    if ($script:branch -eq '(detached)') { Stop-DevGit 'Detached HEAD. Switch to a branch first: git switch <branch>' }

    # ---------- 5. Stage and commit ----------
    $script:committed = $false
    if ($dirty) {
        # One call. Git uses the last value of each key, so check that one.
        $identity = @(git config --get-regexp '^user\.(name|email)$')
        if (@($identity -match '^user\.name( |$)')[-1] -notmatch ' .*\S' -or
            @($identity -match '^user\.email( |$)')[-1] -notmatch ' .*\S') {
            Stop-DevGit 'Git identity is missing. Run: git config --global user.name "Your Name"  and  git config --global user.email "you@example.com"'
        }
        git -c core.safecrlf=false -c advice.addEmbeddedRepo=false add -A
        if ($LASTEXITCODE) { Stop-DevGit 'git add failed (see above). Close programs locking a file, and rename files with reserved names such as nul, con or aux.' }

        $tokens = ((git diff --cached --raw -z -M --no-abbrev) -join "`n").Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
        if ($LASTEXITCODE) { Stop-DevGit 'git diff failed. Nothing was committed.' }
        $files = @(for ($i = 0; $i -lt $tokens.Count; $i++) {
                $meta = $tokens[$i].Split(' ')             # :oldmode newmode oldsha newsha status
                $code = $meta[4].Substring(0, 1)
                $old = if ($code -in 'R', 'C') { $tokens[++$i] }
                [pscustomobject]@{ Status = $code; Mode = $meta[1]; Path = $tokens[++$i]; Old = $old }
            })

        if ($files.Count) {
            Test-Staged $files
            $n = @{ M = 0; T = 0; A = 0; C = 0; D = 0; R = 0 }
            foreach ($f in $files) { $n[$f.Status]++ }

            # Folders emptied by a delete or move are still in the index during
            # the untracked scan, so they are handled here.
            foreach ($f in $files) {
                $gone = if ($f.Status -eq 'D') { $f.Path } else { $f.Old }
                if (-not $gone) { continue }
                $parent = Split-Path -Parent $gone
                # The whole folder may be gone: climb to the first one still there.
                while ($parent -and -not (Test-Path -LiteralPath (Join-Path $PWD.ProviderPath $parent))) { $parent = Split-Path -Parent $parent }
                if (-not $parent) { continue }
                $dir = [IO.DirectoryInfo]::new([IO.Path]::Combine($PWD.ProviderPath, $parent))
                if ($dir.Exists -and -not $dir.GetFileSystemInfos().Count) {
                    New-FileOnce ([IO.Path]::Combine($dir.FullName, '.gitkeep')) ''
                    git add -- ":(literal)$($parent.Replace('\', '/'))/.gitkeep"
                    if (-not $LASTEXITCODE) { $n.A++ }
                }
            }
            # A restored .gitkeep can leave nothing to commit.
            git diff --cached --quiet
            if (-not $LASTEXITCODE) { Say '[Git] No new changes to commit.'; return }
            Say "Modified: $($n.M + $n.T)  Added: $($n.A + $n.C)  Deleted: $($n.D)  Renamed: $($n.R)"
            Show-Files $files

            if ([string]::IsNullOrWhiteSpace($Message)) {
                $Message = if ($initial) { 'Initial commit' }
                else { Read-Host 'Commit message (press Enter for automatic message)' }
            }
            if ([string]::IsNullOrWhiteSpace($Message)) { $Message = Get-AutoMessage $files }

            git commit -q -m $Message
            if ($LASTEXITCODE) { Stop-DevGit 'Commit failed (see above). Changes stay staged.' }
            $script:committed = $true
            Say "[OK] Committed: $Message" Green
        }
    }
    if (-not $script:committed) {
        if ($initial) { Say 'Nothing to commit yet. Add some files and run devgit again.' Yellow; exit 0 }
        Say '[Git] No new changes to commit.'
    }
}

# Phase 3: decide where and whether to push. A commit is never undone.
function Invoke-Sync {
    # ---------- 6. Push only when needed ----------
    if ($upstream) {
        $info = git for-each-ref '--format=%(push:remotename)%09%(upstream:remotename)%09%(upstream:remoteref)' "refs/heads/$branch"
        $failed = $LASTEXITCODE
        $target, $upRemote, $upRef = "$info" -split "`t"
        $dest = "refs/heads/$branch"
        # Pulling is offered only when you pull from and push to the same branch.
        $canPull = -not $failed -and $target -and $target -ne '.' -and $target -ceq $upRemote -and $upRef -ceq $dest

        # Counts are as of your last fetch; Git still rejects a stale push.
        if ($behind) {
            $diverged = $committed -or $ahead
            if (-not ($canPull -and (Invoke-Pull $upRemote $upRef))) {
                if ($diverged) { Stop-DevGit "Branch has diverged from $upstream. Commits are safe. Run: git pull --rebase, then devgit." }
                Say "[WARN] Behind $upstream by $behind commit(s). Run: git pull --ff-only" Yellow
                exit 0
            }
            $script:ahead = [int](git rev-list --count 'FETCH_HEAD..HEAD')
            if (-not $ahead) { Say '[OK] Nothing to push.' Green; return }
        } elseif (-not $committed -and $null -ne $ahead -and $ahead -eq 0) {
            Say '[OK] Nothing to push.' Green
            Say 'Recent:'
            git --no-pager log -3 --no-show-signature '--format=  %h  %s  (%cr)' | ForEach-Object { Say (Format-Name $_) }
            return
        }

        # Never guess where a push goes.
        if ($failed -or -not $target) { Stop-DevGit 'Cannot determine the push destination. Commits are safe. Check: git remote -v' }
        Confirm-Remote $target

        # No ahead/behind count means the upstream branch is not there.
        if ($null -eq $ahead -and
            (Read-Host "$upstream is not on the remote (never pushed, or deleted). Create it? [y/N]") -ne 'y') {
            Say '[OK] Commits kept locally. Not pushed.' Yellow; return
        }
        # Push only this branch, whatever push.default or remote.*.push say.
        if ($target -eq $upRemote -and $upRef -cne $dest) {
            Stop-DevGit "$branch tracks $upstream, which has a different name. Commits are safe. Push manually, or run: git push -u $target $branch"
        }
        $pushArgs = '--no-follow-tags', $target, "refs/heads/${branch}:$dest"
        if (Invoke-Push $pushArgs -CanPull:$canPull) { return }
        if (-not (Invoke-Pull $upRemote $upRef)) {
            Stop-DevGit 'Not pushed. Your commits are safe locally. Run: git pull --rebase, then devgit.'
        }
        if (-not [int](git rev-list --count 'FETCH_HEAD..HEAD')) { Say '[OK] Nothing to push.' Green; return }
        $null = Invoke-Push $pushArgs
    } else {
        $remotes = @(git remote)
        if ($remotes -notcontains 'origin') {
            if ($remotes) { Stop-DevGit "Remotes exist ($($remotes -join ', ')) but none is 'origin'. Push manually once with: git push -u <remote> $branch" }
            if (-not (Connect-GitHub)) { Say '[OK] Kept local only.' Green; exit 0 }
        }
        Confirm-Remote 'origin'
        $null = Invoke-Push '--no-follow-tags', '-u', 'origin', "refs/heads/${branch}:refs/heads/$branch"
    }
}

# ---------- Workflow ----------
$mutex = $null
$owned = $false
$slot = $null
$oldEncoding = [Console]::OutputEncoding
$oldLocale = $env:LC_ALL
$oldCount = $env:GIT_CONFIG_COUNT
Push-Location -LiteralPath $PWD.ProviderPath
try {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new()   # non-ASCII file names
    $env:LC_ALL = 'C'                                        # stable Git messages
    # Paths over 260 characters on Windows. Appended after any existing GIT_CONFIG_* entries.
    $slot = [int]$oldCount
    Set-Item "env:GIT_CONFIG_KEY_$slot" 'core.longpaths'
    Set-Item "env:GIT_CONFIG_VALUE_$slot" 'true'
    $env:GIT_CONFIG_COUNT = $slot + 1

    Invoke-Preflight
    Invoke-LocalWork
    Invoke-Sync
}
finally {
    if ($mutex) {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    $env:LC_ALL = $oldLocale
    $env:GIT_CONFIG_COUNT = $oldCount
    if ($null -ne $slot) { Remove-Item "env:GIT_CONFIG_KEY_$slot", "env:GIT_CONFIG_VALUE_$slot" -ErrorAction Ignore }
    [Console]::OutputEncoding = $oldEncoding
    Pop-Location
}
