#!/bin/bash
# Wrapper for UltraGrid Decoder
# Handles logging and feedback to the unit's healthStatus.
# This will improve in future with some self-healing capability to troubleshoot common failureModes

ETCDINTERACTIONHOOKS=""
if [[ -f "/var/wavelet_ramfs/etcd_interaction_hooks.sh" ]]; then
	source "/var/wavelet_ramfs/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/var/wavelet_ramfs/etcd_interaction_hooks.sh"
else
	source "/usr/local/bin/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/usr/local/bin/etcd_interaction_hooks.sh"
fi

if [[ -f "/var/wavelet_ramfs/ultragrid/squashfs-root/AppRun" ]]; then
	binaryPath="/var/wavelet_ramfs/ultragrid/squashfs-root/AppRun"
else
	binaryPath="/usr/local/bin/ultragrid/squashfs-root/AppRun"
fi

# Load the client's exports file.  This MUST exist for normal operation.
hostNameSys="$HOSTNAME"
source "/etc/wavelet.conf"
sourceFile="$HOME/config/$hostNameSys.conf"
if [[ -f "$sourceFile" ]]; then
	source "$sourceFile"
else
	echo "	ERR: Client configuration file is not available!  This indicates a provisioning error."
	exit 1
fi

ug_dedup_filter(){
	# When a run of identical lines ends, a tally line is emitted:
	#     <original line> (repeated N more times)
	# Runs are flushed when the stream ends
	local prev="" count=0
	local line
	while IFS= read -r line; do
		if [[ "$line" == "$prev" ]]; then
			(( count++ ))
			continue
		fi
		if (( count > 1 )); then
			printf '%s (repeated %d more times)\n' "$prev" "$((count - 1))"
		fi
		printf '%s\n' "$line"
		prev=$line
		count=1
	done
	if (( count > 1 )); then
		printf '%s (repeated %d more times)\n' "$prev" "$((count - 1))"
	fi
}

cleanup(){
	local sig="${1:-EXIT}"
	trap - EXIT TERM INT USR1
	echo "Cleanup triggered by $sig - terminating child processes..." >&2
	/bin/systemd-notify "STOPPING=1"
	for pid in "$DEDUP_FILTER_PID" "$TAIL_PID" "$UG_PID"; do
		(( pid > 0 )) && kill -TERM "$pid" 2>/dev/null
	done
	# Give UG up to ~1s (TimeoutStopSec is 2s), then force.
	local i
	for (( i = 0; i < 10; i++ )); do
		kill -0 "$UG_PID" 2>/dev/null || break
		sleep 0.1
	done
	for pid in "$SWAYIMG_PID" "$TAIL_PID" "$UG_PID"; do
		(( pid > 0 )) && kill -KILL "$pid" 2>/dev/null
	done
	[[ -f "$UG_LOG_FILE" ]] && rm -f "$UG_LOG_FILE"
	[[ -n "${ugFifo:-}" ]] && rm -f "$ugFifo"
}


handle_signal(){
	echo "Received $1" >&2
	cleanup "$1"
	exit 1
}

