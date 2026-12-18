#!/usr/bin/env bash

# Makes a new git worktree ready to use: sets up the toolchain, installs
# dependencies, and copies the untracked local config a checkout does not carry.
#
# usage: worktree-setup.sh [source-worktree]
#
# Run it from inside the new worktree, for example as a T3 Code "run on worktree
# create" script or a grove add hook. The source is the first of: the argument,
# GROVE_SOURCE_WORKTREE, T3CODE_PROJECT_ROOT, the worktree that has the default
# branch checked out, and the worktree named after the default branch. Without
# a source, the script skips the config copy.
#
# Installs run before the config copy. Install scripts and mise config come from
# the new branch, which may be someone else's pull request, so they run before
# the copied secrets exist in the worktree.

set -euo pipefail
shopt -s inherit_errexit

# Git lists only untracked files here, so a file the source tracks is never
# copied, and nested repositories are not entered. Dependency folders hold
# package files, not local config, and are large to walk.
local_config_pathspecs=(
  ':(glob)**/.env'
  ':(glob)**/.env.keys'
  ':(glob)**/.env.local'
  ':(glob)**/.env.*.local'
  ':(glob)**/.dev.vars'
  ':(glob).claude/settings.local.json'
  ':(glob).linear.toml'
  ':(exclude,glob)**/node_modules/**'
  ':(exclude,glob)**/.venv/**'
)

temporary_directory="$(mktemp -d)"
staging_directory=""

cleanup() {
  rm -rf -- "${temporary_directory}"
  if [[ -n "${staging_directory}" ]]; then
    rm -rf -- "${staging_directory}"
  fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log() {
  echo "worktree-setup: $*" >&2
}

fail() {
  log "$*"
  exit 1
}

common_directory_of() {
  local worktree="$1" common_directory

  common_directory="$(git -C "${worktree}" rev-parse --path-format=absolute --git-common-dir)"
  realpath -e -- "${common_directory}"
}

default_branch() {
  local reference branch

  if reference="$(git symbolic-ref --quiet refs/remotes/origin/HEAD)"; then
    printf '%s' "${reference#refs/remotes/origin/}"
    return
  fi

  for branch in main master; do
    if git show-ref --verify --quiet "refs/heads/${branch}"; then
      printf '%s' "${branch}"
      return
    fi
  done

  # A bare clone has no origin/HEAD. Its own HEAD names the default branch.
  if reference="$(git --git-dir="${common_directory}" symbolic-ref --quiet HEAD)"; then
    printf '%s' "${reference#refs/heads/}"
  fi
}

# Leaves out the target, the shared git directory, which a bare repository with
# core.bare=false lists as a worktree, and folders that no longer exist.
is_candidate_worktree() {
  local path="$1" resolved

  if [[ ! -d "${path}" ]]; then
    return 1
  fi

  resolved="$(realpath -e -- "${path}")"
  [[ "${resolved}" != "${common_directory}" && "${resolved}" != "${target}" ]]
}

# Fills worktree_paths and worktree_branches. Skips records git marks as bare
# or prunable.
read_worktrees() {
  local listing="${temporary_directory}/worktrees" field path="" branch="" usable=false

  git worktree list --porcelain -z > "${listing}"
  worktree_paths=()
  worktree_branches=()

  while IFS= read -r -d '' field; do
    case "${field}" in
      "worktree "*)
        path="${field#worktree }"
        branch=""
        usable=true
        ;;
      "branch refs/heads/"*)
        branch="${field#branch refs/heads/}"
        ;;
      bare | prunable*)
        usable=false
        ;;
      "")
        if [[ "${usable}" == true ]] && is_candidate_worktree "${path}"; then
          worktree_paths+=("${path}")
          worktree_branches+=("${branch}")
        fi
        usable=false
        ;;
    esac
  done < "${listing}"
}

# Sets source. A bare repository layout names the default branch's worktree
# after the branch, even when that worktree has another branch checked out.
find_default_source() {
  local branch index

  branch="$(default_branch)"
  if [[ -z "${branch}" ]]; then
    return
  fi

  read_worktrees

  for index in "${!worktree_paths[@]}"; do
    if [[ "${worktree_branches[index]}" == "${branch}" ]]; then
      source="$(realpath -e -- "${worktree_paths[index]}")"
      return
    fi
  done

  for index in "${!worktree_paths[@]}"; do
    if [[ "$(basename -- "${worktree_paths[index]}")" == "${branch}" ]]; then
      source="$(realpath -e -- "${worktree_paths[index]}")"
      return
    fi
  done
}

