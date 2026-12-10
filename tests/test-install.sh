#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
tests_run=0

# shellcheck source=scripts/lib-managed-block.sh
source "${REPO_DIR}/scripts/lib-managed-block.sh"

cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

fail_test() {
  printf '[test] FAIL: %s\n' "$*" >&2
  exit 1
}

pass_test() {
  tests_run=$((tests_run + 1))
  printf '[test] PASS: %s\n' "$1"
}

assert_contains() {
  local output="$1"
  local expected="$2"

  case "$output" in
    *"$expected"*) ;;
    *) fail_test "Expected output to contain: ${expected}" ;;
  esac
}

assert_not_contains() {
  local output="$1"
  local unexpected="$2"

  case "$output" in
    *"$unexpected"*) fail_test "Output exposed or unexpectedly contained: ${unexpected}" ;;
    *) ;;
  esac
}

make_mock_command() {
  local directory="$1"
  local command_name="$2"
  local output="$3"
  local exit_code="${4:-0}"

  mkdir -p -- "$directory"
  printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' '\''%s'\''\nexit %s\n' "$output" "$exit_code" >"${directory}/${command_name}"
  chmod +x -- "${directory}/${command_name}"
}

make_mock_failure() {
  local directory="$1"
  local command_name="$2"
  local output="$3"
  local exit_code="$4"

  mkdir -p -- "$directory"
  printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' '\''%s'\'' >&2\nexit %s\n' "$output" "$exit_code" >"${directory}/${command_name}"
  chmod +x -- "${directory}/${command_name}"
}

make_healthy_environment() {
  local mock_bin="$1"

  make_mock_command "$mock_bin" codex 'codex-cli 1.0.0'
  make_mock_command "$mock_bin" agy 'agy 1.0.0'
  make_mock_command "$mock_bin" opencode '1.0.0'
  make_mock_command "$mock_bin" agent 'agent 1.0.0'
  make_mock_command "$mock_bin" junie 'junie 1.0.0'
  make_mock_command "$mock_bin" npm '10.0.0'
  make_mock_command "$mock_bin" gh 'gh 2.0.0'
  make_mock_command "$mock_bin" curl 'curl must not be invoked' 97
}

count_markers() {
  local target="$1"
  grep -cxF -- "$MANAGED_BLOCK_BEGIN" "$target" || true
}

# write_managed_file <file> <body>
#
# Builds a file that the doctor should accept as correctly provisioned.
write_managed_file() {
  local target="$1"
  local body="$2"

  mkdir -p -- "$(dirname -- "$target")"
  {
    printf '%s\n' "$MANAGED_BLOCK_BEGIN"
    printf '%s\n' "$body"
    printf '%s\n' "$MANAGED_BLOCK_END"
  } >"$target"
}

make_provisioned_home() {
  local home="$1"

  mkdir -p -- "$home"
  # shellcheck disable=SC2016 # literal ${HOME} matches the managed bashrc snippet
  write_managed_file "${home}/.bashrc" 'export PATH="${HOME}/.opencode/bin:${PATH}"'
  write_managed_file "${home}/.gitconfig" "[include]
	path = \"${REPO_DIR}/config/git/gitconfig\""
}

