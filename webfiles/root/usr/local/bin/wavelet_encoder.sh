#!/bin/bash
# Encoder launcher
# generates a systemd --user unit file for the UG AppImage with the appropriate command lines
# Everything else is handled from wavelet_detectv4l.sh and other sources
# It concatenates any available local input devices into a switcher command line and intelligently launches them.

trap 'stop_timer' EXIT
# By the time this module is called, there should already be validation that an encoder task is supposed to be running!

# Etcd Interaction hooks (calls wavelet_etcd_interaction.sh, which more intelligently handles security layer functions as necessary)
ETCDINTERACTIONHOOKS=""
if [[ -f "/var/wavelet_ramfs/etcd_interaction_hooks.sh" ]]; then
	source "/var/wavelet_ramfs/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/var/wavelet_ramfs/etcd_interaction_hooks.sh"
else
	source "/usr/local/bin/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/usr/local/bin/etcd_interaction_hooks.sh"
fi

WAVELET_REFLECTOR_MOD=""
if [[ -f "/var/wavelet_ramfs/etcd_interaction_hooks.sh" ]]; then
	WAVELET_REFLECTOR_MOD="/var/wavelet_ramfs/wavelet_reflector.sh"
else
	WAVELET_REFLECTOR_MOD="/usr/local/bin/wavelet_reflector.sh"
fi

# Source config files
source "/etc/wavelet.conf"
source "/var/home/wavelet/config/$(hostname).conf"

test_newDevice(){
	# Check to see if our host device update flag has been modified.
	KEYNAME="/HOSTS/$hostNameSys/INPUT_DEVICE_NEW"; read_etcd_global
	if [[ "$printvalue" == "1" ]]; then
		echo "	New input flag set, regenerating UltraGrid Encoder systemD unit.."
		generate_local_args
	else
		# Verify systemd unit is running, and that the command lines present correspond to contents of the device map file.
		systemctl --user is-active UltraGrid.Encoder.service >/dev/null 2>&1 && echo "	Systemd unit active.. " || generate_local_args
		# Every mapped device must appear in the running unit as a whole -t entry.
		local unitContents
		unitContents="$(cat /var/home/wavelet/.config/systemd/user/UltraGrid.Encoder.service)"
		local devicesMatching=true lineVar
		# Pad with spaces so -t /dev/video1 can't match inside -t /dev/video10
		local paddedUnitContents=" $unitContents "
		while read -r line; do
			[[ -z "$line" ]] && continue
			lineVar="${line#*-t}"
			lineVar="${lineVar% ,*}"
			lineVar="${lineVar# }"
			[[ -z "$lineVar" ]] && continue
			if [[ "$paddedUnitContents" != *" -t $lineVar "* ]]; then
				devicesMatching=false
				break
			fi
		done <"$deviceMapFile"
		if [[ "$devicesMatching" == true ]]; then
			set_channelIndex
		else
			echo "	Device not present in running encoder unit, regenerating encoder systemd unit and restarting.."
			generate_local_args
		fi
	fi
}