start_ultragrid(){
	# ~/.config/sway/config contains system-level settings for where the UltraGrid window should go
	# In UI Mode, top-left, in normal mode, fullscreen.
	# Note that the UG_ARGUMENTS parsed from the client controller are also different here
	# Note this is a .5s timeout to start UG, not a 5second timeout.
    timeout=5
	# UG -> dedup filter -> ugDirect.log.  FIFO keeps $! as UG's PID.
	ugFifo="/var/home/wavelet/logs/ugDirect.fifo.$$"
	mkfifo "$ugFifo"
	ug_dedup_filter < "$ugFifo" > /var/home/wavelet/logs/ugDirect.log 2>&1 &
	DEDUP_FILTER_PID=$!
	exec {ugFifoFd}> "$ugFifo"
	if [[ -n "${ISOLATED_CPU:-}" ]]; then
		local cpuList="${ISOLATED_CPU//[[:space:]]/}"
		taskset -c "$cpuList" "$binaryPath" "${UG_ARGUMENTS[@]}" >&"$ugFifoFd" 2>&1 &
	else
		"$binaryPath" "${UG_ARGUMENTS[@]}" >&"$ugFifoFd" 2>&1 &
	fi
	UG_PID=$!
    if [[ -z "$swaySocket" ]]; then
        local runtimeDir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        for sock in "${runtimeDir}"/sway-ipc.*.sock; do
            # Verify it's a socket and that sway is actually responding on it
            if [[ -S "$sock" ]] && swaymsg -s "$sock" -t get_tree >/dev/null 2>&1; then
                swaySocket="$sock"
                break
            fi
        done
    fi
    # Get sway socket and move the UltraGrid window to workspace 2 (2nd monitor if one exists, or 2nd workspace on primary monitor)
	swaymsg -t get_tree 2>/dev/null | jq '.nodes[] | select(.name? == "uv")' >/dev/null 2>&1
    while ! swaymsg -t get_tree -s "$swaySocket" 2>/dev/null | jq -e '.nodes[] | select(.name? == "2")' >/dev/null 2>&1; do
		sleep 0.1
		timeout=$((timeout - 1))
		[[ $timeout -le 0 ]] && break
	done
	[[ -z "$swaySocket" ]] && swaySocket="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    swaymsg -s "$swaySocket" workspace 2 >/dev/null 2>&1
	systemd-notify "READY=1"
	echo "	UltraGrid AppImage started successfully at: $EPOCHSECONDS"
	# SEND INITIAL KEEPALIVE FOR WATCHDOG HERE
	send_keepalive
	# Wait for UltraGrid window to appear before issuing swaymsg commands
	waitTimeout=5
	while ! swaymsg -t get_tree -s "$swaySocket" | jq -e '.nodes[] | select(.app_id? == "uv")' >/dev/null 2>&1; do
		sleep 0.1
		waitTimeout=$((waitTimeout - 1))
		[[ $waitTimeout -le 0 ]] && break
	done
	swaymsg -s "$swaySocket" "[app_id=\"uv\"] move container to workspace 2, fullscreen enable" >/dev/null 2>&1
	init_switch
}

send_keepalive(){
	# Rate-limited watchdog keepalive
	(( EPOCHSECONDS - lastkeepalive < WATCHDOG_INTERVAL )) && return 0
	lastkeepalive=$EPOCHSECONDS
	systemd-notify "WATCHDOG=1"
}

write_error_display(){
	# Record the error state in our healthStatus cache
	lastHealthWritten="$1"
	generate_errorDisplay "$1"
}

note_good(){
	(( goodCounter++ ))
	lastGoodLine=$EPOCHSECONDS
	send_keepalive
}

init_switch(){
	local channelIndex
	local errorMessage
	printvalue=""
	# channelData is compound of index-sourcehash (I.E 4-123456hashvalue)
	source "$HOME/config/$hostNameSys.conf"
	if [[ -z "$channelData" ]]; then
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global; channelIndex="${printvalue%%-*}"
	else
		channelIndex="${channelData%%-*}"
	fi
	if [[ -z "$channelIndex" ]]; then
		printvalue=""
		KEYNAME="/HOSTS/$hostNameSys/control/channel-Source"; read_etcd_global
		if [[ -n "$printvalue" ]]; then
			decoder_checkSubscription
		fi
	fi
	if [[ -z "$channelIndex" ]]; then
		errorMessage="ERR:  Channel Index is null, retrying read then setting to static Image channel as fallback."
		notify-send -u critical -r 9000 -t 15000 "$errorMessage" & echo "$errorMessage"
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global; channelIndex="${printvalue%%-*}"
		if [[ -z "$channelIndex" ]]; then
			channelIndex=1
		fi
	fi
	systemd-notify "STATUS=Initializing switcher to channel $channelIndex"
	response=""
	port="6161"; controlPortCmd="capture.data $channelIndex"; netCat
	if [[ "$response" == *"400"* ]]; then
		# 400 Bad Request, means the channelIndex wasn't valid
		channelIndex=1; netCat
		lastHealthWritten="ERR: Invalid Channel Index"
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="$lastHealthWritten"; write_etcd_global &
	else
		echo -e "\033[32m	Switcher initialized, sending channel init!\033[0m" | systemd-cat -t "UltraGrid"
	fi
}

