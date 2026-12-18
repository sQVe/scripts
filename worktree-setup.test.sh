#!/usr/bin/env bash

# Tests for worktree-setup.sh. Each case builds throwaway repositories in a
# temporary folder. The cases use .dev.vars and .claude/settings.local.json as
# the local config files.
#
# usage: worktree-setup.test.sh

set -uo pipefail

script="$(realpath -e -- "$(dirname -- "$0")/worktree-setup.sh")"
root="$(mktemp -d)"
passed=0
failed=0

cleanup() {
  chmod -R u+rwx -- "${root}" 2> /dev/null
  rm -rf -- "${root}"
}

trap cleanup EXIT

check() {
  local description="$1"
  shift

  if "$@"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: ${description}"
  fi
}

file_has() {
  [[ -f "$1" && "$(< "$1")" == "$2" ]]
}

output_has() {
  grep -qF -- "$1" <<< "${output}"
}

output_lacks() {
  ! output_has "$1"
}

git_quiet() {
  git -c user.name=test -c user.email=test@example.com "$@"
}

# Runs the script in a folder without the caller variables from T3 Code and
# grove, and stores its output and status.
setup_in() {
  local folder="$1"
  shift

  output="$(cd "${folder}" && env -u GROVE_SOURCE_WORKTREE -u T3CODE_PROJECT_ROOT "$@" 2>&1)"
  status=$?
}

# Builds <repository>/.bare with core.bare=false, like a repository that a tool
# flipped, and a main worktree with tracked and untracked config.
make_repository() {
  local repository="$1"

  mkdir -p "${repository}"
  git init -q --bare "${repository}/.bare" -b main
  echo "gitdir: .bare" > "${repository}/.git"
  git -C "${repository}/.bare" config core.bare false
  git -C "${repository}" worktree add -q -f --orphan main

  local main="${repository}/main"
  printf 'node_modules\nbuild\n' > "${main}/.gitignore"
  mkdir -p "${main}/tracked"
  echo tracked > "${main}/tracked/.dev.vars"
  git_quiet -C "${main}" add -A
  git_quiet -C "${main}" commit -qm init

  mkdir -p "${main}/apps/web" "${main}/.claude" "${main}/node_modules/package" "${main}/sub/build"
  echo root > "${main}/.dev.vars"
  echo nested > "${main}/apps/web/.dev.vars"
  echo claude > "${main}/.claude/settings.local.json"
  echo linear > "${main}/.linear.toml"
  echo package > "${main}/node_modules/package/.dev.vars"
  echo build > "${main}/sub/build/.dev.vars"
}

test_default_source_and_copy_rules() {
  local repository="${root}/default"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b feature feature

  setup_in "${repository}/feature" "${script}"

  check "default source: exits 0" test "${status}" -eq 0
  check "default source: uses main" output_has "from ${repository}/main"
  check "default source: copies a root file" file_has "${repository}/feature/.dev.vars" root
  check "default source: copies a nested file" file_has "${repository}/feature/apps/web/.dev.vars" nested
  check "default source: copies a file under build" file_has "${repository}/feature/sub/build/.dev.vars" build
  check "default source: copies claude settings" test -f "${repository}/feature/.claude/settings.local.json"
  check "default source: copies linear config" file_has "${repository}/feature/.linear.toml" linear
  check "default source: skips node_modules" test ! -e "${repository}/feature/node_modules"
  check "default source: leaves no staging folders" test -z "$(find "${repository}/feature" -name '.worktree-setup.*')"
  check "default source: new folders are private" test "$(stat -c %a "${repository}/feature/apps")" = 700
}

test_existing_files_are_kept() {
  local repository="${root}/existing"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b keep keep
  echo mine > "${repository}/keep/.dev.vars"
  mkdir -p "${repository}/keep/.claude"
  ln -s nowhere "${repository}/keep/.claude/settings.local.json"

  setup_in "${repository}/keep" "${script}" "${repository}/main"

  check "existing files: exits 0" test "${status}" -eq 0
  check "existing files: keeps a file" file_has "${repository}/keep/.dev.vars" mine
  check "existing files: keeps a dangling symlink" test -L "${repository}/keep/.claude/settings.local.json"
}

