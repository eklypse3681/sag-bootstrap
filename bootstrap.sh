#!/bin/bash
#
# Turns a freshly set-up Mac into a remotely manageable endpoint
# (name + SSH keys + Tailscale), ready for the fleet-management tool.
# The macOS counterpart of bootstrap.ps1.
#
# Safe to host publicly: contains no secrets of any kind.
# Idempotent: re-running is a no-op on an already-configured Mac.
# Non-destructive: never creates, removes or modifies user accounts, never touches
# the firewall, never enables or alters FileVault (fleet does that, with escrow).
#
# Usage, on the Mac, from an administrator account:
#
#   curl -fsSL https://raw.githubusercontent.com/eklypse3681/sag-bootstrap/main/bootstrap.sh | sudo TAILSCALE_AUTH_KEY="tskey-auth-..." bash -s -- --name sag-mba-206
#
# The Tailscale auth key comes from TAILSCALE_AUTH_KEY, as with bootstrap.ps1. Use a
# TAGGED, pre-approved key. Without one, Tailscale is installed but not enrolled.
# It also turns on Remote Login and Screen Sharing for administrators. Run it at
# the Mac: macOS asks a person to approve Tailscale's system extension and VPN
# configuration the first time.
#
# Options:
#   --name <host>        set the computer name (ComputerName, HostName, LocalHostName)
#   --break-glass <user> expected break-glass admin (default SAGAdmin); checked only
#   --skip-tailscale     do not install or enroll Tailscale

set -u
umask 022

NAME=""
BREAK_GLASS="SAGAdmin"
SKIP_TS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="${2:-}"; shift 2 ;;
    --break-glass) BREAK_GLASS="${2:-}"; shift 2 ;;
    --skip-tailscale) SKIP_TS=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# Public keys authorised for administrator SSH logins. Public keys are not secrets;
# the matching private keys never appear here. Remove a line to revoke.
ADMIN_KEYS=(
  'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0TpmF5dPBfC51vncqilL0rN/54+gRDklptfFWoikh steve@sag-fleet'
)
# The fleet's SSH identities. They get passwordless sudo, as fleetadmin's SSH
# session is already elevated on Windows; nobody else does.
SUDO_USERS=("$BREAK_GLASS" "fleetadmin")

TS_PKG_URL="https://pkgs.tailscale.com/stable/Tailscale-latest-macos.pkg"
TS_SIGNER="Developer ID Installer: Tailscale Inc."
TS_CLI="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
KEYS_FILE="/etc/ssh/clinicfleet_admin_keys"
SSHD_DROPIN="/etc/ssh/sshd_config.d/100-clinicfleet.conf"
SUDOERS_FILE="/etc/sudoers.d/clinicfleet"
LOG_DIR="/Library/Logs/ClinicFleet"
LOG="$LOG_DIR/bootstrap.log"

FAILURES=()
declare -a SUMMARY_K SUMMARY_V
summary() { SUMMARY_K+=("$1"); SUMMARY_V+=("$2"); }

mkdir -p "$LOG_DIR"
log() {  # level message
  local line; line="$(date '+%Y-%m-%d %H:%M:%S') [$(printf '%-5s' "$1")] $2"
  echo "$line"; echo "$line" >> "$LOG"
}
step() { log STEP "== $1"; }
fail() { log ERROR "$1"; FAILURES+=("$2"); }

# ------------------------------------------------------------------ preflight

log INFO "================================================================"
log INFO "ClinicFleet bootstrap starting (user: ${SUDO_USER:-root})"
if [ "$(id -u)" -ne 0 ]; then echo "Run with sudo (see the usage line at the top)." >&2; exit 1; fi
log OK "Running as root."
log OK "macOS $(sw_vers -productVersion) ($(uname -m))."
if curl -fsS --max-time 10 -o /dev/null https://pkgs.tailscale.com; then log OK "Internet connectivity confirmed."
else log WARN "Could not reach pkgs.tailscale.com; Tailscale install will likely fail."; fi
summary "macOS" "$(sw_vers -productVersion)"

# -------------------------------------------------- 1. administrators (audit)

