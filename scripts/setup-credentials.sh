#!/usr/bin/env bash
# Create (or rotate) the backup IAM user's access key and store it in the macOS
# login Keychain. The secret only ever lives in shell variables and the
# Keychain: never on disk, never in CloudFormation, never on a command line.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_macos
require_aws_cli
load_config
load_state
require_admin_login

new_key_works() {
  # Run in a subshell so the env vars don't leak into this script.
  ( unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SESSION_TOKEN
    export AWS_ACCESS_KEY_ID="$1" AWS_SECRET_ACCESS_KEY="$2" AWS_REGION="$REGION"
    aws sts get-caller-identity --query Arn --output text 2>/dev/null )
}

info "Checking existing access keys for $(bold "$BACKUP_USER")"
# Oldest first.
old_keys="$(aws_admin iam list-access-keys --user-name "$BACKUP_USER" \
  --query 'sort_by(AccessKeyMetadata,&CreateDate)[].AccessKeyId' --output text)"
old_keys="${old_keys//None/}"
# shellcheck disable=SC2206  # word splitting on whitespace is intended
old_arr=($old_keys)

if (( ${#old_arr[@]} >= 2 )); then
  # IAM allows at most 2 keys per user; make room by removing the oldest.
  warn "User already has 2 keys; deleting the oldest (${old_arr[0]}) to make room."
  aws_admin iam delete-access-key --user-name "$BACKUP_USER" --access-key-id "${old_arr[0]}"
  old_arr=("${old_arr[@]:1}")
fi

info "Creating a new access key"
out="$(aws_admin iam create-access-key --user-name "$BACKUP_USER" \
  --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text)"
key_id="${out%%$'\t'*}"
secret="${out#*$'\t'}"
unset out
[[ -n "$key_id" && -n "$secret" && "$key_id" != "$secret" ]] || die "Unexpected create-access-key output."

keychain_put access-key-id "$key_id"
keychain_put secret-access-key "$secret"
ok "Stored key $key_id in the login Keychain (service '$KEYCHAIN_SERVICE')"

info "Waiting for the new key to become active (IAM is eventually consistent)"
arn=""
for _ in $(seq 1 20); do
  if arn="$(new_key_works "$key_id" "$secret")" && [[ -n "$arn" ]]; then break; fi
  sleep 3
done
unset secret
[[ -n "$arn" ]] || die "New key did not become usable within 60s. Old keys were kept; re-run 'make credentials'."
ok "Key works: $arn"

for k in ${old_arr[@]+"${old_arr[@]}"}; do
  aws_admin iam delete-access-key --user-name "$BACKUP_USER" --access-key-id "$k"
  ok "Deleted old key $k"
done
