#!/bin/bash
# pb.sh script.ps1 [timeout]: runs a short PowerShell script on the computer $EQUIPO, ASCII output.
B=$( (echo '$ProgressPreference="SilentlyContinue"'; cat "$1") | iconv -t UTF-16LE | base64 | tr -d '\r\n')
timeout "${2:-60}" ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 "$EQUIPO" "powershell -NoProfile -EncodedCommand $B" 2>&1 | LC_ALL=C tr -cd '\11\12\40-\176' | grep -v CLIXML
