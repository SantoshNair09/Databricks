#!/usr/bin/env bash
# Store (or rotate) the "new API" URL + PAT in AWS Secrets Manager.
#   - prompts for the PAT without echoing it
#   - tests it against the API first (prints HTTP status codes only)
#   - writes it via a 600-mode temp file that is deleted immediately
#     (AWS CLI v2 on macOS cannot read file:///dev/stdin)
# Usage: scripts/set-newapi-pat.sh [api_url]
#   default api_url: https://api.github.com/user
set -euo pipefail

API_URL="${1:-https://api.github.com/user}"
SECRET_ID="${SECRET_ID:-sandbox-newapi/ci}"
export AWS_PROFILE="${AWS_PROFILE:-default}" AWS_REGION="${AWS_REGION:-eu-west-1}"

read -rsp "Paste the PAT for ${API_URL} (input hidden): " PAT; echo
[[ -n "$PAT" ]] || { echo "Empty PAT, aborting." >&2; exit 1; }

echo "Testing the PAT..."
code=$(printf 'header = "Authorization: Bearer %s"\n' "$PAT" \
  | curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -K - "$API_URL" || echo "curl-error")
noauth=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 "$API_URL" || echo "curl-error")
echo "  with token:    $code"
echo "  without token: $noauth"
if [[ "$code" != "200" ]]; then
  read -rp "Token did not get 200. Store it anyway? [y/N] " ans
  [[ "$ans" == [yY] ]] || { unset PAT; echo "Not stored."; exit 1; }
fi

tmp=$(umask 077; mktemp)
trap 'rm -f "$tmp"' EXIT
jq -n --arg id "$SECRET_ID" --arg url "$API_URL" --arg t "$PAT" \
  '{SecretId:$id, SecretString:({api_url:$url, pat:$t}|tojson)}' > "$tmp"
unset PAT

version=$(aws secretsmanager put-secret-value --cli-input-json "file://$tmp" --query VersionId --output text)
rm -f "$tmp"
echo "Stored in ${SECRET_ID} (version ${version})."

echo "Check (key names and URL only):"
aws secretsmanager get-secret-value --secret-id "$SECRET_ID" --query SecretString --output text \
  | jq -c '{keys: keys, api_url, pat_is_placeholder: (.pat == "CHANGE_ME")}'
