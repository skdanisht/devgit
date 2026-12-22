# devgit

**A simpler, safer Git workflow for everyday development.**

I built `devgit` because I kept running into the same frustration: writing code was straightforward, but getting that code properly into Git and GitHub often meant stopping what I was doing to deal with a sequence of commands.

Initialize a repository. Create a `.gitignore`. Stage files. Check what changed. Write a commit message. Configure a remote. Make sure you're pushing to the right branch. Deal with authentication. Repeat.

None of these steps is particularly difficult on its own. But they add up, especially when you're working across multiple projects.

I wanted something simpler.

Something that would let me open a terminal inside a project, run one command, and get on with my work.

That's why I made **devgit**.

## What is devgit?

`devgit` is a small PowerShell script that automates the everyday Git and GitHub workflow.

Run it from your project directory:

```powershell
devgit
```

It checks the repository, prepares common project files, stages changes, checks for a few common mistakes, creates a commit, and pushes when appropriate.

If the project isn't connected to GitHub yet, it can help you create a repository and connect it.

The goal isn't to replace Git. It's to make the routine around Git less repetitive.

## What does it do?

- **Initialises Git:** Creates a repository when one doesn't already exist.
- **Prepares the project:** Creates a `README.md` for a genuinely empty project and a `.gitignore` if one is missing. It never overwrites an existing `.gitignore`.
- **Keeps empty folders:** Adds `.gitkeep` files where necessary so Git can track otherwise-empty directories.
- **Stages your changes:** Stages additions, modifications and deletions.
- **Checks before committing:** Looks for common secret files, recognisable API keys and private keys, nested Git repositories, and files larger than 100 MB.
- **Handles commits:** Uses `Initial commit` for the first commit. Later, you can provide a message or press Enter for an automatic timestamped one.
- **Connects GitHub:** Helps create a repository when no remote exists. Private is the default visibility.
- **Pushes carefully:** Pushes the current branch rather than relying on Git's potentially broader default push behaviour.

## Safety comes first

Automation is useful only when it doesn't create problems of its own.

A few decisions are deliberate:

- No force pushes.
- No automatic pulls or merges.
- No silently replacing an existing remote.
- No guessing when a branch tracks a differently named remote branch.
- No empty commits.
- No overwriting existing project files.
- No undoing a local commit just because a push fails.

If GitHub is unavailable, authentication fails, or a push is rejected, your local commit stays intact.

`devgit` also checks for unfinished Git operations, such as merges and rebases, before proceeding.

### A note about secret detection

The built-in checks look for common secret filenames and recognisable patterns in staged text changes.

This is a precaution, not a complete security scanner. Binary files, unfamiliar key formats and other unrecognised secrets can still get through.

Always review what you're committing. If a secret has already entered Git history, removing it from the latest commit does not make it safe again: rotate the credential.

## Requirements

- Windows, Linux or macOS
- PowerShell 7.3 or later
- [Git](https://git-scm.com/downloads)
- [GitHub CLI](https://cli.github.com/)

For GitHub operations, authenticate once:

```powershell
gh auth login
```

## Installation

### Requirements

- PowerShell 7.3 or later
- [Git](https://git-scm.com/downloads)
- [GitHub CLI](https://cli.github.com/)

### Windows

1. Install Git and GitHub CLI.
2. Download `devgit.ps1` and place it somewhere convenient, for example `D:\TOOLS\devgit.ps1`.
3. Add the following function to your PowerShell profile:

```powershell
function devgit {
    & "D:\TOOLS\devgit.ps1" @args
}
```

4. Restart PowerShell or reload your profile.

### macOS

1. Install [Homebrew](https://brew.sh/) if you don't already have it.
2. Install the dependencies:

```bash
brew install --cask powershell
brew install git gh
```

3. Download `devgit.ps1` and place it somewhere convenient, for example `~/tools/devgit.ps1`.
4. Open PowerShell:

```bash
pwsh
```

5. Add the following function to your PowerShell profile:

```powershell
if (!(Test-Path $PROFILE)) {
    New-Item -ItemType File -Path $PROFILE -Force
}

Add-Content $PROFILE '
function devgit {
    & "$HOME/tools/devgit.ps1" @args
}
'
```

6. Reload your profile:

```powershell
. $PROFILE
```

### Linux

1. Install PowerShell 7.3 or later using the [official installation instructions](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux).
2. Install Git and GitHub CLI using your distribution's package manager. See the [GitHub CLI installation guide](https://github.com/cli/cli/blob/trunk/docs/install_linux.md).
3. Download `devgit.ps1` and place it somewhere convenient, for example `~/tools/devgit.ps1`.
4. Open PowerShell:

```bash
pwsh
```

5. Add the following function to your PowerShell profile:

```powershell
if (!(Test-Path $PROFILE)) {
    New-Item -ItemType File -Path $PROFILE -Force
}

Add-Content $PROFILE '
function devgit {
    & "$HOME/tools/devgit.ps1" @args
}
'
```

6. Reload your profile:

```powershell
. $PROFILE
```

### Final step: GitHub authentication

On all platforms, authenticate with GitHub once:

```bash
gh auth login
```

After installation, open any project directory **inside PowerShell** and run:

```powershell
devgit
```

You can also run the script directly without adding a profile function:

```powershell
pwsh -File ~/tools/devgit.ps1
```

On Windows, use the corresponding path to `devgit.ps1`.

**Small compatibility note:** macOS and Linux users should run devgit inside PowerShell (pwsh), not directly in their default Bash or Zsh shell. The script is PowerShell-based, not a native Bash script.

## Usage

**Normal workflow**

```powershell
devgit
```

**Provide a commit message**

```powershell
devgit -m "Implemented Roe solver"
```

**Preview the workflow without making changes**

```powershell
devgit -WhatIf
```

**Bypass the built-in secret checks**

```powershell
devgit -AllowSecrets
```

Use this last option carefully. It disables the secret-content and secret-filename checks, not the other checks.

## What devgit deliberately doesn't do

`devgit` is not intended to manage every aspect of Git.

It doesn't automatically resolve merge conflicts, pull remote changes, rewrite history, force-push, or make decisions about how your project should be structured.

It also doesn't replace proper code review or a dedicated secret-scanning tool.

Git remains in control. `devgit` simply handles the repetitive parts and stops when it cannot make a safe decision.

## Why keep it small?

I wanted this to remain a single script.

No background services. No file watchers. No unnecessary dependencies beyond Git, GitHub CLI and PowerShell. No complicated setup.

Just a tool that does its job when you ask it to.

---
