#!/usr/bin/env bash
#
# Fixture tests for the scanner, hooks, installer, doctor and snapshot. Everything runs in a temp
# HOME with package managers and Terminal stubbed, so real files are never touched: make test

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-tests.XXXXXX")" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

export HOME="$WORK/home"
export XDG_CONFIG_HOME="$WORK/xdg"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.test
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.test
export STUB_LOG="$WORK/stub.log"
unset CODESPACES DOTFILES_PRIVATE DOTFILES_FORCE GOPROXY_NETRC_HOST GITHUB_TOKEN SCAN_SECRETS_DENYLIST ZSH STUB_BREW_FAIL STUB_APT_FAIL STUB_HOMEBREW_FAIL XDG_STATE_HOME TERMINAL_IMPORT_TIMEOUT STUB_TERMINAL_IMPORT_DELAY STUB_DEFAULTS_FAIL
export STUB_TERMINAL_DIR="$WORK/terminal"
# Ambient git settings (and the repo a calling hook points at) must not reach the fixtures.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG_GLOBAL
mkdir -p "$HOME" "$WORK/stubs"

PASSED=0
FAILED=0

# ------------- Harness -------------
# run <name> <function>: the status comes from a plain assignment, not an if condition, where
# bash 5 would ignore errexit in the subshell and count a failing step as a pass.
run(){
  local name="$1" output status
  shift
  set +e
  output="$( ( set -euo pipefail; "$@" ) 2>&1 )"
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    PASSED=$((PASSED + 1))
    printf '  ok    %s\n' "$name"
  else
    FAILED=$((FAILED + 1))
    printf '  FAIL  %s\n' "$name"
    printf '%s\n' "$output" | sed 's/^/        /'
  fi
}

assert_eq(){ [[ "$1" == "$2" ]] || { echo "expected '$2' but got '$1'"; return 1; }; }
assert_contains(){ [[ "$1" == *"$2"* ]] || { echo "output should contain: $2"; return 1; }; }
assert_lacks(){ if [[ "$1" == *"$2"* ]]; then echo "output must not contain: $2"; return 1; fi; }
assert_file_has(){ grep -qF -- "$2" "$1" || { echo "$1 should contain: $2"; return 1; }; }
assert_file_lacks(){ if grep -qF -- "$2" "$1"; then echo "$1 must not contain: $2"; return 1; fi; }
# macOS bash 3.2 ignores a failing bare [[ ]] or (( )) under set -e, so file assertions
# are functions that return 1 explicitly.
assert_symlink(){ [ -L "$1" ] || { echo "$1 should be a symlink"; return 1; }; }
assert_not_symlink(){ if [ -L "$1" ]; then echo "$1 should not be a symlink"; return 1; fi; }
assert_regular_file(){ if [ -f "$1" ] && [ ! -L "$1" ]; then return 0; fi; echo "$1 should be a regular file, not a symlink"; return 1; }
assert_exists(){ [ -e "$1" ] || { echo "$1 should exist"; return 1; }; }
assert_dir(){ [ -d "$1" ] || { echo "$1 should be a directory"; return 1; }; }
assert_missing(){ if [ -e "$1" ] || [ -L "$1" ]; then echo "$1 should not exist"; return 1; fi; }
assert_empty(){ [ -z "$1" ] || { echo "expected nothing but got: $1"; return 1; }; }
assert_status(){ # assert_status <expected> <command...>
  local expected="$1" actual=0
  shift
  "$@" >/dev/null 2>&1 || actual=$?
  assert_eq "$actual" "$expected"
}

# ------------- Fixtures -------------
fresh_dir(){ rm -rf "$1"; mkdir -p "$1"; }

# Secrets are assembled at runtime so this file never contains a literal match.
fake_token(){ printf 'ghp_%s' "$(head -c 36 /dev/zero | tr '\0' a)"; }

use_home(){ export HOME="$WORK/home-$1"; fresh_dir "$HOME"; cd "$HOME"; }

use_helpers(){
  SCRIPT_DIR="$1"
  export SCRIPT_DIR
  # shellcheck source=/dev/null
  source "$ROOT/helpers.sh"
}

use_installer(){
  # shellcheck source=/dev/null
  source "$ROOT/install.sh"
}

# new_repo <dir>: a git repo with a copy of the scanner and hooks, one commit.
new_repo(){
  fresh_dir "$1"
  git init -q "$1"
  cp "$ROOT/scan-secrets.sh" "$1/"
  mkdir -p "$1/.githooks"
  cp "$ROOT/.githooks/"* "$1/.githooks/"
  git -C "$1" add -A
  git -C "$1" commit -q -m init
}

# new_clone <dir>: a dotfiles clone with committed shared .zshrc and .gitconfig.
new_clone(){
  fresh_dir "$1"
  git init -q "$1"
  printf '# shared zshrc\nexport SHARED=1\n' > "$1/.zshrc"
  printf '[user]\n\tname = shared\n\temail = shared@example.test\n' > "$1/.gitconfig"
  git -C "$1" add -A
  git -C "$1" commit -q -m init
}

# copy_repo <dir>: the working tree, including uncommitted files, as a fresh git repo.
copy_repo(){
  fresh_dir "$1"
  (cd "$ROOT" && git ls-files -z --cached --others --exclude-standard | tar --null -T - -cf -) | (cd "$1" && tar -xf -)
  git init -q "$1"
  git -C "$1" add -A
  git -C "$1" commit -q -m snapshot
}

make_stubs(){
  local name
  for name in sudo apt-get; do
    # shellcheck disable=SC2016  # $*, $STUB_LOG and $STUB_APT_FAIL belong to the generated stub.
    printf '#!/bin/sh\necho "%s $*" >> "$STUB_LOG"\nif [ -n "${STUB_APT_FAIL:-}" ]; then case "$*" in *"$STUB_APT_FAIL"*) exit 1 ;; esac; fi\nexit 0\n' "$name" > "$WORK/stubs/$name"
  done
  cat > "$WORK/stubs/brew" <<'EOF'
#!/bin/sh
echo "brew $*" >> "$STUB_LOG"
if [ -n "${STUB_BREW_FAIL:-}" ]; then
  case "$*" in *"$STUB_BREW_FAIL"*) exit 1 ;; esac
fi
if [ "$1" = bundle ] && [ "$2" = dump ]; then
  for arg in "$@"; do
    case "$arg" in --file=*) echo '# stub Brewfile' > "${arg#--file=}" ;; esac
  done
fi
exit 0
EOF
  printf '#!/bin/sh\nexit 0\n' > "$WORK/stubs/nvim"
  make_terminal_app_stubs
  chmod +x "$WORK/stubs/"*
}

# open, defaults and plutil backed by $STUB_TERMINAL_DIR, where the profile is already imported.
# An opened profile appears after $STUB_TERMINAL_IMPORT_DELAY reads, as Terminal imports it late.
make_terminal_app_stubs(){
  mkdir -p "$STUB_TERMINAL_DIR"
  printf 'Basic\nSolarized Light\n' > "$STUB_TERMINAL_DIR/profiles"
  : > "$STUB_TERMINAL_DIR/pending"
  cat > "$WORK/stubs/open" <<'EOF'
#!/bin/sh
echo "open $*" >> "$STUB_LOG"
for arg do last="$arg"; done
[ -f "$last" ] || echo "opened a missing file" >> "$STUB_LOG"
basename "$last" .terminal >> "$STUB_TERMINAL_DIR/pending"
echo "${STUB_TERMINAL_IMPORT_DELAY:-0}" > "$STUB_TERMINAL_DIR/delay"
EOF
  cat > "$WORK/stubs/defaults" <<'EOF'
#!/bin/sh
dir="$STUB_TERMINAL_DIR"
if [ "$1" = export ]; then
  if [ -s "$dir/pending" ]; then
    left="$(cat "$dir/delay")"
    if [ "$left" -le 0 ]; then
      cat "$dir/pending" >> "$dir/profiles"
      : > "$dir/pending"
    else
      echo $((left - 1)) > "$dir/delay"
    fi
  fi
  cat "$dir/profiles"
  exit 0
fi
echo "defaults $*" >> "$STUB_LOG"
for arg do last="$arg"; done
grep -qxF "$last" "$dir/profiles" || echo "defaults written before $last was imported" >> "$STUB_LOG"
case "$*" in *"${STUB_DEFAULTS_FAIL:-no failure}"*) exit 1 ;; esac
EOF
  cat > "$WORK/stubs/plutil" <<'EOF'
#!/bin/sh
case "$1" in
  -extract)
    profiles="$(cat)"
    printf '%s\n' "$profiles" | grep -qxF "${2#Window Settings.}" ;;
  -convert) cat ;;
  -replace)
    for arg do last="$arg"; done
    [ -f "$last" ] || { echo "plutil -replace on a missing file" >> "$STUB_LOG"; exit 1; }
    echo "plutil -replace $2" >> "$STUB_LOG" ;;
  *) exit 2 ;;
esac
EOF
}

# tree_state: every file and symlink under $HOME (minus .git), with content checksums.
tree_state(){
  find "$HOME" -path "$HOME/dotfiles/.git" -prune -o -type f -exec cksum {} + | sort
  find "$HOME" -path "$HOME/dotfiles/.git" -prune -o -type l -exec sh -c 'for l; do echo "$l -> $(readlink "$l")"; done' sh {} + | sort
}

# ------------- Scanner -------------
t_scan_clean_repo_passes_every_mode(){
  new_repo "$WORK/s1"
  cd "$WORK/s1"
  ./scan-secrets.sh --tracked
  ./scan-secrets.sh --staged
  ./scan-secrets.sh --history
}

t_scan_blocks_a_staged_token_and_never_prints_it(){
  new_repo "$WORK/s2"
  cd "$WORK/s2"
  local token out
  token="$(fake_token)"
  printf 'export X=%s\n' "$token" > env.sh
  git add env.sh
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "staged token was not blocked"; return 1; fi
  assert_contains "$out" "env.sh:1 [github-token]"
  assert_lacks "$out" "$token"
  assert_lacks "$out" "aaaaaaaaaa"
}

t_scan_allow_marker_suppresses_a_deliberate_match(){
  new_repo "$WORK/s3"
  cd "$WORK/s3"
  printf 'export X=%s # scan-secrets:allow\n' "$(fake_token)" > env.sh
  git add env.sh
  ./scan-secrets.sh --staged
}

t_scan_allow_marker_in_a_file_name_is_not_an_exemption(){
  new_repo "$WORK/s3b"
  cd "$WORK/s3b"
  local name="p:scan-secrets:allow/t.txt" out
  mkdir "p:scan-secrets:allow"
  printf 'T=%s\n' "$(fake_token)" > "$name"
  git add -A
  out="$(./scan-secrets.sh --staged 2>&1 || true)"
  assert_contains "$out" "$name:1 [github-token]"
  git commit -q -m "add token"
  out="$(./scan-secrets.sh --tracked 2>&1 || true)"
  assert_contains "$out" "$name:1 [github-token]"
  out="$(./scan-secrets.sh --history HEAD 2>&1 || true)"
  assert_contains "$out" "$(git rev-parse --short=8 HEAD) $name:1 [github-token]"
  out="$(./scan-secrets.sh --path "$name" 2>&1 || true)"
  assert_contains "$out" "$name:1 [github-token]"
}

t_scan_netrc_flags_literal_passwords_not_variables(){
  new_repo "$WORK/s4"
  cd "$WORK/s4"
  printf 'machine %s login %s password %s\n' example.test nobody literalsecret1 > literal.txt
  # shellcheck disable=SC2016  # The variable reference is the literal text under test.
  printf '%s\n' 'machine example.test login nobody password ${TOKEN}' > variable.txt
  git add variable.txt
  ./scan-secrets.sh --staged
  git add literal.txt
  local out
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "literal netrc password was not flagged"; return 1; fi
  assert_contains "$out" "literal.txt:1 [netrc-password]"
  assert_lacks "$out" "literalsecret1"
}

