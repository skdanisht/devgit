#!/usr/bin/env bash
# devgit - state-aware Git/GitHub workflow for the current directory.
# Runs under Bash 3.2+ (including the macOS system Bash) and Zsh 5+.
#
#   devgit
#   devgit -m "Implemented Roe solver"
#   devgit --what-if

if [ -z "${BASH_VERSION-}${ZSH_VERSION-}" ]; then
    echo 'devgit needs bash or zsh.' >&2
    exit 1
fi

# Before the glob options: unsetting GLOBIGNORE also switches dotglob off.
unset CDPATH GLOBIGNORE

# Sourcing would let "exit" close your terminal, so refuse it.
if [ -n "${ZSH_VERSION-}" ]; then
    case ${ZSH_EVAL_CONTEXT-} in *:file*) echo 'Run devgit, do not source it.' >&2; return 1 ;; esac
    # One dialect for both shells: 0-based arrays, word splitting, BASH_REMATCH.
    emulate -R sh
    setopt BASH_REMATCH NULL_GLOB GLOB_DOTS
else
    if [ "${BASH_SOURCE[0]}" != "$0" ]; then echo 'Run devgit, do not source it.' >&2; return 1; fi
    set +o posix
    shopt -s nullglob dotglob
    shopt -u failglob nocasematch
fi
# Note: "status" and "path" are special in Zsh. Never use them as variable names.

export LC_ALL=C          # stable Git messages, byte-exact file names

MESSAGE='' WHATIF=0 ALLOW_SECRETS=0
TMP='' LOCK='' OWNED=0

# ---------- Output ----------
RED='' GREEN='' YELLOW='' CYAN='' DIM='' OFF=''
if [ -t 1 ] && [ -z "${NO_COLOR-}" ]; then
    RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' CYAN=$'\033[36m' DIM=$'\033[90m' OFF=$'\033[0m'
fi
say()  { printf '%s%s%s\n' "${2-}" "$1" "${2:+$OFF}"; }
stop() { say "[STOP] $1" "$RED" >&2; exit 1; }

# Prompts read stdin. End of input returns 1, so callers can take the safe choice.
ask() {
    printf '%s: ' "$1" >&2
    ANSWER=''
    IFS= read -r ANSWER || { printf '\n' >&2; return 1; }
    ANSWER=${ANSWER%$'\r'}
}
confirm() { ask "$1 [y/N]" && case $ANSWER in y|Y) true ;; *) false ;; esac; }

usage() {
    cat <<'EOF'
Usage: devgit [options]
  -m, --message TEXT    commit message
  -n, --what-if         preview only, changes nothing   (also -WhatIf, --dry-run)
      --allow-secrets   skip the secret checks          (also -AllowSecrets)
  -h, --help            show this help
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        -m|--message|-Message)
            [ $# -ge 2 ] || stop "$1 needs a value."
            MESSAGE=$2; shift ;;
        --message=*) MESSAGE=${1#*=} ;;
        -n|--what-if|--dry-run|-WhatIf) WHATIF=1 ;;
        --allow-secrets|-AllowSecrets) ALLOW_SECRETS=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; stop "Unknown argument: $1" ;;
    esac
    shift
done

cleanup() {
    [ "$OWNED" = 1 ] && rm -rf -- "$LOCK"
    [ -n "$TMP" ] && rm -rf -- "$TMP"
    return 0
}

# ---------- 1. Dependencies ----------
command -v git >/dev/null 2>&1 || stop "'git' was not found in PATH. Install it: https://git-scm.com/downloads"
command -v gh  >/dev/null 2>&1 || stop "'gh' was not found in PATH. Install it: https://cli.github.com/"

