#!/usr/bin/bash
#
# wavelet_installer_display.sh — console progress display for the Wavelet installer.
#
# Tails journald for stage markers emitted by the installer scripts and renders a progres report
#
# Stage codes:
#
#   Server:  0x01-0x06  boot 1, live env, write to disk      -> bar third 0
#            0x10-0x17  boot 2, install & configure OS       -> bar third 1
#            0x21-0x25  boot 3, configure Wavelet services   -> bar third 2
#
#   Decoder: 0x41-0x43  boot 1, install client system        -> bar half 0
#            0x51-0x56  boot 2, configure client             -> bar half 1
#
#   Special: 0xFE = failure (context label follows), 0xFF = complete.
#


UNIT=""
ROLE=""
START_TS_ARG=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--unit) UNIT="$2"; shift 2;;
		--role) ROLE="$2"; shift 2;;
		--start) START_TS_ARG="$2"; shift 2;;
		*) echo "unknown arg: $1" >&2; exit 2;;
	esac
done

if [[ -z "$ROLE" ]]; then
	case "$(hostname)" in
		svr*) ROLE="server";;
		dec*) ROLE="decoder";;
		*)    ROLE="server";;
	esac
fi

# Stage table: code -> label, and code -> (part index, parts in part, total in part)
stage_label() {
	case "$1" in
		# Server boot 1
		# Live boot environment, automated_coreos_deployment.sh
		0x01) echo "Checking installer tools";;
		0x02) echo "Reading install configuration";;
		0x03) echo "Building system configuration";;
		0x04) echo "Locating target disk";;
		0x05) echo "Writing Wavelet to disk";;
		0x06) echo "Configuring boot handoff";;
		# Server boot 2
		# First install boot, wavelet_install_packages.sh
		0x10) echo "Loading offline media";;
		0x11) echo "Preparing host";;
		0x12) echo "Installing Wavelet files";;
		0x13) echo "Setting up container registry";;
		0x14) echo "Fetching video stack images";;
		0x15) echo "Installing OS layer";;
		0x16) echo "Applying package layer";;
		0x17) echo "Finalizing";;
		# Server boot 3
		# Services boot, wavelet_install_services.sh
		0x21) echo "Starting etcd";;
		0x22) echo "Preparing PXE boot files";;
		0x23) echo "Verifying & fetching CoreOS images";;
		0x24) echo "Hardening system";;
		0x25) echo "Generating services";;
		# Decoder boot 1
		# Live boot environm,environment, automated_coreos_deployment.sh
		0x41) echo "Waiting for server";;
		0x42) echo "Installing client system image";;
		0x43) echo "Finalizing";;
		# Decoder boot 2
		# Package installation and service generation, wavelet_install_client.sh
		0x51) echo "Preparing client configuration";;
		0x52) echo "Security layer & domain join";;
		0x53) echo "Configuring firewall";;
		0x54) echo "Generating services";;
		0x55) echo "Optimizing latency";;
		0x56) echo "Finalizing";;
		0xFE) echo "FAILURE";;
		0xFF) echo "COMPLETE";;
		*)    echo "";;
	esac
}

stage_pos() {
	local code="$1"
	PART=0; PARTS=1; IDX=1; TOTAL=1; TITLE=""
	if [[ "$ROLE" == "decoder" ]]; then
		case "$code" in
			0x41) PART=0; IDX=1;; 0x42) PART=0; IDX=2;; 0x43) PART=0; IDX=3;;
			0x51) PART=1; IDX=1;; 0x52) PART=1; IDX=2;; 0x53) PART=1; IDX=3;;
			0x54) PART=1; IDX=4;; 0x55) PART=1; IDX=5;; 0x56) PART=1; IDX=6;;
			*) return 1;;
		esac
		PARTS=2
		if (( PART == 0 )); then TOTAL=3; TITLE="INSTALLING CLIENT SYSTEM"
		else TOTAL=6; TITLE="CONFIGURING WAVELET CLIENT"; fi
		return 0
	fi
	# server
	case "$code" in
		0x01) PART=0; IDX=1;; 0x02) PART=0; IDX=2;; 0x03) PART=0; IDX=3;;
		0x04) PART=0; IDX=4;; 0x05) PART=0; IDX=5;; 0x06) PART=0; IDX=6;;
		0x10) PART=1; IDX=1;; 0x11) PART=1; IDX=2;; 0x12) PART=1; IDX=3;;
		0x13) PART=1; IDX=4;; 0x14) PART=1; IDX=5;; 0x15) PART=1; IDX=6;;
		0x16) PART=1; IDX=7;; 0x17) PART=1; IDX=8;;
		0x21) PART=2; IDX=1;; 0x22) PART=2; IDX=2;; 0x23) PART=2; IDX=3;;
		0x24) PART=2; IDX=4;; 0x25) PART=2; IDX=5;;
		*) return 1;;
	esac
	PARTS=3
	case "$PART" in
		0) TOTAL=6; TITLE="INSTALLING WAVELET TO PERSISTENT STORAGE";;
		1) TOTAL=8; TITLE="INSTALLING AND CONFIGURING OPERATING SYSTEM";;
		2) TOTAL=5; TITLE="CONFIGURING WAVELET SERVICES";;
	esac
	return 0
}