t_scan_flags_netrc_entries_split_across_lines(){
  new_repo "$WORK/s4b"
  cd "$WORK/s4b"
  printf 'notes\nmachine %s\n  login nobody\n  password %s\n' proxy.example.test literalsecret1 > split.txt
  printf 'machine %s login nobody\npassword %s\n' proxy.example.test literalsecret2 > mixed.txt
  printf 'machine learning is fun\nthe password must be long\n' > prose.txt
  printf 'machine %s\nlogin nobody\npassword <token>\n' proxy.example.test > placeholder.txt
  printf 'password %s\n' literalsecret3 > alone.txt
  printf 'machine %s\nlogin nobody\npassword %s # scan-secrets:allow\n' proxy.example.test fixturevalue > allowed.txt
  git add prose.txt placeholder.txt alone.txt allowed.txt
  ./scan-secrets.sh --staged
  git add split.txt mixed.txt
  local out
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "split netrc entries were not flagged"; return 1; fi
  assert_contains "$out" "split.txt:4 [netrc-password]"
  assert_contains "$out" "mixed.txt:2 [netrc-password]"
  assert_lacks "$out" "literalsecret"
  assert_lacks "$out" "prose.txt"
  assert_lacks "$out" "placeholder.txt"
  assert_lacks "$out" "alone.txt"
  assert_lacks "$out" "allowed.txt"
  git commit -q -m "add netrc fixtures"
  assert_status 1 ./scan-secrets.sh --tracked
  assert_status 1 ./scan-secrets.sh --history HEAD
  assert_status 1 ./scan-secrets.sh --path split.txt
  assert_status 0 ./scan-secrets.sh --path prose.txt placeholder.txt alone.txt allowed.txt
}

t_scan_flags_forbidden_filenames_but_not_templates(){
  new_repo "$WORK/s5"
  cd "$WORK/s5"
  : > .env.example
  git add .env.example
  ./scan-secrets.sh --staged
  : > .netrc
  git add -f .netrc
  local out name
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo ".netrc was not flagged"; return 1; fi
  assert_contains "$out" ".netrc [forbidden-filename]"
  for name in .git-credentials .pgpass .vault-token .htpasswd; do
    : > "$name"
    git add -f "$name"
  done
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "credential store files were not flagged"; return 1; fi
  for name in .git-credentials .pgpass .vault-token .htpasswd; do
    assert_contains "$out" "$name [forbidden-filename]"
  done
}

t_scan_hygiene_applies_to_tracked_files_not_history(){
  new_repo "$WORK/s6"
  cd "$WORK/s6"
  printf 'export PATH=/Users/%s/bin\n' someone > path.sh
  git add path.sh
  local out
  if out="$(./scan-secrets.sh --tracked 2>&1)"; then echo "hard-coded home path was not flagged"; return 1; fi
  assert_contains "$out" "path.sh:1 [hardcoded-home-path]"
  git commit -q -m add
  git rm -q path.sh
  git commit -q -m remove
  ./scan-secrets.sh --tracked
  ./scan-secrets.sh --history
}

t_scan_history_finds_a_secret_that_was_later_removed(){
  new_repo "$WORK/s7"
  cd "$WORK/s7"
  printf 'T=%s\n' "$(fake_token)" > old.env.sh
  git add old.env.sh
  git commit -q -m add
  git rm -q old.env.sh
  git commit -q -m remove
  ./scan-secrets.sh --tracked
  local out
  if out="$(./scan-secrets.sh --history 2>&1)"; then echo "history scan missed a removed secret"; return 1; fi
  assert_contains "$out" "old.env.sh:1 [github-token]"
}

t_scan_denylist_flags_private_patterns_and_fails_closed(){
  new_repo "$WORK/s8"
  cd "$WORK/s8"
  printf '# private hosts\ninternal\\.example\\.test\n' > "$WORK/deny"
  printf 'host=internal.example.test\n' > host.txt
  git add host.txt
  local out
  if out="$(SCAN_SECRETS_DENYLIST="$WORK/deny" ./scan-secrets.sh --tracked 2>&1)"; then echo "denylist pattern was not flagged"; return 1; fi
  assert_contains "$out" "host.txt:1 [denylist]"
  printf '(unclosed\n' > "$WORK/deny-broken"
  local rc=0
  SCAN_SECRETS_DENYLIST="$WORK/deny-broken" ./scan-secrets.sh --tracked >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  rc=0
  SCAN_SECRETS_DENYLIST="$WORK/no-such-denylist" ./scan-secrets.sh --tracked >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  assert_status 0 env -u SCAN_SECRETS_DENYLIST ./scan-secrets.sh --tracked
}

t_scan_path_mode_uses_credential_rules_only(){
  fresh_dir "$WORK/s9"
  cd "$WORK/s9"
  printf 'T=%s\n' "$(fake_token)" > secret.txt
  printf 'export PATH=/Users/%s/bin\n' someone > private.txt
  assert_status 1 "$ROOT/scan-secrets.sh" --path secret.txt
  assert_status 0 "$ROOT/scan-secrets.sh" --path private.txt
}

t_scan_covers_jwt_bearer_and_azure_ids(){
  new_repo "$WORK/s12"
  cd "$WORK/s12"
  local segment out
  segment="$(head -c 16 /dev/zero | tr '\0' a)"
  printf 'jwt=eyJ%s.eyJ%s.%s\n' "$segment" "$segment" "$segment" > jwt.txt
  printf 'Authorization: Bearer %s\n' "$(head -c 30 /dev/zero | tr '\0' b)" > bearer.txt
  printf 'tenant_id = "%s"\n' 00000000-0000-0000-0000-000000000000 > azure.txt
  # shellcheck disable=SC2016  # The variable reference is the literal text under test.
  printf '%s\n' 'Authorization: Bearer ${TOKEN}' 'tenant_id = "${TENANT}"' > placeholders.txt
  git add placeholders.txt
  ./scan-secrets.sh --staged
  git add jwt.txt bearer.txt azure.txt
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "credential classes were not flagged"; return 1; fi
  assert_contains "$out" "jwt.txt:1 [jwt]"
  assert_contains "$out" "bearer.txt:1 [bearer-token]"
  assert_contains "$out" "azure.txt:1 [azure-id-assignment]"
}

t_scan_covers_common_credential_shapes_but_not_lookalikes(){
  new_repo "$WORK/s13"
  cd "$WORK/s13"
  local value out
  value="a1b2c3d4e5f6g7h8i9j0"
  printf '%s\n' 'token: <your-token>' 'api_key = get_api_key_from_env' 'password: changeme' > lookalikes.txt
  git add lookalikes.txt
  ./scan-secrets.sh --staged
  printf -- '-----BEGIN PGP %s KEY BLOCK-----\n' PRIVATE > pgp.txt
  printf 'export SERVICE_TOKEN=%s\n' "$value" > unquoted.sh
  printf 'token: %s\n' "$value" > config.yml
  printf '{"api_key": "%s"}\n' "$value" > config.json
  printf 'xapp-1-%s\n' "$(head -c 20 /dev/zero | tr '\0' a)" > slack.txt
  printf '//registry.example.test/:_password=%s\n' "$(printf '%s' abcdefghij | base64)" > npmrc.txt
  printf 'authority=https://login.windows.net/%s\n' 00000000-0000-0000-0000-000000000000 > authority.txt
  git add -A
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "credential shapes were not flagged"; return 1; fi
  assert_contains "$out" "pgp.txt:1 [private-key]"
  assert_contains "$out" "unquoted.sh:1 [credential-unquoted]"
  assert_contains "$out" "config.yml:1 [credential-unquoted]"
  assert_contains "$out" "config.json:1 [credential-assignment]"
  assert_contains "$out" "slack.txt:1 [slack-token]"
  assert_contains "$out" "npmrc.txt:1 [npm-auth-token]"
  assert_contains "$out" "authority.txt:1 [entra-tenant-id]"
  assert_lacks "$out" "$value"
  assert_lacks "$out" "lookalikes.txt"
}

t_scan_covers_url_credentials_aws_keys_basic_auth_and_short_passwords(){
  new_repo "$WORK/s13b"
  cd "$WORK/s13b"
  local pw aws out
  pw=Zx81qLmN9pQ
  aws=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN
  # shellcheck disable=SC2016  # The variable references are the literal text under test.
  printf '%s\n' \
    'url = https://user:${TOKEN}@example.test/repo.git' \
    'url = https://user:<password>@example.test/' \
    'remote = git@github.com:owner/repo.git' \
    'url = ssh://git@example.test:22/owner/repo.git' \
    'url = http://localhost:8080/path@x' \
    'Authorization: Basic ${BASIC_TOKEN}' \
    'Authorization: Basic <base64>' \
    'basic authentication is enabled' \
    'AWS_SECRET_ACCESS_KEY=${AWS_SECRET_ACCESS_KEY}' \
    'password = "<your-password>"' \
    'DB_PASSWORD="$DB_PASSWORD"' \
    'OLDPWD=/some/where/else/entirely' \
    'url = https://user:%s@example.test/' \
    'SECRET_KEY=get_secret_key_from_env' \
    'SECRET_KEY=${SECRET_KEY}' \
    'Endpoint=sb://demo.example.test/;SharedAccessKeyName=RootManageSharedAccessKey' \
    'DefaultEndpointsProtocol=https;AccountName=demo;EndpointSuffix=core.example.test' > lookalikes.txt
  git add lookalikes.txt
  ./scan-secrets.sh --staged
  printf 'url = https://%s:%s@example.test/repo.git\n' octocat "$pw" > url.txt
  printf 'REDIS_URL=redis://:%s@cache.example.test:6379\n' "$pw" > redis.txt
  printf '[default]\naws_secret_access_key = %s\n' "$aws" > aws-credentials
  printf 'export AWS_SECRET_ACCESS_KEY=%s\n' "$aws" > exports.sh
  printf 'curl -H "Authorization: Basic %s"\n' "$(printf 'octocat:%s' "$pw" | base64)" > basic.sh
  printf 'DB_PASSWORD="%s"\n' 'hunter2!x' > short-quoted.sh
  printf 'MYSQL_PWD=%s\n' hunter2hunter2 > mysql.sh
  printf 'url = https://%s:%s@example.test/r.git\n' octocat 'p%40ssw0rd99' > encoded-url.txt
  printf 'export SECRET_KEY=%s\n' 0123456789abcdef0123456789abcdef01234567 > django.sh
  printf 'export DB_PASSWORD=%s\n' 'P@ssw0rd!2024xx' > special.sh
  printf 'DefaultEndpointsProtocol=https;AccountName=demo;AccountKey=%s;EndpointSuffix=core.example.test\n' "$(printf '%088d' 0 | tr 0 A)" > azure.txt
  printf 'Endpoint=sb://demo.example.test/;SharedAccessKeyName=Root;SharedAccessKey=%s\n' "$(printf '%044d' 0 | tr 0 A)" > bus.txt
  git add -A
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "credential shapes were not flagged"; return 1; fi
  assert_contains "$out" "url.txt:1 [url-credentials]"
  assert_contains "$out" "redis.txt:1 [url-credentials]"
  assert_contains "$out" "aws-credentials:2 [aws-secret-key]"
  assert_contains "$out" "exports.sh:1 [aws-secret-key]"
  assert_contains "$out" "basic.sh:1 [basic-auth]"
  assert_contains "$out" "short-quoted.sh:1 [credential-assignment]"
  assert_contains "$out" "mysql.sh:1 [credential-unquoted]"
  assert_contains "$out" "encoded-url.txt:1 [url-credentials]"
  assert_contains "$out" "django.sh:1 [credential-unquoted]"
  assert_contains "$out" "special.sh:1 [credential-unquoted]"
  assert_contains "$out" "azure.txt:1 [azure-storage-key]"
  assert_contains "$out" "bus.txt:1 [azure-storage-key]"
  assert_lacks "$out" "$pw"
  assert_lacks "$out" "$aws"
  assert_lacks "$out" "hunter2"
  assert_lacks "$out" "lookalikes.txt"
}

t_scan_fails_closed_when_git_cannot_answer(){
  new_repo "$WORK/s14"
  cd "$WORK/s14"
  assert_status 2 ./scan-secrets.sh --history nonexistent-revision
  if [ "$(id -u)" != 0 ]; then
    : > "$WORK/denylist-locked"
    chmod 000 "$WORK/denylist-locked"
    local rc=0
    SCAN_SECRETS_DENYLIST="$WORK/denylist-locked" ./scan-secrets.sh --tracked >/dev/null 2>&1 || rc=$?
    chmod 600 "$WORK/denylist-locked"
    assert_eq "$rc" 2
  fi
}

t_scan_staged_reads_the_index_not_the_working_tree(){
  new_repo "$WORK/s10"
  cd "$WORK/s10"
  printf 'T=%s\n' "$(fake_token)" > f.txt
  git add f.txt
  printf 'clean now\n' > f.txt
  assert_status 1 ./scan-secrets.sh --staged
  git add f.txt
  assert_status 0 ./scan-secrets.sh --staged
}