# ---------- Helpers ----------
# Home, drive roots and system folders must never become a repository.
# -ef compares the files themselves, so symlinks and letter case cannot fool it.
assert_safe_root() {
    local full d t unsafe=0
    full=$(pwd -P) || stop "Cannot verify this folder's real location."
    for d in / "${HOME-}" "${HOME-}/Desktop" "${HOME-}/Documents" "${HOME-}/.config" \
             "${HOME-}/.local" "${HOME-}/.local/share" "${HOME-}/Library" \
             "${XDG_CONFIG_HOME-}" "${XDG_DATA_HOME-}" \
             /home /Users /root /opt /var /srv /tmp /mnt /media /Volumes /Applications /mnt/[a-z]; do
        [ -n "$d" ] && [ "$full" -ef "$d" ] && unsafe=1
    done
    d=$full
    while [ -n "$d" ] && [ "$d" != / ]; do
        for t in /bin /boot /dev /etc /lib /lib64 /proc /sbin /sys /usr /System /Library; do
            [ "$d" -ef "$t" ] && unsafe=1
        done
        d=${d%/*}
    done
    [ "$unsafe" = 0 ] || stop "Refusing to use '$full' as a repository (home, system or drive root)."
}

# Writes a file only if it does not exist.
new_file_once() {   # $1 = path relative to the root, $2 = content
    if [ -e "$1" ] || [ -L "$1" ]; then return 0; fi
    if [ "$WHATIF" = 1 ]; then say "Would create $1"; return 0; fi
    # noclobber makes the shell fail instead of overwriting a file that appeared meanwhile.
    if ( set -C; printf '%s' "$2" > "$1" ) 2>/dev/null; then
        say "[NEW] $1" "$DIM"
    elif [ ! -e "$1" ]; then
        stop "Could not create $1."
    fi
}

gitignore_template() {
    cat <<'EOF'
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
EOF
}

# Finds empty folders by walking ONLY the folders Git reports as untracked.
add_gitkeep() {
    local rel dir item name i=0 real nested
    local queue children
    queue=()
    git ls-files -z --others --exclude-standard --directory > "$TMP/others" || stop 'git ls-files failed.'
    while IFS= read -r -d '' rel; do
        case $rel in */) queue+=("./${rel%/}") ;; esac
    done < "$TMP/others"

    while [ "$i" -lt "${#queue[@]}" ]; do
        dir=${queue[$i]}; i=$((i + 1))
        case ${dir##*/} in
            .[gG][iI][tT]|node_modules|.venv|venv|__pycache__) continue ;;
        esac
        [ -L "$dir" ] && continue
        [ -r "$dir" ] && [ -x "$dir" ] || continue      # no permission
        real=0 nested=0
        children=()
        for item in "$dir"/*; do
            name=${item##*/}
            case $name in
                .|..) continue ;;
                desktop.ini|Thumbs.db|.DS_Store) continue ;;   # does not make a folder non-empty
                .git) nested=1 ;;
            esac
            real=1
            [ -d "$item" ] && [ ! -L "$item" ] && children+=("$item")
        done
        if [ "$real" = 0 ]; then new_file_once "${dir#./}/.gitkeep" ''; continue; fi
        [ "$nested" = 1 ] && continue                   # nested repository
        [ "${#children[@]}" -gt 0 ] && queue+=("${children[@]}")
    done
}

is_secret_name() {
    case ${1##*/} in
        .[eE][nN][vV].[eE][xX][aA][mM][pP][lL][eE]|.[eE][nN][vV].[sS][aA][mM][pP][lL][eE]|.[eE][nN][vV].[tT][eE][mM][pP][lL][aA][tT][eE]) return 1 ;;
        .[eE][nN][vV]|.[eE][nN][vV].*) return 0 ;;
        [iI][dD]_[rR][sS][aA]|[iI][dD]_[eE][dD]25519) return 0 ;;
        [cC][rR][eE][dD][eE][nN][tT][iI][aA][lL][sS].[jJ][sS][oO][nN]|[sS][eE][cC][rR][eE][tT][sS].[jJ][sS][oO][nN]) return 0 ;;
        ?*.[pP][eE][mM]|?*.[kK][eE][yY]|?*.[pP][fF][xX]|?*.[pP]12) return 0 ;;
    esac
    return 1
}

reject() { BAD_PATHS+=("$1"); BAD_WHY+=("$2"); }