netCat(){
    # Simple function to submit data to netcat
    local fd
    response=""
    if exec {fd}<>"/dev/tcp/127.0.0.1/$port" 2>/dev/null;then
    	printf '%s\n' "$controlPortCmd" >&"$fd"
    	IFS= read -r -t 1 response <&"$fd"
    	exec {fd}>&-
    else
    	response="ERR: control port $port uncreachable"
    fi
	echo -e "Control port ($port) <<< $controlPortCmd\n  >>> $response" >&2
}

maintenanceTask(){
	if (( EPOCHSECONDS - badResetSince > 30 )); then
		badCounter=0
		badResetSince=$EPOCHSECONDS
	fi
	# After 30 seconds of silence since the last error event, restores OK
	if (( EPOCHSECONDS - lastErrorEvent > 30 )); then
		# Nothing to do once state is already clean and healthStatus is OK
		if [[ -n "${errorSince[*]:-}" || "$lastHealthWritten" != "OK" ]]; then
			if [[ "$lastHealthWritten" != "OK" ]]; then
				KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="OK"; write_etcd_global &
				lastHealthWritten="OK"
			fi
			reset_error_state
			goodCounter=0
		fi
	fi
}

inputError(){
	# This function is the input error handler.
	local errorCase="$1"
	local timer_elapsed stage level
	case "$errorCase" in
		LAVC_DATA)
			if [[ -z "${errorSince[$1]:-}" ]]; then
				errorSince["$1"]=$EPOCHSECONDS
				(( benignCounter++ ))
				return
			fi
			if (( EPOCHSECONDS - errorSince[$1] <= LAVC_GRACE_SECONDS )); then
				(( benignCounter++ ))
				return
			fi
			unset "errorSince[$1]"
			;;
	esac

	# If this error type has been quiet for >30s, treat the next occurrence as a fresh event
	if [[ -n "${errorSince[$1]:-}" ]] && (( EPOCHSECONDS - errorLastSeen[$1] > 30 )); then
		unset "errorSince[$1]"
		error_stages[$1]=0
	fi
	# This is a genuine error event.  Count it toward the burst detection window
	# so that a sustained flood of real errors still trips the BURST_ERROR state.
	(( badCounter++ ))
	lastErrorEvent=$EPOCHSECONDS
	errorLastSeen[$1]=$EPOCHSECONDS
	if [[ -z "${errorSince[$1]:-}" ]]; then
		errorSince["$1"]=$EPOCHSECONDS
		badResetSince=$EPOCHSECONDS
		error_stages["$1"]=1
		send_keepalive
		return
	fi

	timer_elapsed=$(( EPOCHSECONDS - errorSince[$1] ))
	# Map elapsed time to an escalation level (1..5).  5 = fatal, let watchdog restart us.
	if (( timer_elapsed > 30 )); then
		level=5
	elif (( timer_elapsed > 15 )); then
		level=4
	elif (( timer_elapsed > 10 )); then
		level=3
	elif (( timer_elapsed > 5 )); then
		level=2
	else
		level=1
	fi

	stage="${error_stages[$1]:-1}"
	# Step up through any newly-reached levels, running each stage's actions once.
	while (( stage < level )); do
		(( stage++ ))
		error_stages["$1"]=$stage
		case "$stage" in
			2)
				echo -e "\033[32m	Experiencing error: $1!\033[0m" | systemd-cat -t "UltraGrid"
				;;
			3)
				echo -e "\033[32m	Experiencing error: $1!\033[0m" | systemd-cat -t "UltraGrid"
				decoder_checkSubscription
				;;
			4)
				write_error_display "ERR: $1"
				echo -e "\033[32m	Experiencing +15s of error: $1!\033[0m" | systemd-cat -t "UltraGrid"
				;;
			5)
				echo -e "\033[32m	Error: $1 exceeds 30 seconds!  Terminating process!\033[0m" | systemd-cat -t "UltraGrid"
				# Serious > 30second error, we let the watchdog kill the process
				exit 1
				;;
		esac
	done

	# Keep the watchdog alive while we're still attempting to run.
	send_keepalive
	if (( badCounter > 50 && burstNotified == 0 )); then
		burstNotified=1
		write_error_display "ERR: ERROR BURST DETECTED"
	fi
}

