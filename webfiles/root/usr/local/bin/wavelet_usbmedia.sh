#!/bin/bash
# USB media mount manager
#
# This script runs strictly as a system-side rootful service:
#	wavelet-usbmedia@.service / wavelet-usbmedia-cleanup@.service)
# 	from udev 81-wavelet-loopmedia.rules.
#
# PUBLIC-SETTING HARDENING:
#   -	Only an allowlist of filesystems is ever mounted (vfat/exfat).
#   	Anything else is refused before touching the kernel driver.
#		The wavelet user is still poked so userland can health-report
#		the refusal in the UI.
#   -	Mounts are ro,nodev,noexec,nosuid,strictatime.
#   	No device nodes, no execution, no setuid, no atime writes.
#   -	The mount lifetime is bounded
#   	the mount unit blocks on the userland processing unit and the service's ExecStopPost always releases the mount,
#		even if processing fails or the unit is killed on timeout.  A hostile
# 		filesystem image is only engaged by the kernel while actively scanning.
#
# Usage:
#	wavelet_usbmedia.sh mount    <sdXX>
#	wavelet_usbmedia.sh release  <sdXX>
#	wavelet_usbmedia.sh cleanup  <sdXX>
# where sdXX is the kernel name for the drive partition/device (i.e sda1)

set -u

MOUNT_BASE="/run/media/wavelet"
# State markers for mounts created here
MARKER_DIR="/run/wavelet-usbmedia"
WAVELET_USER="wavelet"
WAVELET_UID=1337
WAVELET_GID=1337

# Filesystem allowlist
# These are the formats a public venue would realistically hand us on a USB stick, and is deliberately restrictive.
USBMEDIA_FSTYPES_ALLOWED="vfat exfat"

usbmedia_log(){
	# Journal-only logger
	echo "usbmedia: $*"
}

usbmedia_find_mount(){
	# Echo the mount point under MOUNT_BASE backed by /dev/$1
	local kname="$1" candidate src
	for candidate in "$MOUNT_BASE"/*; do
		[[ -d "$candidate" ]] || continue
		src="$(findmnt -rn -o SOURCE --target "$candidate" 2>/dev/null | head -1)"
		if [[ "$(basename "${src:-/dev/null}")" == "$kname" ]]; then
			echo "$candidate"
			return 0
		fi
	done
	return 1
}

usbmedia_release(){
	# Release USB media
	local kname="$1" force="${2:-}" mpoint marker
	mpoint="$(usbmedia_find_mount "$kname")" || { rm -f "$MARKER_DIR/$kname" 2>/dev/null; return 0; }
	if [[ -z "$force" && ! -e "$MARKER_DIR/$kname" ]]; then
		usbmedia_log "not releasing $mpoint ($kname): mount was not created by wavelet_usbmedia."
		return 0
	fi
	# Lazy unmount so a stuck read on hostile/disappearing media cannot wedge systemd.
	umount -l "$mpoint" 2>/dev/null || true
	rmdir "$mpoint" 2>/dev/null || true
	rm -f "$MARKER_DIR/$kname" 2>/dev/null || true
	usbmedia_log "released $mpoint ($kname)."
}

usbmedia_mount(){
	local kname="$1"
	local devnode="/dev/${kname}"
	local fstype label uuid mpoint
	[[ -b "$devnode" ]] || { usbmedia_log "$devnode is not a block device, noop."; return 0; }
	# If the system already mounted it some other way, do not double-mount
	local existing; existing="$(findmnt -rn -S "$devnode" -o TARGET 2>/dev/null | head -1)"
	if [[ -n "$existing" ]]; then
		usbmedia_log "$devnode already mounted at $existing (not by us), skipping."
		return 0
	fi
	fstype="$(lsblk -no FSTYPE "$devnode" 2>/dev/null | tr -d ' ')"
	# Filesystem allowlist guard
	if [[ -z "$fstype" ]] || ! grep -qw -- "$fstype" <<<"$USBMEDIA_FSTYPES_ALLOWED"; then
		usbmedia_log "REFUSED: $devnode filesystem '${fstype:-none}' is not in allowlist [$USBMEDIA_FSTYPES_ALLOWED], not mounting."
		# Still poke userland so the refusal shows up as a UI health event.
		runuser -u "$WAVELET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${WAVELET_UID}" \
			systemctl --user start "wavelet_loopmedia@${kname}.service" \
			|| true
		return 0
	fi
	label="$(lsblk -no LABEL "$devnode" 2>/dev/null | tr -d ' ')"
	uuid="$(lsblk -no UUID "$devnode" 2>/dev/null | tr -d ' ')"
	[[ -n "$label" ]] || label="$uuid"
	if [[ -z "$label" ]]; then
		usbmedia_log "REFUSED: $devnode has no label or UUID, cannot place under $MOUNT_BASE, noop."
		runuser -u "$WAVELET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${WAVELET_UID}" \
			systemctl --user start "wavelet_loopmedia@${kname}.service" \
			|| true
		return 0
	fi
	mpoint="${MOUNT_BASE}/${label}"
	install -d -m 755 "$mpoint"
	# Read-only, no device nodes, no execution, no setuid, no atime writes.
	# wavelet/1337 owns the files so userland can copy/scan without root.
	if ! mount -t "$fstype" -o "ro,nodev,noexec,nosuid,strictatime,uid=${WAVELET_UID},gid=${WAVELET_GID},fmask=0137,dmask=0077" \
		"$devnode" "$mpoint"; then
		usbmedia_log "REFUSED: kernel mount of $devnode ($fstype) failed, noop."
		rmdir "$mpoint" 2>/dev/null || true
		runuser -u "$WAVELET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${WAVELET_UID}" \
			systemctl --user start "wavelet_loopmedia@${kname}.service" \
			|| true
		return 0
	fi
	install -d -m 755 "$MARKER_DIR"
	touch "$MARKER_DIR/$kname"
	usbmedia_log "mounted $devnode ($fstype) at $mpoint (ro,noexec,nodev,nosuid)."
	# Userland handles copy-to-RAM, clamscan, ffprobe, etcd registration.
	# `systemctl start` blocks until the user unit's job completes
	runuser -u "$WAVELET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${WAVELET_UID}" \
		systemctl --user start "wavelet_loopmedia@${kname}.service" \
		|| usbmedia_log "warning - userland processing unit failed for $kname (NOOP policy, mount will be released)."
}

usbmedia_cleanup(){
	# Deregister in userland first (etcd cleanup), then release the mount the system side created.
	local kname="$1"
	runuser -u "$WAVELET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${WAVELET_UID}" \
		systemctl --user start "wavelet_loopmedia_delete@${kname}.service" \
		|| usbmedia_log "warning - failed to poke wavelet delete unit for $kname"
	usbmedia_release "$kname" force
}


#####
#
# Main
#
#####


if [[ $# -lt 2 ]]; then
	echo "Usage: $0 {mount|release|cleanup} <kernelname>" >&2
	exit 2
fi

case "$1" in
	"mount")	usbmedia_mount "$2" ;;
	"release")	usbmedia_release "$2" ;;
	"cleanup")	usbmedia_cleanup "$2" ;;
	*)		echo "Unknown action '$1'." >&2; exit 2 ;;
esac