# Checks only what is about to be committed. Unstages and stops on a problem.
# Not a full secret scanner: binary files and unfamiliar key formats get through.
test_staged() {
    local pattern='-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{60}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|sk-(ant|proj)-[A-Za-z0-9_-]{20}|xox[bp]-[0-9]{8}'
    local i f line added declared attr
    local hits sized
    BAD_PATHS=() BAD_WHY=()
    hits=() sized=()

    i=0
    while [ "$i" -lt "${#F_PATH[@]}" ]; do
        f=${F_PATH[$i]}
        if [ "${F_STATUS[$i]}" = D ]; then i=$((i + 1)); continue; fi
        if [ "${F_MODE[$i]}" = 160000 ]; then
            if [ "${F_STATUS[$i]}" = A ]; then
                declared=0
                if [ -f .gitmodules ]; then
                    git config -f .gitmodules --get-regexp '\.path$' > "$TMP/modules"
                    while IFS= read -r line; do
                        [ "${line#* }" = "$f" ] && declared=1
                    done < "$TMP/modules"
                fi
                [ "$declared" = 1 ] || reject "$f" 'nested Git repository'
            fi
        elif [ "$ALLOW_SECRETS" = 0 ] && is_secret_name "$f"; then
            case ${F_STATUS[$i]} in
                A|R|C) reject "$f" 'looks like a secret' ;;
                *) reject "$f" 'tracked secret changed. Untrack it: git rm --cached -- <file>, add it to .gitignore, and rotate the secret (history keeps it)' ;;
            esac
        elif [ -f "./$f" ]; then
            sized+=("./$f")
        fi
        i=$((i + 1))
    done

    # Over 100 MB. Checked in batches: one "find" for hundreds of files.
    i=0
    : > "$TMP/big"
    while [ "$i" -lt "${#sized[@]}" ]; do
        find "${sized[@]:$i:500}" -prune -type f -size +104857600c -print0 >> "$TMP/big" ||
            stop 'File size check failed. Nothing was committed.'
        i=$((i + 500))
    done
    while IFS= read -r -d '' f; do
        hits+=("${f#./}")
    done < "$TMP/big"
    i=0
    while [ "$i" -lt "${#hits[@]}" ]; do
        f=${hits[$i]}; i=$((i + 1))
        attr=$(git check-attr filter -- "$f")
        case $attr in *': lfs') ;; *) reject "$f" 'over 100 MB (GitHub rejects it; use Git LFS)' ;; esac
    done

    if [ "$ALLOW_SECRETS" = 0 ]; then
        git diff --cached --no-textconv --name-only -z --diff-filter=AMRCT -G "$pattern" > "$TMP/hits" ||
            stop 'Secret check failed. Nothing was committed.'
        hits=()
        while IFS= read -r -d '' f; do hits+=("$f"); done < "$TMP/hits"
        i=0
        while [ "$i" -lt "${#hits[@]}" ]; do
            f=${hits[$i]}; i=$((i + 1))
            git diff --cached --no-textconv -U0 --no-color --no-ext-diff -- ":(literal)$f" > "$TMP/diff" ||
                stop 'Secret check failed. Nothing was committed.'
            # Only added lines count, so removing a key is not blocked.
            added=$(grep -a '^+' "$TMP/diff" | grep -a -v '^+++ ' | grep -a -c -E -e "$pattern")
            [ "${added:-0}" = 0 ] || reject "$f" 'contains what looks like an API key or private key'
        done
    fi

    [ "${#BAD_PATHS[@]}" -gt 0 ] || return 0
    i=0
    while [ "$i" -lt "${#BAD_PATHS[@]}" ]; do
        git reset -q -- ":(literal)${BAD_PATHS[$i]}"
        say "  ${BAD_PATHS[$i]}: ${BAD_WHY[$i]}" "$YELLOW"
        i=$((i + 1))
    done
    stop 'Nothing was committed. Fix the files above and run devgit again.'
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

keep_local() { say '[OK] Kept local only.' "$GREEN"; exit 0; }