generate_local_args(){
	# Generates correct arguments for the encoder systemd unit
	KEYNAME=""
	echo "	A device change was registered on this system, running UG service assembly for local, or indirect net devices.."
	# Consume the device flag by resetting it
	KEYNAME="/HOSTS/$hostNameSys/INPUT_DEVICE_NEW"; KEYVALUE="0"; write_etcd_global &
	KEYNAME="inputs/cmd/"; read_etcd_prefix
	# Always clear deviceMapFile so it cannot fail to reflect the current cmdline structure
	> "$deviceMapFile"
	local indexInt
	indexInt=0
	sortedLocalDevices=()
	if [[ -n "$printvalue" ]]; then
		# First we need to know what device path matches what command line, so we need a matching array to check against:
		# remove -t, remove preceding space,
		readarray -t localInputsArray <<< "$(echo "$printvalue" | sed 's|-t|\n|g' | cut -d ' ' -f 2 | sed '/^[[:space:]]*$/d')"
		echo "	Local Inputs Array:"
		echo "		${localInputsArray[*]}"
		# Declare the master local inputs array
		declare -A localInputDevices=(); declare -A localInputs=()
		for element in "${localInputsArray[@]}"; do
			# USB-LOOP files take their loop flag from the conf file
			if [[ "$element" == file:* ]]; then
				local loopPath="${element#file:}"
				loopPath="${loopPath%:loop}"
				# Check the file before adding potentially breaking option to UltraGrid cmdline
				if [[ ! -s "$loopPath" ]]; then
					echo "	ERR: loop media file missing or empty: $loopPath"
					echo "	Refusing to generate encoder unit with unavailable input."
					systemctl --user stop UltraGrid.Encoder.service 2>/dev/null || true
					KEYNAME="/HOSTS/$hostNameSys/control/encoder_ready"; KEYVALUE="0"; write_etcd_global &
					KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: ENC loop media missing"; write_etcd_global &
					exit 1
				fi
				local loopModeVar="LOOPMODE_${loopPath//[^[:alnum:]]/_}"
				element="file:${loopPath}"
				if [[ "${!loopModeVar:-1}" == "1" ]]; then
					element="${element}:loop"
				fi
			fi
			# Append "-t " to make it a valid UltraGrid command
			if [[ "$element" != *"-t"* ]];then
				# Note the spaces before & after $element!
				element=" -t $element "
			fi
			localInputs[$indexInt]="$element"
			localInputDevices[$indexInt]="$element"
			(( indexInt++ ))
		done
		# Increment index by N devices present in the local inputs array
		echo "		${#localInputs[@]} device(s) in array.."
		# Note that here we are appending entries to deviceMapFile!
		# Numeric sort so channel order matches -t UG order
		mapfile -d '' sortedLocalDevices < <(printf '%s\0' "${!localInputDevices[@]}" | sort -z -n)
		local newEntries=()
		for i in "${sortedLocalDevices[@]}"; do
			mapEntry="$i,${localInputDevices[$i]},${hostNameSys}"
			# Use awk for faster lookup
			if ! awk -v entry="$mapEntry" '$0==entry{found=1} END{exit !found}' "$deviceMapFile" 2>/dev/null; then
				newEntries+=("ADD:$mapEntry")
			fi
		done
			# Batch all adds and deletes in one go
			if [[ ${#newEntries[@]} -gt 0 ]]; then
				# Remove stale entries and add new ones
				for entry in "${newEntries[@]}"; do
					entryWithoutAdd="${entry#ADD:}"
					sed -i "/^${entryWithoutAdd},/d" "$deviceMapFile" 2>/dev/null
				done
				printf '%s\n' "${newEntries[@]#ADD:}" >> "$deviceMapFile"
			fi
	fi
	# Generate the command line proper
	commandLine="$(while IFS= read -r line; do
		echo "$line"
		done <<< "$(for i in "${sortedLocalDevices[@]}"; do
			echo "${localInputDevices[$i]}"
		done)"
	)"
	commandLine="$(echo "$commandLine" | tr -d '\n')"

	if [[ $indexInt -eq 0 ]]; then
		# Clear device map file so we start with a blank slate
		echo "	Clear device map file"
		echo "" > "$deviceMapFile"
	fi
	networkDeviceCmdLine=""
	# If network device was added, map its hash to channel index
	if [[ -n "$networkDeviceInput" ]]; then
		# Network device is at index where we started adding it (after local devices)
		local networkDeviceIndex="${#localInputsArray[@]}"
		# Map: channelIndex, inputHash, hostNameSys
		echo "	Adding network device: $networkDeviceIndex, $networkDeviceCmdLine"
		echo "$indexInt, $networkDeviceCmdLine, netDevIndirect" >> "$deviceMapFile"
		(( indexInt++ ))
		# Append to cmdline
		commandLine="${commandLine} ${networkDeviceCmdLine}"
	fi
	echo -e "	Generated switcher device list for all local input devices is:\n${sortedLocalDevices[*]}"
	echo -e "	Generated command line input into etcd is:\n		$commandLine\n		Converting to base64 and injecting to etcd.."
	# Read the encoder selection, then pull the correct encoder cmdline
	if [[ -n "${codecCmdline:-}" ]]; then
		printvalue="$codecCmdline"
	else
		KEYNAME="/UI/GROUPS/$groupHash/control/activeCodec"; read_etcd_global
		KEYNAME="/UI/GLOBALS/CODECS/$printvalue"; read_etcd_global
	fi
	if [[ -z "$printvalue" ]]; then
		echo "	ERR: unable to lookup encoder settings from selection in $groupHash/control/activeCodec"
		echo "	Defaulting to libaom-av1."
		printvalue="libavcodec:encoder=libaom-av1:usage=realtime:cpu-used=8:safe"
	fi
	encoderVar="${printvalue%%;*}"
	if [[ -n "$encoderVar" ]]; then
		echo "	Found codec commandline: $encoderVar"
	else
		err="	ERR: No encoder parameters defined!"
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="$err"; write_etcd_global
		echo "$err"
		exit 1
	fi
	# We should now have all local input variables populated correctly
	generate_systemd_unit
}

generate_systemd_unit(){
	# Checks for requested device and regenerates the systemD unit if it is not available
	# For Audio we will select pipewire here as it seems to do a decent job of finding the current device or providing a null if none.
	audiovar="-s pipewire"
	# If we are running an encoder, we are now (by default) running a reflector also.
	if [[ -n "${HOST_IP:-}" ]]; then
		destinationipv4="$HOST_IP"
	else
		KEYNAME="/HOSTS/$hostNameSys/control/IP"; read_etcd_global
		destinationipv4="$printvalue"
	fi
	# N.B This isn't the same as ethernet MTU.
	# Revert this from 9000->1500 as an MTU of 9000 seems to be breaking now.
	UGMTU="1500"
	# Grab our inputVars.
	if [[ "$hostNameSys" = *"svr"* ]]; then
		KEYNAME="/HOSTS/$hostNameSys/server_commands"; read_etcd_global; serverInputvar="$(base64 -d <<<"$printvalue")"
		# Reject newlines/control chars to prevent systemd unit injection
		if [[ "$serverInputvar" =~ [$'\n\r\t'] ]] || [[ ! "$serverInputvar" =~ ^[a-zA-Z0-9_./\-:]+$ ]]; then
			echo "	ERR: Invalid characters in decoded serverInputvar, rejecting!"
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: Invalid serverInputvar"; write_etcd_global &
			unset serverInputvar
		fi
	else
		# Zero that out so nothing will be populated
		unset serverInputvar
	fi
	localInputvar="$commandLine"
	# Check if blankstatus != 1
	KEYNAME="/HOSTS/$hostNameSys/control/blankStatus"; read_etcd_global
	# This is a sparse array, not all values need to be set.
	# Note excl_init so we don't open all the input devices at once.
	commandLine=(\
		[1]="--tool uv" \
		[3]="--control-port 6162" \
		[4]="-f V:rs:200:250" \
		[11]="-t switcher:excl_init" [21]="$serverInputvar" [22]="$localInputvar" [29]="$audiovar" \
		[31]="-c $encoderVar" \
		[91]="-P 5004" [92]="-m $UGMTU" [93]="$destinationipv4")
	ugargs="${commandLine[*]}"
	local binaryFile
	if [[ -f "/var/wavelet_ramfs/ultragrid/squashfs-root/AppRun" ]]; then
		binaryFile="/var/wavelet_ramfs/ultragrid/squashfs-root/AppRun"
	else
		binaryFile="/usr/local/bin/ultragrid/squashfs-root/AppRun"
	fi
	cat > "/var/home/wavelet/.config/systemd/user/UltraGrid.Encoder.service" <<-EOF
		[Unit]
		Description=UltraGrid AppImage Encoder executable
		After=network-online.target
		Wants=network-online.target

		[Service]
		# Pin the encoder to the isolated data-path cores (from wavelet.conf)
		CPUAffinity=${ISOLATED_CPU:-}
		# Raise to real-time scheduling for consistent encode/decode timing
		LimitRTPRIO=55
		# Bounded mlock so the hot media buffers stay resident without locking all RAM
		LimitMEMLOCK=512M
		ExecStart=$binaryFile $ugargs
		KillMode=control-group
		TimeoutStopSec=1

		[Install]
		WantedBy=default.target
		EOF
	# Tell wavelet my encoder IP address, which is always my active network connection
	activeConnection="$(nmcli -t -f NAME,DEVICE c s -a | head -n 1)"
	activeConnectionIP="$(nmcli dev show "${activeConnection#*:}" | grep 'ADDRESS' | awk '{print $2}' | head -n 1)"
	systemctl --user daemon-reload
	systemctl --user enable UltraGrid.Encoder.service --now
	echo "	Encoder systemd unit instructed to start.."
	# sequence for streaming:
	# V4L2 / USB Devices:
	# 	first: vidcap_v4l2_init
	# 	second: [transmit] FEC symbol size: 41, symbols per packet: 218, payload size: 8938
	# 	final: [V4L2 capture] 140 frames in 5.00074 seconds = 27.9959 FPS
	# File Loop / Playback:
	#	File cap {Audio,Video} format
	# Decklink:
	#	[DeckLink capture] Format change detected (...)
	#	[DeckLink capture] Enable video input: (...)
	#
	# Once these sequences have gone through we can be confident we are streaming video from a v4l2 device
	local new_matches=0 encoderReady=0 primedSet=0 line
	while IFS= read -r line; do
		case "$line" in
			*vidcap_v4l2_init) (( ++new_matches )) ;;
			*transmit*FEC*symbol*size*symbols*per*packet*payload*size*) (( ++new_matches )) ;;
			*V4L2*capture]*frames*in*seconds*=*FPS) (( ++new_matches )) ;;
			*\[File*cap\.\]*Audio*format*) (( ++new_matches )) ;;
			*\[File*cap\.\]*Video*format*) (( ++new_matches )) ;;
			*\[DeckLink*capture\]*Format*change*detected*) (( ++new_matches )) ;;
			*\[DeckLink*capture\]*Enable*video*input*) (( ++new_matches )) ;;
		esac
		if (( new_matches >= 1 )) && (( primedSet == 0 )); then
			primedSet=1
			echo "		Encoder primed, setting key.."
			KEYNAME="/HOSTS/$hostNameSys/control/encoder_primed"; KEYVALUE="1"; write_etcd_global &
		fi
		if (( new_matches >= 3 )); then
			encoderReady=1
			break
		fi
	done < <(timeout 10 journalctl --user -u UltraGrid.Encoder -f 2>/dev/null)
	if (( encoderReady )); then
		echo "	Multiple UltraGrid log patterns detected, encoder is encoding!"
		KEYNAME="/HOSTS/$hostNameSys/control/encoder_ready"; KEYVALUE="1"; write_etcd_global &
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="OK: ENC STARTUP SUCCESS"; write_etcd_global &
	else
		echo "	Timeout waiting for encoder startup signatures."
		echo "	Stopping encoder unit so a bad input cannot be retried indefinitely.."
		systemctl --user stop UltraGrid.Encoder.service 2>/dev/null || true
		KEYNAME="/HOSTS/$hostNameSys/control/encoder_ready"; KEYVALUE="0"; write_etcd_global &
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: ENC STARTUP FAILURE"; write_etcd_global &
		exit 1
	fi
	echo "	UG Process generated and task started, moving on to setting channel index.."
	set_channelIndex
}