test_folder_outside_target_is_skipped() {
  local repository="${root}/escape"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b escape escape
  mkdir -p "${root}/outside"
  ln -s "${root}/outside" "${repository}/escape/apps"

  setup_in "${repository}/escape" "${script}" "${repository}/main"

  check "outside folder: exits 0" test "${status}" -eq 0
  check "outside folder: writes nothing outside" test ! -e "${root}/outside/web"
}

test_tracked_paths_are_not_written() {
  local repository="${root}/tracked"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b dropped dropped
  git_quiet -C "${repository}/dropped" rm -q tracked/.dev.vars
  git_quiet -C "${repository}/dropped" commit -qm drop

  setup_in "${repository}/dropped" "${script}" "${repository}/main"
  check "tracked: a file the source tracks is not copied" test ! -e "${repository}/dropped/tracked/.dev.vars"

  git -C "${repository}" worktree add -q -b deleted deleted
  git -C "${repository}/main" rm -q --cached tracked/.dev.vars
  rm "${repository}/deleted/tracked/.dev.vars"

  setup_in "${repository}/deleted" "${script}" "${repository}/main"
  check "tracked: a path the target tracks is not written" test ! -e "${repository}/deleted/tracked/.dev.vars"
  check "tracked: logs the skip" output_has "the target branch tracks this path"
}

test_caller_variables_choose_the_source() {
  local repository="${root}/callers"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b chosen chosen
  echo chosen > "${repository}/chosen/.dev.vars"
  git -C "${repository}" worktree add -q -b grove grove
  git -C "${repository}" worktree add -q -b t3 t3

  output="$(cd "${repository}/grove" && GROVE_SOURCE_WORKTREE="${repository}/chosen" "${script}" 2>&1)"
  check "callers: grove source" file_has "${repository}/grove/.dev.vars" chosen

  output="$(cd "${repository}/t3" && T3CODE_PROJECT_ROOT="${repository}/chosen" "${script}" 2>&1)"
  check "callers: T3 Code source" file_has "${repository}/t3/.dev.vars" chosen
}

test_invalid_sources_are_refused() {
  local repository="${root}/invalid"
  make_repository "${repository}"
  make_repository "${root}/other"
  git -C "${repository}" worktree add -q -b target target

  setup_in "${repository}/target" "${script}" "${root}/other/main"
  check "invalid: another repository fails" test "${status}" -ne 0
  check "invalid: another repository is named" output_has "another repository"
  check "invalid: copies nothing" test ! -e "${repository}/target/.dev.vars"

  setup_in "${repository}/target" "${script}" "${root}/missing"
  check "invalid: a missing folder fails" test "${status}" -ne 0

  setup_in "${repository}/target" "${script}" "${repository}/.bare"
  check "invalid: the bare folder fails" test "${status}" -ne 0
  check "invalid: the bare folder is named" output_has "not a git worktree"
}

test_relative_sources() {
  local repository="${root}/relative"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b target target
  mkdir -p "${repository}/target/deep/folder"

  setup_in "${repository}/target/deep/folder" "${script}" ../../../main
  check "relative: resolves from the caller's folder" file_has "${repository}/target/.dev.vars" root

  git -C "${repository}" worktree add -q -b cdpath cdpath
  setup_in "${repository}/cdpath" env CDPATH=. "${script}" ../main
  check "relative: works with CDPATH set" file_has "${repository}/cdpath/.dev.vars" root
}

test_no_source_still_succeeds() {
  local repository="${root}/no-source"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b side side
  git -C "${repository}/main" switch -q -c moved
  mv "${repository}/main" "${repository}/renamed"
  git -C "${repository}" worktree repair "${repository}/renamed" > /dev/null 2>&1

  setup_in "${repository}/side" "${script}"

  check "no source: exits 0" test "${status}" -eq 0
  check "no source: warns" output_has "found no source worktree"
}