# First-time GitHub connection. This is the only path that calls the GitHub API.
# Ends the script if you choose to stay local.
connect_github() {
    local login default name full view found empty web ssh vis flag out protocol url
    local query='[.nameWithOwner, (.isEmpty|tostring), .url, .sshUrl, .visibility] | join("\t")'
    say '[GitHub] No remote repository detected.' "$CYAN"
    login=$(gh api user --jq .login 2>"$TMP/gh") ||
        stop "GitHub check failed: $(cat "$TMP/gh")
Check your internet, or run: gh auth login. Your commit is safe."

    default=${PWD##*/}
    default=$(printf '%s' "$default" | tr '\n' '-' | sed -E 's/[^A-Za-z0-9_-]+/-/g; s/^-+//; s/-+$//')
    [ -n "$default" ] || default=project

    while :; do
        ask "Repository name [$default] (q = keep local only)" || keep_local
        name=$ANSWER
        name=${name#"${name%%[![:space:]]*}"}
        name=${name%"${name##*[![:space:]]}"}
        case $name in q|Q) keep_local ;; esac
        [ -n "$name" ] || name=$default
        case $name in
            .|..|*.[gG][iI][tT]|*[!A-Za-z0-9._-]*)
                say 'Use only letters, digits, . _ - (no spaces).' "$YELLOW"; continue ;;
        esac
        if [ "${#name}" -gt 100 ]; then say 'The name is too long (100 characters at most).' "$YELLOW"; continue; fi
        full=$login/$name

        found=0
        if view=$(gh repo view "$full" --json nameWithOwner,isEmpty,url,sshUrl,visibility --jq "$query" 2>"$TMP/gh"); then
            IFS=$'\t' read -r found empty web ssh vis <<EOF
$view
EOF
            # A different name means a redirect left by a renamed repository.
            if [ "$(lower "$found")" = "$(lower "$full")" ]; then found=1; else found=0; fi
        else
            grep -q 'Could not resolve to a Repository' "$TMP/gh" || stop "Could not check the name: $(cat "$TMP/gh")"
        fi

        if [ "$found" = 1 ]; then
            if [ "$empty" != true ]; then
                say "Repository '$name' already exists and has history. Choose another." "$YELLOW"; continue
            fi
            confirm "'$name' exists, is empty and is $vis. Use it?" || continue
        else
            while :; do
                ask 'Visibility: [1] Private (default)  [2] Public' || keep_local
                case $ANSWER in ''|1) flag=--private; break ;; 2) flag=--public; break ;; esac
            done
            if ! out=$(gh repo create "$full" "$flag" 2>&1); then
                case $out in *'Name already exists'*) say "'$name' is taken. Choose another." "$YELLOW"; continue ;; esac
                stop "GitHub could not create the repository. Your commit is safe.
$out"
            fi
            view=$(gh repo view "$full" --json nameWithOwner,isEmpty,url,sshUrl,visibility --jq "$query") ||
                stop "Created $full but could not read its URL. Run devgit again."
            IFS=$'\t' read -r found empty web ssh vis <<EOF
$view
EOF
        fi
        protocol=$(gh config get git_protocol --host github.com 2>/dev/null)
        if [ "$protocol" = ssh ]; then url=$ssh; else url=$web.git; fi
        git remote add origin "$url" || stop 'Could not add origin.'
        return 0
    done
}

# Asks once before pushing anywhere other than github.com.
confirm_remote() {
    local remote=$1 url host shown i=0
    local urls
    local re_url='^(https?|ssh|git)://([^@/]*@)?([^/:]+)'
    local re_scp='^([^@/\]+@)?([^/\:]{2,}):'        # git@host:owner/repo
    [ "$remote" = . ] && return 0
    git remote get-url --push --all "$remote" > "$TMP/urls" || stop "Cannot read the URL of remote '$remote'."
    urls=()
    while IFS= read -r url; do urls+=("$url"); done < "$TMP/urls"
    while [ "$i" -lt "${#urls[@]}" ]; do
        url=${urls[$i]}; i=$((i + 1))
        host=''
        if [[ $url =~ $re_url ]]; then host=${BASH_REMATCH[3]}
        elif [[ $url =~ $re_scp ]]; then host=${BASH_REMATCH[2]}
        fi
        case $(lower "$host") in github.com|ssh.github.com) continue ;; esac
        git config --get-all devgit.allowedRemote | grep -q -x -F -e "$url" && continue
        shown=$(printf '%s' "$url" | sed -E 's#//[^@/]+@#//#')     # hide embedded tokens
        if ! confirm "'$remote' is not github.com ($shown). Push there?"; then
            say '[OK] Commit kept locally. Not pushed.' "$YELLOW"; exit 0
        fi
        [ "$shown" = "$url" ] && git config --add devgit.allowedRemote "$url"
    done
    return 0
}

