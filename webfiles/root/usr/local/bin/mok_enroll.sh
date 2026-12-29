#!/usr/bin/bash
# Enroll the Wavelet MOK so deployment-signed kernel modules (DeckLink and
# anything else we sign with the bench key) load under Secure Boot.
#
#   /var/lib/blackmagic/MOK.der  - the bench MOK certificate (ignition)
#   /etc/wavelet.conf            - MOK_PASSWORD, from the installer conf
#
# N.B: The MokManager confirmation at next boot needs MOK_PASSWORD typed once per machine!
# A missed prompt re-appears on every boot until enrolled, so it cannot be silently skipped.
set -u
set -o pipefail

MOK="/var/lib/blackmagic/MOK.der"
WAVELET_CONF="/etc/wavelet.conf"

log(){ echo "[mok-enroll] $*"; }

command -v mokutil >/dev/null 2>&1 || {
	# Failure expected on first boot
	log "mokutil missing - expected on first boot (pre-overlay); will retry next boot"
	exit 0
}
[[ -f "$MOK" ]] || { log "no MOK at $MOK - skipping"; exit 0; }
if ! mokutil --sb-state 2>/dev/null | grep -q "SecureBoot enabled"; then
	log "############################################################"
	log "# Secure Boot is DISABLED in firmware - the MokManager     #"
	log "# enrollment prompt will not appear.  Enable Secure Boot   #"
	log "# in UEFI setup, or accept that modules must be unsigned.  #"
	log "############################################################"
	exit 0
fi
if mokutil --list-enrolled 2>/dev/null | grep -qi "wavelet"; then
	log "already enrolled - done"
	exit 0
fi
if mokutil --list-pending 2>/dev/null | grep -qi "wavelet"; then
	log "enrollment already pending - confirm in MokManager at next boot"
	exit 0
fi
if ! grep -q '^MOK_PASSWORD=' "$WAVELET_CONF" 2>/dev/null; then
	log "MOK_PASSWORD not defined in $WAVELET_CONF - cannot enroll"
	exit 1
fi
# shellcheck disable=SC1090
source "$WAVELET_CONF"

if [[ -z "${MOK_PASSWORD:-}" ]]; then
	log "MOK_PASSWORD empty after sourcing $WAVELET_CONF - cannot enroll"
	exit 1
fi

log "importing MOK ( MokManager will prompt for the wavelet.conf MOK_PASSWORD at next boot )"
printf '%s\n%s\n' "$MOK_PASSWORD" "$MOK_PASSWORD" | mokutil --import "$MOK" \
	|| { log "import failed"; exit 1; }
log "enrollment pending - confirm in MokManager at next boot"
exit 0