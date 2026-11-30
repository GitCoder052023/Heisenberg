# hb init: writes the config and the secrets file, safely.

test_init_writes_config_and_secrets() {
  run "${HB}" init --name shop --domain api.shop.test.io --git https://github.com/acme/shop.git --yes
  assert_rc 0
  assert_file "${WORK}/heisenberg.env"
  assert_contains "$(cat "${WORK}/heisenberg.env")" "HB_APP_NAME=shop"
  assert_contains "$(cat "${WORK}/heisenberg.env")" "HB_SERVER_NAME=api.shop.test.io"
  local env="${HOME}/.heisenberg/shop/app.env"
  assert_file "${env}"
  assert_eq "600" "$(stat -f %Lp "${env}")"
  assert_eq "700" "$(stat -f %Lp "${HOME}/.heisenberg/shop")"
  assert_match "$(grep '^REDIS_PASSWORD=' "${env}")" '^REDIS_PASSWORD=[0-9a-f]{64}$'
}

test_init_result_is_a_valid_config() {
  run "${HB}" init --name shop --domain api.shop.test.io --git https://github.com/acme/shop.git --yes
  run "${HB}" config --check
  assert_rc 0
}

test_init_defaults_from_folder_and_remote() {
  mkdir -p "${WORK}/My_Cool App" && cd "${WORK}/My_Cool App"
  git init -q && git remote add origin https://github.com/acme/cool.git
  run "${HB}" init --domain api.cool.test.io --yes
  assert_rc 0
  assert_contains "$(cat heisenberg.env)" "HB_APP_NAME=my-cool-app"
  assert_contains "$(cat heisenberg.env)" "HB_GIT_URL='https://github.com/acme/cool.git'"
}

test_init_refuses_to_overwrite() {
  echo "HB_APP_NAME=keep" >"${WORK}/heisenberg.env"
  run "${HB}" init --name shop --domain api.shop.test.io --yes
  assert_rc 1
  assert_eq "HB_APP_NAME=keep" "$(cat "${WORK}/heisenberg.env")"
}

test_init_force_overwrites_config_but_never_secrets() {
  run "${HB}" init --name shop --domain api.shop.test.io --yes
  echo "MY_SECRET=1" >>"${HOME}/.heisenberg/shop/app.env"
  run "${HB}" init --name shop --domain api.shop.test.io --port 8000 --yes --force
  assert_rc 0
  assert_contains "$(cat "${WORK}/heisenberg.env")" "HB_APP_PORT=8000"
  assert_contains "$(cat "${HOME}/.heisenberg/shop/app.env")" "MY_SECRET=1"
}

test_init_validates_before_writing() {
  run "${HB}" init --name "Bad Name!" --domain api.shop.test.io --yes
  assert_rc 1
  assert_no_file "${WORK}/heisenberg.env"
}

test_init_rejects_bad_hostname() {
  run "${HB}" init --name shop --domain "not a host" --yes
  assert_rc 1
  assert_contains "${OUT}" "HB_SERVER_NAME"
  assert_no_file "${WORK}/heisenberg.env"
}

test_init_redis_flag() {
  run "${HB}" init --name shop --domain api.shop.test.io --redis --yes
  assert_contains "$(cat "${WORK}/heisenberg.env")" "HB_REDIS=on"
}

test_values_with_sed_metacharacters_survive() {
  run "${HB}" init --name shop --domain api.shop.test.io --git 'https://github.com/a&b/c|d.git' --yes
  assert_rc 0
  run "${HB}" config --get HB_GIT_URL
  assert_eq 'https://github.com/a&b/c|d.git' "${OUT}"
}

test_single_quotes_in_values_survive() {
  run "${HB}" init --name shop --domain api.shop.test.io --git "https://example.com/it's.git" --yes
  assert_rc 0
  run "${HB}" config --get HB_GIT_URL
  assert_eq "https://example.com/it's.git" "${OUT}"
}