test_installer_is_idempotent_and_secret_safe() {
  local case_root="${TEST_ROOT}/idempotent"
  local mock_bin="${case_root}/bin"
  local home="${case_root}/home"
  local config_home="${case_root}/config"
  local secret='test-openrouter-secret-value'
  local output
  local destination="${config_home}/opencode/opencode.json"
  local rerun_message

  make_healthy_environment "$mock_bin"
  mkdir -p -- "$home"

  if ! output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" OPENROUTER_API_KEY="$secret" bash "${REPO_DIR}/install.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'First mocked installation failed.'
  fi

  assert_contains "$output" '[antigravity] Already installed: agy 1.0.0'
  assert_contains "$output" 'Antigravity: installed'
  assert_contains "$output" '[cursor] Already installed: agent 1.0.0'
  assert_contains "$output" 'Cursor:      installed'
  assert_contains "$output" '[junie] Already installed: junie 1.0.0'
  assert_contains "$output" 'Junie:       installed'
  assert_contains "$output" 'OpenRouter:  secret available'
  assert_not_contains "$output" "$secret"
  if [[ -L "$destination" ]]; then
    [[ "$(readlink -f -- "$destination")" == "$(readlink -f -- "${REPO_DIR}/config/opencode/opencode.json")" ]] || fail_test 'OpenCode config points to the wrong source.'
    rerun_message='OpenCode configuration is already linked.'
  elif cmp -s -- "$destination" "${REPO_DIR}/config/opencode/opencode.json"; then
    # Git Bash can emulate `ln -s` by copying when Windows symlinks are unavailable.
    rerun_message='OpenCode configuration already exists at'
  else
    fail_test 'OpenCode config was not installed correctly.'
  fi

  if ! output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" OPENROUTER_API_KEY="$secret" bash "${REPO_DIR}/install.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Second mocked installation failed.'
  fi

  assert_contains "$output" "$rerun_message"
  assert_not_contains "$output" "$secret"
  pass_test 'installer reruns safely and does not disclose the secret'
}

test_existing_config_is_preserved() {
  local case_root="${TEST_ROOT}/existing-config"
  local mock_bin="${case_root}/bin"
  local home="${case_root}/home"
  local config_home="${case_root}/config"
  local destination="${config_home}/opencode/opencode.json"
  local output

  make_healthy_environment "$mock_bin"
  mkdir -p -- "$home" "$(dirname -- "$destination")"
  printf 'keep-me\n' >"$destination"

  if ! output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" bash "${REPO_DIR}/install.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Installation with an existing config failed.'
  fi

  [[ "$(<"$destination")" == 'keep-me' ]] || fail_test 'Existing OpenCode config was modified.'
  assert_contains "$output" 'leaving it unchanged'
  pass_test 'existing OpenCode config is preserved'
}

test_antigravity_installer_uses_agy() {
  local case_root="${TEST_ROOT}/agy-detection"
  local mock_bin="${case_root}/bin"
  local output

  make_mock_command "$mock_bin" agy 'agy 1.0.0'
  make_mock_command "$mock_bin" curl 'curl must not be invoked' 97

  if ! output="$(PATH="${mock_bin}:/usr/bin:/bin" bash "${REPO_DIR}/scripts/install-antigravity.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Antigravity installer did not recognize agy.'
  fi

  assert_contains "$output" '[antigravity] Already installed: agy 1.0.0'
  assert_not_contains "$output" 'curl must not be invoked'
  pass_test 'Antigravity installation is detected through agy'
}

test_cursor_installer_uses_agent() {
  local case_root="${TEST_ROOT}/agent-detection"
  local mock_bin="${case_root}/bin"
  local output

  make_mock_command "$mock_bin" agent 'agent 1.0.0'
  make_mock_command "$mock_bin" curl 'curl must not be invoked' 97

  if ! output="$(PATH="${mock_bin}:/usr/bin:/bin" bash "${REPO_DIR}/scripts/install-cursor.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Cursor installer did not recognize agent.'
  fi

  assert_contains "$output" '[cursor] Already installed: agent 1.0.0'
  assert_not_contains "$output" 'curl must not be invoked'
  pass_test 'Cursor installation is detected through agent'
}

test_cursor_missing_curl_is_reported() {
  local empty_bin="${TEST_ROOT}/missing-curl-cursor/bin"
  local output

  mkdir -p -- "$empty_bin"
  if output="$(PATH="$empty_bin" "$BASH" "${REPO_DIR}/scripts/install-cursor.sh" 2>&1)"; then
    fail_test 'Cursor installer succeeded without curl.'
  fi

  assert_contains "$output" 'curl is required'
  pass_test 'Cursor installer reports a missing curl dependency'
}