# Rendering
FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
BAR_WIDTH=30
RED=$'\033[1;31m'
GREEN=$'\033[1;32m'
YELLOW=$'\033[1;33m'
NC=$'\033[0m'

CODE=""
LABEL=""
TITLE=""
FAILED=0
FAILED_LABEL=""
DONE=0
SEEN_ANY=0
# Installer wallclock
START_TS=""
if [[ "$START_TS_ARG" =~ ^[0-9]+$ ]]; then
	START_TS="$START_TS_ARG"
elif [[ -r /var/roothome/.wavelet_install_start ]]; then
	START_TS="$(sed -nE 's/^WAVELET_INSTALL_START=([0-9]+).*$/\1/p' /var/roothome/.wavelet_install_start | head -1)"
fi
if [[ ! "$START_TS" =~ ^[0-9]+$ ]]; then
	START_TS="$(awk '/^btime /{print $2; exit}' /proc/stat 2>/dev/null)"
fi
[[ "$START_TS" =~ ^[0-9]+$ ]] || START_TS="$(date +%s)"
FRAME=0
FRAME_COLS=()
DISP_COLS=80
DISP_ROWS=24
exec 3>&1
probe_size() {
	# Read the real VT geometry
	local sz r c
	sz="$(stty size <&3 2>/dev/null)"
	r="${sz%% *}"; c="${sz##* }"
	[[ "$r" =~ ^[0-9]+$ && "$c" =~ ^[0-9]+$ ]] || return 1
	(( r >= 10 && c >= 40 )) || return 1
	DISP_ROWS="$r"
	DISP_COLS="$c"
	return 0
}
probe_size || true
# Re-check geometry if the console is resized
trap 'probe_size || true' WINCH

global_pct() {
	# Integer percent of the *entire* install (across all boot phases).
	awk -v p="$PART" -v ps="$PARTS" -v i="$IDX" -v t="$TOTAL" \
		'BEGIN { printf "%d", ((p + i/t) / ps) * 100 }'
}

bar_line() {
	local pct filled bar i
	pct=$(global_pct)
	(( pct > 100 )) && pct=100
	filled=$(( pct * BAR_WIDTH / 100 ))
	bar=""
	for (( i = 0; i < BAR_WIDTH; i++ )); do
		if (( i < filled )); then bar+="█"; else bar+="░"; fi
	done
	local elapsed=$(( $(date +%s) - START_TS ))
	(( elapsed < 0 )) && elapsed=0
	if (( elapsed >= 3600 )); then
		printf ' [%s] %3d%%  (%02d:%02d:%02d)' "$bar" "$pct" \
			$(( elapsed / 3600 )) $(( elapsed % 3600 / 60 )) $(( elapsed % 60 ))
	else
		printf ' [%s] %3d%%  (%02d:%02d)' "$bar" "$pct" $(( elapsed / 60 )) $(( elapsed % 60 ))
	fi
}

spinner() { printf '%s' "${FRAMES[FRAME % ${#FRAMES[@]}]}"; }