invoke_push() {
    local out hint
    say '[Git] Pushing...' "$CYAN"
    if out=$(git push "$@" 2>&1); then say '[OK] Pushed.' "$GREEN"; return 0; fi
    say "$out" "$DIM"
    case $out in
        *GH001*|*'exceeds GitHub'*) hint='A committed file is too large for GitHub. Remove it from the unpushed commits.' ;;
        *GH007*) hint='GitHub blocked your private email. Use your noreply address in git config user.email.' ;;
        *'Authentication failed'*|*'Permission denied'*|*'could not read Username'*|*'error: 403'*)
            hint='Authentication problem. HTTPS: run gh auth login, then gh auth setup-git. SSH: check your SSH key and agent.' ;;
        *non-fast-forward*|*'fetch first'*|*'[rejected]'*) hint='The remote has commits you do not have. Run: git pull --rebase, then devgit.' ;;
        *'Could not resolve host'*|*'unable to access'*|*'timed out'*|*'Could not read from remote'*)
            hint='Cannot reach the remote. Run devgit again when online.' ;;
        *) hint='See the Git message above.' ;;
    esac
    stop "Push failed. Your commits are safe locally. $hint"
}

# One devgit per repository. mkdir is atomic on Linux and macOS.
acquire_lock() {
    local pid=''
    LOCK=$GIT_DIR_ABS/devgit.lock
    if ! mkdir "$LOCK" 2>/dev/null; then
        [ -d "$LOCK" ] || stop "Cannot write to $GIT_DIR_ABS."
        { IFS= read -r pid < "$LOCK/pid"; } 2>/dev/null
        if [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null; then
            stop "devgit is already running in this repository. If it is not, delete: $LOCK"
        fi
        # Left by a killed run. The second mkdir lets only one process clean it up.
        mkdir "$LOCK.reclaim" 2>/dev/null || stop "devgit is already running. If it is not, delete: $LOCK.reclaim"
        rm -rf -- "$LOCK"
        mkdir "$LOCK" 2>/dev/null; pid=$?
        rmdir "$LOCK.reclaim"
        [ "$pid" = 0 ] || stop 'devgit is already running in this repository.'
    fi
    OWNED=1
    printf '%s\n' "$$" > "$LOCK/pid"
}

# ---------- The three phases ----------
# Phase 1: find the repository and make sure it is safe to work in.
preflight() {
    local probe code problem inside cdup marker
    cd -P . || stop 'Run devgit inside a normal folder.'
    probe=$(git rev-parse --is-inside-work-tree --absolute-git-dir --show-cdup 2>"$TMP/probe")
    code=$?
    if [ "$code" != 0 ]; then
        problem=$(cat "$TMP/probe")
        # "Not a repository" is the only error that justifies git init.
        case $problem in *'not a git repository'*) ;; *) stop "$problem" ;; esac
        assert_safe_root
        if [ "$WHATIF" = 1 ]; then
            say 'Would run git init here.'
            is_empty_root && say 'Would create README.md'
            [ -e .gitignore ] || say 'Would create .gitignore'
            say "Would add .gitkeep to empty folders, commit as 'Initial commit' and offer GitHub setup."
            exit 0
        fi
        git -c init.defaultBranch=main init -q || stop 'git init failed.'
        say '[Git] Repository initialized.' "$CYAN"
        GIT_DIR_ABS=$PWD/.git
    else
        { IFS= read -r inside; IFS= read -r GIT_DIR_ABS; IFS= read -r cdup; } <<EOF
$probe
EOF
        [ "$inside" = true ] || stop 'You are inside a .git folder or a bare repository.'
        if [ -n "$cdup" ]; then
            cd -P "$cdup" || stop 'Cannot enter the repository root.'
            say "[Git] Using repository root: $PWD" "$YELLOW"
        fi
        assert_safe_root
    fi

    [ "$WHATIF" = 1 ] || acquire_lock
    for marker in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply sequencer BISECT_LOG; do
        [ -e "$GIT_DIR_ABS/$marker" ] &&
            stop "A merge, rebase, cherry-pick, revert or bisect is in progress ($marker). Finish or abort it first."
    done
    return 0
}

# "Empty" = nothing at the root except .git.
is_empty_root() {
    local item
    for item in ./*; do
        case ${item##*/} in .|..|.git) ;; *) return 1 ;; esac
    done
    return 0
}

has_commits() { git rev-parse -q --verify HEAD >/dev/null 2>&1; }

