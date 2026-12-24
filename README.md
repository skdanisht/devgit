# devgit

**A simpler, safer Git workflow for everyday development.**

I built `devgit` because I kept running into the same frustration: writing code was straightforward, but getting that code properly into Git and GitHub often meant stopping what I was doing to deal with a sequence of commands.

Initialize a repository. Create a `.gitignore`. Stage files. Check what changed. Write a commit message. Configure a remote. Make sure you're pushing to the right branch. Deal with authentication. Repeat.

None of these steps is particularly difficult on its own. But they add up, especially when you're working across multiple projects.

I wanted something simpler.

Something that would let me open a terminal inside a project, run one command, and get on with my work.

That's why I made **devgit**.

## What is devgit?

`devgit` is a small script that automates the everyday Git and GitHub workflow. It comes in two editions that follow the same workflow:

| File | Runs in | For |
| --- | --- | --- |
| `devgit.sh` | Bash or Zsh | Linux, macOS, WSL |
| `devgit.ps1` | PowerShell 7.3+ | Windows (also works on Linux and macOS) |

Run it from your project directory:

```bash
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
- **Handles commits:** Uses `Initial commit` for the first commit. Later, you can provide a message or press Enter for an automatic one that names the changed files.
- **Shows what's going in:** Lists up to 10 changed files before asking for the message.
- **Connects GitHub:** Helps create a repository when no remote exists. Private is the default visibility.
- **Pushes carefully:** Pushes the current branch rather than relying on Git's potentially broader default push behaviour.
- **Offers to catch up:** If the remote has new commits, it asks before rebasing yours on top, then continues. A conflict is undone.
- **Links to a pull request:** Prints the link GitHub sends when you push a new branch.
- **Reminds you where you were:** Shows the last three commits when there's nothing to push.
- **Hints at undo:** After pushing a new commit, shows how to revert it.

## Safety comes first

Automation is useful only when it doesn't create problems of its own.

A few decisions are deliberate:

- No force pushes.
- No pulls without asking first, and no automatic conflict resolution.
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

- [Git](https://git-scm.com/downloads)
- [GitHub CLI](https://cli.github.com/)
- **Shell edition:** Bash 3.2 or later, or Zsh 5 or later
- **PowerShell edition:** PowerShell 7.3 or later

## Installation

### Linux, macOS and WSL (Bash or Zsh)

1. Install Git and GitHub CLI. On macOS with [Homebrew](https://brew.sh/): `brew install git gh`. On Linux, use your package manager ([GitHub CLI guide](https://github.com/cli/cli/blob/trunk/docs/install_linux.md)).
2. From the folder that holds `devgit.sh`, install it as a command:

```bash
mkdir -p ~/.local/bin
cp devgit.sh ~/.local/bin/devgit
chmod +x ~/.local/bin/devgit
```

3. If `~/.local/bin` is not already on your `PATH`, add it to your shell's startup file:

```bash
# Zsh (the macOS default)
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc

# Bash (use ~/.bash_profile on macOS)
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
```

4. Open a new terminal.

Installed this way, the script runs with Bash, whichever shell you type the command in. To run it with Zsh instead, use `zsh ~/.local/bin/devgit`. Don't `source` it.

### Windows (PowerShell)

1. Install Git and GitHub CLI.
2. Download `devgit.ps1` and place it somewhere convenient, for example `D:\TOOLS\devgit.ps1`.
3. Add this function to your PowerShell profile:

```powershell
function devgit {
    & "D:\TOOLS\devgit.ps1" @args
}
```

4. Restart PowerShell or reload your profile.

### Final step: GitHub authentication

On every platform, authenticate once:

```bash
gh auth login
```

Then open any project directory and run `devgit`.

## Usage

| Action | Bash / Zsh | PowerShell |
| --- | --- | --- |
| Normal workflow | `devgit` | `devgit` |
| Provide a commit message | `devgit -m "Implemented Roe solver"` | `devgit -m "Implemented Roe solver"` |
| Preview without making changes | `devgit --what-if` (or `-n`) | `devgit -WhatIf` |
| Bypass the secret checks | `devgit --allow-secrets` | `devgit -AllowSecrets` |
| Show help | `devgit --help` | `Get-Help D:\TOOLS\devgit.ps1` |

Bypass the secret checks carefully. That option disables the secret-content and secret-filename checks, not the other checks.

## What devgit deliberately doesn't do

`devgit` is not intended to manage every aspect of Git.

It doesn't resolve merge conflicts, pull without asking, rewrite pushed history, force-push, manage branches, open pull requests for you, or make decisions about how your project should be structured.

It also doesn't replace proper code review or a dedicated secret-scanning tool.

Git remains in control. `devgit` simply handles the repetitive parts and stops when it cannot make a safe decision.

## Branches and undo

There are no extra commands for these. Start a branch once with `git switch -c my-idea`, then run `devgit` as usual.

To undo a pushed commit, run `git revert HEAD`, then `devgit`. This adds a new commit and leaves history intact, so it does **not** remove a leaked secret.

The pull prompt rebases only your local commits. It isn't offered when you push to a different branch than you pull from, and devgit stops if it sees that the remote history was rewritten.

## Why keep it small?

I wanted each edition to remain a single script.

No background services. No file watchers. No unnecessary dependencies beyond Git, GitHub CLI and your shell (plus the standard Unix tools for `devgit.sh`). No complicated setup.

Just a tool that does its job when you ask it to.

---