check_sourceHashStatus(){
	if [[ -z "$GROUP_HASH" ]]; then
		# The GROUP_HASH value is not populated in our conf!
		KEYNAME="/UI/HOSTS/$CLIENT_HOSTHASH/control/GROUP"; read_etcd_global
		if [[ -z "$printvalue" ]]; then
			echo "	ERR:	NO GROUPHASH AVAILABLE!"
			inputError "NO_GROUP_HASH"
			return 1
		fi
		# Guarantee a trailing newline so the appended line doesn't glue onto the
		# end of the last existing line in the conf file.
		[[ -s "/var/home/wavelet/config/$hostNameSys.conf" && -n "$(tail -c1 "/var/home/wavelet/config/$hostNameSys.conf")" ]] && echo >> "/var/home/wavelet/config/$hostNameSys.conf"
		GROUP_HASH="$printvalue"
		echo "export GROUP_HASH=\"$GROUP_HASH\"" >> "/var/home/wavelet/config/$hostNameSys.conf"
	fi
    KEYNAME="/UI/GROUPS/$GROUP_HASH/control/sourceHashStatus"; read_etcd_global
    case "$printvalue" in
        2) echo "	Encoder is priming, waiting..."; encoderStatus=2 ;;
        1) echo "	Encoder ready."; encoderStatus=1 ;;
        3|*)
            # Encoder dead or unknown — trigger fallback
            inputError "ENCODER_DEAD"; encoderStatus=3
            ;;
    esac
}

decoder_checkSubscription(){
	# This function checks whether a decoder is supposed to be subscribed to a reflector, and if not unsubs.
	KEYNAME="/HOSTS/$hostNameSys/control/channel-Source"; read_etcd_global
	channelIndex="${printvalue%%-*}"; sourceHash="${printvalue##*-}"
	KEYNAME="/HOSTS/$hostNameSys/reflectorRequest"; read_etcd_global; reflectorHash="$printvalue"
	if [[ "$printvalue" == "$sourceHash" ]]; then
		echo "	Video source and reflector match, resetting channel index"
		check_sourceHashStatus
		if [[ $encoderStatus -eq 1 ]]; then
			port="6161"; controlPortCmd="capture.data $channelIndex"; netCat
			if [[ "$response" == *"400"* ]]; then
				# 400 Bad Request, means the channelIndex wasn't valid,.
				# Don't send keepalive and let decoder process regenerate ug servicefile.
				echo "	ERROR: supplied channel index invalid, allowing systemd unit regeneration."
				exit 1
			fi
		else
			# We wait until the source hash shows ready from the encoder
			local max_wait=60  # 6 seconds
			until [[ "$encoderStatus" == 1 ]] || (( wait_count >= max_wait )); do
				check_sourceHashStatus
				sleep 0.1
				((wait_count++))
			done
			if [[ "$encoderStatus" != 1 ]]; then
				inputError "ENCODER_TIMEOUT"
			fi
		fi
	else
		# The reflector and source hash do not match, this isn't an UltraGrid source and reflector is not necessary
		echo "	ERR: Video source hash and reflector do not match, unsubscribing from reflector!"
		send_keepalive
	fi
}

loop_playback_ended(){
	# UltraGrid reports "[File cap.] Playback ended." at EOF of a file input
	# If looping was not selected for this input, the orchestrator is notified to reset the group input option.
	local sourceData sourceHash entry deviceLabel devicePathFull devicePath loopModeVar
	sourceData="${channelData:-}"
	if [[ -z "$sourceData" ]]; then
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global
		sourceData="$printvalue"
	fi
	sourceHash="${sourceData##*-}"
	if [[ -z "$sourceHash" || "$sourceHash" == "$sourceData" ]]; then
		# channelData is missing or has no source component; fall back to the group source.
		if [[ -n "${GROUP_HASH:-}" ]]; then
			KEYNAME="/UI/GROUPS/$GROUP_HASH/control/sourceHash"; read_etcd_global
			sourceHash="$printvalue"
		fi
	fi
	if [[ -z "$sourceHash" ]]; then
		return 0
	fi
	# Only act if the active source is a local USB-LOOP input.
	KEYNAME="/HOSTS/$hostNameSys/inputs/$sourceHash"; read_etcd_global
	entry="$printvalue"
	if [[ "$entry" != *"USB-LOOP"* ]]; then
		return 0
	fi
	# The conf file is the source of truth for the loop flag.
	IFS=';' read -r _ deviceLabel devicePathFull _ _ <<<"$entry"
	devicePath="${devicePathFull%/$deviceLabel}"
	source "$HOME/config/$hostNameSys.conf"
	loopModeVar="LOOPMODE_${devicePath//[^[:alnum:]]/_}"
	if [[ "${!loopModeVar:-1}" == "1" ]]; then
		note_good
		return 0
	fi
	echo "	USB-LOOP file reached end of playback (loop mode off), requesting group revert to Loop." | systemd-cat -t "UltraGrid"
	KEYNAME="/HOSTS/$hostNameSys/control/loopPlaybackEnd"; KEYVALUE="$sourceHash"; write_etcd_global &
}