step "Local administrators (read-only audit)"
for u in $(dscl . -read /Groups/admin GroupMembership 2>/dev/null | cut -d: -f2-); do
  log INFO "  admin: $u"
done
if id "$BREAK_GLASS" >/dev/null 2>&1; then
  if dseditgroup -o checkmember -m "$BREAK_GLASS" admin 2>/dev/null | grep -q '^yes'; then
    tok=$(sysadminctl -secureTokenStatus "$BREAK_GLASS" 2>&1 | grep -o 'ENABLED\|DISABLED' | head -1)
    log OK "Break-glass account '$BREAK_GLASS': administrator, secure token ${tok:-unknown}; untouched."
    [ "$tok" = "ENABLED" ] || log WARN "Without a secure token, fleet cannot create FileVault users or turn FileVault on."
    summary "Break-glass" "$BREAK_GLASS (admin, secure token ${tok:-unknown})"
  else
    fail "'$BREAK_GLASS' exists but is not an administrator." "break-glass"
    summary "Break-glass" "$BREAK_GLASS NOT ADMIN"
  fi
else
  fail "Break-glass account '$BREAK_GLASS' does not exist. Create it in Setup Assistant (first account)." "break-glass"
  summary "Break-glass" "MISSING"
fi

# ------------------------------------------------------------- 2. computer name

step "Computer name"
if [ -n "$NAME" ]; then
  if ! printf '%s' "$NAME" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'; then
    fail "'$NAME' is not a valid hostname (letters, digits and hyphens)." "name"
  else
    scutil --set ComputerName "$NAME"; scutil --set HostName "$NAME"; scutil --set LocalHostName "$NAME"
    log OK "Computer name set to '$NAME'."
  fi
fi
CURRENT=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
log OK "Machine name: '$CURRENT'."
summary "Machine" "$CURRENT"

# --------------------------------------------------- 3. remote login & sharing

step "Remote Login and Screen Sharing"
# A service counts as on only when something is listening on its port; launchd
# owns both sockets, so this is true whether or not a session is active.
listening() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }

# Limit a service to administrators: macOS allows everyone unless the service's
# com.apple.access_* group exists, so create it and nest the admin group in it.
# Equivalent to "Allow access for: Administrators" in System Settings.
admins_only() {  # group
  dseditgroup -o read "$1" >/dev/null 2>&1 || dseditgroup -o create -q "$1" >/dev/null 2>&1
  dseditgroup -o checkmember -m admin "$1" 2>/dev/null | grep -q '^yes' ||
    dseditgroup -o edit -a admin -t group "$1" >/dev/null 2>&1
}

# Remote Login. systemsetup needs Full Disk Access for the calling app on current
# macOS, so launchd is tried as well.
admins_only com.apple.access_ssh
if ! listening 22; then
  systemsetup -f -setremotelogin on >/dev/null 2>&1 || true
  if ! listening 22; then
    launchctl enable system/com.openssh.sshd >/dev/null 2>&1 || true
    launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist >/dev/null 2>&1 || true
  fi
  sleep 2
fi
if listening 22; then
  log OK "Remote Login (SSH) is on, for administrators."; summary "SSH" "On (administrators)"
else
  fail "Could not turn on Remote Login. Give Terminal Full Disk Access (Privacy & Security) and re-run, or turn it on in System Settings > General > Sharing." "ssh"
  summary "SSH" "OFF"
fi

# Screen Sharing (VNC, port 5900): the Mac equivalent of Remote Desktop.
admins_only com.apple.access_screensharing
if ! listening 5900; then
  launchctl enable system/com.apple.screensharing >/dev/null 2>&1 || true
  launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist >/dev/null 2>&1 || true
  sleep 2
fi
if listening 5900; then
  log OK "Screen Sharing is on, for administrators."; summary "Screen Sharing" "On (administrators)"
else
  fail "Could not turn on Screen Sharing. Turn it on in System Settings > General > Sharing." "screen sharing"
  summary "Screen Sharing" "OFF"
fi

# ----------------------------------------------------------- 4. admin SSH keys