set_channelIndex(){
	# This previously resided in the controller, but makes more sense here.
	# Called after server or client encoder blocks have concatenated and generated their respective device maps and cmdlines
	if [[ ! -f "$deviceMapFile" ]]; then
		echo "	DEBUG: Device map file doesn't exist!"
		echo "	Attempting to regenerate input device map.."
		generate_local_args
		exit 0
	fi

	if [[ "$(cat /var/home/wavelet/.config/systemd/user/UltraGrid.Encoder.service)" != *"$localInputvar"* ]]; then
		echo "	SystemD unit missing local inputs!  Regenerating"
		generate_systemd_unit
	fi

	if [[ "$requestedInputHash" =~ ^[0-2]$ ]]; then
		echo "	Skipping static input processing.."
	else
		# USB-LOOP inputs are not resolvable via devpath_lookup
		local loopEntry loopSrc loopPathLabel
		KEYNAME="/HOSTS/$hostNameSys/inputs/$requestedInputHash"; read_etcd_global
		loopEntry="$printvalue"
		if [[ "$loopEntry" == *"USB-LOOP"* ]]; then
			loopSrc="${loopEntry#*;}"
			loopSrc="${loopSrc#*;}"
			loopSrc="${loopSrc%%;*}"
			devicePath="${loopSrc%/*}"
			loopPathLabel="${loopSrc##*/}"
			if [[ -z "$devicePath" || -z "$loopPathLabel" || "$devicePath" == "$loopSrc" ]]; then
				echo "	ERR: cannot parse USB-LOOP media path from entry: $loopEntry"
				KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: ENC bad loop entry"; write_etcd_global &
				exit 1
			fi
			if [[ ! -s "$devicePath" ]]; then
				# If the media is gone, stop the encoder so it cannot keep retrying a missing file.
				echo "	ERR: USB-LOOP media file missing or empty: $devicePath"
				systemctl --user stop UltraGrid.Encoder.service 2>/dev/null || true
				KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: ENC loop media missing"; write_etcd_global &
				exit 1
			fi
			local mapLine
			mapLine="$(grep -F " -t file:${devicePath} " "$deviceMapFile" || true)"
			[[ -z "$mapLine" ]] && mapLine="$(grep -F " -t file:${devicePath}:loop " "$deviceMapFile" || true)"
			if [[ -n "$mapLine" ]]; then
				channelIndex="$(cut -d ',' -f1 <<<"$mapLine")"
				echo "	USB-LOOP input $requestedInputHash mapped to channel index: $channelIndex ($devicePath)"
			else
				echo "	ERR: USB-LOOP input $requestedInputHash not present in device map (expected -t file:${devicePath})"
				KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: ENC loop input unmapped"; write_etcd_global &
				exit 1
			fi
		elif [[ -n "$devicePath" ]]; then
			# This should be populated from the controller call site
			printvalue="$devicePath"
		else
			KEYNAME="/HOSTS/$hostNameSys/inputs/devpath_lookup/$requestedInputHash"; read_etcd_global
		fi
#	    echo "	Device path lookup result for $requestedInputHash is: $printvalue"
		# USB-LOOP already resolved channelIndex above
		if [[ "$loopEntry" == *"USB-LOOP"* ]]; then
			printvalue=""
		elif [[ -z "$printvalue" ]]; then
			echo "	Device path lookup failure! Continue to fallback for net device.."
			printvalue="netDevIndirect"
		else
			devicePath="$printvalue"
			echo "	Requested input Hash; $requestedInputHash, path; $devicePath"
			# Match the device= field exactly so that something like /dev/video1 cannot resolve to a /dev/video10 entry.
			if grep -qF "device=$devicePath:" "$deviceMapFile" ; then
				channelIndex="$(grep -F "device=$devicePath:" "$deviceMapFile" | cut -d ',' -f1)"
				echo "	Entry found in host device map file, with channel index: $channelIndex"
			fi
		fi
	fi

	if [[ -z "$channelIndex" ]]; then
		if grep -q ",$requestedInputHash," "$deviceMapFile"; then
			channelIndex="$(grep -F ",$requestedInputHash," "$deviceMapFile" | cut -d ',' -f1)"
			echo "	Network device mapping found, channel index: $channelIndex"
		else
			echo "	devpath lookup failure! Proceeding to guess (may result in the wrong input being shown)"
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: ENC devpath lookup failure"; write_etcd_global &
			exit 1
		fi
	fi

	# Read the encoder selection, then pull the correct encoder cmdline
	if [[ -z "${encoderVar:-}" ]]; then
		KEYNAME="/UI/GROUPS/$groupHash/control/activeCodec"; read_etcd_global
		if [[ -z "$printvalue" ]]; then printvalue="libaom-av1"; fi
		KEYNAME="/UI/GLOBALS/CODECS/$printvalue"; read_etcd_global
		encoderVar="${printvalue%%;*}"
	fi
	echo "	Found codec commandline: $encoderVar"
	if [[ "$(cat /var/home/wavelet/.config/systemd/user/UltraGrid.Encoder.service)" == *"$encoderVar"* ]]; then
		echo "	Codec has not changed.."
	else
		generate_systemd_unit
	fi

	echo "	Switching encoder to channel ${channelIndex%,*}"
	response="$(nc 127.0.0.1 6162 <<<"capture.data ${channelIndex%,*}")"
	echo "	Task complete with response code: $response"
	# Task launched successfully - ensure healthStatus is updated
	if systemctl --user is-active UltraGrid.Encoder.service >/dev/null 2>&1; then
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="OK: ENC STARTUP SUCCESS"; write_etcd_global
	fi
	exit 0
}