# Phase 2: project files, checks, staging and commit. No network.
local_work() {
    local line initial=0 dirty=0 ab name_ok email_ok

    # Project files are never overwritten.
    if is_empty_root && ! has_commits; then
        new_file_once README.md "# ${PWD##*/}"$'\n'
    fi
    # Only during first setup, so that deleting it later sticks.
    if [ ! -e .gitignore ] && ! has_commits; then
        new_file_once .gitignore "$(gitignore_template)"$'\n'
    fi
    add_gitkeep
    if [ "$WHATIF" = 1 ]; then
        say 'Would commit the changes below (plus files listed above), then push if needed:'
        git --no-optional-locks status --short --branch
        exit 0
    fi

    # One status call gives branch, upstream, ahead and changes.
    git status --porcelain=v2 --branch --ahead-behind --untracked-files=normal > "$TMP/status" ||
        stop 'git status failed.'
    BRANCH='' UPSTREAM='' AHEAD='' BEHIND=0
    while IFS= read -r line; do
        case $line in
            '# branch.oid (initial)') initial=1 ;;
            '# branch.head '*) BRANCH=${line#'# branch.head '} ;;
            '# branch.upstream '*) UPSTREAM=${line#'# branch.upstream '} ;;
            '# branch.ab '*)
                ab=${line#'# branch.ab +'}
                AHEAD=${ab%% *}; BEHIND=${ab##*-} ;;
            'u '*) stop 'Unresolved conflicts. Fix them first.' ;;
            '#'*) ;;
            *) dirty=1 ;;
        esac
    done < "$TMP/status"
    [ "$BRANCH" = '(detached)' ] && stop 'Detached HEAD. Switch to a branch first: git switch <branch>'

    COMMITTED=0
    if [ "$dirty" = 1 ]; then
        # One call. Git uses the last value of each key, so check that one.
        git config --get-regexp '^user\.(name|email)$' > "$TMP/identity"
        name_ok=0 email_ok=0
        while IFS= read -r line; do
            case $line in
                'user.name '*[![:space:]]*) name_ok=1 ;;
                user.name*) name_ok=0 ;;
                'user.email '*[![:space:]]*) email_ok=1 ;;
                user.email*) email_ok=0 ;;
            esac
        done < "$TMP/identity"
        [ "$name_ok$email_ok" = 11 ] ||
            stop 'Git identity is missing. Run: git config --global user.name "Your Name"  and  git config --global user.email "you@example.com"'

        git -c core.safecrlf=false -c advice.addEmbeddedRepo=false add -A ||
            stop 'git add failed (see above). Close programs locking a file and check file permissions.'
        stage_and_commit "$initial"
    fi
    if [ "$COMMITTED" = 0 ]; then
        if [ "$initial" = 1 ]; then say 'Nothing to commit yet. Add some files and run devgit again.' "$YELLOW"; exit 0; fi
        say '[Git] No new changes to commit.'
    fi
}

stage_and_commit() {
    local initial=$1 meta code old name i=0 gone parent
    local m=0 a=0 d=0 r=0
    F_STATUS=() F_MODE=() F_PATH=() F_OLD=()

    git diff --cached --raw -z -M --no-abbrev > "$TMP/raw" || stop 'git diff failed. Nothing was committed.'
    # Records are ":oldmode newmode oldsha newsha status" NUL path [NUL newpath].
    while IFS= read -r -d '' meta; do
        code=${meta##* }; code=${code%"${code#?}"}
        meta=${meta#* }
        old=''
        case $code in R|C) IFS= read -r -d '' old ;; esac
        IFS= read -r -d '' name
        F_STATUS+=("$code"); F_MODE+=("${meta%% *}"); F_PATH+=("$name"); F_OLD+=("$old")
    done < "$TMP/raw"
    [ "${#F_PATH[@]}" -gt 0 ] || return 0

    test_staged

    while [ "$i" -lt "${#F_PATH[@]}" ]; do
        gone=${F_OLD[$i]}
        case ${F_STATUS[$i]} in
            M|T) m=$((m + 1)) ;;
            A|C) a=$((a + 1)) ;;
            D) d=$((d + 1)); gone=${F_PATH[$i]} ;;
            R) r=$((r + 1)) ;;
        esac
        i=$((i + 1))
        # Folders emptied by a delete or move are still in the index during
        # the untracked scan, so they are handled here.
        case $gone in */*) parent=${gone%/*} ;; *) continue ;; esac
        # The whole folder may be gone: climb to the first one still there.
        while [ -n "$parent" ] && [ ! -e "./$parent" ]; do
            case $parent in */*) parent=${parent%/*} ;; *) parent='' ;; esac
        done
        [ -n "$parent" ] || continue
        if [ -d "./$parent" ] && [ ! -L "./$parent" ] && [ -r "./$parent" ] && is_empty_dir "./$parent"; then
            new_file_once "$parent/.gitkeep" ''
            git add -- ":(literal)$parent/.gitkeep" && a=$((a + 1))
        fi
    done

    # A restored .gitkeep can leave nothing to commit.
    git diff --cached --quiet && return 0
    say "Modified: $m  Added: $a  Deleted: $d  Renamed: $r"

    if [ -z "${MESSAGE//[[:space:]]/}" ]; then
        if [ "$initial" = 1 ]; then MESSAGE='Initial commit'
        elif ask 'Commit message (press Enter for automatic message)'; then MESSAGE=$ANSWER
        fi
    fi
    [ -n "${MESSAGE//[[:space:]]/}" ] || MESSAGE="Update — $(date '+%Y-%m-%d %H:%M:%S')"

    git commit -q -m "$MESSAGE" || stop 'Commit failed (see above). Changes stay staged.'
    COMMITTED=1
    say "[OK] Committed: $MESSAGE" "$GREEN"
}

is_empty_dir() {
    local item
    for item in "$1"/*; do
        case ${item##*/} in .|..) ;; *) return 1 ;; esac
    done
    return 0
}