emit_frame() {
	# Emits the frame centered in the terminal.	
	local -a L=("$@")
	local n w=0 pad top i col out=""
	for n in "${L[@]}"; do
		(( ${#n} > w )) && w=${#n}
	done
	(( w > DISP_COLS - 4 )) && w=$(( DISP_COLS - 4 ))
	pad=$(( (DISP_COLS - w) / 2 ))
	(( pad < 0 )) && pad=0
	top=$(( (DISP_ROWS - ${#L[@]}) / 2 ))
	(( top < 0 )) && top=0
	out+=$'\033[H'
	for (( i = 0; i < top; i++ )); do out+=$'\033[2K\n'; done
	for i in "${!L[@]}"; do
		col=""
		case "${FRAME_COLS[$i]:-}" in
			R) col="$RED";;
			G) col="$GREEN";;
			Y) col="$YELLOW";;
		esac
		out+=$(printf '%*s' "$pad" '')
		out+=$'\033[2K'"$col${L[$i]}"$'\033[K\n'
		[[ -n "$col" ]] && out+="$NC"
	done
	out+=$'\033[0J'
	printf '%s' "$out"
}

stopped_frame() {
	local -a L=()
	FRAME_COLS=()
	L+=("$TITLE")
	FRAME_COLS+=("")
	L+=("")
	FRAME_COLS+=("")
	L+=("$1")
	FRAME_COLS+=("Y")
	L+=("")
	FRAME_COLS+=("")
	L+=("$(bar_line)")
	FRAME_COLS+=("")
	emit_frame "${L[@]}"
}

draw() {
	local role_title empty_bar
	local -a L=()
	FRAME_COLS=()
	if [[ "$ROLE" == "decoder" ]]; then role_title="DECODER"; else role_title="SERVER"; fi
	L+=("WAVELET INSTALLER — ${role_title}")
	FRAME_COLS+=("")
	L+=("")
	FRAME_COLS+=("")
	if (( ! SEEN_ANY )); then
		empty_bar="$(printf '░%.0s' $(seq 1 "$BAR_WIDTH"))"
		L+=("Waiting for installer...")
		FRAME_COLS+=("")
		L+=("")
		FRAME_COLS+=("")
		L+=(" [${empty_bar}]   ---%")
		FRAME_COLS+=("")
		emit_frame "${L[@]}"
		return
	fi
	L+=("$TITLE")
	FRAME_COLS+=("")
	L+=("")
	FRAME_COLS+=("")
	if (( FAILED )); then
		L+=("$(spinner) [0xFE] ${FAILED_LABEL}")
		FRAME_COLS+=("R")
		L+=("$(bar_line)")
		FRAME_COLS+=("")
		L+=("")
		FRAME_COLS+=("")
		L+=("Installation failed. See the installer logs for details.")
		FRAME_COLS+=("R")
		emit_frame "${L[@]}"
		return
	fi
	if (( DONE )); then
		L+=("$(spinner) [0xFF] ${LABEL}")
		FRAME_COLS+=("G")
		L+=("$(bar_line)")
		FRAME_COLS+=("")
		L+=("")
		FRAME_COLS+=("")
		L+=("Installation complete.")
		FRAME_COLS+=("G")
		emit_frame "${L[@]}"
		return
	fi
	L+=("$(spinner) [0x${CODE#0x}] ${LABEL}")
	FRAME_COLS+=("")
	L+=("$(bar_line)")
	FRAME_COLS+=("")
	emit_frame "${L[@]}"
}

process_line() {
	# Expected format is "WAVELET INSTALLER: 0xNN optional label text"
	local line="$1" code label
	code="$(awk '{print $3}' <<< "$line")"
	label="$(cut -d' ' -f4- <<< "$line")"
	[[ "$code" =~ ^0x[0-9A-Fa-f]{2}$ ]] || return 0
	SEEN_ANY=1
	CODE="$code"
	case "$code" in
		0xFE)
			FAILED=1
			FAILED_LABEL="${label:-installation error}"
			return 0;;
		0xFF)
			DONE=1
			LABEL="${label:-installation complete}"
			return 0;;
	esac
	if stage_pos "$code"; then
		LABEL="$(stage_label "$code")"
		[[ -n "$label" ]] && LABEL="$label"
	else
		# Unknown code
		LABEL="${label:-unknown stage}"
	fi
}

unit_active() {
	# oneshot units read "activating" for the whole duration of ExecStart
	[[ -n "$UNIT" ]] || return 1
	local st
	st="$(systemctl show -p ActiveState --value "$UNIT" 2>/dev/null)"
	case "$st" in
		active|activating|deactivating|reloading) return 0;;
	esac
	[[ -n "$st" ]] && return 1
	# No answer from systemd: fall back to whether our parent still exists.
	[[ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" != "1" ]]
}

cleanup() {
	# Leave the final frame on screen; do not clear.
	printf '\n\033[?25h'
	exit "${1:-0}"
}
trap 'cleanup 0' INT TERM
# Hide the hardware cursor
printf '\033[?25l'


#####
#
# Main loop
#
#####


reader_args=(-b -f -q -o cat -t wavelet-installer)

if ! command -v journalctl >/dev/null 2>&1; then
	echo "journalctl unavailable; cannot render progress." >&2
	exit 1
fi
# Feed the marker stream into the read loop below.
exec < <(journalctl "${reader_args[@]}")

while true; do
	stream_eof=0
	while true; do
		IFS= read -r -t 0.5 line
		rc=$?
		if (( rc == 0 )); then
			process_line "$line"
			draw
			if (( FAILED || DONE )); then
				sleep 4
				cleanup $(( FAILED ? 1 : 0 ))
			fi
		elif (( rc > 128 )); then
			(( FRAME++ ))
			draw
			if (( FRAME % 4 == 0 )) && ! unit_active; then
				if (( SEEN_ANY )); then
					stopped_frame "Installer stopped without a completion marker."
					cleanup 1
				fi
				cleanup 0
			fi
		else
			# EOF on the journal stream.
			stream_eof=1
			break
		fi
	done
	(( stream_eof )) || continue
	# Stream ends.
	# If the installer unit is still running, restart the tail, otherwise finish.
	unit_active && continue
	if (( SEEN_ANY )) && (( ! FAILED && ! DONE )); then
		stopped_frame "Installer stream ended without a completion marker."
		cleanup 1
	fi
	cleanup 0
done