#####
#
# Main
#
#####


start_timer
exec >/var/home/wavelet/logs/encoder.log 2>&1
trap 'stop_timer "$timer_id_out"; echo "Total: ${timer_duration}s" >&2' EXIT

deviceMapFile="/var/home/wavelet/device_map"
hostNameSys="$(hostname)"
requestedInputHash=""
groupHash=""
networkDeviceInput=""
devicePath=""

for i in "$@"; do
	case "$i" in
		*inputHash=*)
			requestedInputHash="${i#*=}";
			if [[ -z $requestedInputHash ]]; then
				echo "	Error:  Input hash value required"
				exit 0
			fi
			;;
		*devicePath=*)
			devicePath="${i#*=}"
			;;
		*groupHash=*)
			groupHash="${i#*=}";
			if [[ -z $groupHash ]]; then
				echo "	Error:  Group hash  value required"
				exit 0
			fi
			;;
		*netDevIngest=*)
			networkDeviceInput="${i#*=}";
			;;
	esac
done

#hostNamePretty="$(hostnamectl --pretty)"
exec >/var/home/wavelet/logs/encoder.log 2>&1
# Get this hosts group hash

if [[ -n "$networkDeviceInput" ]]; then
	echo "	Network device input provided!"
	networkDeviceCmdLine="$(base64 -d <<<"$networkDeviceInput")"
else
	unset networkDeviceInput
fi

# All encoders imply a reflector
# Check to see if reflector service exists, init if no.
echo "	Checking for reflector process.."
if [[ ! -f "/var/home/wavelet/.config/systemd/user/UltraGrid.Reflector.service" ]]; then
	echo "	Running reflector initialization.."
	"$WAVELET_REFLECTOR_MOD" "INIT" &
else
	echo "	Reflector running, continuing.."
fi

test_newDevice