test_stale_record_falls_back_to_named_folder() {
  local repository="${root}/stale"
  make_repository "${repository}"
  git -C "${repository}/main" switch -q -c other
  git -C "${repository}" worktree add -q -f stale-main main
  rm -rf "${repository}/stale-main"
  git -C "${repository}" worktree add -q -b next next

  setup_in "${repository}/next" "${script}"

  check "stale record: exits 0" test "${status}" -eq 0
  check "stale record: uses the folder named main" output_has "from ${repository}/main"
}

test_target_is_not_its_own_source() {
  local repository="${root}/self"
  make_repository "${repository}"
  git -C "${repository}/main" switch -q -c feature
  git -C "${repository}" worktree add -q -f new-main main

  setup_in "${repository}/new-main" "${script}"

  check "self: uses the folder named main" output_has "from ${repository}/main"
  check "self: copies config" file_has "${repository}/new-main/.dev.vars" root
}

test_unreadable_source_folder_fails() {
  local repository="${root}/unreadable"
  make_repository "${repository}"
  mkdir -p "${repository}/main/locked"
  echo locked > "${repository}/main/locked/.dev.vars"
  chmod 000 "${repository}/main/locked"
  git -C "${repository}" worktree add -q -b target target

  setup_in "${repository}/target" "${script}" "${repository}/main"
  chmod 755 "${repository}/main/locked"

  check "unreadable: fails" test "${status}" -ne 0
  check "unreadable: does not report ready" output_lacks "ready:"
}

test_failed_worktree_listing_fails() {
  local repository="${root}/listing"
  local fake_bin="${root}/fake-bin"
  local real_git
  real_git="$(command -v git)"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b target target
  mkdir -p "${fake_bin}"
  printf '#!/usr/bin/env bash\nif [[ "$*" == *"worktree list"* ]]; then exit 3; fi\nexec %q "$@"\n' "${real_git}" > "${fake_bin}/git"
  chmod +x "${fake_bin}/git"

  setup_in "${repository}/target" env PATH="${fake_bin}:${PATH}" "${script}"

  check "listing: fails" test "${status}" -ne 0
  check "listing: does not report ready" output_lacks "ready:"
}

test_file_in_folder_path_is_skipped() {
  local repository="${root}/file-in-path"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b blocked blocked
  echo mine > "${repository}/blocked/apps"

  setup_in "${repository}/blocked" "${script}" "${repository}/main"

  check "file in folder path: exits 0" test "${status}" -eq 0
  check "file in folder path: keeps the file" file_has "${repository}/blocked/apps" mine
  check "file in folder path: reports the skip" output_has "skipped apps/web/.dev.vars"
  check "file in folder path: copies the other files" file_has "${repository}/blocked/sub/build/.dev.vars" build
}

test_folder_that_cannot_be_created_fails() {
  local repository="${root}/readonly"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b target target
  mkdir -p "${repository}/target/apps"
  chmod 555 "${repository}/target/apps"

  setup_in "${repository}/target" "${script}" "${repository}/main"
  chmod 755 "${repository}/target/apps"

  check "readonly folder: fails" test "${status}" -ne 0
  check "readonly folder: does not report ready" output_lacks "ready:"
}

test_source_symlinks_are_copied_as_symlinks() {
  local repository="${root}/symlinks"
  make_repository "${repository}"
  echo secret > "${root}/shared-config"
  rm "${repository}/main/.dev.vars" "${repository}/main/apps/web/.dev.vars"
  ln -s "${root}/shared-config" "${repository}/main/.dev.vars"
  ln -s missing "${repository}/main/apps/web/.dev.vars"
  git -C "${repository}" worktree add -q -b target target

  setup_in "${repository}/target" "${script}" "${repository}/main"

  check "symlinks: exits 0" test "${status}" -eq 0
  check "symlinks: copies a link as a link" test "$(readlink "${repository}/target/.dev.vars")" = "${root}/shared-config"
  check "symlinks: copies a dangling link" test -L "${repository}/target/apps/web/.dev.vars"
}