test_download_failure_propagates() {
  local case_root="${TEST_ROOT}/download-failure"
  local mock_bin="${case_root}/bin"
  local output

  make_mock_failure "$mock_bin" curl 'simulated download failure' 42

  if output="$(PATH="${mock_bin}:/usr/bin:/bin" bash "${REPO_DIR}/scripts/install-antigravity.sh" 2>&1)"; then
    fail_test 'Antigravity installer succeeded after a simulated download failure.'
  fi

  assert_contains "$output" 'simulated download failure'
  pass_test 'download failures propagate to the caller'
}

test_missing_npm_is_reported() {
  local empty_bin="${TEST_ROOT}/missing-npm/bin"
  local output

  mkdir -p -- "$empty_bin"
  if output="$(PATH="$empty_bin" "$BASH" "${REPO_DIR}/scripts/install-codex.sh" 2>&1)"; then
    fail_test 'Codex installer succeeded without npm.'
  fi

  assert_contains "$output" 'npm is required'
  pass_test 'missing installer dependencies are reported'
}

test_doctor_detects_healthy_and_broken_commands() {
  local case_root="${TEST_ROOT}/doctor"
  local mock_bin="${case_root}/bin"
  local home="${case_root}/home"
  local config_home="${case_root}/config"
  local secret='doctor-secret-value'
  local output

  make_healthy_environment "$mock_bin"
  make_provisioned_home "$home"
  mkdir -p -- "${config_home}/opencode"
  ln -s -- "${REPO_DIR}/config/opencode/opencode.json" "${config_home}/opencode/opencode.json"

  if ! output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" OPENROUTER_API_KEY="$secret" bash "${REPO_DIR}/scripts/doctor.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Doctor rejected a healthy mocked environment.'
  fi

  assert_contains "$output" 'Finished with 0 error(s)'
  assert_not_contains "$output" "$secret"

  make_mock_command "$mock_bin" agy 'simulated broken agy' 9
  if output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" OPENROUTER_API_KEY="$secret" bash "${REPO_DIR}/scripts/doctor.sh" 2>&1)"; then
    fail_test 'Doctor accepted an agy command with a broken version check.'
  fi

  assert_contains "$output" "'agy --version' failed"
  assert_not_contains "$output" "$secret"
  pass_test 'doctor distinguishes healthy and broken commands without exposing secrets'
}

test_shell_defaults_install_idempotently_and_keep_user_content() {
  local case_root="${TEST_ROOT}/shell-defaults"
  local mock_bin="${case_root}/bin"
  local home="${case_root}/home"
  local config_home="${case_root}/config"
  local bashrc="${home}/.bashrc"
  local gitconfig="${home}/.gitconfig"
  local vscode_settings="${home}/.vscode-server/data/Machine/settings.json"
  local run_environment
  local output

  make_healthy_environment "$mock_bin"
  mkdir -p -- "$home"
  printf 'export CLASS_NOTE=keep-me\n' >"$bashrc"
  printf '[user]\n\tname = Test Student\n\temail = test@example.com\n' >"$gitconfig"

  run_environment=(env "HOME=${home}" "XDG_CONFIG_HOME=${config_home}" "PATH=${mock_bin}:/usr/bin:/bin")
  if ! output="$("${run_environment[@]}" bash "${REPO_DIR}/install.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Installation of the shell defaults failed.'
  fi
  if ! output="$("${run_environment[@]}" bash "${REPO_DIR}/install.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Rerunning the installer over existing shell defaults failed.'
  fi

  grep -qF -- 'CLASS_NOTE=keep-me' "$bashrc" ||
    fail_test 'Existing .bashrc content was discarded.'
  grep -qF -- 'test@example.com' "$gitconfig" ||
    fail_test 'Existing .gitconfig identity was discarded.'
  # shellcheck disable=SC2016 # literal ${HOME} matches the managed bashrc snippet
  grep -qF -- '${HOME}/.opencode/bin' "$bashrc" ||
    fail_test 'The managed block does not export the agent CLI PATH.'

  [[ "$(count_markers "$bashrc")" == '1' ]] ||
    fail_test 'Rerunning duplicated the managed block in .bashrc.'
  [[ "$(count_markers "$gitconfig")" == '1' ]] ||
    fail_test 'Rerunning duplicated the managed block in .gitconfig.'

  grep -qF -- "${REPO_DIR}/config/git/gitconfig" "$gitconfig" ||
    fail_test '.gitconfig does not include the repository git settings.'
  [[ -f "${bashrc}.pre-dotfiles" ]] ||
    fail_test 'The original .bashrc was not backed up.'
  [[ -f "$vscode_settings" ]] ||
    fail_test 'VS Code machine settings were not installed.'

  # Regression guard: a snippet without a trailing newline used to run into the
  # closing marker and produce an unparseable shell file.
  bash -n "$bashrc" ||
    fail_test 'The generated .bashrc is not valid bash syntax.'

  pass_test 'shell defaults install idempotently and preserve user content'
}