# Sets source, or leaves it empty when the folder is inside this repository but
# is not one of its worktrees. A bare layout's wrapper folder is such a folder:
# its .git file makes git treat it as a worktree, but it holds no checkout.
resolve_requested_source() {
  local requested="$1" resolved inside_work_tree top_level path

  if [[ ! -d "${requested}" ]]; then
    fail "source worktree not found: ${requested}"
  fi

  resolved="$(realpath -e -- "${requested}")"
  inside_work_tree="$(git -C "${resolved}" rev-parse --is-inside-work-tree 2> /dev/null || true)"
  if [[ "${inside_work_tree}" != true ]]; then
    fail "source is not a git worktree: ${resolved}"
  fi

  if [[ "$(common_directory_of "${resolved}")" != "${common_directory}" ]]; then
    fail "source belongs to another repository: ${resolved}"
  fi

  top_level="$(git -C "${resolved}" rev-parse --show-toplevel)"
  resolved="$(realpath -e -- "${top_level}")"
  if [[ "${resolved}" == "${target}" ]]; then
    source="${resolved}"
    return
  fi

  read_worktrees
  for path in "${worktree_paths[@]}"; do
    if [[ "$(realpath -e -- "${path}")" == "${resolved}" ]]; then
      source="${resolved}"
      return
    fi
  done
}

is_inside_target() {
  local path="$1" resolved

  resolved="$(realpath -m -- "${path}")"
  [[ "${resolved}" == "${target}" || "${resolved}" == "${target}/"* ]]
}

# The nearest existing path decides: when it is a folder, so are all above it.
folder_path_holds_file() {
  local path="$1"

  while [[ "${path}" != "${target}" ]]; do
    if [[ -e "${path}" || -L "${path}" ]]; then
      [[ ! -d "${path}" ]]
      return
    fi
    path="${path%/*}"
  done

  return 1
}