test_names_with_newlines() {
  local repository="${root}/newlines"
  make_repository "${repository}"
  mkdir -p "${repository}/main/odd"$'\n'
  echo newline > "${repository}/main/odd"$'\n'"/.dev.vars"
  git -C "${repository}" worktree add -q -b target target

  setup_in "${repository}/target" "${script}" "${repository}/main"
  check "newlines: copies from a folder name ending in a newline" file_has "${repository}/target/odd"$'\n'"/.dev.vars" newline

  git -C "${repository}/main" switch -q -c away
  git -C "${repository}" worktree add -q -f "line"$'\n'"main" main
  echo from-newline-path > "${repository}/line"$'\n'"main/.dev.vars"
  git -C "${repository}" worktree add -q -b second second

  setup_in "${repository}/second" "${script}"
  check "newlines: uses a worktree path with a newline" file_has "${repository}/second/.dev.vars" from-newline-path
}

test_many_worktrees_and_shadowing_branch() {
  local repository="${root}/many"
  local index
  make_repository "${repository}"
  git -C "${repository}" branch origin/main main
  git -C "${repository}" update-ref refs/remotes/origin/main refs/heads/main
  git -C "${repository}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  for index in $(seq 1 300); do
    git -C "${repository}" worktree add -q --detach "w${index}" main 2> /dev/null
  done

  git -C "${repository}" worktree add -q -b last last
  setup_in "${repository}/last" "${script}"

  check "many worktrees: exits 0" test "${status}" -eq 0
  check "many worktrees: uses main" output_has "from ${repository}/main"
}

test_bare_clone_with_custom_default_branch() {
  local upstream="${root}/upstream"
  local repository="${root}/trunk"
  mkdir -p "${upstream}"
  git init -q -b trunk "${upstream}"
  git_quiet -C "${upstream}" commit -q --allow-empty -m init
  mkdir -p "${repository}"
  git clone -q --bare "${upstream}" "${repository}/.bare"
  echo "gitdir: .bare" > "${repository}/.git"
  git -C "${repository}" worktree add -q trunk trunk
  echo trunk > "${repository}/trunk/.dev.vars"
  git -C "${repository}" worktree add -q -b feature feature

  setup_in "${repository}/feature" "${script}"

  check "custom default branch: uses trunk" file_has "${repository}/feature/.dev.vars" trunk
}

test_unreadable_nvmrc_with_mise() {
  local repository="${root}/nvmrc"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b target target
  printf '[tools]\n' > "${repository}/target/mise.toml"
  echo 20 > "${repository}/target/.nvmrc"
  chmod 000 "${repository}/target/.nvmrc"

  setup_in "${repository}/target" "${script}" "${repository}/main"
  chmod 644 "${repository}/target/.nvmrc"

  check "unreadable nvmrc with mise: exits 0" test "${status}" -eq 0
}