t_scan_history_flags_forbidden_filenames_even_after_removal(){
  new_repo "$WORK/s11"
  cd "$WORK/s11"
  : > .netrc
  git add -f .netrc
  git commit -q -m add
  git rm -q .netrc
  git commit -q -m remove
  local out
  if out="$(./scan-secrets.sh --history 2>&1)"; then echo "history scan missed a removed .netrc"; return 1; fi
  assert_contains "$out" ".netrc [forbidden-filename]"
}

t_scan_history_flags_a_forbidden_file_introduced_by_a_merge(){
  new_repo "$WORK/s12"
  cd "$WORK/s12"
  git checkout -q -b side
  printf 'x\n' > side.txt
  git add side.txt
  git commit -q -m side
  git checkout -q -
  printf 'y\n' > main.txt
  git add main.txt
  git commit -q -m main
  git merge -q --no-ff --no-commit side
  : > .netrc
  git add -f .netrc
  git commit -q -m "merge with a stray credential file"
  local out
  if out="$(./scan-secrets.sh --history 2>&1)"; then echo "a forbidden file added in a merge was not flagged"; return 1; fi
  assert_contains "$out" ".netrc [forbidden-filename]"
}

t_scan_finds_credentials_in_binary_files(){
  new_repo "$WORK/s13"
  cd "$WORK/s13"
  printf 'AB\0 %s\0 tail\n' "$(fake_token)" > blob.bin
  git add blob.bin
  local out
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "a token in a binary file was not flagged"; return 1; fi
  assert_contains "$out" "blob.bin:1 [github-token]"
  assert_lacks "$out" "ghp_"
  git commit -q -m "add blob"
  assert_status 1 ./scan-secrets.sh --tracked
  assert_status 1 ./scan-secrets.sh --history HEAD
  assert_status 1 ./scan-secrets.sh --path blob.bin
}

# A forbidden file committed earlier with the hooks bypassed stays in every later snapshot.
t_scan_staged_checks_every_indexed_file_name(){
  new_repo "$WORK/s16"
  cd "$WORK/s16"
  : > .netrc
  git add -f .netrc
  git commit -q -m "forbidden file committed with the hooks bypassed"
  printf 'unrelated\n' > notes.txt
  git add notes.txt
  local out
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "a forbidden file kept in the index was not flagged"; return 1; fi
  assert_contains "$out" ".netrc [forbidden-filename]"
  git rm -q --cached .netrc
  ./scan-secrets.sh --staged
}

t_scan_output_does_not_depend_on_ambient_git_settings(){
  new_repo "$WORK/s17"
  cd "$WORK/s17"
  git config color.ui always
  git config color.grep always
  git config grep.column true
  git config log.showRoot false
  printf 'machine proxy.example.test\nlogin nobody\npassword %s\n' literalsecret1 > split.txt
  printf 'T=%s\n' "$(fake_token)" > token.txt
  git add split.txt token.txt
  local out
  if out="$(./scan-secrets.sh --staged 2>&1)"; then echo "findings were missed under ambient git settings"; return 1; fi
  assert_contains "$out" "split.txt:3 [netrc-password]"
  assert_contains "$out" "token.txt:1 [github-token]"
  assert_lacks "$out" "literalsecret1"

  fresh_dir "$WORK/s18"
  git init -q "$WORK/s18"
  cd "$WORK/s18"
  git config log.showRoot false
  : > .netrc
  git add -f .netrc
  git commit -q -m "root commit with a credential file"
  printf 'x\n' > a.txt
  git add a.txt
  git commit -q -m second
  if out="$("$ROOT/scan-secrets.sh" --history 2>&1)"; then echo "a file name in the root commit was missed"; return 1; fi
  assert_contains "$out" ".netrc [forbidden-filename]"
}

# ------------- Hooks -------------
t_pre_commit_hook_blocks_secrets_and_allows_clean_commits(){
  new_repo "$WORK/h1"
  cd "$WORK/h1"
  git config core.hooksPath .githooks
  printf 'fine\n' > fine.txt
  git add fine.txt
  git commit -q -m fine
  printf 'T=%s\n' "$(fake_token)" > bad.txt
  git add bad.txt
  if git commit -q -m bad >/dev/null 2>&1; then echo "commit containing a token was not blocked"; return 1; fi
}

t_pre_push_hook_blocks_a_secret_added_then_removed(){
  git init -q --bare "$WORK/remote.git"
  new_repo "$WORK/h2"
  cd "$WORK/h2"
  git config core.hooksPath .githooks
  git remote add origin "$WORK/remote.git"
  git push -q origin HEAD:refs/heads/main
  printf 'T=%s\n' "$(fake_token)" > t.txt
  git add t.txt
  git -c core.hooksPath=/dev/null commit -q -m add
  git rm -q t.txt
  git -c core.hooksPath=/dev/null commit -q -m remove
  if git push -q origin HEAD:refs/heads/main >/dev/null 2>&1; then echo "push containing a secret in history was not blocked"; return 1; fi
}

t_hooks_fail_closed_when_the_scanner_is_unavailable(){
  git init -q --bare "$WORK/remote-closed.git"
  new_repo "$WORK/h3"
  cd "$WORK/h3"
  git config core.hooksPath .githooks
  git remote add origin "$WORK/remote-closed.git"
  chmod -x scan-secrets.sh
  printf 'plain\n' > a.txt
  git add a.txt
  if git commit -q -m plain >/dev/null 2>&1; then echo "commit passed without a scanner"; return 1; fi
  git -c core.hooksPath=/dev/null commit -q -m plain
  if git push -q origin HEAD:refs/heads/main >/dev/null 2>&1; then echo "push passed without a scanner"; return 1; fi
}

t_pre_push_ignores_stale_tracking_refs_and_scans_a_new_remote_ref_in_full(){
  git init -q --bare "$WORK/remote-stale.git"
  new_repo "$WORK/h4"
  cd "$WORK/h4"
  git config core.hooksPath .githooks
  git remote add origin "$WORK/remote-stale.git"
  printf 'T=%s\n' "$(fake_token)" > leak.txt
  git add leak.txt
  git -c core.hooksPath=/dev/null commit -q -m "unscanned commit"
  git -c core.hooksPath=/dev/null push -q origin HEAD:refs/heads/main
  git --git-dir="$WORK/remote-stale.git" update-ref -d refs/heads/main
  assert_eq "$(git rev-parse --verify -q refs/remotes/origin/main >/dev/null && echo stale-ref-present)" stale-ref-present
  if git push -q origin HEAD:refs/heads/main >/dev/null 2>&1; then echo "a stale remote-tracking ref hid an unscanned commit"; return 1; fi
}

# ------------- safe_link and permissions -------------
t_safe_link_never_destroys_anything(){
  fresh_dir "$WORK/sl"
  cd "$WORK/sl"
  use_helpers "$ROOT"
  : > src
  : > other
  safe_link "$WORK/sl/src" "$WORK/sl/t-missing"
  assert_eq "$(readlink t-missing)" "$WORK/sl/src"
  safe_link "$WORK/sl/src" "$WORK/sl/t-missing"
  assert_eq "$(readlink t-missing)" "$WORK/sl/src"

  ln -s "$WORK/sl/other" t-foreign
  safe_link "$WORK/sl/src" "$WORK/sl/t-foreign"
  assert_eq "$(readlink t-foreign)" "$WORK/sl/other"
  DOTFILES_FORCE=1 safe_link "$WORK/sl/src" "$WORK/sl/t-foreign"
  assert_eq "$(readlink t-foreign)" "$WORK/sl/src"

  printf 'keep me\n' > t-file
  safe_link "$WORK/sl/src" "$WORK/sl/t-file"
  assert_symlink t-file
  local backup
  for backup in t-file.bak.*; do assert_file_has "$backup" "keep me"; done

  ln -s "$WORK/sl/gone" t-dangling
  safe_link "$WORK/sl/src" "$WORK/sl/t-dangling"
  assert_eq "$(readlink t-dangling)" "$WORK/sl/src"

  printf 'precious\n' > t-unbacked
  mkdir -p "$WORK/fail-mv"
  printf '#!/bin/sh\nexit 1\n' > "$WORK/fail-mv/mv"
  chmod +x "$WORK/fail-mv/mv"
  local rc=0
  PATH="$WORK/fail-mv:$PATH" safe_link "$WORK/sl/src" "$WORK/sl/t-unbacked" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "a failed backup was not reported"; return 1; }
  assert_regular_file t-unbacked
  assert_file_has t-unbacked precious
}

t_secure_file_tightens_files_and_skips_symlinks(){
  fresh_dir "$WORK/sf"
  cd "$WORK/sf"
  use_helpers "$ROOT"
  : > plain
  chmod 644 plain
  secure_file "$WORK/sf/plain" 600
  assert_eq "$(file_mode plain)" 600
  : > target
  chmod 644 target
  ln -s target link
  secure_file "$WORK/sf/link" 600
  assert_eq "$(file_mode target)" 644
  secure_file "$WORK/sf/absent" 600
}

t_netrc_is_secured_before_any_early_return_and_never_leaks_the_token(){
  use_home netrc
  use_helpers "$ROOT"
  printf 'machine %s login %s password %s\n' old.example.test nobody oldvalue > "$HOME/.netrc"
  chmod 644 "$HOME/.netrc"
  ensure_goproxy_netrc >/dev/null
  assert_eq "$(file_mode "$HOME/.netrc")" 600

  rm "$HOME/.netrc"
  local token out
  token="$(fake_token)"
  out="$(GOPROXY_NETRC_HOST=proxy.example.test GITHUB_TOKEN="$token" ensure_goproxy_netrc)"
  assert_lacks "$out" "$token"
  assert_eq "$(file_mode "$HOME/.netrc")" 600
  GOPROXY_NETRC_HOST=proxy.example.test GITHUB_TOKEN="$token" ensure_goproxy_netrc >/dev/null
  assert_eq "$(grep -c proxy.example.test "$HOME/.netrc")" 1

  printf 'machine %s login %s password %s' keep.example.test nobody keepvalue > "$HOME/.netrc"
  GOPROXY_NETRC_HOST=second.example.test GITHUB_TOKEN="$token" ensure_goproxy_netrc >/dev/null
  assert_eq "$(grep -c '^machine' "$HOME/.netrc")" 2

  rm "$HOME/.netrc"
  # shellcheck disable=SC2317,SC2329  # Overrides the real function that ensure_goproxy_netrc calls.
  secure_file(){ :; }
  GOPROXY_NETRC_HOST=proxy.example.test GITHUB_TOKEN="$token" ensure_goproxy_netrc >/dev/null
  assert_eq "$(file_mode "$HOME/.netrc")" 600
}

t_goproxy_netrc_is_not_appended_through_a_symlink(){
  use_home netrc-link
  use_helpers "$ROOT"
  local token
  token="$(fake_token)"
  printf 'machine %s login %s password %s\n' keep.example.test nobody keepvalue > "$WORK/netrc-target"
  chmod 644 "$WORK/netrc-target"
  ln -s "$WORK/netrc-target" "$HOME/.netrc"
  GOPROXY_NETRC_HOST=proxy.example.test GITHUB_TOKEN="$token" ensure_goproxy_netrc >/dev/null 2>&1
  assert_file_lacks "$WORK/netrc-target" proxy.example.test
  assert_eq "$(file_mode "$WORK/netrc-target")" 644
  rm "$HOME/.netrc"
  ln -s "$WORK/not-created" "$HOME/.netrc"
  GOPROXY_NETRC_HOST=proxy.example.test GITHUB_TOKEN="$token" ensure_goproxy_netrc >/dev/null 2>&1
  assert_missing "$WORK/not-created"
}

t_setup_secures_netrc_on_every_platform(){
  use_home setup-netrc
  use_helpers "$ROOT"
  local os
  for os in Darwin Linux; do
    mkdir -p "$WORK/os-$os"
    printf '#!/bin/sh\necho %s\n' "$os" > "$WORK/os-$os/uname"
    chmod +x "$WORK/os-$os/uname"
    printf 'machine %s login %s password %s\n' old.example.test nobody oldvalue > "$HOME/.netrc"
    chmod 644 "$HOME/.netrc"
    PATH="$WORK/os-$os:$WORK/stubs:$PATH" setup >/dev/null 2>&1
    assert_eq "$(file_mode "$HOME/.netrc")" 600
  done
}