# Phase 3: decide where and whether to push. A commit is never undone.
sync_remote() {
    local info target up_remote up_ref dest tab=$'\t'

    # Counts are as of your last fetch; Git still rejects a stale push.
    if [ -n "$UPSTREAM" ] && [ "$BEHIND" -gt 0 ]; then
        if [ "$COMMITTED" = 1 ] || [ "${AHEAD:-0}" -gt 0 ]; then
            stop "Branch has diverged from $UPSTREAM. Commits are safe. Run: git pull --rebase, then devgit."
        fi
        say "[WARN] Behind $UPSTREAM by $BEHIND commit(s). Run: git pull --ff-only" "$YELLOW"
        exit 0
    fi
    if [ -n "$UPSTREAM" ]; then
        if [ "$COMMITTED" = 0 ] && [ "$AHEAD" = 0 ]; then say '[OK] Nothing to push.' "$GREEN"; return 0; fi

        # Never guess where a push goes.
        info=$(git for-each-ref '--format=%(push:remotename)%09%(upstream:remotename)%09%(upstream:remoteref)' "refs/heads/$BRANCH") || info=''
        target=${info%%"$tab"*}
        info=${info#*"$tab"}
        up_remote=${info%%"$tab"*}
        up_ref=${info#*"$tab"}
        [ -n "$target" ] || stop 'Cannot determine the push destination. Commits are safe. Check: git remote -v'
        confirm_remote "$target"

        # No ahead/behind count means the upstream branch is not there.
        if [ -z "$AHEAD" ] && ! confirm "$UPSTREAM is not on the remote (never pushed, or deleted). Create it?"; then
            say '[OK] Commits kept locally. Not pushed.' "$YELLOW"; return 0
        fi
        # Push only this branch, whatever push.default or remote.*.push say.
        dest=refs/heads/$BRANCH
        if [ "$target" = "$up_remote" ] && [ "$up_ref" != "$dest" ]; then
            stop "$BRANCH tracks $UPSTREAM, which has a different name. Commits are safe. Push manually, or run: git push -u $target $BRANCH"
        fi
        invoke_push --no-follow-tags "$target" "refs/heads/$BRANCH:$dest"
    else
        git remote > "$TMP/remotes"
        if ! grep -q -x origin "$TMP/remotes"; then
            if [ -s "$TMP/remotes" ]; then
                stop "Remotes exist ($(tr '\n' ' ' < "$TMP/remotes")) but none is 'origin'. Push manually once with: git push -u <remote> $BRANCH"
            fi
            connect_github
        fi
        confirm_remote origin
        invoke_push --no-follow-tags -u origin "refs/heads/$BRANCH:refs/heads/$BRANCH"
    fi
}

# ---------- Workflow ----------
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
TMP=$(mktemp -d "${TMPDIR:-/tmp}/devgit.XXXXXX") || stop 'Cannot create a temporary folder.'

preflight
local_work
sync_remote
