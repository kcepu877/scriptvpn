#!/usr/bin/env bash
set -euo pipefail

# ================= KONFIGURASI =================
GITHUB_TOKEN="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"
REPO_OWNER="kcepu877"
REPO_NAME="izin"
FILE_PATH="ip"
BRANCH="main"
# ===============================================

IP="${1:-}"
HARI="${2:-}"

if [[ -z "$IP" || -z "$HARI" ]]; then
    echo "gagal: argumen kurang (format: liteextend <ip> <jumlah_hari>)"
    exit 1
fi

if ! [[ "$HARI" =~ ^[0-9]+$ ]] || [[ "$HARI" -lt 1 ]]; then
    echo "gagal: jumlah hari harus angka positif"
    exit 1
fi

if [[ -z "$GITHUB_TOKEN" || "$GITHUB_TOKEN" == "ghp_TOKEN_KLASIK_KAMU" ]]; then
    echo "gagal: GITHUB_TOKEN belum diatur"
    exit 1
fi

API_URL="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/contents/${FILE_PATH}?ref=${BRANCH}"
RESP=$(curl -sS -w "\n%{http_code}" \
    -H "Authorization: token ${GITHUB_TOKEN}" \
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

# Cari baris yang cocok dengan IP (hindari match sebagian seperti .171 vs .1710)
MATCH_LINE=$(printf "%s\n" "$CURRENT_CONTENT" | grep -E "(^|[[:space:]])${IP}([[:space:]]|$)" | head -n 1 || true)

if [[ -z "$MATCH_LINE" ]]; then
    echo "gagal: IP ${IP} tidak ditemukan di daftar"
    exit 1
fi

# Ekstrak tanggal YYYY-MM-DD bila ada
OLD_DATE=$(printf "%s\n" "$MATCH_LINE" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -n 1 || true)
TODAY=$(date +"%Y-%m-%d")
TODAY_EPOCH=$(date -d "$TODAY" +%s)

if [[ -n "$OLD_DATE" ]] && OLD_EPOCH=$(date -d "$OLD_DATE" +%s 2>/dev/null); then
    if [[ "$OLD_EPOCH" -ge "$TODAY_EPOCH" ]]; then
        BASE_DATE="$OLD_DATE"
    else
        BASE_DATE="$TODAY"
    fi
else
    BASE_DATE="$TODAY"
fi

NEW_DATE=$(date -d "${BASE_DATE} +${HARI} days" +"%Y-%m-%d")

# Ganti tanggal lama di baris yang cocok; jika belum ada format tanggal, sisipkan sebelum IP
if [[ -n "$OLD_DATE" ]]; then
    NEW_LINE="${MATCH_LINE/$OLD_DATE/$NEW_DATE}"
else
    NEW_LINE="${MATCH_LINE/ $IP/ ${NEW_DATE} ${IP}}"
fi

UPDATED_CONTENT=$(printf "%s\n" "$CURRENT_CONTENT" | awk -v old="$MATCH_LINE" -v nw="$NEW_LINE" '
    !done && $0 == old { print nw; done=1; next }
    { print }
')

ENCODED_CONTENT=$(printf "%s\n" "$UPDATED_CONTENT" | base64 -w 0)

PAYLOAD=$(jq -n \
    --arg msg "extend ${IP} (+${HARI}d -> ${NEW_DATE})" \
    --arg content "$ENCODED_CONTENT" \
    --arg sha "$SHA" \
    --arg branch "$BRANCH" \
    '{message: $msg, content: $content, sha: $sha, branch: $branch}')

PUT_RESP=$(curl -sS -w "\n%{http_code}" -X PUT \
    -H "Authorization: token ${GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -d "$PAYLOAD" \
    "https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/contents/${FILE_PATH}")

PUT_CODE=$(echo "$PUT_RESP" | tail -n1)

if [[ "$PUT_CODE" == "200" || "$PUT_CODE" == "201" ]]; then
    echo "IP VPS      : ${IP}"
    echo "Tambahan    : ${HARI} Hari"
    echo "Expired Baru: ${NEW_DATE}"
    echo "Status      : Diperpanjang"
else
    echo "gagal: update GitHub gagal (HTTP ${PUT_CODE})"
    exit 1
fi