t_apt_setup_installs_only_missing_tools_and_retries_one_at_a_time(){
  use_home apt-missing
  use_helpers "$ROOT"
  local out
  mkdir -p "$WORK/apt-bin"
  cp "$WORK/stubs/sudo" "$WORK/stubs/apt-get" "$WORK/apt-bin/"
  printf '#!/bin/sh\nexit 0\n' > "$WORK/apt-bin/jq"
  chmod +x "$WORK/apt-bin/jq"
  : > "$STUB_LOG"
  (PATH="$WORK/apt-bin" apt_setup >/dev/null)
  assert_file_has "$STUB_LOG" "apt-get install -y git curl zsh gh tmux neovim"
  assert_file_lacks "$STUB_LOG" " jq"
  : > "$STUB_LOG"
  out="$(STUB_APT_FAIL=" gh" PATH="$WORK/apt-bin" apt_setup 2>&1)"
  assert_file_has "$STUB_LOG" "apt-get install -y tmux"
  assert_contains "$out" "Could not install gh; install it yourself"
  assert_contains "$out" "install it from https://cli.github.com"
  assert_eq "$(grep -c 'apt-get update' "$STUB_LOG")" 1
}

t_preflight_installs_missing_tools_on_linux_and_points_macos_to_xcode(){
  use_home preflight
  local bin="$WORK/preflight-bin" out rc
  fresh_dir "$bin"
  ln -s "$(command -v git)" "$bin/git"
  printf '#!/bin/sh\necho Linux\n' > "$bin/uname"
  cat > "$bin/sudo" <<'EOF'
#!/bin/sh
[ "$1" = -v ] && exit 0
exec "$@"
EOF
  cat > "$bin/apt-get" <<'EOF'
#!/bin/sh
echo "apt-get $*" >> "$STUB_LOG"
[ -z "${STUB_APT_FAIL:-}" ] || exit 1
if [ "$*" = "install -y curl" ]; then
  printf '#!/bin/sh\n' > "${0%/*}/curl"
  /bin/chmod +x "${0%/*}/curl"
fi
exit 0
EOF
  chmod +x "$bin/uname" "$bin/sudo" "$bin/apt-get"

  : > "$STUB_LOG"
  out="$( (use_installer; PATH="$bin" preflight; PATH="$bin" apt_setup) 2>&1 )"
  assert_contains "$out" "Preflight OK"
  assert_file_has "$STUB_LOG" "apt-get install -y curl"
  assert_eq "$(grep -c 'apt-get update' "$STUB_LOG")" 1

  rm -f "$bin/curl"
  : > "$STUB_LOG"
  rc=0
  out="$( (use_installer; STUB_APT_FAIL=1 PATH="$bin" preflight) 2>&1 )" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "Missing required tool: curl"
  assert_lacks "$out" "xcode-select"
  assert_eq "$(grep -c 'apt-get install -y curl' "$STUB_LOG")" 1

  printf '#!/bin/sh\necho Darwin\n' > "$bin/uname"
  rm -f "$bin/git"
  : > "$STUB_LOG"
  rc=0
  out="$( (use_installer; PATH="$bin" preflight) 2>&1 )" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "xcode-select --install"
  assert_empty "$(cat "$STUB_LOG")"
}

t_apt_install_reports_missing_sudo_access_without_running_apt(){
  use_home no-sudo
  use_helpers "$ROOT"
  local bin="$WORK/no-sudo-bin" out
  fresh_dir "$bin"
  cp "$WORK/stubs/apt-get" "$bin/"
  cat > "$bin/sudo" <<'EOF'
#!/bin/sh
echo "sudo $*" >> "$STUB_LOG"
exit 1
EOF
  chmod +x "$bin/sudo"
  : > "$STUB_LOG"
  out="$( (PATH="$bin" apt_install curl; PATH="$bin" apt_install jq) 2>&1 )"
  assert_contains "$out" "Installing curl needs root or sudo access"
  assert_contains "$out" "Installing jq needs root or sudo access"
  assert_eq "$(cat "$STUB_LOG")" "sudo -v"
  rm "$bin/sudo"
  out="$(PATH="$bin" apt_install curl 2>&1)"
  assert_contains "$out" "needs root or sudo access"
  assert_eq "$(cat "$STUB_LOG")" "sudo -v"
}

t_macos_setup_installs_only_missing_packages(){
  use_home brew-missing
  use_helpers "$ROOT"
  local bin="$WORK/brew-missing-bin" entry cmd
  fresh_dir "$bin"
  ln -s "$WORK/stubs/brew" "$bin/brew"
  for entry in "${DEPENDENCIES[@]}" copilot; do
    cmd="${entry%%:*}"
    case "$cmd" in jq|rg) ;; *) printf '#!/bin/sh\n' > "$bin/$cmd" ;; esac
  done
  chmod +x "$bin/"*
  : > "$STUB_LOG"
  PATH="$bin" macos_setup >/dev/null
  assert_eq "$(cat "$STUB_LOG")" "brew install jq ripgrep"
  printf '#!/bin/sh\n' > "$bin/jq"
  printf '#!/bin/sh\n' > "$bin/rg"
  chmod +x "$bin/jq" "$bin/rg"
  : > "$STUB_LOG"
  PATH="$bin" macos_setup >/dev/null
  assert_empty "$(cat "$STUB_LOG")"
}

# ------------- Local wrappers -------------
t_zsh_wrapper_survives_tool_appends_and_a_moved_clone(){
  use_home zsh
  new_clone "$HOME/dotfiles"
  use_helpers "$HOME/dotfiles"
  wrap_local_file .zshrc zsh >/dev/null
  assert_regular_file "$HOME/.zshrc"
  # shellcheck disable=SC2016  # The wrapper stores a literal $HOME.
  assert_file_has "$HOME/.zshrc" 'source "$HOME/dotfiles/.zshrc"'

  printf 'export TOOL=1\n' >> "$HOME/.zshrc"
  local before
  before="$(cksum < "$HOME/.zshrc")"
  wrap_local_file .zshrc zsh >/dev/null
  assert_eq "$(cksum < "$HOME/.zshrc")" "$before"

  mv "$HOME/dotfiles" "$HOME/moved"
  use_helpers "$HOME/moved"
  wrap_local_file .zshrc zsh >/dev/null
  # shellcheck disable=SC2016  # The wrapper stores a literal $HOME.
  assert_file_has "$HOME/.zshrc" 'source "$HOME/moved/.zshrc"'
  assert_file_has "$HOME/.zshrc" "export TOOL=1"
  assert_file_lacks "$HOME/.zshrc" "dotfiles/.zshrc"
}

t_wrapper_is_not_repointed_to_a_second_live_clone(){
  use_home second-clone
  new_clone "$HOME/clone-a"
  new_clone "$HOME/clone-b"
  local kind name
  for kind in zsh git; do
    if [[ "$kind" == zsh ]]; then name=.zshrc; else name=.gitconfig; fi
    use_helpers "$HOME/clone-a"
    wrap_local_file "$name" "$kind" >/dev/null 2>&1
    assert_file_has "$HOME/$name" "/clone-a/$name"
    use_helpers "$HOME/clone-b"
    wrap_local_file "$name" "$kind" >/dev/null 2>&1
    assert_file_has "$HOME/$name" "/clone-a/$name"
    assert_file_lacks "$HOME/$name" "/clone-b/$name"
    DOTFILES_FORCE=1 wrap_local_file "$name" "$kind" >/dev/null 2>&1
    assert_file_has "$HOME/$name" "/clone-b/$name"
    assert_file_lacks "$HOME/$name" "/clone-a/$name"
    rm "$HOME/$name"
  done
}

t_managed_block_refresh_works_on_a_read_only_file(){
  use_home block-readonly
  new_clone "$HOME/dotfiles"
  local kind name
  for kind in zsh git; do
    if [[ "$kind" == zsh ]]; then name=.zshrc; else name=.gitconfig; fi
    use_helpers "$HOME/dotfiles"
    rm -f "$HOME/$name"
    wrap_local_file "$name" "$kind" >/dev/null 2>&1
    chmod 444 "$HOME/$name"
    wrap_local_file "$name" "$kind" >/dev/null 2>&1
    assert_eq "$(file_mode "$HOME/$name")" 444
    mv "$HOME/dotfiles" "$HOME/moved"
    use_helpers "$HOME/moved"
    wrap_local_file "$name" "$kind" >/dev/null 2>&1
    assert_file_has "$HOME/$name" "/moved/$name"
    assert_eq "$(file_mode "$HOME/$name")" 444
    mv "$HOME/moved" "$HOME/dotfiles"
  done
}

t_zsh_wrapper_converts_a_clean_legacy_symlink_but_keeps_a_dirty_one(){
  use_home legacy
  new_clone "$HOME/dotfiles"
  use_helpers "$HOME/dotfiles"
  ln -s "$HOME/dotfiles/.zshrc" "$HOME/.zshrc"
  printf 'export UV_DEFAULT_INDEX=local\n' >> "$HOME/.zshrc"
  wrap_local_file .zshrc zsh >/dev/null
  assert_symlink "$HOME/.zshrc"
  assert_file_has "$HOME/dotfiles/.zshrc" "UV_DEFAULT_INDEX"
  git -C "$HOME/dotfiles" checkout -- .zshrc
  wrap_local_file .zshrc zsh >/dev/null
  assert_regular_file "$HOME/.zshrc"
}

t_zsh_wrapper_leaves_foreign_symlinks_and_backs_up_plain_files(){
  use_home foreign
  new_clone "$HOME/dotfiles"
  use_helpers "$HOME/dotfiles"
  mkdir -p "$HOME/elsewhere"
  : > "$HOME/elsewhere/.zshrc"
  ln -s "$HOME/elsewhere/.zshrc" "$HOME/.zshrc"
  wrap_local_file .zshrc zsh >/dev/null
  assert_eq "$(readlink "$HOME/.zshrc")" "$HOME/elsewhere/.zshrc"
  rm "$HOME/.zshrc"
  printf 'echo old config\n' > "$HOME/.zshrc"
  wrap_local_file .zshrc zsh >/dev/null
  local backup
  for backup in "$HOME"/.zshrc.bak.*; do assert_file_has "$backup" "echo old config"; done
  assert_file_lacks "$HOME/.zshrc" "echo old config"
}

t_git_wrapper_layers_local_over_shared_and_tools_write_locally(){
  use_home git
  new_clone "$HOME/dotfiles"
  use_helpers "$HOME/dotfiles"
  printf '[user]\n\temail = local@example.test\n' > "$HOME/.gitconfig"
  wrap_local_file .gitconfig git >/dev/null
  assert_eq "$(git config --get user.name)" shared
  assert_eq "$(git config --get user.email)" local@example.test
  local shared_before
  shared_before="$(cksum < "$HOME/dotfiles/.gitconfig")"
  git config --global tool.setting yes
  assert_file_has "$HOME/.gitconfig" "setting = yes"
  assert_eq "$(cksum < "$HOME/dotfiles/.gitconfig")" "$shared_before"
}

t_git_wrapper_quotes_clone_paths_with_comment_characters(){
  use_home git-comment-chars
  new_clone "$HOME/dot#work;x"
  use_helpers "$HOME/dot#work;x"
  wrap_local_file .gitconfig git >/dev/null
  assert_eq "$(git config --get user.name)" shared
}

# ------------- Private overlay and snapshot -------------
t_private_overlay_restores_without_overwriting(){
  use_home overlay
  use_helpers "$ROOT"
  local overlay="$WORK/overlay"
  fresh_dir "$overlay/home/.ssh"
  printf 'Host example\n' > "$overlay/home/.ssh/config"
  printf 'registry=https://registry.example.test\n' > "$overlay/home/.npmrc"
  chmod 644 "$overlay/home/.ssh/config" "$overlay/home/.npmrc"
  printf 'mine\n' > "$HOME/.npmrc"
  mkdir -p "$overlay/home/.copilot/skills/demo"
  printf '#!/bin/sh\n' > "$overlay/home/.copilot/skills/demo/run.sh"
  chmod 755 "$overlay/home/.copilot/skills/demo/run.sh"
  DOTFILES_PRIVATE="$overlay" restore_private_overlay >/dev/null
  assert_file_has "$HOME/.ssh/config" "Host example"
  assert_file_has "$HOME/.npmrc" "mine"
  assert_eq "$(file_mode "$HOME/.ssh")" 700
  assert_eq "$(file_mode "$HOME/.ssh/config")" 600
  assert_eq "$(file_mode "$HOME/.copilot/skills/demo/run.sh")" 700
}