decoder_unSub(){
	# Send an unsubscribe request to a reflector
	local channelData; local channelIndex; local channelSourceHash
	# channelData is compound of index-sourcehash (I.E 4-123456hashvalue)
	KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global; channelData="$printvalue"
	channelIndex="${channelData%%-*}"
	channelSourceHash="${channelData##*-}"
	KEYNAME="/HOSTS/$hostNameSys/unsubRequest"; KEYVALUE="$channelSourceHash"; write_etcd_global &
}

switcherError(){
	# This is called if we get a known switcher error message
	(( badSwitchCounter++ ))
	badResetSince=$EPOCHSECONDS
	lastErrorEvent=$EPOCHSECONDS
	echo "		Switcher error! remediating.."
	# we need to "do something here"
}

process_fecData(){
	# Video dec stats (cumulative): 893 total / 867 disp / 26 drop / 1 corr / 0 miss FEC noerr/OK/NOK: 892/0/1
	echo "	Processing Error Data: $line"
	# Here, we'd calculate the error ratio for FEC/dropped frames, and if above a certain threshhold, do something abt it.
}

# Rotation policy for the wrapper's own log and the raw UltraGrid (ugDirect) log.
LOG_ROTATE_BYTES=10485760          # 10 MB
LOG_ROTATE_KEEP=5                  # retain .1 .. .5
# LAVC "Invalid data" errors are expected for a brief moment
LAVC_GRACE_SECONDS=2

rotate_log_file(){
	# copytruncate-style rotation for the wrapper's own UltraGrid.log.
	local f="$1"
	if [[ -f "$f" ]] && (( "$(stat -c%s "$f")" > LOG_ROTATE_BYTES )); then
		# Shift retained copies: N -> N+1, dropping the oldest (LOG_ROTATE_KEEP).
		local i=$((LOG_ROTATE_KEEP - 1))
		while (( i > 0 )); do
			if [[ -f "${f}.$i" ]]; then
				mv -f "${f}.$i" "${f}.$((i+1))"
			fi
			((i--))
		done
		cp -f "$f" "${f}.1"
		: > "$f"
		echo "	Rotated $f (copytruncate) at $(stat -c%s "${f}.1") bytes." | systemd-cat -t "UltraGrid"
	fi
}

rotate_ug_log(){
	# Raw UltraGrid output.
	if [[ -f "$UG_LOG_FILE" ]] && (( "$(stat -c%s "$UG_LOG_FILE")" > LOG_ROTATE_BYTES )); then
		# Shift retained copies of the raw log.
		local i=$((LOG_ROTATE_KEEP - 1))
		while (( i > 0 )); do
			if [[ -f "/var/home/wavelet/logs/ugDirect.log.$i" ]]; then
				mv -f "/var/home/wavelet/logs/ugDirect.log.$i" "/var/home/wavelet/logs/ugDirect.log.$((i+1))"
			fi
			((i--))
		done
		cp -f "$UG_LOG_FILE" "/var/home/wavelet/logs/ugDirect.log.1"
		: > "$UG_LOG_FILE"
		echo "	Rotated ugDirect.log (copytruncate) at $(stat -c%s "/var/home/wavelet/logs/ugDirect.log.1") bytes." | systemd-cat -t "UltraGrid"
	fi
}

reset_error_state(){
    badCounter=0
    goodCounter=0
    badSwitchCounter=0
    benignCounter=0
    burstNotified=0
    errorSince=()
    error_stages=()
    errorLastSeen=()
    systemd-notify "STATUS=Stable"
}


