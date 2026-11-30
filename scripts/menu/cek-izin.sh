#!/bin/bash

MYIP=$(curl -4 -sS --max-time 5 ipv4.icanhazip.com || curl -4 -sS --max-time 5 ifconfig.me)
if [ -z "$MYIP" ]; then
    MYIP=$(curl -6 -sS --max-time 5 ipv6.icanhazip.com || curl -6 -sS --max-time 5 ifconfig.me)
fi

if [ -z "$MYIP" ]; then
    echo -e "\e[91m[ERROR]\e[0m Gagal mendeteksi IP Publik VPS."
    exit 1
fi

IZIN_URL="https://raw.githubusercontent.com/kcepu877/izin/main/ip"
MATCH_LINES=$(curl -sS --max-time 10 "$IZIN_URL" | grep -F -w "$MYIP")

lock_cli() {
    clear
    echo -e "\e[91m====================================================\e[0m"
    echo -e "\e[93m               AKSES SCRIPT TERKUNCI                \e[0m"
    echo -e "\e[91m====================================================\e[0m"
    echo -e " IP VPS      : \e[96m$MYIP\e[0m"
    echo -e " Username    : \e[96m${username:-Tidak Terdaftar}\e[0m"
    echo -e " Status      : \e[91m$1\e[0m"
    echo -e " Expired     : \e[93m${valid:-N/A}\e[0m"
    echo -e "\e[91m----------------------------------------------------\e[0m"
    echo -e " Masa aktif script habis atau IP belum terdaftar."
    echo -e " Hubungi Admin untuk perpanjang / aktivasi:"
    echo -e " Telegram    : \e[92m@kcepu877\e[0m"
    echo -e " WhatsApp    : \e[92m087861167414\e[0m"
    echo -e "\e[91m====================================================\e[0m"
    exit 1
}

if [ -z "$MATCH_LINES" ]; then
    echo "" > /usr/bin/user
    echo "" > /usr/bin/e
    lock_cli "IP TIDAK TERDAFTAR"
fi

LAST_LINE=$(echo "$MATCH_LINES" | tail -n 1)
username=$(echo "$LAST_LINE" | awk '{for(i=1;i<=NF;i++) if($i=="###") {print $(i+1); exit}}')
valid=$(echo "$LAST_LINE" | awk '{for(i=1;i<=NF;i++) if($i=="###") {print $(i+2); exit}}')

echo "$username" > /usr/bin/user
echo "$valid" > /usr/bin/e

TODAY_SEC=$(date -d "$(date +%Y-%m-%d)" +%s)
YEAR_PART=$(echo "$valid" | cut -d'-' -f1)
if [ "$YEAR_PART" -ge 3000 ] 2>/dev/null; then
    echo "Lifetime" > /usr/bin/sisa_hari
    exit 0
fi

EXP_SEC=$(date -d "$valid" +%s 2>/dev/null)
if [ -z "$EXP_SEC" ]; then
    lock_cli "FORMAT TANGGAL INVALID"
fi

if [ "$TODAY_SEC" -gt "$EXP_SEC" ]; then
    lock_cli "MASA AKTIF EXPIRED"
fi

SISA_HARI=$(( (EXP_SEC - TODAY_SEC) / 86400 ))
echo "$SISA_HARI Hari" > /usr/bin/sisa_hari