t_private_overlay_restore_skips_paths_behind_symlinks(){
  use_home overlay-links
  use_helpers "$ROOT"
  local overlay="$WORK/overlay-links"
  fresh_dir "$overlay/home/.config/atuin"
  printf 'private\n' > "$overlay/home/.config/atuin/config.toml"
  printf 'plain\n' > "$overlay/home/.npmrc"
  fresh_dir "$WORK/public-checkout"
  ln -s "$WORK/public-checkout" "$HOME/.config"
  DOTFILES_PRIVATE="$overlay" restore_private_overlay >/dev/null 2>&1
  assert_empty "$(find "$WORK/public-checkout" -mindepth 1)"
  assert_file_has "$HOME/.npmrc" plain
  rm "$HOME/.config"
  ln -s "$WORK/missing-dir" "$HOME/.config"
  DOTFILES_PRIVATE="$overlay" restore_private_overlay >/dev/null 2>&1
  assert_missing "$WORK/missing-dir"

  fresh_dir "$WORK/ssh-target"
  chmod 755 "$WORK/ssh-target"
  ln -s "$WORK/ssh-target" "$HOME/.ssh"
  mkdir -p "$overlay/home/.ssh"
  printf 'Host example\n' > "$overlay/home/.ssh/config"
  DOTFILES_PRIVATE="$overlay" restore_private_overlay >/dev/null 2>&1
  assert_missing "$WORK/ssh-target/config"
  assert_eq "$(file_mode "$WORK/ssh-target")" 755
}

t_wrap_replaces_dangling_links_and_protects_malformed_files(){
  use_home wrap-edge
  new_clone "$HOME/dotfiles"
  use_helpers "$HOME/dotfiles"
  ln -s "$HOME/gone/.zshrc" "$HOME/.zshrc"
  wrap_local_file .zshrc zsh >/dev/null
  assert_regular_file "$HOME/.zshrc"

  wrap_local_file .zshrc zsh >/dev/null
  assert_empty "$(find "$HOME" -maxdepth 1 -name '.zshrc.bak.*')"

  rm "$HOME/.zshrc"
  printf '%s\nkeep this\n%s\n' "$WRAPPER_END" "$WRAPPER_BEGIN" > "$HOME/.zshrc"
  local before
  before="$(cksum < "$HOME/.zshrc")"
  wrap_local_file .zshrc zsh >/dev/null
  assert_eq "$(cksum < "$HOME/.zshrc")" "$before"
  assert_empty "$(find "$HOME" -maxdepth 1 -name '.zshrc.bak.*')"
}

# Runs after "|| rc=$?", where errexit is off as in a command substitution.
t_managed_block_refresh_leaves_the_file_intact_when_a_step_fails(){
  use_home block-fail
  new_clone "$HOME/dotfiles"
  use_helpers "$HOME/dotfiles"
  local kind name tool before rc
  for kind in zsh git; do
    if [[ "$kind" == zsh ]]; then
      name=.zshrc
      printf 'export MINE=1\n' > "$HOME/$name"
    else
      name=.gitconfig
      printf '[user]\n\temail = mine@example.test\n' > "$HOME/$name"
    fi
    wrap_local_file "$name" "$kind" >/dev/null 2>&1
    printf '# appended by a tool\n' >> "$HOME/$name"
    chmod 640 "$HOME/$name"
    new_clone "$HOME/moved"
    SCRIPT_DIR="$HOME/moved"
    before="$(cksum < "$HOME/$name")"
    for tool in mktemp cp awk; do
      mkdir -p "$WORK/fail-$tool"
      printf '#!/bin/sh\nexit 1\n' > "$WORK/fail-$tool/$tool"
      chmod +x "$WORK/fail-$tool/$tool"
      rc=0
      DOTFILES_FORCE=1 PATH="$WORK/fail-$tool:$PATH" wrap_local_file "$name" "$kind" >/dev/null 2>&1 || rc=$?
      [ "$rc" -ne 0 ] || { echo "a failing $tool was not reported for $name"; return 1; }
      assert_eq "$(cksum < "$HOME/$name")" "$before"
      assert_empty "$(find "$HOME" -maxdepth 1 -name "$name.??????")"
    done
    DOTFILES_FORCE=1 wrap_local_file "$name" "$kind" >/dev/null 2>&1
    assert_file_has "$HOME/$name" "appended by a tool"
    assert_file_has "$HOME/$name" "/moved/$name"
    assert_eq "$(file_mode "$HOME/$name")" 640
    SCRIPT_DIR="$HOME/dotfiles"
  done
}

t_enable_git_hooks_respects_a_global_hooks_path(){
  use_home hooks
  new_repo "$WORK/hk"
  use_helpers "$WORK/hk"
  git config --global core.hooksPath "$WORK/global-hooks"
  enable_git_hooks >/dev/null
  assert_empty "$(git -C "$WORK/hk" config --local --get core.hooksPath || true)"
  git config --global --unset core.hooksPath
  enable_git_hooks >/dev/null
  assert_eq "$(git -C "$WORK/hk" config --local --get core.hooksPath)" .githooks
}

t_snapshot_copies_clean_files_and_skips_credentials(){
  use_home snapshot
  printf 'export A=1\n' > "$HOME/.zshrc.local"
  printf '//registry.example.test/:_auth%s=%s\n' Token abcdef123456 > "$HOME/.npmrc"
  ln -s "$WORK/nowhere" "$HOME/.zshenv"
  mkdir -p "$HOME/.config/dotfiles"
  printf 'internal\\.example\\.test\n' > "$HOME/.config/dotfiles/denylist"
  local out
  out="$(PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$WORK/priv" "$ROOT/snapshot-private.sh" 2>&1)"
  assert_exists "$WORK/priv/home/.zshrc.local"
  assert_exists "$WORK/priv/home/.config/dotfiles/denylist"
  assert_missing "$WORK/priv/home/.npmrc"
  assert_missing "$WORK/priv/home/.zshenv"
  assert_dir "$WORK/priv/.git"
  assert_lacks "$out" "abcdef123456"
}

t_snapshot_keeps_files_that_a_global_ignore_would_hide(){
  use_home snapshot-ignored
  cp "$ROOT/.gitignore_global" "$HOME/.gitignore"
  git config --global core.excludesfile "$HOME/.gitignore"
  fresh_dir "$WORK/plain-repo"
  git init -q "$WORK/plain-repo"
  : > "$WORK/plain-repo/.zshrc.local"
  assert_status 0 git -C "$WORK/plain-repo" check-ignore -q .zshrc.local
  printf 'export A=1\n' > "$HOME/.zshrc.local"
  local overlay="$WORK/snap-ignored" before
  PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" >/dev/null 2>&1
  git -C "$overlay" add -A
  assert_contains "$(git -C "$overlay" ls-files)" "home/.zshrc.local"
  before="$(cat "$overlay/.gitignore")"
  PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" >/dev/null 2>&1
  assert_eq "$(cat "$overlay/.gitignore")" "$before"
  assert_eq "$(grep -c 'zshrc.local' "$overlay/.gitignore")" 1
}

t_snapshot_appends_to_a_gitignore_that_lacks_a_trailing_newline(){
  use_home snapshot-ignore-newline
  cp "$ROOT/.gitignore_global" "$HOME/.gitignore"
  git config --global core.excludesfile "$HOME/.gitignore"
  printf 'export A=1\n' > "$HOME/.zshrc.local"
  local overlay="$WORK/snap-ign-nl"
  fresh_dir "$overlay"
  printf '*.log' > "$overlay/.gitignore"
  PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" >/dev/null 2>&1
  assert_eq "$(grep -cx '\*\.log' "$overlay/.gitignore")" 1
  assert_eq "$(grep -cxF '!/home/.zshrc.local' "$overlay/.gitignore")" 1
  git -C "$overlay" add -A
  assert_contains "$(git -C "$overlay" ls-files)" "home/.zshrc.local"
}

t_snapshot_never_writes_through_a_symlinked_gitignore(){
  use_home snapshot-ignore-link
  cp "$ROOT/.gitignore_global" "$HOME/.gitignore"
  git config --global core.excludesfile "$HOME/.gitignore"
  printf 'export A=1\n' > "$HOME/.zshrc.local"
  local overlay="$WORK/snap-ign-link" out
  fresh_dir "$overlay"
  printf 'victim\n' > "$WORK/ign-victim"
  ln -s "$WORK/ign-victim" "$overlay/.gitignore"
  out="$(PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" 2>&1)"
  assert_eq "$(cat "$WORK/ign-victim")" victim
  assert_contains "$out" "symlink"
  rm "$overlay/.gitignore"
  ln -s "$WORK/ign-not-created" "$overlay/.gitignore"
  PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" >/dev/null 2>&1
  assert_missing "$WORK/ign-not-created"
}

t_snapshot_reports_overlay_files_it_did_not_refresh(){
  use_home snapshot-stale
  mkdir -p "$HOME/.ssh" "$HOME/.copilot/skills/demo"
  printf 'Host example\n' > "$HOME/.ssh/config"
  printf 'export A=1\n' > "$HOME/.zshrc.local"
  printf 'skill\n' > "$HOME/.copilot/skills/demo/SKILL.md"
  local overlay="$WORK/snap-stale" out
  PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" --with-skills >/dev/null 2>&1
  assert_exists "$overlay/home/.ssh/config"
  assert_exists "$overlay/home/.copilot/skills/demo/SKILL.md"
  rm "$HOME/.ssh/config" "$HOME/.copilot/skills/demo/SKILL.md"
  out="$(PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" --with-skills 2>&1)"
  assert_contains "$out" "Not refreshed: $overlay/home/.ssh/config"
  assert_contains "$out" "Not refreshed: $overlay/home/.copilot/skills/demo/SKILL.md"
  assert_lacks "$out" "Not refreshed: $overlay/home/.zshrc.local"
  assert_exists "$overlay/home/.ssh/config"
  assert_exists "$overlay/home/.copilot/skills/demo/SKILL.md"
  out="$(PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" 2>&1)"
  assert_contains "$out" "Not refreshed: $overlay/home/.ssh/config"
  assert_lacks "$out" "skills/demo"
  out="$(PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$overlay" "$ROOT/snapshot-private.sh" --dry-run 2>&1)"
  assert_contains "$out" "Not refreshed: $overlay/home/.ssh/config"
  assert_lacks "$out" "Not refreshed: $overlay/home/.zshrc.local"
  assert_exists "$overlay/home/.ssh/config"
}

t_snapshot_refuses_an_overlay_inside_the_public_repo(){
  use_home snapshot-inside
  trap 'rm -rf "$ROOT/private-overlay-test"' EXIT
  ln -s "$ROOT" "$WORK/link-to-repo"
  assert_status 1 env DOTFILES_PRIVATE="$ROOT/private-overlay-test" "$ROOT/snapshot-private.sh"
  assert_status 1 env DOTFILES_PRIVATE="$WORK/link-to-repo/private-overlay-test" "$ROOT/snapshot-private.sh"
  assert_status 1 env DOTFILES_PRIVATE="$ROOT/sub/../private-overlay-test" "$ROOT/snapshot-private.sh"
  cd "$ROOT"
  assert_status 1 env DOTFILES_PRIVATE=private-overlay-test "$ROOT/snapshot-private.sh"
  assert_missing "$ROOT/private-overlay-test"
  # On a case-insensitive volume a differently cased path is the same directory.
  local shouty
  shouty="$(dirname "$ROOT")/$(basename "$ROOT" | tr '[:lower:]' '[:upper:]')"
  if [[ "$shouty" != "$ROOT" && -d "$shouty" ]]; then
    assert_status 1 env DOTFILES_PRIVATE="$shouty/private-overlay-test" "$ROOT/snapshot-private.sh"
    assert_missing "$ROOT/private-overlay-test"
  fi
}

t_snapshot_never_writes_through_symlinks_in_the_overlay(){
  use_home snapshot-links
  printf 'export A=1\n' > "$HOME/.zshrc.local"
  fresh_dir "$HOME/.ssh"
  printf 'Host example\n' > "$HOME/.ssh/config"
  fresh_dir "$WORK/snap-public"
  fresh_dir "$WORK/snap-priv"
  ln -s "$WORK/snap-public" "$WORK/snap-priv/home"
  assert_status 1 env PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$WORK/snap-priv" "$ROOT/snapshot-private.sh"
  assert_empty "$(find "$WORK/snap-public" -mindepth 1)"
  rm "$WORK/snap-priv/home"
  mkdir "$WORK/snap-priv/home"
  ln -s "$WORK/snap-public" "$WORK/snap-priv/home/.ssh"
  printf 'victim\n' > "$WORK/snap-victim"
  ln -s "$WORK/snap-victim" "$WORK/snap-priv/home/.zshrc.local"
  ln -s "$WORK/snap-victim" "$WORK/snap-priv/Brewfile"
  PATH="$WORK/stubs:$PATH" DOTFILES_PRIVATE="$WORK/snap-priv" "$ROOT/snapshot-private.sh" >/dev/null 2>&1
  assert_empty "$(find "$WORK/snap-public" -mindepth 1)"
  assert_eq "$(cat "$WORK/snap-victim")" victim
}