test_snippet_without_trailing_newline_is_normalized() {
  local case_root="${TEST_ROOT}/newline"
  local target="${case_root}/target"
  local snippet="${case_root}/snippet"
  mkdir -p -- "$case_root"

  printf 'export PARTIAL=yes' >"$snippet"
  printf 'preexisting\n' >"$target"
  rewrite_managed_block "$target" "$snippet"

  bash -n "$target" ||
    fail_test 'A snippet without a trailing newline produced invalid syntax.'
  grep -qF -- 'preexisting' "$target" ||
    fail_test 'Content before the managed block was lost.'
  grep -qxF -- "$MANAGED_BLOCK_END" "$target" ||
    fail_test 'The closing marker was glued to the snippet body.'

  pass_test 'a snippet without a trailing newline cannot corrupt the block'
}

test_doctor_reports_missing_shell_configuration() {
  local case_root="${TEST_ROOT}/doctor-unprovisioned"
  local mock_bin="${case_root}/bin"
  local home="${case_root}/home"
  local config_home="${case_root}/config"
  local output

  make_healthy_environment "$mock_bin"
  mkdir -p -- "$home" "${config_home}/opencode"
  ln -s -- "${REPO_DIR}/config/opencode/opencode.json" "${config_home}/opencode/opencode.json"

  if output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" bash "${REPO_DIR}/scripts/doctor.sh" 2>&1)"; then
    fail_test 'Doctor accepted a home directory with no managed shell block.'
  fi

  assert_contains "$output" '.bashrc has no managed block'
  assert_contains "$output" '.gitconfig has no managed block'
  pass_test 'doctor reports an unprovisioned shell configuration'
}

test_existing_vscode_settings_are_preserved() {
  local case_root="${TEST_ROOT}/vscode-settings"
  local mock_bin="${case_root}/bin"
  local home="${case_root}/home"
  local config_home="${case_root}/config"
  local settings="${home}/.vscode-server/data/Machine/settings.json"
  local output

  make_healthy_environment "$mock_bin"
  mkdir -p -- "$(dirname -- "$settings")"
  printf '{"keepMe": true}\n' >"$settings"

  if ! output="$(HOME="$home" XDG_CONFIG_HOME="$config_home" PATH="${mock_bin}:/usr/bin:/bin" bash "${REPO_DIR}/install.sh" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail_test 'Installation with existing VS Code settings failed.'
  fi

  [[ "$(<"$settings")" == '{"keepMe": true}' ]] ||
    fail_test 'Existing VS Code settings were modified.'
  assert_contains "$output" 'leaving them unchanged'
  pass_test 'existing VS Code settings are preserved'
}

test_installer_is_idempotent_and_secret_safe
test_existing_config_is_preserved
test_antigravity_installer_uses_agy
test_cursor_installer_uses_agent
test_cursor_missing_curl_is_reported
test_download_failure_propagates
test_missing_npm_is_reported
test_doctor_detects_healthy_and_broken_commands
test_shell_defaults_install_idempotently_and_keep_user_content
test_snippet_without_trailing_newline_is_normalized
test_doctor_reports_missing_shell_configuration
test_existing_vscode_settings_are_preserved

printf '[test] Completed %d test(s).\n' "$tests_run"