# The fake pnpm logs its arguments, and its install creates the sst binary
# when the project has a has-sst marker, as a real install of the package does.
test_sst_providers_are_installed() {
  local repository="${root}/sst"
  local fake_bin="${root}/sst-bin"
  local calls="${root}/pnpm-calls"
  local frozen='install --frozen-lockfile --prefer-offline'
  local unlocked='install --prefer-offline'
  local name
  make_repository "${repository}"
  mkdir -p "${fake_bin}"
  cat > "${fake_bin}/pnpm" << EOF_PNPM
#!/usr/bin/env bash
echo "\$*" >> $(printf %q "${calls}")
if [[ "\$1" == install && -e has-sst ]]; then
  mkdir -p node_modules/.bin
  touch node_modules/.bin/sst
fi
EOF_PNPM
  printf '#!/usr/bin/env bash\n' > "${fake_bin}/bun"
  chmod +x "${fake_bin}/pnpm" "${fake_bin}/bun"

  for name in sst nested no-package bun workspace package-manager; do
    git -C "${repository}" worktree add -q -b "${name}" "${name}"
    mkdir -p "${repository}/${name}/apps/web"
    touch "${repository}/${name}/has-sst" "${repository}/${name}/pnpm-lock.yaml" "${repository}/${name}/sst.config.ts"
  done
  mv "${repository}/nested/sst.config.ts" "${repository}/nested/apps/web/sst.config.ts"
  rm "${repository}/no-package/has-sst"
  mv "${repository}/bun/pnpm-lock.yaml" "${repository}/bun/bun.lock"
  mv "${repository}/workspace/pnpm-lock.yaml" "${repository}/workspace/pnpm-workspace.yaml"
  rm "${repository}/package-manager/pnpm-lock.yaml" "${repository}/package-manager/sst.config.ts"
  echo '{"packageManager": "pnpm@9.0.0"}' > "${repository}/package-manager/package.json"

  setup_in "${repository}/sst" env PATH="${fake_bin}:${PATH}" "${script}" "${repository}/main"
  check "sst: exits 0" test "${status}" -eq 0
  check "sst: installs providers after dependencies" file_has "${calls}" "${frozen}"$'\nexec sst install'

  for name in nested no-package; do
    rm -f "${calls}"
    setup_in "${repository}/${name}" env PATH="${fake_bin}:${PATH}" "${script}" "${repository}/main"
    check "sst ${name}: exits 0" test "${status}" -eq 0
    check "sst ${name}: installs only dependencies" file_has "${calls}" "${frozen}"
  done

  rm -f "${calls}"
  setup_in "${repository}/bun" env PATH="${fake_bin}:${PATH}" "${script}" "${repository}/main"
  check "sst bun: exits 0" test "${status}" -eq 0
  check "sst bun: runs no pnpm command" test ! -e "${calls}"

  rm -f "${calls}"
  setup_in "${repository}/workspace" env PATH="${fake_bin}:${PATH}" "${script}" "${repository}/main"
  check "sst workspace: exits 0" test "${status}" -eq 0
  check "sst workspace: installs without a lockfile, then providers" file_has "${calls}" "${unlocked}"$'\nexec sst install'

  rm -f "${calls}"
  setup_in "${repository}/package-manager" env PATH="${fake_bin}:${PATH}" "${script}" "${repository}/main"
  check "pnpm package manager: exits 0" test "${status}" -eq 0
  check "pnpm package manager: installs without a lockfile" file_has "${calls}" "${unlocked}"
}

test_repository_folder_as_source() {
  local repository="${root}/wrapper"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b target target

  output="$(cd "${repository}/target" && env -u GROVE_SOURCE_WORKTREE T3CODE_PROJECT_ROOT="${repository}" "${script}" 2>&1)"
  check "repository folder: a caller variable falls back to main" file_has "${repository}/target/.dev.vars" root

  rm "${repository}/target/.dev.vars"
  setup_in "${repository}/target" "${script}" "${repository}"
  check "repository folder: an argument fails" test "${status}" -ne 0
  check "repository folder: the argument is named" output_has "not a worktree of this repository"
  check "repository folder: an argument copies nothing" test ! -e "${repository}/target/.dev.vars"
}

test_failed_index_read_fails() {
  local repository="${root}/index"
  make_repository "${repository}"
  git -C "${repository}" worktree add -q -b target target
  echo corrupt > "$(git -C "${repository}/target" rev-parse --git-path index)"

  setup_in "${repository}/target" "${script}" "${repository}/main"

  check "failed index read: fails" test "${status}" -ne 0
  check "failed index read: copies nothing" test ! -e "${repository}/target/.dev.vars"
  check "failed index read: does not report ready" output_lacks "ready:"
}

test_default_source_and_copy_rules
test_existing_files_are_kept
test_folder_outside_target_is_skipped
test_tracked_paths_are_not_written
test_caller_variables_choose_the_source
test_invalid_sources_are_refused
test_relative_sources
test_no_source_still_succeeds
test_stale_record_falls_back_to_named_folder
test_target_is_not_its_own_source
test_unreadable_source_folder_fails
test_failed_worktree_listing_fails
test_file_in_folder_path_is_skipped
test_folder_that_cannot_be_created_fails
test_source_symlinks_are_copied_as_symlinks
test_names_with_newlines
test_many_worktrees_and_shadowing_branch
test_bare_clone_with_custom_default_branch
test_unreadable_nvmrc_with_mise
test_sst_providers_are_installed
test_repository_folder_as_source
test_failed_index_read_fails

echo "passed ${passed}, failed ${failed}"
[[ ${failed} -eq 0 ]]