# ------------- Doctor -------------
t_doctor_reports_loose_permissions_bad_identity_files_and_tool_written_links(){
  use_home doctor
  use_helpers "$ROOT"
  printf 'machine %s login %s password %s\n' example.test nobody value > "$HOME/.netrc"
  chmod 644 "$HOME/.netrc"
  mkdir -p "$HOME/.ssh"
  printf 'Host *\n  IdentityFile ~/.ssh/config/id_rsa\n' > "$HOME/.ssh/config"
  new_clone "$HOME/live-clone"
  ln -s "$HOME/live-clone/.zshrc" "$HOME/.zshrc"
  printf 'export TOOL=1\n' >> "$HOME/live-clone/.zshrc"
  local out
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" ".netrc is mode 644"
  assert_contains "$out" "does not exist"
  assert_contains "$out" "uncommitted edits"
  assert_contains "$out" "no credentials or machine-specific paths in tracked files"
  assert_contains "$out" "no private-pattern denylist"
  assert_contains "$out" "git user.email is not set"
  assert_contains "$out" "set it locally with"
  printf '[core]\n' > "$HOME/live-clone/no-email.gitconfig"
  ln -s "$HOME/live-clone/no-email.gitconfig" "$HOME/.gitconfig"
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" "once ~/.gitconfig is a local file"
  rm "$HOME/.gitconfig"
  mkdir -p "$HOME/.config/dotfiles"
  printf 'zzz-no-such-host-[0-9]+\n' > "$HOME/.config/dotfiles/denylist"
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" "private-pattern denylist present"
  assert_lacks "$out" "no private-pattern denylist"
  "$ROOT/doctor.sh" --fix >/dev/null 2>&1 || true
  assert_eq "$(file_mode "$HOME/.netrc")" 600
}

t_doctor_tells_another_live_clone_from_a_gone_one(){
  use_home doctor-clones
  new_clone "$HOME/other-clone"
  use_helpers "$HOME/other-clone"
  wrap_local_file .zshrc zsh >/dev/null 2>&1
  local out
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" "another clone that still exists"
  assert_contains "$out" "DOTFILES_FORCE=1"
  rm -rf "$HOME/other-clone"
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" "a clone that is gone"
  use_helpers "$ROOT"
  DOTFILES_FORCE=1 wrap_local_file .zshrc zsh >/dev/null 2>&1
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" "$HOME/.zshrc loads .zshrc from this clone"
  awk '{ if (index($0, "if [[ -r")) print "# " $0; else print }' "$HOME/.zshrc" > "$HOME/.zshrc.new"
  mv "$HOME/.zshrc.new" "$HOME/.zshrc"
  out="$("$ROOT/doctor.sh" 2>&1 || true)"
  assert_contains "$out" "does not load .zshrc"
}

# ------------- Installer -------------
prepare_install_home(){ # prepare_install_home <name>: a HOME with Oh My Zsh and Spaceship already present
  use_home "$1"
  use_helpers "$ROOT"
  mkdir -p "$HOME/.oh-my-zsh/custom/themes/spaceship-prompt"
  : > "$HOME/.oh-my-zsh/oh-my-zsh.sh"
  : > "$HOME/.oh-my-zsh/custom/themes/spaceship-prompt/spaceship.zsh-theme"
  export PATH="$WORK/stubs:$PATH" CODESPACES=true
}

prepare_brew_bootstrap(){
  prepare_install_home "$1"
  local clone="$HOME/dotfiles" bin="$HOME/bootstrap-bin"
  copy_repo "$clone"
  export STUB_BREW_PREFIX="$HOME/brew-prefixes/opt/homebrew" STUB_BREW="$WORK/stubs/brew"
  export TMPDIR="$HOME/tmp"
  mkdir -p "$bin" "$TMPDIR"
  # Relocate the standard prefixes so discovery cannot pick up the runner's brew.
  # shellcheck disable=SC2016  # $HOME is expanded by the fixture installer.
  sed -E 's@(/opt/homebrew|/usr/local|/home/linuxbrew/\.linuxbrew)(/bin/brew)?@"$HOME/brew-prefixes\1\2"@g' \
    "$ROOT/helpers.sh" > "$clone/helpers.sh"
  printf '#!/bin/sh\necho Darwin\n' > "$bin/uname"
  ln -s "$WORK/stubs/nvim" "$WORK/stubs/open" "$WORK/stubs/defaults" "$WORK/stubs/plutil" "$bin/"
  cat > "$bin/curl" <<'EOF'
#!/bin/sh
set -eu
prev=
for arg do
  if [ "$prev" = -o ]; then output="$arg"; fi
  prev="$arg"
done
[ "$prev" = 'https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh' ] || exit 2
echo 'download Homebrew' >> "$STUB_LOG"
cat > "$output" <<'INSTALLER'
#!/bin/bash
set -eu
echo 'install Homebrew' >> "$STUB_LOG"
case "${STUB_HOMEBREW_FAIL:-}" in
  install) exit 10 ;;
  missing) exit 0 ;;
esac
mkdir -p "$STUB_BREW_PREFIX/bin"
cp "$STUB_BREW" "$STUB_BREW_PREFIX/bin/brew"
INSTALLER
[ "${STUB_HOMEBREW_FAIL:-}" != download ]
EOF
  chmod +x "$bin/uname" "$bin/curl"
  export PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin"
  assert_status 1 command -v brew
  : > "$STUB_LOG"
}

t_install_bootstraps_homebrew_and_reuses_it_on_rerun(){
  prepare_brew_bootstrap brew-bootstrap
  local clone="$HOME/dotfiles" out
  out="$("$clone/install.sh" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "Bootstrap complete"
  assert_eq "$(grep -cxF 'download Homebrew' "$STUB_LOG")" 1
  assert_eq "$(grep -cxF 'install Homebrew' "$STUB_LOG")" 1
  assert_file_has "$STUB_LOG" "brew install "
  assert_symlink "$HOME/.tmux.conf"
  assert_empty "$(find "$TMPDIR" -mindepth 1)"

  : > "$STUB_LOG"
  out="$("$clone/install.sh" 2>&1)"
  assert_contains "$out" "Bootstrap complete"
  assert_file_lacks "$STUB_LOG" "download Homebrew"
}

t_install_stops_when_homebrew_bootstrap_fails(){
  prepare_brew_bootstrap brew-bootstrap-fail
  local failure out rc
  for failure in download install missing; do
    : > "$STUB_LOG"
    rc=0
    out="$(STUB_HOMEBREW_FAIL="$failure" "$HOME/dotfiles/install.sh" 2>&1)" || rc=$?
    assert_eq "$rc" 1
    case "$failure" in
      download)
        assert_contains "$out" "Could not download the Homebrew installer"
        assert_file_lacks "$STUB_LOG" "install Homebrew"
        ;;
      install) assert_contains "$out" "Homebrew installation failed" ;;
      missing) assert_contains "$out" "brew was not found" ;;
    esac
    assert_file_lacks "$STUB_LOG" "brew install"
    assert_missing "$HOME/.tmux.conf"
    assert_empty "$(find "$TMPDIR" -mindepth 1)"
  done
}

t_install_end_to_end_and_second_run_changes_nothing(){
  prepare_install_home e2e
  local clone="$HOME/dotfiles"
  copy_repo "$clone"
  "$clone/install.sh" > "$WORK/install-1.log" 2>&1
  assert_eq "$(readlink "$HOME/.tmux.conf")" "$clone/.tmux.conf"
  assert_eq "$(readlink "$HOME/.gitignore")" "$clone/.gitignore_global"
  assert_regular_file "$HOME/.zshrc"
  assert_regular_file "$HOME/.gitconfig"
  assert_eq "$(file_mode "$HOME/.zshrc.local")" 600
  assert_eq "$(git -C "$clone" config --local --get core.hooksPath)" .githooks
  assert_file_has "$WORK/install-1.log" "git has no user.email"
  local first second
  first="$(tree_state)"
  "$clone/install.sh" > "$WORK/install-2.log" 2>&1
  second="$(tree_state)"
  assert_eq "$second" "$first"
  git config --global user.email me@example.test
  "$clone/install.sh" > "$WORK/install-3.log" 2>&1
  assert_file_lacks "$WORK/install-3.log" "user.email"
  assert_status 1 git config --file "$clone/.gitconfig" --get user.email
}

t_install_on_macos_with_everything_present_installs_nothing(){
  prepare_install_home everything-present
  local clone="$HOME/dotfiles" bin="$WORK/present-bin" entry cmd run
  copy_repo "$clone"
  fresh_dir "$bin"
  printf '#!/bin/sh\necho Darwin\n' > "$bin/uname"
  for entry in "${DEPENDENCIES[@]}" copilot; do
    cmd="${entry%%:*}"
    has_command "$cmd" || printf '#!/bin/sh\n' > "$bin/$cmd"
  done
  chmod +x "$bin/"*
  mkdir -p "$HOME/Library/Fonts"
  : > "$HOME/Library/Fonts/MesloLGSNerdFont-Regular.ttf"
  : > "$STUB_LOG"
  for run in 1 2; do
    PATH="$bin:$PATH" "$clone/install.sh" > "$WORK/present-$run.log" 2>&1
  done
  assert_empty "$(cat "$STUB_LOG")"
  assert_file_has "$WORK/present-2.log" "Meslo Nerd Font is already installed"
  assert_file_has "$WORK/present-2.log" "Terminal profile Solarized Light is already installed"
}

t_install_removes_retired_links_into_this_clone_only(){
  prepare_install_home retired
  local clone="$HOME/dotfiles" other="$WORK/other-clone" skills="$HOME/.copilot/skills"
  copy_repo "$clone"
  mkdir -p "$HOME/.local/bin" "$HOME/bin" "$skills/catchup" "$skills/pr-review-loop" "$skills/multi-model-pr-loop"
  ln -s "$clone/.local/bin/catchup" "$HOME/.local/bin/catchup"
  ln -s "$clone/sparse-checkout.sh" "$HOME/bin/sparse-checkout.sh"
  ln -s "$clone/.gitignore" "$HOME/.gitignore"
  ln -s "$clone/.copilot/skills/catchup/SKILL.md" "$skills/catchup/SKILL.md"
  ln -s "$clone/.copilot/skills/pr-review-loop/SKILL.md" "$skills/pr-review-loop/SKILL.md"
  : > "$skills/pr-review-loop/notes.md"
  ln -s "$other/.local/bin/pr-review" "$HOME/.local/bin/pr-review"
  ln -s "$other/.copilot/skills/multi-model-pr-loop/SKILL.md" "$skills/multi-model-pr-loop/SKILL.md"
  "$clone/install.sh" > "$WORK/retired.log" 2>&1
  assert_missing "$HOME/.local/bin/catchup"
  assert_missing "$HOME/bin/sparse-checkout.sh"
  assert_missing "$skills/catchup"
  assert_missing "$skills/pr-review-loop/SKILL.md"
  assert_exists "$skills/pr-review-loop/notes.md"
  assert_eq "$(readlink "$HOME/.gitignore")" "$clone/.gitignore_global"
  assert_symlink "$HOME/.local/bin/pr-review"
  assert_symlink "$skills/multi-model-pr-loop/SKILL.md"
}

t_install_migrates_clean_legacy_symlinks(){
  prepare_install_home migrate
  local clone="$HOME/dotfiles"
  copy_repo "$clone"
  ln -s "$clone/.zshrc" "$HOME/.zshrc"
  ln -s "$clone/.gitconfig" "$HOME/.gitconfig"
  "$clone/install.sh" > "$WORK/migrate.log" 2>&1
  assert_not_symlink "$HOME/.zshrc"
  assert_not_symlink "$HOME/.gitconfig"
}

t_install_leaves_a_dirty_legacy_symlink_alone(){
  prepare_install_home dirty
  local clone="$HOME/dotfiles"
  copy_repo "$clone"
  ln -s "$clone/.zshrc" "$HOME/.zshrc"
  printf 'export TOOL=1\n' >> "$HOME/.zshrc"
  "$clone/install.sh" > "$WORK/dirty.log" 2>&1
  assert_symlink "$HOME/.zshrc"
  assert_file_has "$clone/.zshrc" "export TOOL=1"
  assert_file_has "$WORK/dirty.log" "local edits"
}

