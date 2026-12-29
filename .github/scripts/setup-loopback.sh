#!/usr/bin/env bash
# Give a GitHub-hosted macOS runner an audio path quill can record.
#
# Hosted runners are VMs with no audio hardware. BlackHole is a virtual
# loopback device: whatever is played to its output comes back on its input.
# With it as both the default output and the default input, one afplay lands
# on both quill tracks — the system tap hears it as output, the mic engine
# hears it as input — which is exactly the shape the alignment check needs.
#
# Then grant quill microphone and system-audio-capture consent in TCC, since
# there is nobody to click the prompts. That only works where SIP is off (the
# TCC databases are SIP-protected); where it is on, the grants fail and the
# recording checks report silence instead of passing quietly.
#
# Usage: setup-loopback.sh /path/to/quill
set -euo pipefail

QUILL_BIN="$1"

echo "::group::Install BlackHole and SwitchAudioSource"
brew install --cask blackhole-2ch
# A second loopback for the device-switching check (#8). Optional: that check
# skips with a warning without it.
brew install --cask blackhole-16ch || echo "::warning::blackhole-16ch didn't install"
brew install switchaudio-osx
# coreaudiod only loads HAL plug-ins at start.
sudo killall coreaudiod || true
for _ in $(seq 1 20); do
  SwitchAudioSource -a -t output 2>/dev/null | grep -q "BlackHole 2ch" && break
  sleep 1
done
echo "::endgroup::"

echo "::group::Route default input and output through BlackHole"
SwitchAudioSource -a
SwitchAudioSource -t output -s "BlackHole 2ch"
SwitchAudioSource -t system -s "BlackHole 2ch" || true
SwitchAudioSource -t input -s "BlackHole 2ch"
echo "output: $(SwitchAudioSource -c -t output)"
echo "input:  $(SwitchAudioSource -c -t input)"
echo "::endgroup::"

echo "::group::TCC consent for quill"
csrutil status || true
now=$(date +%s)
user_db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
system_db="/Library/Application Support/com.apple.TCC/TCC.db"
# The client TCC attributes capture to can be quill itself or the process
# that launched it (the shell, the runner), so grant all of them.
# The image already grants the microphone to the runner's own agents; the
# same list gets system-audio capture.
clients=("$QUILL_BIN" /bin/bash /bin/zsh /bin/sh
  /usr/local/opt/runner/provisioner/provisioner /usr/local/opt/runner/runprovisioner.sh
  /opt/hca/hosted-compute-agent /opt/hca/start_hca.sh)
for service in kTCCServiceMicrophone kTCCServiceAudioCapture; do
  for client in "${clients[@]}"; do
    for db in "$user_db" "$system_db"; do
      sudo sqlite3 "$db" "INSERT OR REPLACE INTO access
        (service, client, client_type, auth_value, auth_reason, auth_version,
         indirect_object_identifier, flags, last_modified)
        VALUES ('$service', '$client', 1, 2, 4, 1, 'UNUSED', 0, $now);" \
        2>&1 | sed "s|^|  $db: |" || true
    done
  done
done
# tccd caches decisions; restart it so the new rows are read.
sudo killall tccd || true
killall tccd || true
for db in "$user_db" "$system_db"; do
  echo "$db:"
  sudo sqlite3 "$db" "SELECT service, client, auth_value FROM access
    WHERE service IN ('kTCCServiceMicrophone', 'kTCCServiceAudioCapture');" 2>&1 \
    | sed 's/^/  /' || true
done
echo "::endgroup::"