step "Administrator SSH keys"
# One shared key file for every member of the admin group - the same model as
# Windows' administrators_authorized_keys - added alongside each user's own file.
touch "$KEYS_FILE"
added=0
for k in "${ADMIN_KEYS[@]}"; do
  fp=$(printf '%s' "$k" | awk '{print $1" "$2}')
  if ! awk '{print $1" "$2}' "$KEYS_FILE" | grep -qxF "$fp"; then echo "$k" >> "$KEYS_FILE"; added=$((added+1)); fi
done
chown root:wheel "$KEYS_FILE"; chmod 644 "$KEYS_FILE"
[ $added -gt 0 ] && log OK "Authorised $added new administrator key(s)." || log OK "Administrator keys already authorised."

if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*' /etc/ssh/sshd_config; then
  fail "/etc/ssh/sshd_config does not include sshd_config.d; key logins will not work." "ssh keys"
else
  tmp=$(mktemp)
  cat > "$tmp" <<EOF
# Managed by the ClinicFleet bootstrap. Administrators also accept the fleet keys.
Match Group admin
    AuthorizedKeysFile .ssh/authorized_keys $KEYS_FILE
# Close the block so nothing after this include is scoped to it.
Match all
EOF
  if cmp -s "$tmp" "$SSHD_DROPIN" 2>/dev/null; then rm -f "$tmp"; log OK "sshd rule already in place."
  else
    cp "$SSHD_DROPIN" "$SSHD_DROPIN.bak" 2>/dev/null || true
    install -o root -g wheel -m 644 "$tmp" "$SSHD_DROPIN"; rm -f "$tmp"
    if /usr/sbin/sshd -t 2>/dev/null; then log OK "sshd rule installed and validated."
    else
      # Never leave sshd unable to start: roll back.
      if [ -f "$SSHD_DROPIN.bak" ]; then mv "$SSHD_DROPIN.bak" "$SSHD_DROPIN"; else rm -f "$SSHD_DROPIN"; fi
      fail "sshd rejected the new rule; rolled back." "ssh keys"
    fi
  fi
  rm -f "$SSHD_DROPIN.bak"
fi
summary "SSH admin keys" "$(grep -c . "$KEYS_FILE") authorised"

# ------------------------------------------------------------ 5. sudo for fleet

step "Passwordless sudo for the fleet accounts"
tmp=$(mktemp)
{
  echo "# Managed by the ClinicFleet bootstrap. Fleet runs every change through sudo -n."
  for u in "${SUDO_USERS[@]}"; do echo "$u ALL=(ALL) NOPASSWD: ALL"; done
} > "$tmp"
if visudo -cf "$tmp" >/dev/null 2>&1; then
  install -o root -g wheel -m 440 "$tmp" "$SUDOERS_FILE"
  log OK "sudo rule installed for: ${SUDO_USERS[*]}."
  summary "Fleet sudo" "${SUDO_USERS[*]}"
else
  fail "Generated sudoers rule failed validation; not installed." "sudo"
  summary "Fleet sudo" "FAILED"
fi
rm -f "$tmp"

# --------------------------------------------------------------- 6. Tailscale

step "Tailscale"
if [ $SKIP_TS -eq 1 ]; then
  log INFO "Skipped (--skip-tailscale)."; summary "Tailscale" "Skipped"