# Copies through a staging folder and an atomic no-clobber rename, so an
# interrupted copy leaves no partial file and an existing file is never
# replaced, even one created while this script runs. Symlinks are copied as
# symlinks. New folders are private, because they hold secrets.
copy_file() {
  local relative_path="$1"
  local name="${relative_path##*/}"
  local directory="${target}"
  local resolved_directory staged tracked

  if [[ -e "${target}/${relative_path}" || -L "${target}/${relative_path}" ]]; then
    return
  fi

  # Not in a condition, so a failed index read stops the script.
  tracked="$(git -C "${target}" ls-files --cached -- ":(literal)${relative_path}")"
  if [[ -n "${tracked}" ]]; then
    log "skipped ${relative_path}: the target branch tracks this path"
    return
  fi

  if [[ "${relative_path}" == */* ]]; then
    directory="${target}/${relative_path%/*}"
  fi

  if ! is_inside_target "${directory}"; then
    log "skipped ${relative_path}: its folder resolves outside ${target}"
    return
  fi

  if folder_path_holds_file "${directory}"; then
    log "skipped ${relative_path}: a file in the target blocks its folder"
    return
  fi

  if ! (umask 077 && mkdir -p -- "${directory}"); then
    fail "cannot create the folder for ${relative_path} in ${target}"
  fi

  # The x keeps a trailing newline in the folder name, which command
  # substitution would drop.
  resolved_directory="$(realpath -e -- "${directory}" && printf x)"
  resolved_directory="${resolved_directory%$'\n'x}"
  if ! is_inside_target "${resolved_directory}"; then
    log "skipped ${relative_path}: its folder resolves outside ${target}"
    return
  fi

  staging_directory="$(mktemp -d --tmpdir="${resolved_directory}" .worktree-setup.XXXXXX)"
  staged="${staging_directory}/${name}"
  cp --no-dereference --preserve=mode,timestamps -- "${source}/${relative_path}" "${staged}"
  mv --no-target-directory --update=none -- "${staged}" "${resolved_directory}/${name}"

  if [[ -e "${staged}" || -L "${staged}" ]]; then
    log "skipped ${relative_path}: it appeared during the copy"
  else
    log "copied ${relative_path}"
  fi

  rm -rf -- "${staging_directory}"
  staging_directory=""
}

copy_local_config() {
  local listing="${temporary_directory}/local-config"
  local warnings="${temporary_directory}/local-config-warnings"
  local relative_path

  git -C "${source}" ls-files -z --others -- "${local_config_pathspecs[@]}" > "${listing}" 2> "${warnings}"

  # Git only warns about a folder it cannot read and still exits 0.
  if [[ -s "${warnings}" ]]; then
    cat -- "${warnings}" >&2
    fail "could not list every file in ${source}"
  fi

  while IFS= read -r -d '' relative_path; do
    copy_file "${relative_path}"
  done < "${listing}"
}

has_file() {
  local name

  for name in "$@"; do
    if [[ -f "${target}/${name}" ]]; then
      return 0
    fi
  done

  return 1
}

is_installable_node_version() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]
}

# Reads .nvmrc, .node-version, then an exact engines.node in package.json.
pinned_node_version() {
  local name version

  for name in .nvmrc .node-version; do
    if [[ ! -f "${target}/${name}" ]]; then
      continue
    fi

    version="$(head -n 1 -- "${target}/${name}" 2> /dev/null || true)"
    version="${version#v}"
    if is_installable_node_version "${version}"; then
      printf '%s' "${version}"
      return
    fi

    log "ignored ${name}: mise cannot install node version '${version}'"
  done

  if has_file package.json && command -v jq > /dev/null; then
    version="$(jq -r '.engines.node // empty' "${target}/package.json" 2> /dev/null || true)"
    if [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "${version}"
    fi
  fi
}

# A project without a lockfile still names pnpm in its workspace file or in
# package.json.
declares_pnpm() {
  local package_manager

  if has_file pnpm-workspace.yaml; then
    return 0
  fi

  if ! has_file package.json || ! command -v jq > /dev/null; then
    return 1
  fi

  package_manager="$(jq -r '.packageManager // empty' "${target}/package.json" 2> /dev/null || true)"
  [[ "${package_manager}" == pnpm@* ]]
}

run() {
  log "running $*"
  "$@"
}

target="$(realpath -e -- "$(git rev-parse --show-toplevel)")"
common_directory="$(common_directory_of "${target}")"

# Resolved before changing folder, so a relative source keeps its meaning.
source=""
if [[ -n "${1:-}" ]]; then
  resolve_requested_source "$1"
  if [[ -z "${source}" ]]; then
    fail "source is not a worktree of this repository: $1"
  fi
else
  requested="${GROVE_SOURCE_WORKTREE:-${T3CODE_PROJECT_ROOT:-}}"
  if [[ -n "${requested}" ]]; then
    resolve_requested_source "${requested}"
  fi

  # A caller may pass the repository folder of a bare layout, so a folder that
  # is not a worktree means: choose the source as if none was passed.
  if [[ -z "${source}" ]]; then
    find_default_source
  fi
fi

cd "${target}"

install_commands=()
pnpm_install=""
if has_file pnpm-lock.yaml; then
  pnpm_install="pnpm install --frozen-lockfile --prefer-offline"
elif has_file bun.lock bun.lockb; then
  install_commands+=("bun install --frozen-lockfile")
elif has_file package-lock.json; then
  install_commands+=("npm ci --prefer-offline")
elif declares_pnpm; then
  pnpm_install="pnpm install --prefer-offline"
fi

if [[ -n "${pnpm_install}" ]]; then
  install_commands+=("${pnpm_install}")

  # SST generates .sst/platform, which the project's config imports. The sst
  # binary exists only after the install, so the check runs with it.
  if has_file sst.config.ts; then
    install_commands+=("if [[ -e node_modules/.bin/sst ]]; then pnpm exec sst install; fi")
  fi
fi

if has_file go.mod; then
  install_commands+=("go mod download")
fi

if has_file Cargo.lock; then
  install_commands+=("cargo fetch --locked")
fi

toolchain=()
if has_file mise.toml .mise.toml .tool-versions; then
  if has_file mise.toml .mise.toml; then
    run mise trust
  fi

  run mise install
  toolchain=(mise exec --)
elif has_file flake.nix; then
  toolchain=(nix develop --command)
else
  node_version="$(pinned_node_version)"
  if [[ -n "${node_version}" ]]; then
    run mise install "node@${node_version}"
    toolchain=(mise exec "node@${node_version}" --)
  fi
fi

# One shell runs every install command, so a nix dev shell starts once. An
# empty list still enters the toolchain to build the nix dev shell.
if [[ ${#install_commands[@]} -eq 0 ]]; then
  install_commands=(true)
fi

if [[ ${#toolchain[@]} -gt 0 || "${install_commands[0]}" != true ]]; then
  install_script="$(printf '%s\n' "${install_commands[@]}")"
  run "${toolchain[@]}" bash -euxc "${install_script}"
fi

if [[ -z "${source}" ]]; then
  log "found no source worktree, skipping the config copy; pass one as an argument to copy config"
elif [[ "${source}" == "${target}" ]]; then
  log "source and target are the same worktree, skipping the config copy"
else
  log "copying local config from ${source}"
  copy_local_config
fi

log "ready: ${target}"
