#!/usr/bin/env bash
# scripts/repos.sh - Manage bland-tools parent repository and child tool submodules.
# Allows updating individual tools on their own or all tools at once from the parent.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ALL_SUBMODULES=(blcap blconv bldiff blfmt blmake-pro)

resolve_submodule() {
    local name="${1%/}"
    case "$name" in
        blcap|blconv|bldiff|blfmt|blmake-pro)
            printf '%s\n' "$name"
            ;;
        blmake)
            printf 'blmake-pro\n'
            ;;
        *)
            echo "error: unknown tool repository '$1' (available: blcap, blconv, bldiff, blfmt, blmake)" >&2
            return 1
            ;;
    esac
}

tool_display_name() {
    case "$1" in
        blmake-pro) printf 'blmake (blmake-pro)' ;;
        *)          printf '%s' "$1" ;;
    esac
}

tracked_branch() {
    local sub="$1"
    local br
    br="$(git config -f "$ROOT_DIR/.gitmodules" --get "submodule.${sub}.branch" 2>/dev/null || true)"
    printf '%s\n' "${br:-main}"
}

collect_targets() {
    if [ "$#" -eq 0 ]; then
        printf '%s\n' "${ALL_SUBMODULES[@]}"
    else
        local arg
        for arg in "$@"; do
            resolve_submodule "$arg"
        done
    fi
}

print_usage() {
    cat <<'EOF'
Usage: ./scripts/repos.sh <command> [options] [tool...]

Commands:
  status [tool...]                 Show git branch, commit, dirty state, and upstream delta
  init                             Initialize submodules and attach each to its tracked branch
  pull [--rebase] [tool...]        Pull latest upstream changes for all (or selected) tools
  update [--rebase] [tool...]      Alias for 'pull'
  sync [-c|--commit] [-m MSG] [tool...]
                                   Pull tool updates and stage (or commit) updated pointers in parent
  push [--parent] [tool...]        Push unpushed commits in child tools (and parent with --parent)
  checkout <branch> [tool...]      Check out a branch across selected (or all) child tools
  foreach <shell-cmd...>           Run a shell command inside every active child repository
  help                             Show this help message

Tools:
  blcap, blconv, bldiff, blfmt, blmake (alias for blmake-pro)

Examples:
  ./scripts/repos.sh status
  ./scripts/repos.sh pull blfmt          # Update only blfmt
  ./scripts/repos.sh pull                # Update all child tools at once
  ./scripts/repos.sh sync --commit       # Pull all tools & commit new pointers in parent repo
  ./scripts/repos.sh push blconv         # Push local commits made inside blconv/
EOF
}

repo_state_line() {
    local dir="$1"
    local label="$2"
    if [ ! -e "$dir/.git" ]; then
        printf "  %-22s %-14s %-10s %s\n" "$label" "(uninitialized)" "-" "run './scripts/repos.sh init'"
        return
    fi

    local branch sha dirty ahead_behind upstream
    branch="$(git -C "$dir" symbolic-ref --short -q HEAD || echo "DETACHED")"
    sha="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo "no-commits")"
    if [ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ]; then
        dirty="dirty"
    else
        dirty="clean"
    fi

    upstream="$(git -C "$dir" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
    if [ -n "$upstream" ]; then
        local counts ahead behind
        counts="$(git -C "$dir" rev-list --left-right --count HEAD..."$upstream" 2>/dev/null || echo "0	0")"
        ahead="$(printf '%s' "$counts" | awk '{print $1}')"
        behind="$(printf '%s' "$counts" | awk '{print $2}')"
        ahead_behind="up=${upstream} (+${ahead}/-${behind})"
    else
        ahead_behind="(no upstream)"
    fi

    printf "  %-22s %-14s %-10s %-8s %s\n" "$label" "$branch" "$sha" "$dirty" "$ahead_behind"
}

cmd_status() {
    local -a targets
    mapfile -t targets < <(collect_targets "$@")

    printf "  %-22s %-14s %-10s %-8s %s\n" "REPOSITORY" "BRANCH" "COMMIT" "TREE" "UPSTREAM"
    printf "  %-22s %-14s %-10s %-8s %s\n" "----------" "------" "------" "----" "--------"
    if [ "$#" -eq 0 ]; then
        repo_state_line "$ROOT_DIR" "bland-tools (parent)"
    fi
    local sub
    for sub in "${targets[@]}"; do
        repo_state_line "$ROOT_DIR/$sub" "$(tool_display_name "$sub")"
    done
}

cmd_init() {
    echo "==> Initializing submodules..."
    git submodule update --init --recursive
    local sub br
    for sub in "${ALL_SUBMODULES[@]}"; do
        br="$(tracked_branch "$sub")"
        echo "==> Attaching $sub to branch '$br'..."
        git -C "$ROOT_DIR/$sub" checkout "$br"
    done
    echo "==> All child repositories initialized and attached."
}

