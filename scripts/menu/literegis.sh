#!/usr/bin/env bash
set -euo pipefail

# ================= KONFIGURASI =================
GITHUB_TOKEN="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"
REPO_OWNER="kcepu877"
REPO_NAME="izin"
FILE_PATH="ip"
BRANCH="main"
# ===============================================

USERNAME="${1:-}"
BULAN="${2:-}"
IP="${3:-}"

if [[ -z "$USERNAME" || -z "$BULAN" || -z "$IP" ]]; then
    echo "gagal: argumen kurang (format: literegis <username> <bulan> <ip>)"
    exit 1
fi

if ! [[ "$BULAN" =~ ^[0-9]+$ ]] || [[ "$BULAN" -lt 1 ]]; then
    echo "gagal: durasi bulan harus angka positif"
    exit 1
fi

HARI=$((BULAN * 30))
EXP_DATE=$(date -d "+${HARI} days" +"%Y-%m-%d")
NEW_LINE="### ${USERNAME} ${EXP_DATE} ${IP}"

API_URL="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/contents/${FILE_PATH}?ref=${BRANCH}"
RESP=$(curl -sS -w "\n%{http_code}" \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "$API_URL")

HTTP_CODE=$(echo "$RESP" | tail -n1)
BODY=$(echo "$RESP" | sed '$d')

if [[ "$HTTP_CODE" != "200" ]]; then
    echo "gagal: gagal mengambil file dari GitHub (HTTP ${HTTP_CODE})"
    exit 1
fi

SHA=$(echo "$BODY" | jq -r '.sha')
CURRENT_CONTENT=$(echo "$BODY" | jq -r '.content' | tr -d '\n' | base64 -d)

# Cegah IP ganda
if printf "%s\n" "$CURRENT_CONTENT" | grep -qE "(^|[[:space:]])${IP}([[:space:]]|$)"; then
    echo "gagal: IP ${IP} sudah terdaftar"
    exit 1
fi

# Sisipkan setelah baris #BUYER RAM 2 (atau di paling bawah jika header tidak ada)
if printf "%s\n" "$CURRENT_CONTENT" | grep -q '^#BUYER RAM 2$'; then
    UPDATED_CONTENT=$(printf "%s\n" "$CURRENT_CONTENT" | awk -v line="$NEW_LINE" '
        { print }
        /^#BUYER RAM 2$/ { print line }
    ')
else
    UPDATED_CONTENT=$(printf "%s\n%s\n" "$CURRENT_CONTENT" "$NEW_LINE")
fi

ENCODED_CONTENT=$(printf "%s\n" "$UPDATED_CONTENT" | base64 -w 0)

PAYLOAD=$(jq -n \
    --arg msg "add ${USERNAME} (${IP}, exp ${EXP_DATE})" \
    --arg content "$ENCODED_CONTENT" \
    --arg sha "$SHA" \
    --arg branch "$BRANCH" \
    '{message: $msg, content: $content, sha: $sha, branch: $branch}')

PUT_RESP=$(curl -sS -w "\n%{http_code}" -X PUT \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -d "$PAYLOAD" \
    "https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/contents/${FILE_PATH}")

PUT_CODE=$(echo "$PUT_RESP" | tail -n1)

if [[ "$PUT_CODE" == "200" || "$PUT_CODE" == "201" ]]; then
    echo "Username : ${USERNAME}"
    echo "IP VPS   : ${IP}"
    echo "Durasi   : ${BULAN} Bulan (${HARI} Hari)"
    echo "Expired  : ${EXP_DATE}"
    echo "Status   : Terdaftar"
else
    echo "gagal: update GitHub gagal (HTTP ${PUT_CODE})"
    exit 1
fi