t_install_never_repoints_links_owned_by_another_clone(){
  prepare_install_home foreign-clone
  copy_repo "$HOME/live"
  copy_repo "$HOME/worktree"
  ln -s "$HOME/live/.tmux.conf" "$HOME/.tmux.conf"
  ln -s "$HOME/live/.zshrc" "$HOME/.zshrc"
  "$HOME/worktree/install.sh" > "$WORK/foreign.log" 2>&1
  assert_eq "$(readlink "$HOME/.tmux.conf")" "$HOME/live/.tmux.conf"
  assert_eq "$(readlink "$HOME/.zshrc")" "$HOME/live/.zshrc"
}

t_install_survives_failing_package_installs(){
  prepare_install_home brew-fails
  local clone="$HOME/dotfiles" overlay="$WORK/overlay-fails"
  copy_repo "$clone"
  fresh_dir "$overlay/home"
  printf 'export FROM_OVERLAY=1\n' > "$overlay/home/.zshenv"
  printf 'brew "stale-entry"\n' > "$overlay/Brewfile"
  DOTFILES_PRIVATE="$overlay" STUB_BREW_FAIL=Brewfile "$clone/install.sh" > "$WORK/brew-fails.log" 2>&1
  assert_symlink "$HOME/.tmux.conf"
  assert_regular_file "$HOME/.zshrc"
  assert_exists "$HOME/.zshenv"
  assert_file_has "$WORK/brew-fails.log" "overlay Brewfile reported failures"
}

t_install_continues_after_a_failed_clone_and_still_enables_hooks(){
  use_home clone-fails
  export PATH="$WORK/stubs:$PATH" CODESPACES=true
  local clone="$HOME/dotfiles" shim="$WORK/git-shim" real_git rc=0
  copy_repo "$clone"
  real_git="$(command -v git)"
  mkdir -p "$shim"
  # shellcheck disable=SC2016  # $1 and $@ belong to the generated shim.
  printf '#!/bin/sh\nif [ "$1" = clone ]; then echo "fatal: simulated network failure" >&2; exit 128; fi\nexec "%s" "$@"\n' "$real_git" > "$shim/git"
  chmod +x "$shim/git"
  PATH="$shim:$PATH" "$clone/install.sh" > "$WORK/clone-fails.log" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "a failed clone was not reflected in the exit status"; return 1; }
  assert_eq "$(git -C "$clone" config --local --get core.hooksPath)" .githooks
  assert_regular_file "$HOME/.zshrc"
  assert_symlink "$HOME/.tmux.conf"
  assert_file_has "$WORK/clone-fails.log" "install_oh_my_zsh"
  assert_file_has "$WORK/clone-fails.log" "Spaceship theme is skipped"
  assert_file_lacks "$WORK/clone-fails.log" "install_spaceship failed"
  assert_missing "$HOME/.oh-my-zsh/custom/themes/spaceship-prompt"
}

t_install_enables_hooks_before_a_step_that_aborts(){
  use_home hooks-first
  export PATH="$WORK/stubs:$PATH" CODESPACES=true
  local clone="$HOME/dotfiles" shim="$WORK/ln-shim" rc=0
  copy_repo "$clone"
  mkdir -p "$shim"
  printf '#!/bin/sh\nexit 1\n' > "$shim/ln"
  chmod +x "$shim/ln"
  PATH="$shim:$PATH" "$clone/install.sh" > "$WORK/hooks-first.log" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "a failing ln did not stop the installer"; return 1; }
  assert_eq "$(git -C "$clone" config --local --get core.hooksPath)" .githooks
}

t_apt_setup_warns_instead_of_aborting_when_apt_fails(){
  use_home apt-fails
  use_helpers "$ROOT"
  mkdir -p "$WORK/apt-bin" "$WORK/empty-bin"
  cp "$WORK/stubs/sudo" "$WORK/stubs/apt-get" "$WORK/apt-bin/"
  local out
  : > "$STUB_LOG"
  out="$(STUB_APT_FAIL=update PATH="$WORK/apt-bin" apt_setup 2>&1)"
  assert_contains "$out" "apt-get update failed"
  assert_file_has "$STUB_LOG" "apt-get install -y"
  out="$(STUB_APT_FAIL=install PATH="$WORK/apt-bin" apt_setup 2>&1)"
  assert_contains "$out" "Installing them together failed"
  out="$(PATH="$WORK/empty-bin" apt_setup 2>&1)"
  assert_contains "$out" "apt-get not found"
}


t_oh_my_zsh_partial_directory_is_repaired_keeping_custom_content(){
  use_home omz
  local origin="$WORK/omz-origin"
  fresh_dir "$origin"
  git init -q "$origin"
  printf '#!/bin/sh\n' > "$origin/oh-my-zsh.sh"
  mkdir -p "$origin/custom"
  : > "$origin/custom/example.zsh"
  git -C "$origin" add -A
  git -C "$origin" commit -q -m omz
  mkdir -p "$HOME/.oh-my-zsh/custom/themes/spaceship-prompt"
  printf 'mine\n' > "$HOME/.oh-my-zsh/custom/themes/spaceship-prompt/marker"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$origin.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/ohmyzsh/ohmyzsh.git
  # shellcheck source=/dev/null
  source "$ROOT/install.sh"
  install_oh_my_zsh >/dev/null 2>&1
  assert_exists "$HOME/.oh-my-zsh/oh-my-zsh.sh"
  assert_file_has "$HOME/.oh-my-zsh/custom/themes/spaceship-prompt/marker" "mine"
  assert_empty "$(find "$HOME" -maxdepth 1 -name '.oh-my-zsh.partial.*')"
}

t_spaceship_incomplete_directory_is_moved_aside_and_the_theme_is_linked(){
  use_home spaceship
  local origin="$WORK/spaceship-origin" themes="$HOME/.oh-my-zsh/custom/themes" aside
  fresh_dir "$origin"
  git init -q "$origin"
  printf '# theme\n' > "$origin/spaceship.zsh-theme"
  git -C "$origin" add -A
  git -C "$origin" commit -q -m theme
  mkdir -p "$themes/spaceship-prompt"
  : > "$HOME/.oh-my-zsh/oh-my-zsh.sh"
  printf 'mine\n' > "$themes/spaceship-prompt/marker"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$origin.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/spaceship-prompt/spaceship-prompt.git
  # shellcheck source=/dev/null
  source "$ROOT/install.sh"
  install_spaceship >/dev/null 2>&1
  assert_exists "$themes/spaceship-prompt/spaceship.zsh-theme"
  assert_eq "$(readlink "$themes/spaceship.zsh-theme")" "$themes/spaceship-prompt/spaceship.zsh-theme"
  aside="$(find "$themes" -maxdepth 1 -name 'spaceship-prompt.partial.*')"
  assert_file_has "$aside/marker" mine
  rm "$themes/spaceship.zsh-theme"
  install_spaceship >/dev/null 2>&1
  assert_symlink "$themes/spaceship.zsh-theme"
  assert_eq "$(find "$themes" -maxdepth 1 -name 'spaceship-prompt.partial.*' | wc -l | tr -d ' ')" 1
}

# make_terminal_stubs <dir>: a macOS uname, an instant sleep, a curl that writes a stand-in
# profile, a shasum that reports $STUB_PROFILE_SHA256, and a Terminal without the profile yet.
make_terminal_stubs(){
  local bin="$1"
  mkdir -p "$bin" "$STUB_TERMINAL_DIR"
  printf 'Basic\n' > "$STUB_TERMINAL_DIR/profiles"
  : > "$STUB_TERMINAL_DIR/pending"
  export TMPDIR="$HOME/tmp"
  mkdir -p "$TMPDIR"
  STUB_PROFILE_SHA256="$(sed -n 's/^TERMINAL_PROFILE_SHA256="\(.*\)"$/\1/p' "$ROOT/install.sh")"
  export STUB_PROFILE_SHA256
  printf '#!/bin/sh\necho Darwin\n' > "$bin/uname"
  # shellcheck disable=SC2016  # $* and $STUB_LOG belong to the generated stub.
  printf '#!/bin/sh\necho "sleep $*" >> "$STUB_LOG"\n' > "$bin/sleep"
  cat > "$bin/curl" <<'EOF'
#!/bin/sh
for arg do last="$arg"; done
echo "curl $last" >> "$STUB_LOG"
while [ $# -gt 0 ]; do
  if [ "$1" = -o ]; then out="$2"; fi
  shift
done
printf 'stand-in profile\n' > "$out"
EOF
  # shellcheck disable=SC2016  # $3 and $STUB_PROFILE_SHA256 belong to the generated stub.
  printf '#!/bin/sh\necho "$STUB_PROFILE_SHA256  $3"\n' > "$bin/shasum"
  chmod +x "$bin/"*
}

t_install_themes_installs_shell_themes_and_a_second_run_changes_nothing(){
  prepare_install_home themes
  local clone="$HOME/dotfiles" bin="$WORK/themes-linux-bin" out before
  copy_repo "$clone"
  mkdir -p "$bin"
  printf '#!/bin/sh\necho Linux\n' > "$bin/uname"
  chmod +x "$bin/uname"
  out="$(PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_symlink "$HOME/.oh-my-zsh/custom/themes/spaceship.zsh-theme"
  assert_contains "$out" "The Terminal profile is for macOS Terminal; skipping"
  before="$(tree_state)"
  PATH="$bin:$PATH" "$clone/install-themes.sh" >/dev/null 2>&1
  assert_eq "$(tree_state)" "$before"
}

t_install_themes_customizes_the_download_waits_for_the_import_and_imports_once(){
  prepare_install_home themes-macos
  local clone="$HOME/dotfiles" bin="$WORK/themes-macos-bin" out key
  copy_repo "$clone"
  export STUB_TERMINAL_DIR="$WORK/terminal-delayed" STUB_TERMINAL_IMPORT_DELAY=3
  make_terminal_stubs "$bin"
  : > "$STUB_LOG"
  out="$(PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "Imported Terminal profile Solarized Light"
  assert_eq "$(grep -c '^curl https://raw.githubusercontent.com/tomislav/osx-terminal.app-colors-solarized/[0-9a-f]\{40\}/Solarized%20Light.terminal$' "$STUB_LOG")" 1
  for key in Font FontWidthSpacing CursorColor CursorType CursorBlink SelectionColor useOptionAsMetaKey Bell; do
    assert_file_has "$STUB_LOG" "plutil -replace $key"
  done
  assert_eq "$(grep -c '^open -a Terminal .*/Solarized Light\.terminal$' "$STUB_LOG")" 1
  awk '/^plutil -replace/ { last_replace = NR } /^open / { open = NR } END { exit !(last_replace && open && last_replace < open) }' "$STUB_LOG" \
    || { echo "the profile was opened before it was customized"; return 1; }
  assert_file_lacks "$STUB_LOG" "missing file"
  assert_eq "$(grep -c '^sleep ' "$STUB_LOG")" 3
  assert_file_has "$STUB_LOG" "Default Window Settings -string Solarized Light"
  assert_file_has "$STUB_LOG" "Startup Window Settings -string Solarized Light"
  assert_file_lacks "$STUB_LOG" "defaults written before"
  assert_missing "$HOME/.local/state/dotfiles/terminal-default-pending"
  assert_empty "$(ls -A "$TMPDIR")"
  : > "$STUB_LOG"
  out="$(PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "Terminal profile Solarized Light is already installed"
  assert_empty "$(cat "$STUB_LOG")"
}

t_install_themes_refuses_a_download_that_does_not_match_the_pinned_checksum(){
  prepare_install_home themes-checksum
  local clone="$HOME/dotfiles" bin="$WORK/themes-checksum-bin" out rc=0
  copy_repo "$clone"
  export STUB_TERMINAL_DIR="$WORK/terminal-checksum"
  make_terminal_stubs "$bin"
  : > "$STUB_LOG"
  out="$(STUB_PROFILE_SHA256=0000 PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a checksum mismatch was not reflected in the exit status"; return 1; }
  assert_contains "$out" "does not match its pinned checksum"
  assert_file_lacks "$STUB_LOG" "plutil -replace"
  assert_file_lacks "$STUB_LOG" "open "
  assert_missing "$HOME/.local/state/dotfiles/terminal-default-pending"
  assert_empty "$(ls -A "$TMPDIR")"
}