cmd_pull() {
    local pull_mode="--ff-only"
    local autostash=0
    local -a args=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --rebase) pull_mode="--rebase"; shift ;;
            --ff-only) pull_mode="--ff-only"; shift ;;
            --autostash) autostash=1; shift ;;
            *) args+=("$1"); shift ;;
        esac
    done

    local -a targets
    mapfile -t targets < <(collect_targets "${args[@]}")

    local sub br cur_br remote_sha
    for sub in "${targets[@]}"; do
        br="$(tracked_branch "$sub")"
        echo "==> Updating $(tool_display_name "$sub") [branch: $br]..."
        if [ ! -e "$ROOT_DIR/$sub/.git" ]; then
            git submodule update --init "$sub"
        fi
        cur_br="$(git -C "$ROOT_DIR/$sub" symbolic-ref --short -q HEAD || true)"
        if [ "$cur_br" != "$br" ]; then
            git -C "$ROOT_DIR/$sub" checkout "$br"
        fi
        git -C "$ROOT_DIR/$sub" fetch origin "$br"
        remote_sha="$(git -C "$ROOT_DIR/$sub" rev-parse --verify "origin/$br" 2>/dev/null || true)"
        if [ -n "$remote_sha" ] && git -C "$ROOT_DIR/$sub" merge-base --is-ancestor "$remote_sha" HEAD 2>/dev/null; then
            echo "    Already up to date with origin/$br."
            continue
        fi
        if [ "$autostash" -eq 1 ]; then
            git -C "$ROOT_DIR/$sub" pull --rebase --autostash origin "$br"
        else
            git -C "$ROOT_DIR/$sub" pull "$pull_mode" origin "$br"
        fi
    done
}

cmd_sync() {
    local do_commit=0
    local commit_msg=""
    local pull_flag="--ff-only"
    local -a args=()

    while [ "$#" -gt 0 ]; do
        case "$1" in
            -c|--commit) do_commit=1; shift ;;
            -m|--message)
                commit_msg="${2:?missing commit message after $1}"
                do_commit=1
                shift 2
                ;;
            --rebase) pull_flag="--rebase"; shift ;;
            *) args+=("$1"); shift ;;
        esac
    done

    cmd_pull "$pull_flag" "${args[@]}"

    local -a targets
    mapfile -t targets < <(collect_targets "${args[@]}")
    git add "${targets[@]}"

    if git diff --cached --quiet -- "${targets[@]}"; then
        echo "==> Parent submodule pointers are already up to date."
    else
        echo "==> Staged updated submodule pointers in parent repository:"
        git status -s -- "${targets[@]}"
        if [ "$do_commit" -eq 1 ]; then
            if [ -z "$commit_msg" ]; then
                commit_msg="Update child tool submodules (${targets[*]})"
            fi
            git commit -m "$commit_msg" -- "${targets[@]}"
        else
            echo "    (Run 'git commit' or re-run with '--commit' to record in parent history.)"
        fi
    fi
}

cmd_push() {
    local push_parent=0
    local -a args=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --parent) push_parent=1; shift ;;
            *) args+=("$1"); shift ;;
        esac
    done

    local -a targets
    mapfile -t targets < <(collect_targets "${args[@]}")

    local sub br
    for sub in "${targets[@]}"; do
        if [ -n "$(git -C "$ROOT_DIR/$sub" status --porcelain 2>/dev/null)" ]; then
            echo "warning: $sub has uncommitted local changes; commit inside '$sub' before pushing." >&2
        fi
        br="$(git -C "$ROOT_DIR/$sub" symbolic-ref --short -q HEAD || tracked_branch "$sub")"
        echo "==> Pushing $(tool_display_name "$sub") ($br -> origin)..."
        git -C "$ROOT_DIR/$sub" push origin "$br"
    done

    if [ "$push_parent" -eq 1 ]; then
        local pbr
        pbr="$(git symbolic-ref --short -q HEAD || echo main)"
        echo "==> Pushing parent repository ($pbr -> origin)..."
        git push origin "$pbr"
    fi
}

cmd_checkout() {
    if [ "$#" -lt 1 ]; then
        echo "error: usage: ./scripts/repos.sh checkout <branch> [tool...]" >&2
        exit 1
    fi
    local branch="$1"
    shift
    local -a targets
    mapfile -t targets < <(collect_targets "$@")

    local sub
    for sub in "${targets[@]}"; do
        echo "==> Checking out '$branch' in $(tool_display_name "$sub")..."
        git -C "$ROOT_DIR/$sub" checkout "$branch"
    done
}

cmd_foreach() {
    if [ "$#" -eq 0 ]; then
        echo "error: usage: ./scripts/repos.sh foreach <command...>" >&2
        exit 1
    fi
    local sub
    for sub in "${ALL_SUBMODULES[@]}"; do
        echo "==> [$sub]"
        (cd "$ROOT_DIR/$sub" && "$@")
    done
}

COMMAND="${1:-status}"
if [ "$#" -gt 0 ]; then
    shift
fi

case "$COMMAND" in
    status)         cmd_status "$@" ;;
    init)           cmd_init "$@" ;;
    pull|update)    cmd_pull "$@" ;;
    sync)           cmd_sync "$@" ;;
    push)           cmd_push "$@" ;;
    checkout)       cmd_checkout "$@" ;;
    foreach)        cmd_foreach "$@" ;;
    -h|--help|help) print_usage ;;
    *)
        echo "error: unknown command '$COMMAND'" >&2
        print_usage >&2
        exit 1
        ;;
esac