#####
#
# Main
#
#####


#set -m
exec >> "/var/home/wavelet/logs/UltraGrid.log" 2>&1
UG_ARGUMENTS=("$@")
UG_PID=0
SWAYIMG_PID=0
swaySocket=""
goodCounter=0
badCounter=0
sampleCounter=0
badSwitchCounter=0
benignCounter=0
burstNotified=0
lastHealthWritten=""
lastkeepalive=0
lastGoodLine=$EPOCHSECONDS
badResetSince=$EPOCHSECONDS
lastErrorEvent=$EPOCHSECONDS
lineCount=0
WATCHDOG_INTERVAL=2
ROTATE_CHECK_LINES=500
declare -gA errorSince
declare -gA error_stages
declare -gA errorLastSeen

trap 'handle_signal SIGINT'  INT
trap 'handle_signal SIGTERM' TERM
trap 'handle_signal SIGUSR1' USR1
trap 'cleanup EXIT' EXIT

# Note that each timer has a specific timer_id
start_timer

UG_LOG_FILE="$(mktemp)"
echo "Log Begin" > "$UG_LOG_FILE"
echo "	Starting up.." | systemd-cat -t "UltraGrid"
ln -sf "$UG_LOG_FILE" /var/home/wavelet/logs/ugDirect.log
start_ultragrid
start_timer "badReset"
exec 3< <(stdbuf -oL tail -n0 -F "$UG_LOG_FILE")
TAIL_PID=$!

echo -e "Reading log outputs..\nPID: $UG_PID\nLOG: $UG_LOG_FILE\n" | systemd-cat -t "UltraGrid"
while IFS= read -r line <&3; do
	if (( ++lineCount % ROTATE_CHECK_LINES == 0 )); then
		rotate_ug_log
		rotate_log_file "/var/home/wavelet/logs/UltraGrid.log"
	fi
	maintenanceTask
	case "$line" in
		*\[switcher\]*frames*seconds*FPS*)
			note_good ;;
		*\[File*cap\.\]*Rewinding*the*file\.*)
			note_good ;;
		*\[File*cap\.\]*Playback*ended\.*)
			loop_playback_ended ;;
		*video*dec\.*New*incoming*video*format*)
			note_good ;;
		*Resinding*the*file*)
			note_good ;;
		*Pbuf*video*packets*received*0*lost,*max*loss*0)
			note_good ;;
		*\[display\]*Successfully*reconfigured*display*to*)
			note_good ;;
		*Setting*GL*size*\.)
			note_good ;;
		*\[switcher\]*Switched*from*device*to*device*)
			note_good ;;
		*NDI*cap*)
			note_good ;;
		*Vulkan*SDL3*frames*in*seconds*)
			note_good ;;
		*WARNING:*Selected*capture*card*was*not*found*)
			echo -e "\033[33m	UltraGrid is unable to start with bad command line!\033[0m" | systemd-cat -t "UltraGrid"
			write_error_display "FTL: BAD ULTRAGRID COMMAND LINE"
			exit 1
			;;
		*\[ug_input\]*Dropping*frame!)
			inputError "UG_FRAMEDROP" ;;
		*\[lavd\]*Invalid*data*found*when*processing*input*)
			inputError "LAVC_DATA" ;;
		*video*dec*stats*cumulative*)
			process_fecData "$line" ;;
		*Error*while*decoding*frame*Invalid*data*found*when*processing*input.)
			write_error_display "ERR: MAJOR CODEC ERROR"
			echo -e "\033[33m	UltraGrid reports corrupted codec data for input stream!\033[0m" | systemd-cat -t "UltraGrid"
			;;
		*)
			((sampleCounter++))
			if (( sampleCounter % 50 == 0 )); then
				if [[ "$line" == *"Could"* ]]; then
					switcherError
				fi
			fi
			;;
	esac
done

wait "$UG_PID"
UG_EXIT_CODE=$?
# Release the FIFO so the dedup filter sees EOF and flushes its final tally.
exec {ugFifoFd}>&-
wait "$DEDUP_FILTER_PID" 2>/dev/null
echo "UltraGrid exited with code $UG_EXIT_CODE" | systemd-cat -t "UltraGrid"