t_install_themes_rerun_finishes_an_interrupted_default_profile_setup(){
  prepare_install_home themes-rerun
  local clone="$HOME/dotfiles" bin="$WORK/themes-rerun-bin" pending="$HOME/.local/state/dotfiles/terminal-default-pending" out rc=0
  copy_repo "$clone"
  export STUB_TERMINAL_DIR="$WORK/terminal-rerun"
  make_terminal_stubs "$bin"

  : > "$STUB_LOG"
  out="$(TERMINAL_IMPORT_TIMEOUT=2 STUB_TERMINAL_IMPORT_DELAY=100 PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "an import timeout was not reflected in the exit status"; return 1; }
  assert_contains "$out" "Terminal has not imported Solarized Light after 2s"
  assert_file_lacks "$STUB_LOG" "Window Settings"
  assert_exists "$pending"
  assert_empty "$(ls -A "$TMPDIR")"
  echo 0 > "$STUB_TERMINAL_DIR/delay"
  out="$(PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "Terminal profile Solarized Light is already installed"
  assert_eq "$(grep -c '^open ' "$STUB_LOG")" 1
  assert_file_has "$STUB_LOG" "Startup Window Settings -string Solarized Light"
  assert_missing "$pending"

  printf 'Basic\n' > "$STUB_TERMINAL_DIR/profiles"
  : > "$STUB_LOG"
  rc=0
  out="$(STUB_DEFAULTS_FAIL="Startup Window Settings" PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a failed defaults write was not reflected in the exit status"; return 1; }
  assert_contains "$out" "Could not make Solarized Light the default Terminal profile"
  assert_exists "$pending"
  : > "$STUB_LOG"
  out="$(PATH="$bin:$PATH" "$clone/install-themes.sh" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_file_lacks "$STUB_LOG" "open "
  assert_file_has "$STUB_LOG" "Startup Window Settings -string Solarized Light"
  assert_missing "$pending"
}

t_nerd_font_check_requires_a_font_file(){
  use_home fonts
  use_helpers "$ROOT"
  local bin="$WORK/fonts-bin" fonts="$HOME/.local/share/fonts"
  fresh_dir "$bin"
  printf '#!/bin/sh\necho Linux\n' > "$bin/uname"
  chmod +x "$bin/uname"
  export PATH="$bin:$PATH"
  mkdir -p "$fonts/MesloNerdFont"
  : > "$fonts/MesloNerdFont.zip"
  ln -s "$WORK/gone.ttf" "$fonts/MesloLGSNerdFont-Bold.ttf"
  assert_status 1 has_nerd_font
  : > "$WORK/MesloLGSNerdFont-Regular.ttf"
  ln -s "$WORK/MesloLGSNerdFont-Regular.ttf" "$fonts/MesloLGSNerdFont-Regular.ttf"
  assert_status 0 has_nerd_font
}

t_install_neovim_missing_is_a_warning_not_an_abort(){
  use_home no-nvim
  use_helpers "$ROOT"
  mkdir -p "$WORK/empty-bin"
  local out
  out="$(PATH="$WORK/empty-bin" install_neovim 2>&1)"
  assert_contains "$out" "Neovim is not installed"
  assert_missing "$HOME/.config/nvim"
}

t_install_neovim_leaves_a_symlinked_config_alone(){
  use_home nvim-link
  use_helpers "$ROOT"
  mkdir -p "$HOME/.config"
  ln -s "$WORK/nvim-dangling" "$HOME/.config/nvim"
  PATH="$WORK/stubs:$PATH" install_neovim >/dev/null 2>&1
  assert_missing "$WORK/nvim-dangling"
  rm "$HOME/.config/nvim"
  fresh_dir "$WORK/nvim-target"
  ln -s "$WORK/nvim-target" "$HOME/.config/nvim"
  PATH="$WORK/stubs:$PATH" install_neovim >/dev/null 2>&1
  assert_empty "$(find "$WORK/nvim-target" -mindepth 1)"
}

main(){
  make_stubs
  if (( $# > 0 )); then
    local name
    for name in "$@"; do run "$name" "$name"; done
    printf '\n%d passed, %d failed\n' "$PASSED" "$FAILED"
    (( FAILED == 0 ))
    return
  fi
  printf 'Scanner\n'
  run "clean repo passes every mode" t_scan_clean_repo_passes_every_mode
  run "staged token is blocked and never printed" t_scan_blocks_a_staged_token_and_never_prints_it
  run "allow marker suppresses a deliberate match" t_scan_allow_marker_suppresses_a_deliberate_match
  run "allow marker in a file name is not an exemption" t_scan_allow_marker_in_a_file_name_is_not_an_exemption
  run "netrc literal flagged, variable allowed" t_scan_netrc_flags_literal_passwords_not_variables
  run "netrc entry split across lines flagged in every mode" t_scan_flags_netrc_entries_split_across_lines
  run "forbidden filenames flagged, templates allowed" t_scan_flags_forbidden_filenames_but_not_templates
  run "home-path hygiene: tracked yes, history no" t_scan_hygiene_applies_to_tracked_files_not_history
  run "history finds a removed secret" t_scan_history_finds_a_secret_that_was_later_removed
  run "denylist flags private patterns, bad pattern fails closed" t_scan_denylist_flags_private_patterns_and_fails_closed
  run "--path uses credential rules only" t_scan_path_mode_uses_credential_rules_only
  run "JWT, bearer token and Azure ids flagged, placeholders allowed" t_scan_covers_jwt_bearer_and_azure_ids
  run "common credential shapes flagged, lookalikes allowed" t_scan_covers_common_credential_shapes_but_not_lookalikes
  run "URL credentials, AWS keys, Basic auth, short passwords flagged" t_scan_covers_url_credentials_aws_keys_basic_auth_and_short_passwords
  run "scanner fails closed when git or the denylist cannot be read" t_scan_fails_closed_when_git_cannot_answer
  run "staged scan reads the index, not the working tree" t_scan_staged_reads_the_index_not_the_working_tree
  run "history flags a removed credential file name" t_scan_history_flags_forbidden_filenames_even_after_removal
  run "history flags a credential file added by a merge" t_scan_history_flags_a_forbidden_file_introduced_by_a_merge
  run "binary files are scanned as text" t_scan_finds_credentials_in_binary_files
  run "staged scan checks every indexed file name" t_scan_staged_checks_every_indexed_file_name
  run "scanner output does not depend on ambient git settings" t_scan_output_does_not_depend_on_ambient_git_settings
  printf '\nHooks\n'
  run "pre-commit blocks secrets, allows clean commits" t_pre_commit_hook_blocks_secrets_and_allows_clean_commits
  run "pre-push blocks a secret added then removed" t_pre_push_hook_blocks_a_secret_added_then_removed
  run "hooks fail closed when the scanner is unavailable" t_hooks_fail_closed_when_the_scanner_is_unavailable
  run "pre-push ignores stale tracking refs, scans a new ref in full" t_pre_push_ignores_stale_tracking_refs_and_scans_a_new_remote_ref_in_full
  printf '\nLinking and permissions\n'
  run "safe_link never destroys anything" t_safe_link_never_destroys_anything
  run "secure_file tightens files, skips symlinks" t_secure_file_tightens_files_and_skips_symlinks
  run "netrc secured before early returns, token not leaked" t_netrc_is_secured_before_any_early_return_and_never_leaks_the_token
  run "goproxy netrc entry is not appended through a symlink" t_goproxy_netrc_is_not_appended_through_a_symlink
  run "setup secures .netrc on every platform" t_setup_secures_netrc_on_every_platform
  run "apt setup installs only missing tools, retries one at a time" t_apt_setup_installs_only_missing_tools_and_retries_one_at_a_time
  run "Homebrew installs only missing packages" t_macos_setup_installs_only_missing_packages
  run "preflight installs git/curl on Linux, points macOS to xcode" t_preflight_installs_missing_tools_on_linux_and_points_macos_to_xcode
  run "apt install without sudo access errors once, runs no apt" t_apt_install_reports_missing_sudo_access_without_running_apt
  printf '\nLocal wrappers\n'
  run "zsh wrapper keeps tool appends, follows a moved clone" t_zsh_wrapper_survives_tool_appends_and_a_moved_clone
  run "a block is not repointed to a second live clone" t_wrapper_is_not_repointed_to_a_second_live_clone
  run "legacy symlink: clean converted, dirty kept" t_zsh_wrapper_converts_a_clean_legacy_symlink_but_keeps_a_dirty_one
  run "foreign symlink kept, plain file backed up" t_zsh_wrapper_leaves_foreign_symlinks_and_backs_up_plain_files
  run "git wrapper: local over shared, tool writes stay local" t_git_wrapper_layers_local_over_shared_and_tools_write_locally
  run "git include path with # and ; is quoted" t_git_wrapper_quotes_clone_paths_with_comment_characters
  run "dangling links replaced, malformed markers protected" t_wrap_replaces_dangling_links_and_protects_malformed_files
  run "managed block refresh leaves the file intact when a step fails" t_managed_block_refresh_leaves_the_file_intact_when_a_step_fails
  run "managed block refresh works on a read-only file" t_managed_block_refresh_works_on_a_read_only_file
  run "git hooks respect a global hooksPath" t_enable_git_hooks_respects_a_global_hooks_path
  printf '\nPrivate overlay\n'
  run "overlay restores without overwriting, owner-only" t_private_overlay_restores_without_overwriting
  run "overlay restore skips paths behind symlinks" t_private_overlay_restore_skips_paths_behind_symlinks
  run "snapshot copies clean files, skips credentials" t_snapshot_copies_clean_files_and_skips_credentials
  run "snapshot keeps files a global ignore would hide" t_snapshot_keeps_files_that_a_global_ignore_would_hide
  run "snapshot appends to a gitignore without a trailing newline" t_snapshot_appends_to_a_gitignore_that_lacks_a_trailing_newline
  run "snapshot never writes through a symlinked .gitignore" t_snapshot_never_writes_through_a_symlinked_gitignore
  run "snapshot reports overlay files it did not refresh" t_snapshot_reports_overlay_files_it_did_not_refresh
  run "snapshot refuses an overlay inside the repo" t_snapshot_refuses_an_overlay_inside_the_public_repo
  run "snapshot never writes through symlinks in the overlay" t_snapshot_never_writes_through_symlinks_in_the_overlay
  printf '\nDoctor\n'
  run "doctor reports permissions, identity files, tool-written links" t_doctor_reports_loose_permissions_bad_identity_files_and_tool_written_links
  run "doctor tells another live clone from a gone one" t_doctor_tells_another_live_clone_from_a_gone_one
  printf '\nInstaller\n'
  run "macOS bootstraps missing Homebrew and reuses it on rerun" t_install_bootstraps_homebrew_and_reuses_it_on_rerun
  run "Homebrew bootstrap failures stop the install" t_install_stops_when_homebrew_bootstrap_fails
  run "end to end, second run changes nothing" t_install_end_to_end_and_second_run_changes_nothing
  run "macOS with everything present installs nothing, twice" t_install_on_macos_with_everything_present_installs_nothing
  run "retired links into this clone are removed, others kept" t_install_removes_retired_links_into_this_clone_only
  run "clean legacy symlinks are migrated" t_install_migrates_clean_legacy_symlinks
  run "dirty legacy symlink is left alone" t_install_leaves_a_dirty_legacy_symlink_alone
  run "links owned by another clone are not repointed" t_install_never_repoints_links_owned_by_another_clone
  run "failing package installs never block the install" t_install_survives_failing_package_installs
  run "a failed clone still enables hooks and links the rest" t_install_continues_after_a_failed_clone_and_still_enables_hooks
  run "hooks are enabled before a step that aborts" t_install_enables_hooks_before_a_step_that_aborts
  run "apt failures warn instead of aborting" t_apt_setup_warns_instead_of_aborting_when_apt_fails
  run "partial Oh My Zsh directory is repaired" t_oh_my_zsh_partial_directory_is_repaired_keeping_custom_content
  run "incomplete Spaceship directory moved aside, theme linked" t_spaceship_incomplete_directory_is_moved_aside_and_the_theme_is_linked
  run "theme installer installs shell themes, second run changes nothing" t_install_themes_installs_shell_themes_and_a_second_run_changes_nothing
  run "theme installer customizes the download, waits for the import, imports once" t_install_themes_customizes_the_download_waits_for_the_import_and_imports_once
  run "theme installer refuses a download that fails the pinned checksum" t_install_themes_refuses_a_download_that_does_not_match_the_pinned_checksum
  run "theme installer rerun finishes an interrupted default profile setup" t_install_themes_rerun_finishes_an_interrupted_default_profile_setup
  run "font check needs an actual font file" t_nerd_font_check_requires_a_font_file
  run "missing Neovim is a warning, not an abort" t_install_neovim_missing_is_a_warning_not_an_abort
  run "a symlinked Neovim config is left alone" t_install_neovim_leaves_a_symlinked_config_alone
  printf '\n%d passed, %d failed\n' "$PASSED" "$FAILED"
  (( FAILED == 0 ))
}

main "$@"