else
  if [ ! -x "$TS_CLI" ]; then
    pkg=$(mktemp -d)/tailscale.pkg
    log INFO "Downloading the standalone Tailscale package..."
    if curl -fsSL --retry 3 -o "$pkg" "$TS_PKG_URL"; then
      sig=$(pkgutil --check-signature "$pkg" 2>&1)
      if printf '%s' "$sig" | grep -q "Status: signed" && printf '%s' "$sig" | grep -qF "$TS_SIGNER"; then
        installer -pkg "$pkg" -target / >/dev/null 2>&1 && log OK "Tailscale installed." || fail "Tailscale installer failed." "tailscale"
      else
        fail "Tailscale package signature did not match '$TS_SIGNER'; not installed." "tailscale"
      fi
    else
      fail "Could not download Tailscale." "tailscale"
    fi
    rm -rf "$(dirname "$pkg")"
  else
    log OK "Tailscale already installed."
  fi

  if [ -x "$TS_CLI" ]; then
    # The app has to run once so macOS asks for the system extension and VPN approval.
    # Opened in the signed-in user's GUI session; as root it would have no screen.
    if [ -n "${SUDO_USER:-}" ]; then launchctl asuser "$(id -u "$SUDO_USER")" sudo -u "$SUDO_USER" open -a Tailscale 2>/dev/null || true
    else open -a Tailscale 2>/dev/null || true; fi
    for i in $(seq 1 60); do "$TS_CLI" status >/dev/null 2>&1 && break
      state=$("$TS_CLI" status --json 2>/dev/null | grep -o '"BackendState": *"[A-Za-z]*"' | cut -d'"' -f4)
      [ "$state" = "NeedsLogin" ] && break
      [ "$i" = 1 ] && log INFO "Waiting for Tailscale. Approve the system extension (System Settings > Privacy & Security) and the VPN configuration if asked..."
      sleep 5
    done

    if "$TS_CLI" status >/dev/null 2>&1; then
      log OK "Already enrolled in a tailnet; not re-authenticating."
    else
      KEY="${TAILSCALE_AUTH_KEY:-}"
      if [ -n "$KEY" ]; then
        # Handed over as a file, deleted straight away, so the key never appears in
        # the process list or this log.
        kf=$(mktemp); chmod 600 "$kf"; printf '%s' "$KEY" > "$kf"; KEY=""
        if "$TS_CLI" up --auth-key="file:$kf" --hostname="$CURRENT" >/dev/null 2>&1; then log OK "Enrolled."
        else fail "tailscale up failed (expired or revoked key?)." "tailscale"; fi
        rm -P "$kf" 2>/dev/null || rm -f "$kf"
      else
        log WARN "TAILSCALE_AUTH_KEY not set; enrol later with: $TS_CLI up"
      fi
    fi

    ip=$("$TS_CLI" ip -4 2>/dev/null | head -1)
    tags=$("$TS_CLI" status --self --json 2>/dev/null | tr -d '\n ' | grep -o '"Tags":\[[^]]*\]' | head -1 | sed 's/"Tags"://; s/[]["]//g')
    summary "Tailscale" "$([ -n "$ip" ] && echo Running || echo 'Not connected')"
    summary "Tailscale IP" "${ip:--}"
    summary "Tailscale tags" "${tags:--}"
    if [ -n "$ip" ] && [ -z "$tags" ]; then
      log WARN "Node is user-owned, not tagged: its key will expire and the fleet ACLs will not match it."
    fi
  fi
fi

# ------------------------------------------------------------------ 7. power

step "Power settings (AC only)"
pmset -c sleep 0 disksleep 0 >/dev/null 2>&1 && log OK "On AC power: system sleep disabled; display sleep unchanged." \
  || log WARN "pmset failed."
log INFO "Revert with: pmset -c sleep 10 disksleep 10"
summary "Power" "No sleep on AC"

# --------------------------------------------------------- 8. FileVault (report)

step "FileVault (report only)"
fv=$(fdesetup status 2>/dev/null | head -1)
log INFO "  $fv"
log INFO "FileVault not modified (fleet turns it on and escrows the recovery key)."
summary "FileVault" "${fv:-unknown}"

# ------------------------------------------------------------------- summary

echo
log INFO "----------------------------------------------------------------"
log STEP "BOOTSTRAP SUMMARY"
for i in "${!SUMMARY_K[@]}"; do log INFO "$(printf '%-16s %s' "${SUMMARY_K[$i]}:" "${SUMMARY_V[$i]}")"; done
log INFO "$(printf '%-16s %s' 'Log:' "$LOG")"
log INFO "----------------------------------------------------------------"
if [ ${#FAILURES[@]} -gt 0 ]; then
  log ERROR "Completed with errors in: $(IFS=,; echo "${FAILURES[*]}")"
  exit 1
fi
log OK "Completed."
