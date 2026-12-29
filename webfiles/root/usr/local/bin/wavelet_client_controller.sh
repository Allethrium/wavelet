#!/bin/bash

# This module is responsible for orchestrating client activities based off key changes from /UI/HOSTS/$hostname/control
# It replaces the previous approach of having many different individual modules and watcher systemd services.
# The client controller runs on the client devices directly.

# /UI/HOSTS/$hostHash						-	the device prefix key and hostname
# /UI/HOSTS/$hostHash/control/IP			-	IP4 Addr
# /UI/HOSTS/$hostHash/control/blankStatus	-	function decides on what to do based off type, blanks the input/output
# /UI/HOSTS/$hostHash/control/rebootStatus	-	reboot flag for this host
# /UI/HOSTS/$hostHash/control/resetStatus	-	process term/restart to avoid cold reset
# /UI/HOSTS/$hostHash/control/revealStatus	-	displays a testcard from host if encoder, displays testcard on only host if decoder
# /UI/HOSTS/$hostHash/control/label 		-	changes the device pretty hostname
# /UI/HOSTS/$hostHash/control/PROMOTE 		-	switches clients between encoders or decoders
# /UI/HOSTS/$hostHash/hash 					-	does not change, this is the device's unique ID used to populate the webUI and identify it
# /UI/HOSTS/$hostHash/control/type			-	the device type
# /UI/HOSTS/$hostHash/groupHash				-	the identifying hash of the device's group membership

# Clients may also write to their own prefixes in /HOSTS/$hostNameSys///

# Therefore, this module may be thought of as informing hosts in /HOSTS/$hostNameSys, whereas the orchestrator handles the opposite flow.
# Note changes made by this module will automatically run through the orchestrator, so verification is built-in.
# This module should employ filtering to prevent malicious data being submitted from the UI, eventually.

# Source files
ETCDINTERACTIONMOD=""
if [[ -f /var/wavelet_ramfs/etcd_interaction_hooks.sh ]]; then
	source "/var/wavelet_ramfs/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/var/wavelet_ramfs/etcd_interaction_hooks.sh"
else
	source "/usr/local/bin/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/usr/local/bin/etcd_interaction_hooks.sh"
fi

WAVELET_DETECTV4L_MOD=""
if [[ -f "/var/wavelet_ramfs/wavelet_detectv4l.sh" ]]; then
	WAVELET_DETECTV4L_MOD="/var/wavelet_ramfs/wavelet_detectv4l.sh"
else
	WAVELET_DETECTV4L_MOD="/usr/local/bin/wavelet_detectv4l.sh"
fi

WAVELET_ENCODER_MOD=""
if [[ -f "/var/wavelet_ramfs/wavelet_encoder.sh" ]]; then
	WAVELET_ENCODER_MOD="/var/wavelet_ramfs/wavelet_encoder.sh"
else
	WAVELET_ENCODER_MOD="/usr/local/bin/wavelet_encoder.sh"
fi

WAVELET_SCREENCAST_MOD=""
if [[ -f "/var/wavelet_ramfs/wavelet_screencast.sh" ]]; then
	WAVELET_SCREENCAST_MOD="/var/wavelet_ramfs/wavelet_screencast.sh"
else
	WAVELET_SCREENCAST_MOD="/usr/local/bin/wavelet_screencast.sh"
fi

# Process inputs
detect_operation(){
	# Inputs are specified from the etcdctl process which spawns this module
	# Therefore they will be populated along with their revision numbers in ENV
	thisHostHash="${etcdKey#/UI/HOSTS/}"
	thisHostHash="${thisHostHash%%/*}"
	local control_suffix="${etcdKey#/UI/HOSTS/$thisHostHash/control/}"
	control_suffix="${control_suffix##*/}"
	if [[ "$thisHostHash" != "$hostHash" ]]; then
		# Not meant for this machine
		echo "	No match for this host hash: $thisHostHash"
		exit 0
	fi
#	echo -e "	Host Matching:\n		Key: $etcdKey\n		Value: $etcdValue"
	case "$control_suffix" in
		"label")			handler_function="event_relabel";;
		"authScreencast")	handler_function="authorize_screencast";;
		"blankStatus")		handler_function="event_blank";;
		"bannerStatus")		handler_function="event_host_banner";;
		"liveStreamStatus")	handler_function="event_host_liveStream";;
		"deprovision")		handler_function="event_deprovision";;
		"directMode")		handler_function="event_set_directMode";;
		"loopMode")			handler_function="event_set_loopMode";;
		"enableScreencast")	handler_function="toggle_screencast";;
		"GROUP")			handler_function="event_change_group";;
		"promote")			handler_function="event_promote";;
		"rebootStatus")	    handler_function="event_reboot";;
		"resetStatus")	    handler_function="event_reset";;
		"revealStatus")	    handler_function="event_reveal";;
		"updateImage")		handler_function="regenerate_staticImage";;
		"WAVELET_SOFTWARE_UPDATE")	handler_function="event_software_update";;
		"UIEnable")			handler_function="toggle_userInterface";;
		"videoSource")		handler_function="wavelet_run";;
		"confUpdate")		handler_function="update_config";;
		*) echo "	Invalid function key: $control_suffix"; exit 0;; #noop
	esac
	if [[ -n "$handler_function" ]] && declare -f "$handler_function" > /dev/null; then
        $handler_function
    fi
}

detect_operation_server(){
	# This specifically runs from the server and handles group and other UI signals
	if [[ "$etcdKey" == *"//"* ]] || [[ -z "$etcdKey" ]]; then
		# getting a double // delimeter or a null means we have a bad key, and we should noop it.
		exit 0
	fi
	echo "	Server Matching $etcdKey -- $etcdValue"
	if [[ "$etcdKey" == *"/deprovision"* ]]; then
		# we should start a deprovision timer here.
		event_deprovision_timer
	fi
	local control_suffix="${etcdKey#/UI/HOSTS/$thisHostHash/control/}"
	control_suffix="${control_suffix%%/*}"
	if [[ "$etcdKey" == "/UI/GLOBALS/control/GROUP-CREATE" ]]; then
		event_create_group
	elif [[ "$etcdKey" == "/UI/GLOBALS/control/GROUP-DELETE" ]]; then
		event_delete_group
	elif [[ "$etcdKey" == "/UI/GROUPS/"* ]]; then
		groupHash="${etcdKey#/UI/GROUPS/}"
		local control_suffix="${groupHash##*/}"
		groupHash="${groupHash%%/*}"
		# Guard: a valid group key is always a full sha256 hash. Anything else
		# is malformed/phantom data (e.g. source values like "1" or "2--2" that
		# were once used as group keys). Delete it so it cannot pollute the UI
		# or keep being re-emitted on every SSE reconnect.
		# Note the second if block prevents deletion of the entire groups prefix.
		if [[ ! "$groupHash" =~ ^[a-f0-9]{64}$ ]] && [[ "$groupHash" != "/UI/GROUPS/" ]]; then
			echo "	Auto-cleaning malformed group key: /UI/GROUPS/$groupHash"
			KEYNAME="/UI/GROUPS/$groupHash"; delete_etcd_key_prefix_global &
			exit 0
		fi
		case "$control_suffix" in
			"audioStatus")		handler_function="event_group_enable_audio";;
			"bannerStatus")		handler_function="event_group_enable_banner";;
			"blankStatus")		handler_function="event_group_host_blank";;
			"liveStreamStatus")	handler_function="event_group_liveStream";;
			"persistStatus")	handler_function="event_group_input_persist";;
			"rebootStatus")		handler_function="event_group_host_reboot";;
			"resetStatus")		handler_function="event_group_host_reset";;
			"revealStatus")		handler_function="event_group_host_reveal";;
			"bannercontent")	handler_function="event_group_set_bannerContent";;
			"liveStreamData")	handler_function="event_group_set_liveStreamConfig";;
			"blueToothMAC")		handler_function="event_group_set_blueToothMAC";;
			"sourceHash")		handler_function="event_group_set_video_source";;
			"staticImage")		handler_function="event_group_set_staticImage";;
			"activeCodec")		handler_function="event_group_set_codec";;
			"chainedToGroup")	handler_function="event_group_chaining";;
			*) exit 0;;
		esac
		if [[ -n "$handler_function" ]] && declare -f "$handler_function" > /dev/null; then
			$handler_function
		fi
	elif [[ "$etcdKey" == "/UI/HOSTS/"* ]]; then
		local thisHostHash
		thisHostHash="${etcdKey#/UI/HOSTS/}"
		thisHostHash="${thisHostHash%%/*}"
		# Note the second if block prevents deletion of the entire groups prefix.
    	if [[ ! "$thisHostHash" =~ ^[a-f0-9]{64}$ ]] && [[ "$thisHostHash" != "/UI/HOSTS/" ]]; then
    		# Guard: host keys are full sha256 hashes. Auto-clean malformed ones.
    		echo "	Auto-cleaning malformed host key: /UI/HOSTS/$thisHostHash"
    		KEYNAME="/UI/HOSTS/$thisHostHash"; delete_etcd_key_prefix_global &
    		exit 0
    	fi
    	if [[ "$thisHostHash" == "$hostHash" ]]; then
    		echo "	HOSTS operation targeted at server, proceeding to detect_operation.."
    		detect_operation
    	fi
	else
		echo "  Invalid key match, exiting."
		exit 0
	fi
}

# GROUP functionality
event_group_enable_audio() {
	# Enables audio output from the encoder in the group via bluetooth.
	# Note this does NOT enable audio output to wavelet decoders for latency and sync reasons.
	echo "		Enabling audio output to the MAC specified in group settings."
	echo "		Please note the installation engineer is responsible for ensuring the bluetooth device is available."
	# Get bluetooth MAC
	# ensure encoder is aware of these data
	# encoder handles the rest
}

event_group_enable_banner() {
	# Enables the graphical banner for all hosts in this group
	# The banner is rendered client-side via swayimg over the UltraGrid window
	local KEYVALUE
	if [[ "$etcdValue" == "1" ]]; then
	  echo "	Enabling banner for group $groupHash"
	  KEYVALUE="1"
	else
		# Privacy gate: the livestream cannot run without the banner visible.
		local liveStreamStatus="0"
		KEYNAME="/UI/GROUPS/$groupHash/control/liveStreamStatus"; read_etcd_global
		liveStreamStatus="${printvalue:-0}"
		if [[ "$liveStreamStatus" == "1" ]]; then
			echo "	Banner is required for the livestream; refusing to disable."
			return 0
		fi
	  echo "	Disabling banner for group $groupHash"
	  KEYVALUE="0"
	fi
	process_hostlist "bannerStatus" "$KEYVALUE"
}
event_group_set_bannerContent() {
	# Stores the group's banner text.
	local content="$etcdValue"
	content="${content//$'\r'/}"
	content="${content//$'\n'/ }"
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerContent"; read_etcd_global
	if [[ "$printvalue" == "$content" ]]; then
		return 0
	fi
	echo "	Setting bannerContent for group $groupHash: $content"
	local bannerStatus="0"
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerStatus"; read_etcd_global
	bannerStatus="${printvalue:-0}"
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerContent"; KEYVALUE="$content"
	write_etcd_global
	# Ensure we refresh the banner status for all clients in this group
	if [[ "$bannerStatus" == "1" ]]; then
		process_hostlist "bannerStatus" "1"
	fi
}

process_hostlist() {
	# Performs $1 for value $2 on $hostsInGroup array
    local groupHash="${groupHash:-}"
    if [[ "${processing_group[$groupHash]:-0}" == "1" ]]; then
        echo "	Warning: Already processing group $groupHash, skipping."
        return 0
    fi
	local hostFunction="$1"
	local hostValue="$2"
	local serverReboot
	serverReboot=0
	write_cmds=()
#	echo "	Getting hosts in group hash: $groupHash"
	get_hosts_in_group
	if [[ -z "${hostsInGroup[*]}" ]]; then
		echo "	No hosts in this group."
		return 0
	fi
    for host in "${hostsInGroup[@]}"; do
        if [[ "$host" == *"svr"* ]]; then
        	if [[ "$1" =~ ^(blank|reveal|promote)$ ]] ; then
        		# server should not respond to these toggle requests
        		# it will also check when directly activated with these control keys
        		continue
        	fi
        	if [[ "$1" == "reboot" ]]; then
        		serverReboot=1
        	fi
        fi
        write_cmds+=("/UI/HOSTS/$host/control/$hostFunction=$hostValue")
    done
	if [[ "$hostFunction" == "rebootStatus" ]] && [[ "$serverReboot" -eq 1 ]]; then
		# If the server is part of this group (IE daily reboot) the clients need to delay themselves rebooting
		hostValue="SVR"
    fi
	local txn_buffer=""
	for cmd in "${write_cmds[@]}"; do
		local k="${cmd%=*}"
		local v="${cmd#*=}"
		# Attempt to validate k and v to prevent etcd transaction injection
		if [[ ! "$k" =~ ^/UI/HOSTS/[^/]+/control/[a-zA-Z0-9_-]+$ ]] || [[ ! "$v" =~ ^[a-zA-Z0-9_-]+$ ]]; then
			echo "	ERR: Invalid characters in etcd transaction key/value, rejecting!"
			return 1
		fi
		txn_buffer+="put \"$k\" \"$v\""$'\n'
	done
	# Execute as a single transaction
	if [[ ${#write_cmds[@]} -gt 0 ]]; then
		local KEYDATA
		KEYDATA="
${txn_buffer}

"
#		echo "	Writing txn Data:"
#		echo "$KEYDATA"
		write_etcd_txn "$KEYDATA" &
		wait
	fi
	unset write_cmds
}

event_group_host_blank() {
	# Blanks all hosts in the group
	local KEYVALUE
	if [[ "$etcdValue" == "1" ]]; then
	  echo "	Blanking all hosts for group $groupHash"
	  KEYVALUE="1"
	else
	  echo "	Un-blanking all hosts for group $groupHash"
	  KEYVALUE="0"
	fi
	process_hostlist "blankStatus" "$KEYVALUE"
}
event_group_host_reboot() {
	# Reboots all hosts in the group
	if [[ "$etcdValue" != "1" ]]; then
		exit 0
	fi
	echo "	Rebooting all hosts for group $groupHash"
	process_hostlist "rebootStatus" "1"
	# reset the group key to 0
	KEYNAME="$etcdKey"; KEYVALUE="0"; write_etcd_global &
}
event_group_host_reset() {
	# Resets all hosts in the group
	if [[ "$etcdValue" != "1" ]]; then
		exit 0
	fi
	echo "	Resetting all hosts for group $groupHash"
	process_hostlist "resetStatus" "1"
}
event_group_host_reveal() {
	# Reveals all hosts in the group
	if [[ "$etcdValue" != "1" ]]; then
		exit 0
	fi
	echo "	Revealing all hosts for group $groupHash"
	process_hostlist "revealStatus" "1"
	(
    	# subshell so we don't hang the rest of the process
      	sleep 15
		echo "	Reverting reveal keyvalue after 15s wait"
      	KEYNAME="$etcdKey"; KEYVALUE=0; write_etcd_global &
    ) &
}
event_group_liveStream() {
	# Turns group livestreaming on/off.
	# Livestreaming cannot run without the room banner visible
	local bannerStatus="0"
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerStatus"; read_etcd_global
	bannerStatus="${printvalue:-0}"
	if [[ "$etcdValue" != "1" ]]; then
		echo "	Disabling livestreaming for group $groupHash.."
		pkill -f "ug\.sdp"
		# Clients drop the red notification banner; the content banner is independent and stays.
		process_hostlist "liveStreamStatus" "0"
		return 0
	fi
	echo "	Enabling livestreaming for group $groupHash.."
	if [[ "$bannerStatus" != "1" ]]; then
		echo "	Privacy gate: livestream requires a visible banner, enabling it."
		KEYNAME="/UI/GROUPS/$groupHash/control/bannerStatus"; KEYVALUE="1"; write_etcd_global
	fi
	# Banner first so the red notification can stack below it.
	process_hostlist "bannerStatus" "1"
	process_hostlist "liveStreamStatus" "1"
	# The push runs on the server only.
	if [[ "$hostNameSys" == *"svr"* ]]; then
		nohup /usr/local/bin/wavelet_livestream.sh >/dev/null 2>&1 &
	fi
}
event_group_set_liveStreamConfig() {
	# Stores the group's livestream target (URL;API key) for the ffmpeg relay.
	# Sanitize and skip no-op writes
	local data="$etcdValue"
	data="${data//$'\r'/}"; data="${data//$'\n'/ }"
	KEYNAME="/UI/GROUPS/$groupHash/control/liveStreamData"; read_etcd_global
	if [[ "$printvalue" == "$data" ]]; then
		return 0
	fi
	echo "	Setting liveStreamData for group $groupHash"
	KEYNAME="/UI/GROUPS/$groupHash/control/liveStreamData"; KEYVALUE="$data"
	write_etcd_global
}
event_group_input_persist() {
	# This tells wavelet_init to not reset the default to the static image option on system restart
	echo "	Enabling input persistence for this group.."
	# NOOP, by enabling it on the UI it's parsed on boot appropriately by the server/encoders.  Or should be pending testing.
}

# HOST functionality
event_deprovision(){
	# Deprovision functionality
	if [[ $hostNameSys == *"svr"* ]]; then
		echo "	ERR:  Server may not be deprovisioned!"
		exit 0
	fi
	if [[ "$etcdValue" == "1" ]]; then
		echo "	Deprovision flag is set.  System will deprovision itself.."
		echo "	Setting hard deprovision flag to start teardown timer.."
		targetHostName="/UI/HOSTS/$thisHostHash"; read_etcd_global; targetHostName="$printvalue"
		KEYNAME="/HOSTS/$targetHostName/DEPROVISION"; KEYVALUE="1"; write_etcd_global
		security_layer_deprovision
		echo "	Host deprovisioning.."
		shred -u /var/home/wavelet/.ssh/secrets
		shred -u /var/home/wavelet/config
		shutdown -P now
	else
		echo "	Deprovision key is set to 0, doing nothing.."
		exit 0
	fi
}
event_deprovision_timer(){
	if [[ $hostNameSys == *"svr"* ]]; then
		echo "	ERROR: Server may not deprovision!"
		exit 0
	fi
	if [[ "$etcdValue" == "1" ]]; then
		# This starts a timer which will activate wavelet_deprovision_watcher to perform cleanup
		if [[ -z "$thisHostHash" ]]; then
			echo "	ERR: hostHash is null, cannot continue!"
			exit 0
		fi
		echo "	Deprovision flag is set.  System will deprovision itself.."
		echo "	Setting hard deprovision flag to start teardown timer.."
		# Get hostname from the UI/HOSTS/hostHash key
		# As we already know our own hostname, this is another guard to ensure etcd set everything correctly.
		KEYNAME="/UI/HOSTS/$thisHostHash"; read_etcd_global
		targetHostName="$printvalue"
		if [[ -z "$targetHostName" ]]; then
			echo "	ERR: target host name is null, cannot continue!"
			exit 0
		fi
		echo "	Writing deprovision key for $targetHostName"
		KEYNAME="/HOSTS/$targetHostName/DEPROVISION"; KEYVALUE="1"; write_etcd_global
	else
		echo "	Deprovision key is set to 0, doing nothing.."
		exit 0
	fi
}
security_layer_deprovision(){
	echo "		Removing client from IPA Domain.."
	ipa-client-install --uninstall
	echo "		Removing pregenerated configs.."
	rm -rf /var/home/wavelet/config
	echo "		Removal complete.  This host may be redeployed by imaging from scratch via PXE.  It will not be able to reconnect to Wavelet in its current state."
}
# Device redetect functionality
device_redetect(){
	# Populate available devices
	echo "		Calling detectv4l with redetect flag.."
	"$WAVELET_DETECTV4L_MOD" "redetect"
	exit 0
}

# Update software functionality
event_software_update(){
	local triggerValue="${etcdValue//\"/}"
	if [[ "$triggerValue" != "1" ]]; then
		# 0 = update already applied (or reset by the orchestrator), noop to avoid loops.
		exit 0
	fi
	echo "	WAVELET_SOFTWARE_UPDATE flag detected, pulling update package from server.."
	local serverVar="${SVR_HOSTNAME:-$(dnsdomainname)}"
	local tarballUrl="http://${serverVar}:8080/ignition/wavelet_files_update.tar.gz"
	local checksumUrl="http://${serverVar}:8080/ignition/wavelet_files_update.tar.gz.sha256"
	local workDir="/var/home/wavelet/config/setup/software_update"
	mkdir -p "$workDir"
	if ! curl -s -L --max-time 300 -o "$workDir/wavelet_files_update.tar.gz" "$tarballUrl"; then
		echo "	ERR:  Could not download $tarballUrl"
		rm -rf "$workDir"
		return 0
	fi
	if ! curl -s -L --max-time 30 -o "$workDir/wavelet_files_update.tar.gz.sha256" "$checksumUrl"; then
		echo "	ERR:  Could not download $checksumUrl"
		rm -rf "$workDir"
		return 0
	fi
	# Verify the outer tarball's sha256 (server regenerated this with every publish)
	local expectedSha actualSha
	expectedSha="$(awk '{print $1}' "$workDir/wavelet_files_update.tar.gz.sha256" | head -1)"
	actualSha="$(sha256sum "$workDir/wavelet_files_update.tar.gz" | cut -d' ' -f1)"
	if [[ -z "$expectedSha" || "$expectedSha" != "$actualSha" ]]; then
		echo "	ERR:  Checksum verification failed for wavelet_files_update.tar.gz"
		echo "		Expected: $expectedSha"
		echo "		Actual:   $actualSha"
		rm -rf "$workDir"
		return 0
	fi
	echo "	Checksum verification passed, extracting sub-archives.."
	# The outer archive carries the sub-archives and a .sha256 listing each sub-archive's digest.
	rm -rf "$workDir/webfiles"
	mkdir -p "$workDir/webfiles"
	if ! tar xf "$workDir/wavelet_files_update.tar.gz" -C "$workDir/webfiles"; then
		echo "	ERR:  Failed to extract wavelet_files_update.tar.gz"
		rm -rf "$workDir"
		return 0
	fi
	# Verify every sub-archive against the manifest before touching system paths
	local manifestOk="true" subArchive expectSha subActual
	while read -r subArchive expectSha; do
		[[ -z "$subArchive" || "$subArchive" == \#* ]] && continue
		subActual="$(sha256sum "$workDir/webfiles/$subArchive" 2>/dev/null | cut -d' ' -f1)"
		if [[ "$subActual" != "$expectSha" ]]; then
			echo "	ERR:  Manifest mismatch for $subArchive (expected $expectSha, got $subActual)"
			manifestOk="false"
		fi
	done < "$workDir/webfiles/MANIFEST.sha256"
	if [[ "$manifestOk" != "true" ]]; then
		rm -rf "$workDir"
		return 0
	fi
	echo "	Manifest verification passed, applying update.."
	# Apply the sub-archives to the live system paths
	tar xJf "$workDir/webfiles/etc.tar.xz" -C / --no-same-owner --no-same-permissions 2>/dev/null || \
		echo "	WARN: etc.tar.xz extraction reported errors"
	tar xJf "$workDir/webfiles/wavelethome.tar.xz" -C / --no-same-owner --no-same-permissions || {
		echo "	ERR:  wavelethome.tar.xz extraction failed"
		rm -rf "$workDir"
		return 0
	}
	tar xJf "$workDir/webfiles/usrlocalbin.tar.xz" -C / --no-same-owner --no-same-permissions || {
		echo "	ERR:  usrlocalbin.tar.xz extraction failed"
		rm -rf "$workDir"
		return 0
	}
	# Post-extraction ownership and permissions (matches the installer update script)
	chown -R wavelet:wavelet "/var/home/wavelet" 2>/dev/null || true
	chown -R wavelet-root:wavelet-root "/var/home/wavelet-root" 2>/dev/null || true
	chmod 0755 "/var/home/wavelet/http" 2>/dev/null || true
	chmod -R 0755 "/var/home/wavelet/http-php" 2>/dev/null || true
	chmod 0755 /usr/local/bin/* 2>/dev/null || true
	# Keep the ramfs module copy in sync if it is mounted
	if [[ -d "/var/wavelet_ramfs" ]]; then
		cp -af /usr/local/bin/* /var/wavelet_ramfs/ 2>/dev/null || true
	fi
	rm -rf "$workDir"
	# Report completion through our own /HOSTS prefix.
	echo "	Software update applied on $(hostname), reporting completion.."
	KEYNAME="/HOSTS/$hostNameSys/control/WAVELET_SOFTWARE_UPDATE"; KEYVALUE="0"; write_etcd_global
	KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="OK: SOFTWARE UPDATED"; write_etcd_global &
	# Modules are re-sourced fresh on every watch event, so the new code is already live.
	(
		sleep 5
		systemctl --user daemon-reload
		systemctl --user restart wavelet_client_controller.service
	) >/dev/null 2>&1 &
	return 0
}

# Reboot functionality
event_reboot(){
	if [[ -z "$etcdValue" ]]; then
		exit 0
	fi
    if [[ "$etcdValue" == 1 ]]; then
    	# Normal reboot
	    echo -e "\n     System Reboot \n\n\n\n***SYSTEM IS GOING DOWN FOR REBOOT IMMEDIATELY***\n\n\n"
	    KEYNAME="/HOSTS/$hostNameSys/control/rebootStatus"; KEYVALUE=0; write_etcd_global &
	    KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="UNR: REBOOTING"; write_etcd_global
	    systemctl reboot -i
    elif [[ "$etcdValue" == "SVR" ]]; then
    	# This reboot occurs daily, and therefore clients must wait for the server to come back up before rebooting.
    	if [[ "$hostNameSys" != *"svr"* ]]; then
			KEYNAME="/HOSTS/$hostNameSys/control/rebootStatus"; KEYVALUE=0; write_etcd_global &
			# Error display generates a visual, and also updates the host health key,
			generate_errorDisplay "UNR: REBOOT IN $sleepTimer"
    		sleep $sleepTimer
			systemctl reboot -i
    	else
    		# we are the server and reboot immediately with a 30+ second head start.
			KEYNAME="/HOSTS/$hostNameSys/control/rebootStatus"; KEYVALUE=0; write_etcd_global &
    		systemctl reboot -i
	    fi
	else
		exit 0
    fi
}
# Reset functionality
event_reset(){
	# Reset the appImage service
	echo "		Decoder Reset flag change detected, resetting flag and restarting the UltraGrid service.."
	if [[ "$etcdValue" == 1 ]]; then
		systemctl --user restart UltraGrid.Decoder.service --no-block
		KEYNAME="/HOSTS/$hostNameSys/control/resetStatus"; KEYVALUE="0"; write_etcd_global &
	    KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="WARN: RESTARTING ULTRAGRID"; write_etcd_global &
		reapply_ug_window_state
		echo  "     Task Complete."
		exit 0
	fi
}
updatelocalConfig(){
	# Takes input ARG=$KEYNAME, value in $KEYVALUE
	local confKey="$1"
	configFile="/var/home/wavelet/config/$hostNameSys.conf"
	local safeValue="${KEYVALUE//$'\n'/}"
	safeValue="${safeValue//$'\r'/}"
	safeValue="${safeValue//\"/}"
	if grep -q "^export $confKey=" "$configFile"; then
		# Replace the entire line
		local tmpFile; tmpFile="$(mktemp)"
		grep -v "^export $confKey=" "$configFile" > "$tmpFile"
		echo "export $confKey=\"$safeValue\"" >> "$tmpFile"
		cat "$tmpFile" > "$configFile"
		rm -f "$tmpFile"
	else
		echo "export $confKey=\"$safeValue\"" >> "$configFile"
	fi
}
# Blank functionality
event_blank(){
	# Work out which subfunction to call based off our type and key value.
	echo "	Testing call-in value for blankStatus: $etcdValue"
	if [[ "$hostNameSys" == *"svr"* ]]; then
		exit 0
	fi
	# Get current channelData
	if [[ "$etcdValue" == "0" ]]; then
		event_unblank
		pactl set-sink-unmute "$(pactl get-default-sink)" 1
		KEYNAME="/HOSTS/$hostNameSys/control/blankStatus"; KEYVALUE="0"; write_etcd_global &
		updatelocalConfig "blankStatus"
	else
		echo "	Blank flag change detected (blank), switching host to blank input channel (3).."
		# mute audio for this output as privacy is implied
		pactl set-sink-mute "$(pactl get-default-sink)" 1
		# Now, we switch channel to option 3 which is always the blank screen
		controlPortCmd="capture.data 3"; netCat "6161" "$controlPortCmd"
		KEYNAME="/HOSTS/$hostNameSys/control/blankStatus"; KEYVALUE="1"; write_etcd_global &
		updatelocalConfig "blankStatus"
		# Update local config with the channel data so that we can switch back
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global; KEYVALUE="$printvalue"
		updatelocalConfig "channelData"
	fi
}
event_unblank(){
	# Separate function because we need to read channelData to discover our last state.
	if [[ "$hostNameSys" == *"svr"* ]]; then
		exit 0
	fi
	local channelIndex; local channelSourceHash
	echo -e "	Blank flag change detected (unblank), switching host to selected input channel..\n"
    pactl set-sink-mute "$(pactl get-default-sink)" 0
    # Get channel data from persistent key
    if [[ -z "$channelData" ]]; then
    	KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global
    	channelData="$printvalue"
    	if [[ -z "$channelData" ]]; then
	    	echo "	Warning: No channelData value found, defaulting to channel 1"
	    	channelData="1-1"
	    fi
	    KEYVALUE="$channelData"
	    updatelocalConfig "channelData"
	fi
    channelIndex="${channelData%%-*}"
    channelSourceHash="${channelData##*-}"
    echo "	Previous video source is on channel: $channelIndex with source hash: $channelSourceHash"
	controlPortCmd="capture.data $channelIndex"; netCat "6161" "$controlPortCmd"
}
event_host_banner(){
	# Handles displaying a banner.
	# The banner content lives on the group key /UI/GROUPS/$groupHash/control/bannerContent
	echo "	Testing call-in value for bannerStatus: $etcdValue"
	if [[ "$hostNameSys" == *"svr"* ]]; then
		exit 0
	fi
	# Resolve groupHash; fall back to etcd if the conf has no GROUP_HASH.
	if [[ -z "$groupHash" ]]; then
		KEYNAME="/UI/HOSTS/$thisHostHash/groupHash"; read_etcd_global
		groupHash="$printvalue"
	fi
	if [[ "$etcdValue" == "1" ]]; then
		echo "	Banner ON, activating overlay.."
		KEYNAME="/HOSTS/$hostNameSys/control/bannerStatus"; KEYVALUE="1"; write_etcd_global
		updatelocalConfig "bannerStatus"
		banner_activate
	else
		echo "	Banner OFF, deactivating overlay.."
		KEYNAME="/HOSTS/$hostNameSys/control/bannerStatus"; KEYVALUE="0"; write_etcd_global
		updatelocalConfig "bannerStatus"
		banner_deactivate
	fi
}
event_host_liveStream(){
	# Red livestream notification banner
	# May be copresent with info banner
	echo "	Testing call-in value for liveStreamStatus: $etcdValue"
	if [[ "$hostNameSys" == *"svr"* ]]; then
		exit 0
	fi
	KEYNAME="/HOSTS/$hostNameSys/control/liveStreamStatus"; KEYVALUE="$etcdValue"; write_etcd_global
	updatelocalConfig "liveStreamStatus"
	get_swaySocket || return 0
	if [[ "$etcdValue" == "1" ]]; then
		echo "	Livestream ON, showing notification banner.."
		banner_activate
	else
		echo "	Livestream OFF, hiding notification banner.."
		# Set here so the kill works without a prior activate in this process.
		BANNER_LS_APP_ID="waveletbannerls"
		swaymsg -s "$swaySocket" "[app_id=\"$BANNER_LS_APP_ID\"] kill" >/dev/null 2>&1
	fi
}
event_relabel(){
	# Relabel Functionality
	if [[ "$hostNameSys" != *"svr"* ]]; then
		echo "      Relabeling this host.."
		hostnamectl --pretty hostname "$etcdValue"
	else
		echo "		Server cannot be relabeled."
	fi
}
event_reveal(){
	# shows a test card on the host(s) in question for 15 seconds, then reverts to previous channel
	if [[ "$hostNameSys" == *"svr"* ]] || [[ "$etcdValue" == "0" ]] || [[ -z "$etcdValue" ]]; then
		exit 0
	fi
   	local channelIndex; local channelSourceHash
   	echo "	Showing testcard on this client for 15 seconds.."
    # Get channel data from persistent key
    if [[ -z "$channelData" ]]; then
    	KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global
    	channelData="$printvalue"
    	if [[ -z "$channelData" ]]; then
	    	echo "	Warning: No channelData value found, defaulting to channel 1"
	    	channelData="1-1"
	    fi
	    KEYVALUE="$channelData"
	    updatelocalConfig "channelData"
	fi
    channelIndex="${channelData%%-*}"
    channelSourceHash="${channelData##*-}"
   	controlPortCmd="capture.data 2"; netCat "6161" "$controlPortCmd"
   	(
   		# subshell so we don't hang the rest of the process
   		sleep 15
   		KEYNAME="/HOSTS/$thisHostHash/control/revealStatus"; KEYVALUE=0; write_etcd_global &
    	echo "	Previous video source is on channel: $channelIndex with source hash: $channelSourceHash"
		controlPortCmd="capture.data $channelIndex"; netCat "6161" "$controlPortCmd"
	) &
}

remove_associated_inputs(){
	echo "      Removing input devices associated with my hostname.."
	# Since we are running on the affected host here, all we need do is look at an array output of /hostname/inputs/devpath_lookup
	KEYNAME="/HOSTS/$hostNameSys/inputs/devpath_lookup"; read_etcd_prefix_global; devPath=("$printvalue")
	for i in "${devPath[@]}"; do
		echo "      Calling wavelet_detect_v4l.sh to remove $i"
		# Detectv4l will now handle graceful removal of all device keys from the videopath of the device I.E /dev/video0 parsed as _dev_video0
		"$WAVELET_DETECTV4L_MOD" "delete" "${i//_\//}"; sleep 2
	done
	KEYNAME="/HOSTS/$hostNameSys/INPUT_DEVICE_PRESENT"; delete_etcd_key_global &
}
set_newHostName(){
	myNewHostname="$1"
	if hostnamectl hostname --pretty "$myNewHostname"; then
		echo -e "\n     Host Name set as $myNewHostname successfully!, writing relabel_active to 0."
		KEYNAME="/HOSTS/$hostNameSys/relabel_active"; KEYVALUE="0";	write_etcd_global &
		KEYNAME="/HOSTS/$hostNameSys/RECENT_RELABEL"; KEYVALUE="1"; write_etcd_global &
		echo "      Done, no further actions needed."
	else
		echo "     Hostname change command failed, please check logs"
	fi
}
# Promotion functionality
event_promote(){
	echo "	Host type is: $hostType"
	if [[ "$hostType" == "svr" ]]; then
		echo "	Server cannot be promoted/demoted."
		exit 0
	fi
	# Switches the type designator under /hostLabel/$(hostname)/control/type
	# This is now checking and modifying the local host's /type key from what was set in the UI.
	if [[ "$etcdValue" = "1" ]]; then
		echo "		Switching to an encoder"
		updateLocalConfig "HOST_TYPE"
		KEYNAME="/HOSTS/$hostNameSys/control/type"; KEYVALUE="enc"; write_etcd_global
		# Launch detectV4l so that we generate a list of attached devices
		"$WAVELET_DETECTV4L_MOD" "redetect"
		# terminate existing UG decoder tasks
		systemctl --user disable \
			UltraGrid.Decoder.service --now
		# Generate reflector service
		local targetFile
		if [[ -f "/var/wavelet_ramfs/wavelet_reflector.sh" ]]; then
			targetFile="/var/wavelet_ramfs/wavelet_reflector.sh"
		else
			targetFile="/usr/local/bin/wavelet_reflector.sh"
		fi
		# Note the wrapper files do not reside on the ramdisk
		cat > "/var/home/wavelet/.config/systemd/user/wavelet_reflector.service" <<-EOF
			[Unit]
			Description=Wavelet wavelet_reflector
			After=network-online.target
			Wants=network-online.target

			[Service]
			Type=simple
			ExecStart=/var/lib/wavelet/bin/wavelet/wavelet_client_controller_wrapper.sh 'wavelet' '/HOSTS/%H/DECODER_SUB_LIST' "$targetFile"
			Restart=always
			RestartSec=10s
			# Security hardening
			NoNewPrivileges=true
			PrivateTmp=true
			ProtectSystem=strict
			# ProtectHome=true
			RuntimeDirectory=wavelet_reflector
			RuntimeDirectoryMode=0700
			# Memory protection
			MemoryDenyWriteExecute=true
			SystemCallArchitectures=native

			[Install]
			WantedBy=default.target
		EOF
		systemctl --user daemon-reload
		systemctl --user restart wavelet_reflector.service
		# launch encoder process and ensure we have the proper blank image available
		notifyID="$(notify-send -h string:x-mako-align:center "Currently Running Encoder Process")"
		echo "$notifyID" > "/var/home/wavelet/config/notifyID"
		# An encoder will take no further action until it receives an actionable videoSource value from etcd.
	else
		echo "		Switching to become a decoder.."
           updateLocalConfig "HOST_TYPE"
		KEYNAME="/HOSTS/$hostNameSys/control/type"; KEYVALUE="dec"; write_etcd_global
		remove_associated_inputs
		# Terminate encoder processes
		systemctl --user disable \
			UltraGrid.Encoder.service \
			wavelet_reflector.service \
			UltraGrid.Reflector.service --now
		notifyID="$(cat /var/home/wavelet/config/notifyID)"
		notify-send -r="$notifyID" -e "Encoder task stopped"
		# Call decoder
		wavelet_run
	fi
}
toggle_userInterface() {
	# Enables the UI and switches UltraGrid from fullscreen mode to windowed mode.
	# perform workspace config.  In non-UI mode, UG's args will be :fs for fullscreen.
	# Legacy settings from config file
	# for_window [app_id="uv"] floating enable, fullscreen enable
	# for_window [class="uv"] floating enable, fullscreen enable
	# Abort the whole toggle if sway is unreachable
	get_swaySocket || { echo "	ERROR: sway socket unavailable, aborting UI toggle."; return 1; }
	# Set here so the banner presence checks work without a prior activate in this process.
	BANNER_APP_ID="waveletbanner"
	echo "	Checking for running UltraGrid container.."
	local width; local height; local displayResolution; local noDecoderWindow; local workspace
	noDecoderWindow=false
	if [[ "$etcdValue" == 0 ]] || [[ -z "$etcdValue" ]]; then
		echo "	Disabling UI functionality on this device.."
		notify-send -e "UI Disabled"
		rm -rf "/var/home/wavelet/config/webui.enabled"
		# Clear the launch rate-limit stamp so a quick disable/enable cycle re-launches promptly.
		rm -f "/var/home/wavelet/config/webui_launch.stamp"
		if [[ -n "$(banner_find_con_id "$BANNER_APP_ID")" ]]; then
			# Banner is up: UG is already tiled from banner activation and
			# must stay that way - fullscreen UV would cover the banner.
			echo "	Banner active, keeping UltraGrid tiled for it.."
			pkill -x waybar
		else
			uiDisable_moveUGWindow
		fi
		swaymsg -s "$swaySocket" '[app_id="org.mozilla.firefox"] kill' 2>/dev/null
		# Revert to the workspace holding the primary content after disabling UI.
		if [[ "$hostNameSys" == *"svr"* ]]; then
			swaymsg -s "$swaySocket" "workspace 1"
		else
			swaymsg -s "$swaySocket" "workspace 2"
		fi
		# Send more insistent termination signal to firefox if still running (hung etc.)
		# pkill firefox
	else
		echo "	Enabling Web interface on this host.  Recommend keyboard/mouse as Human Interface Device!"
		notify-send -e "UI Enabled"
		# Determine workspace for enabling UI.
		# The UG window lives on workspace 2 so browser must launch there too
		if [[ "$hostNameSys" == *"svr"* ]]; then
			local bootUptimeSecs
			bootUptimeSecs="$(awk '{printf "%d", $1}' /proc/uptime)"
			if (( bootUptimeSecs < 180 )); then
				workspace=2
			else
				workspace=3
			fi
		else
			workspace=2
		fi
		# Resolve the server URL
		local svrUrl="${SVR_HOSTNAME:-${serverHostname:-$(dnsdomainname)}}"
		if [[ -z "$svrUrl" ]]; then
			echo "	ERROR: No server hostname resolvable, cannot launch browser at a usable URL."
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: No server hostname for UI"; write_etcd_global &
			return 1
		fi
		uiEnable_moveUGWindow
		echo "$workspace" > "/var/home/wavelet/config/webui.enabled"
		# A banner may have killed waybar; UI mode wants the bar back.
		if ! pidof -x waybar >/dev/null 2>&1; then
			echo "	Banner had killed waybar, bringing it back.."
			swaymsg -s "$swaySocket" exec waybar
		fi
		# Banner stays in place, refreshed
		if [[ -n "$(banner_find_con_id "$BANNER_APP_ID")" ]]; then
			banner_activate
		fi
		# Only ever launch one browser
		local existingBrowser; local launchStampFile="/var/home/wavelet/config/webui_launch.stamp"
		local lastLaunch=0; local nowEpoch; nowEpoch="$(date +%s)"
		existingBrowser="$(banner_find_con_id "org.mozilla.firefox")"
		if [[ -f "$launchStampFile" ]]; then
			lastLaunch="$(cat "$launchStampFile" 2>/dev/null)"
			[[ "$lastLaunch" =~ ^[0-9]+$ ]] || lastLaunch=0
		fi
		if [[ -n "$existingBrowser" ]]; then
			echo "	Web browser already running (con $existingBrowser), not launching a duplicate."
		elif (( nowEpoch - lastLaunch < 20 )); then
			echo "	Browser launch already in progress (${nowEpoch}s - ${lastLaunch}s < 20s), skipping duplicate."
		else
			echo "$nowEpoch" > "$launchStampFile"
			echo "	Launching web browser on workspace $workspace with args:  /usr/bin/firefox $svrUrl"
			swaymsg -s "$swaySocket" "workspace $workspace"
			swaymsg -s "$swaySocket" exec "/usr/bin/firefox $svrUrl"
		fi
	fi
}
toggle_screencast(){
	# This is a stub implementation as there are many WiDi/Peering issues to overcome.
	# Screencasting has been enabled for this client.  Implies already encoder.
	# The button shouldn't appear on hosts without a capable WiFi card (control/screenCastCapable)
	if [[ -f "/var/home/wavelet/config/screenCastActive" ]]; then
    	echo "		ScreenCast already active, disabling service."
    	# disable the quadlet
    	# remove input data from host to depopulate the input option on UI
    	# remove all screencast keys from the host entry.
		/usr/local/bin/wavelet_screencast.sh down "$screenCastDevice"
    	rm -rf "$HOME/.config/containers/systemd/screencast.container"
    	# screencast must have been enabled at least once for this to work.
		KEYDATA="mod(\"$BASEKEYNAME/control/enableScreencast\") > \"0\"

del \"$BASEKEYNAME/control/authorizeScreencast\"
del \"$BASEKEYNAME/control/screencastActive\"
del \"$BASEKEYNAME/control/screencastRequest\"

"
		write_etcd_txn "$KEYDATA" &
		rm -rf "/var/home/wavelet/config/screenCastActive"
		rm -rf "/var/home/wavelet/config/screencast/device.connected"
    	exit 0
	else
		local screenCastDevice
		BASEKEYNAME="/HOSTS/$hostNameSys"
		if [[ "$hostType" != "enc" ]]; then
			echo "	Enabling screenCast for this encoder"
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: Not encoder"; write_etcd_global &
			exit 0
			# If not encoder -> exit ERR (log to frontend client control)
		fi
		KEYNAME="/HOSTS/$hostNameSys/control/screenCastCapable"; read_etcd_global; screenCastDevice="$printvalue"
		if [[ -z "$screenCastDevice" ]]; then
			message="	ERR: No device name available!"
			echo "$message"; KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="$message"; write_etcd_global &
			exit 0
		fi
		if ! /usr/local/bin/wavelet_screencast.sh up "$screenCastDevice"; then
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"
			KEYVALUE="ERR: Screencast bring-up failed on $screenCastDevice"
			write_etcd_global &
			exit 0
		fi
		touch "/var/home/wavelet/config/screenCastActive"
		# Block until a peer arrives (sinkctl wrapper writes this).
		until [[ -f "/var/home/wavelet/config/screencast/device.connected" ]]; do
			sleep 0.1
		done
		# TODO change this to the local machine $HOME/config/$hostname.conf file.
		peerInfo="$(< /var/home/wavelet/config/screencast/device.connected)"
		KEYNAME="/HOSTS/$hostNameSys/control/screencastRequest"; KEYVALUE="$peerInfo"; write_etcd_global &
		rm -f /var/home/wavelet/config/screencast/device.connected
		# authorize_screencast() is invoked later by the /control/authScreencast key path.
		# Listen for connections, when connection detected a local flag is written
		until [[ -f "/var/home/wavelet/config/screencast/device.connected" ]]; do
			sleep .1
		done
		KEYNAME="/HOSTS/$hostNameSys/control/screencastRequest"; KEYVALUE="screenCastDevice"; write_etcd_global &
		rm -rf "/var/home/wavelet/config/screencast/device.connected"
		# Now nothing happens until we get the authorized flag back from the frontend.
	fi
}

authorize_screencast(){
	# Step 2 of screencasting.   Called from /control/screencastApproved
	echo "	Pending screencast is authorized! Setting up screencast sink and enabling as UG source!"
	# Here we would in broad strokes
	# perform the most efficient command line tasks to inject the streaming source to UltraGrid as an additional switcher option
	# Write the appropriate key in our inputs to populate this additional input under this host's encoder options
}

# Video source functionality
event_group_set_video_source() {
	# Server-only
	# Triggered by activity in /UI/GROUPS/$groupHash/control/sourceHash
	# Our first task is to get a list of hosts within the group
	echo "	Working on group video source event.."
	local KEYNAME; local KEYVALUE; local groupHash; local hostSourceData; local hostSourceKey
	groupHash="${etcdKey#/UI/GROUPS/}"
	groupHash="${groupHash%%/*}"
	# Source change resets any indirect encoder claim from the previous source
	KEYNAME="/UI/GROUPS/$groupHash/control/indirectSourceOwner"; delete_etcd_key_global &
	get_hosts_in_group
	echo "	Hosts in group (hash value):"
	for h in "${hostsInGroup[@]}"; do
		echo "		$h"
	done
	if [[ "$etcdValue" =~ ^(0|1|2|3)$ ]]; then
	    KEYNAME="/UI/GROUPS/$groupHash/control/previousVideoSourceKey"; KEYVALUE="$etcdValue--$etcdValue"; write_etcd_global &
		unset decoderSubscribecmd
		cmd="del"
		event_process_group_videoSource_hosts
	else
		echo "	Not static input, setting source hash and stream data for hosts in group.."
    	cmd="put"
    	# Capture the output of event_get_subscribeStreamCommand into local variables
    	mapfile -t cmdOutput < <(event_get_subscribeStreamCommand)
    	local directMode="${cmdOutput[0]}"
    	local decoderSubType="${cmdOutput[1]}"
    	local decoderSubscribecmd="${cmdOutput[2]}"
    	if [[ -n "$decoderSubscribecmd" ]]; then
    		echo "	Populated base64 commandline: $decoderSubscribecmd, for subType $decoderSubType, with mode: $directMode"
    	else
    		echo "	No special decoder commands required.  UltraGrid local source."
    	fi
    	event_process_group_videoSource_hosts
	fi
}

event_get_subscribeStreamCommand(){
   	# Server only
   	# This returns the correct subscribe stream command for the input device that's been selected --
   	# If that device is a network device which requires specific inputs
   	# Outputs: decoderSubType decoderSubscribecmd
   	local KEYNAME; local KEYVALUE; local printvalue; local deviceHostName; local hostIP
	if [[ -n "${_inputDeviceMap[$etcdValue]:-}" ]]; then
		hostSourceKey="${_inputDeviceMap[$etcdValue]}"
	else
		return 1
	fi
	KEYNAME="$hostSourceKey"; read_etcd_global; hostSourceData="$printvalue"
#	hostUIKey="${hostSourceKey%/inputs/*}"
	# Generate the device fields hostSourceData - note ordering
	hostIP="${hostSourceData%;*}"
	deviceHostName="${hostIP#*;}"
	hostIP="${hostIP%%;*}"
	deviceHostName="${deviceHostName%%;*}.$(dnsdomainname)"
	if [[ "$hostSourceData" == *"NDI"* ]] || [[ "$hostSourceData" == *"RTSP"* ]]; then
		# Check directMode in the HOSTS prefix (not UI)
		KEYNAME="/HOSTS/$deviceHostName/control/directMode"; read_etcd_global
		local directMode="$printvalue"
		if [[ "$directMode" == "1" ]]; then
			# Verify the device still has the subscription command available
			KEYNAME="/HOSTS/$deviceHostName/uv_stream_cmd/subscribeStream"; read_etcd_global
			if [[ -n "$printvalue" ]]; then
				KEYNAME="/HOSTS/$deviceHostName/subType"; read_etcd_global
				local decoderSubType="$printvalue"
				if [[ "$decoderSubType" == "NDI" ]] || [[ "$decoderSubType" == "RTSP" ]]; then
					KEYNAME="/HOSTS/$deviceHostName/uv_stream_cmd/subscribeStream"
					read_etcd_global
					local decoderSubscribecmd="$printvalue"
					echo "$directMode"
					echo "$decoderSubType"
					echo "$decoderSubscribecmd"
				else
					echo ""
					echo ""
				fi
			else
				echo ""
				echo ""
			fi
		else
			# We provide the stream command for an encoder to use
			KEYNAME="/HOSTS/$deviceHostName/uv_encode_cmd/inputStream"; read_etcd_global
			echo "0"
			echo "UG"
			echo "$printvalue"
		fi
	else
		echo ""
		echo ""
	fi
}

event_process_group_videoSource_hosts(){
	# Server only
    if [[ -z "$cmd" ]]; then
        exit 0
    fi
    local tempTxn; tempTxn=$(mktemp)
    for hostHash in "${hostsInGroup[@]}"; do
        (
            local deviceHostName="${_hostNameMap[$hostHash]:-}"; local configPayload
#            local versionKey; versionKey="/HOSTS/$deviceHostName/control/sourceCheckVersion"
#            KEYNAME="$versionKey"; read_etcd_global
            local currentVersion; currentVersion="0"
            if [[ "$directMode" -eq 1 ]]; then
                # Direct NDI mode: keep cmd, set streamMode to subType
                configPayload="type:network|active:1|subType:$decoderSubType|cmd:$decoderSubscribecmd"
				cat >> "$tempTxn" <<-EOF
					put "/HOSTS/$deviceHostName/control/videoSourceConfig" "$configPayload"
				EOF
            elif [[ -z "$decoderSubscribecmd" ]]; then
                # No direct subscription: set explicit inactive state
                # Note the video source subtype being "static" doesn't mean a the static image option.
                configPayload="type:static|active:0|subType:static|cmd:"
                cat >> "$tempTxn" <<-EOF
					put "/HOSTS/$deviceHostName/control/videoSourceConfig" "$configPayload"
				EOF
            else
                # We are feeding a network video source through UltraGrid
                configPayload="type:ug|active:1|subType:ug|cmd:"
            	cat >> "$tempTxn" <<-EOF
            		put "/HOSTS/$deviceHostName/control/videoSourceConfig" "$configPayload"
				EOF
            fi
            # Increment version counter to trigger client re-evaluation
			# local newVersion=$((currentVersion + 1))
			#put "$versionKey" "$newVersion"
			cat >> "$tempTxn" <<-EOF
				put "/UI/HOSTS/$hostHash/control/videoSource" "$etcdValue"
			EOF
        ) &
    done
    wait
    txnArray="$(< "$tempTxn")"
    rm -rf "$tempTxn"
    # /UI/HOSTS will always have been modified more than once, at this point.
    KEYDATA="
$txnArray

"
    echo -e "Txn Data:\n$KEYDATA"
    write_etcd_txn &
    stop_timer
}

event_group_set_staticImage(){
	# Run on the server only!
	# Generates a static image file for the affected group, and applies an available URL to the key value
	# Hosts will download the generated file directly.
	local staticImageFile;
	if [[ "$etcdValue" == *"://"* ]]; then
	  # this is a URL and this task has already run
	  # If an actual update, this will just be a filename
	  exit 0
	fi
	echo "		$etcdValue is not a URL, updating static image for this group.."
	staticImageFile="/var/home/wavelet/http-php/html/images/staticImage_$groupHash.mp4"
	if [[ ! -f "$staticImageFile" ]]; then
		echo "		ERROR: Image file $staticImageFile does not exist"
		exit 0
	fi
	clamscan "$staticImageFile" || {
		echo "		CRITICAL: Malicious payload detected in image file: $staticImageFile"
		rm -rf "$staticImageFile"
		exit 0
	}
	ffmpeg \
		-fflags +genpts -loop 1 -i "$staticImageFile" \
		-t 30 -c:v mjpeg -q:v 0 "/var/home/wavelet/http-php/html/images/staticImage_$groupHash.mp4" 2>/dev/null
	cat > "staticImage_$groupHash.sha256" <<- EOF
$(sha256sum < "/var/home/wavelet/http-php/html/images/staticImage_$groupHash.mp4")
EOF
	KEYVALUE="https://$hostNameSys/images/staticImage_$groupHash.mp4"
	KEYNAME="/UI/GROUPS/$groupHash/control/staticImage"; write_etcd_global # This will call this function again, but now it'll be a URL.
	get_hosts_in_group
	for groupHostHash in "${hostsInGroup[@]}"; do
		(
			KEYNAME="/UI/HOSTS/$groupHostHash/control/updateImage"
			KEYVALUE="1"
			write_etcd_global
		) &
	done
	wait
	rm -rf "$staticImageFile"
}

event_group_set_codec(){
	# Changes the active codec for any UltraGrid clients in the group.
	# Non-UG clients will not be affected, and have their own vendor-specific codec controls.
	# For this we should get the full keyvalue back for the codec which was selected in the dropdown, fairly direct.
	# We should verify we have an active encoder task running and that we own the active input first.
	# if no, exit 0
	# Example input: "ffv1")           	KEYVALUE="$codeCmd;FFMPEG FFV1.  High bandwidth, high quality, lossless";;
	#	strip anything after the semicolon delimiter, this is our codec command
	codecCmd="${etcdValue%%;*}"
	controlPortCmd="compress $codecCmd"; netCat "6162" "$controlPortCmd"
	KEYNAME="/UI/GLOBALS/CODECS/$codecCmd"; read_etcd_global
	KEYVALUE="$printvalue"; updatelocalConfig "codecCmdline"
	# here we'd check for video output and if something went wrong, we should restart our encoder process to self-heal.
}
event_set_directMode(){
	# This sets the direct mode for the network host in question.  Server handles this.
	KEYNAME="${etcdKey%%/control/directMode*}"; read_etcd_global
	KEYNAME="/HOSTS/$printvalue/control/directMode"; KEYVALUE="$etcdValue"; write_etcd_global &
}

event_group_chaining() {
	# Only responsible for removing null orphan key left behind when a group is unchained
	# This is arguably a race condition fix from the index.js implementation uncoupling groups prior to deletion
	if [[ "$etcdValue" == "null" ]] || [[ -z "$etcdValue" ]]; then
		KEYNAME="$etcdKey"; delete_etcd_key_global &
	fi
}
# Group membership
event_create_group(){
	if [[ "$etcdValue" != "PLEASE" ]]; then
		#..how rude!
		KEYVALUE="$etcdKey"; delete_etcd_key_global &
		exit 0
	fi
	# Generate a new group hash
	# Check that this hash doesn't already exist (REALLY small chance of a collision but.. why not)
	local newGroupHash; newGroupHash="$(sha256sum < /proc/sys/kernel/random/uuid | tr -d ' -')"
	if [[ -z "$newGroupHash" ]]; then
		echo "	ERR:  Failure generating a group hash value!"
		exit 0
	fi
	# Declare vars locally
	local KEYNAME
	local KEYVALUE
	local KEYDATA
	local BASEKEYNAME
	BASEKEYNAME="/UI/GROUPS/$newGroupHash"
	# Pick a random swatch color from a palette that fits the dark teal UI theme
	local swatchColors=( "#1d5161" "#08507c" "#113b53" "#133446" "#143b51" "#0f2b39" "#0a3d5c" "#1a6b8a" "#0d4f6e" )
	local newSwatch; newSwatch="${swatchColors[$((RANDOM % ${#swatchColors[@]}))]}"
	# Create a txn which will complete only if the generated hash doesn't exist
	KEYDATA="mod(\"$BASEKEYNAME\") = \"0\"

put \"$BASEKEYNAME/control/newGroup\" \"1\"
put \"$BASEKEYNAME\" \"New Group\"
put \"$BASEKEYNAME/control/label\" \"New Group\"
put \"$BASEKEYNAME/control/audioStatus\" \"0\"
put \"$BASEKEYNAME/control/bannerStatus\" \"0\"
put \"$BASEKEYNAME/control/blankStatus\" \"0\"
put \"$BASEKEYNAME/control/chainedToGroup\" \"\"
put \"$BASEKEYNAME/control/liveStreamStatus\" \"0\"
put \"$BASEKEYNAME/control/persistStatus\" \"0\"
put \"$BASEKEYNAME/control/PRIMARY\" \"0\"
put \"$BASEKEYNAME/control/rebootStatus\" \"0\"
put \"$BASEKEYNAME/control/resetStatus\" \"0\"
put \"$BASEKEYNAME/control/revealStatus\" \"0\"
put \"$BASEKEYNAME/control/sourceHash\" \"1\"
put \"$BASEKEYNAME/control/sourceHashStatus\" \"1\"
put \"$BASEKEYNAME/control/encoderTimeout\" \"5\"
put \"$BASEKEYNAME/control/swatchValue\" \"$newSwatch\"
del \"/UI/GLOBALS/control/GROUP-CREATE\"

"
	write_etcd_txn "$KEYDATA"
}

event_change_group(){
	# Runs on host
	KEYNAME=""; KEYVALUE=""
   	if [[ "$hostNameSys" == *"svr"* ]]; then
   		echo "		The server may not change groups from the primary group."
   		exit 0
	fi
   	if [[ "$etcdValue" == "$groupHash" ]]; then
   		echo "      Group value was updated to the same value as current group membership, doing nothing."
   		exit 0
   	fi
   	if [[ -z "$etcdValue" ]]; then
   		# Fall back to the group in our local conf (last known good membership);
   		if [[ -n "$groupHash" ]]; then
   			echo "		No groupHash in trigger value, restoring conf group membership: $groupHash"
			etcdValue="$groupHash"
		else
   			echo "		No groupHash populated, resetting to server group.."
			KEYNAME="/GROUPS/$serverHostname"; read_etcd_global; etcdValue="$printvalue"
		fi
   		# Write the group key back and let the server orchestrator update the UI.
   	fi
	echo "	Changing client group to hash: $etcdValue"
	# Will also trigger a conf update, but since the checksum should match, no issue
	# If it doesn't, server conf will overwrite host conf.
	KEYNAME="/HOSTS/$hostNameSys/control/GROUP"; KEYVALUE="$etcdValue"; write_etcd_global &
	configKey="GROUP_HASH"
	# Attempt to  validate etcdValue to prevent an sed injection (reject / and newlines)
	if [[ "$etcdValue" == *"/"* ]] || [[ "$etcdValue" == *$'\n'* ]] || [[ "$etcdValue" == *$'\r'* ]]; then
		echo "	ERR: Invalid characters in group hash, rejecting!"
		exit 0
	fi
	if grep -q "^export $configKey=" "$configFile"; then
		sed -i "s/^export $configKey=.*/export $configKey=\"$etcdValue\"/" "$configFile"
	else
		echo "export $configKey=\"$etcdValue\"" >> "$configFile"
	fi
}

#delete a group
event_delete_group(){
	# Server only
	echo "		Finding components in specified group.."
	# Validate etcdValue is not empty and matches hash format
	if [[ -z "$etcdValue" ]]; then
		echo "		Cannot delete group: etcdValue is empty!"
		exit 0
	fi
	if [[ ! "$etcdValue" =~ ^[a-f0-9]{64}$ ]]; then
		echo "		Cannot delete group: etcdValue '$etcdValue' is not a valid hash format!"
		exit 0
	fi
	# We also need the hash of the primary group
	if [[ -z "$primaryGroupHash" ]]; then
		# We are now in an error state because primaryGroupHash wasn't in the loaded client conf file!
		echo "		ERR: Primary group hash not populated in client conf!  Retrieving from etcd.."
		KEYNAME="/GROUPS/$hostNameSys"; read_etcd_global; primaryGroupHash="$printvalue"
	fi
	# As this is always run on the server, and the server is always in the primary group:
	if [[ "$etcdValue" == "$primaryGroupHash" ]]; then
		echo "		Cannot delete the primary group!!"
		exit 0
	fi
	KEYNAME="/UI/HOSTS/"; read_etcd_prefix_list
	hostsGroupMemberArray=()
	while read -r line; do
		if [[ "$line" == *"GROUP"* ]]; then
			hostsGroupMemberArray+=("$line")
		fi
	done <<<"$printvalue"
	# We now have a list of /UI/HOSTS/$hash/control/GROUP keys to test.
	for hostKey in "${hostsGroupMemberArray[@]}"; do
		# This is slow because we must perform a read for every host on the system
		KEYNAME="$hostKey"; read_etcd_global
		if [[ "$etcdValue" == "$printvalue" ]]; then
			echo "		Moving host $hostKey to primary group.."
			KEYNAME="$hostKey"; KEYVALUE="$primaryGroupHash"; write_etcd_global
		fi
	done
	# delete the group prefix (this includes every key inside the group)
	KEYNAME="/UI/GROUPS/$etcdValue"; delete_etcd_key_prefix_global
	KEYNAME="/UI/GLOBALS/control/GROUP-DELETE"; delete_etcd_key_global
	echo "		Group deleted!"
	# SSE should pick up the changes and apply them back to the frontend
}

get_ipValue(){
	# Gets the current IPv4 address for this host from active ethernet/wifi connections
	# Prioritizes wired connections, falls back to wifi if no wired connection active
	local ipValue; local connectionName; local connType; local uuid
	local ipValue_wired=""; local ipValue_wireless=""
	# First try to get IP from active wired (ethernet) connection
	while read -r uuid; do
		connType=$(nmcli -g connection.type con show "$uuid")
		if [[ "$connType" == "802-3-ethernet" ]]; then
			connectionName=$(nmcli -g connection.id con show "$uuid")
			# Todo try to replace with bash param expansion
			ipValue=$(nmcli -g IP4.ADDRESS con show "$uuid" | head -n1 | cut -d'/' -f1)
			if [[ -n "$ipValue" && "$ipValue" != "--" ]]; then
				echo -e "	Found active wired connection \"$connectionName\" with IP: $ipValue"
				break
			fi
		fi
	done < <(nmcli -g UUID con show --active)
	# If no wired connection with IP found, try wifi
	if [[ -z "$ipValue" || "$ipValue" == "--" ]]; then
		while read -r uuid; do
			connType=$(nmcli -g connection.type con show "$uuid")
			if [[ "$connType" == "802-11-wireless" ]]; then
				connectionName=$(nmcli -g connection.id con show "$uuid")
				# Todo try to replace with bash param expansion
				ipValue=$(nmcli -g IP4.ADDRESS con show "$uuid" | head -n1 | cut -d'/' -f1)
				if [[ -n "$ipValue" && "$ipValue" != "--" ]]; then
					echo -e "	Found active wireless connection \"$connectionName\" with IP: $ipValue"
					break
				fi
			fi
		done < <(nmcli -g UUID con show --active)
	fi
	# Null value guard
	if [[ -z "$ipValue" || "$ipValue" == "--" ]]; then
		echo -e "	No valid IP address found, using alternative approach.....\n"
		# Todo try to replace with bash param expansion
		ipValue="$(ip -4 route get 1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1)"
		return
	fi
	# Validate
	if valid_ipv4 "$ipValue"; then
		echo "	IP Address is valid: $ipValue, continuing.."
		# Update config file with new data
		configKey="HOST_IP"
        if grep -q "^export $configKey=" "$configFile"; then
           	sed -i "s/^export $configKey=.*/export $configKey=\"$ipValue\"/" "$configFile"
		else
			echo "export $configKey=\"$ipValue\"" >> "$configFile"
		fi
		KEYNAME="/HOSTS/$hostNameSys/control/IP"; KEYVALUE="$ipValue"; write_etcd_global &
	else
		echo -e "	IP Address '$ipValue' is not valid, retrying...\n"
		sleep .25
		get_ipValue
	fi
}

wavelet_run(){
	# Processes the videoSource key provided to the host via the dispatch table
	case "$hostType" in
		enc*)
			run_encoder
			;;
		dec*)
			run_decoder
			;;
		svr*)
			run_encoder
			;;
		*)
			echo -e "	    This device Hostname is not set appropriately, exiting\n"
			exit 0
			;;
	esac
}

run_encoder(){
	# Check for input devices
	if [[ "$etcdValue" == 0 ]] || [[ "$etcdValue" == 1 ]] || [[ "$etcdValue" == 2 ]]; then
		# The requested input device is a static.  Taking no further action
		exit 0
	fi
	# Pull a list of any inputs available on this system's host keys
	# This would most commonly be v4l2 devices but could be others.
	# Ensure local encoder keys are correctly sourced
	source "/var/home/wavelet/config/$hostNameSys.conf"
	if [[ -z "$INPUT_DEVICE_PRESENT" ]]; then
		KEYNAME="/HOSTS/$hostNameSys/INPUT_DEVICE_PRESENT"; read_etcd_global
		echo "export INPUT_DEVICE_PRESENT=$printvalue"
		export INPUT_DEVICE_PRESENT="$printvalue"
	fi
	if [[ "$INPUT_DEVICE_PRESENT" == "1" ]]; then
		echo "	Reading etcd prefix for: /UI/HOSTS/$CLIENT_HOST_HASH/inputs/"
		KEYNAME="/UI/HOSTS/$CLIENT_HOST_HASH/inputs/"; read_etcd_prefix_keys
	else
		echo "	No input devices are present on this host, ending task."
		exit 0
	fi
	if [[ -z "$CLIENT_HOST_HASH" ]]; then
		KEYNAME="/HOSTS/$hostNameSys"; read_etcd_global; CLIENT_HOST_HASH="$printvalue"
	fi
	KEYNAME="/UI/HOSTS/$CLIENT_HOST_HASH/inputs/"; read_etcd_prefix_keys
    if [[ "$printvalue" != *"$etcdValue"* ]]; then
		echo "	The requested input device is not present on this client."
		if [[ $hostNameSys == *"svr"* ]]; then
			echo "	Checking for indirect NET devices in this group.."
			check_DirectMode
		else
			claim_indirect_source
		fi
	else
		echo "	The requested input device is present on this client, running encoder."
	fi
    if [[ "$(systemctl --user is-active wavelet_reflector.service 2>/dev/null)" != "active" ]]; then
    	# UltraGrid reflector systemd unit launched from this service
        systemctl --user enable wavelet_reflector.service --now
    fi
	# Pre-resolve the requested input device path so the encoder doesn't read etcd at launch
	local devicePathValue=""
	KEYNAME="/HOSTS/$hostNameSys/inputs/devpath_lookup/$etcdValue"; read_etcd_global
	[[ -n "$printvalue" ]] && devicePathValue="$printvalue"
	"$WAVELET_ENCODER_MOD" "inputHash=$etcdValue" "groupHash=$GROUP_HASH" "netDevIngest=$1" "devicePath=$devicePathValue" &
}

check_DirectMode() {
	# TODO - Needs updating to be more of a location-aware state store to pair indirect netdevs with free encoders.
	# Interrogate the selected device hash to see if its parent host is in directMode.  If so, clients subscribe directly.
	if [[ -z "${_inputDeviceMap[$etcdValue]:-}" ]]; then
		echo "	Input device $etcdValue not found in cache."
		exit 0
	fi
	local hostKey="${_inputDeviceMap[$etcdValue]}"
	KEYNAME="$hostKey"; read_etcd_global; hostSourceData="$printvalue"
	if [[ "$hostSourceData" != *"NDI"* ]] && [[ "$hostSourceData" != *"RTSP"* ]]; then
		echo "	Input device $etcdValue is not a network device (type: $hostSourceData). Skipping."
		exit 0
	fi
	local hostHash="${hostKey#/UI/HOSTS/}"
	hostHash="${hostHash%%/*}"
	local targetHostName="${_hostNameMap[$hostHash]:-}"
	if [[ -z "$targetHostName" ]]; then
		echo "	Hostname not found for host hash $hostHash."
		exit 0
	fi
	KEYNAME="/HOSTS/$targetHostName/control/directMode"; read_etcd_global
	echo "directMode for device is $printvalue"
	if [[ "$printvalue" == 1 ]]; then
		# The net device is in direct mode and clients will subscribe directly.
		exit 0
	else
		# We regenerate our encoder process and handle this as an UltraGrid input
		KEYNAME="/HOSTS/$targetHostName/uv_encode_cmd/inputStream"; read_etcd_global
		echo "		Network streaming device set to indirect mode!  Searching for free encoders with SVR as fallback.."
		# TODO - check the UI prefix for group-adjacent encoders, and update their keys to take over encoding.
		KEYNAME="/HOSTS/$targetHostName/control/GROUP"; read_etcd_key_global; netDevGroup="$printvalue"
		# get_hosts_in_group
		# for host in hostsInGroup[@]; do
		#	KEYNAME="/HOSTS/$host/netDevice"; KEYVALUE="$netDevGroup"; write_etcd_global &
		# done
	fi
}

claim_indirect_source(){
	# Client-side counterpart to check_DirectMode
	# the best-scoring idle encoder in the group claims an indirect netdev.
	if [[ -z "${_inputDeviceMap[$etcdValue]:-}" ]]; then
		echo "	Input device $etcdValue not found in cache."
		exit 0
	fi
	local hostKey="${_inputDeviceMap[$etcdValue]}"
	KEYNAME="$hostKey"; read_etcd_global; hostSourceData="$printvalue"
	if [[ "$hostSourceData" != *"NDI"* ]] && [[ "$hostSourceData" != *"RTSP"* ]]; then
		echo "	Input device $etcdValue is not a network device (type: $hostSourceData). Skipping."
		exit 0
	fi
	local hostHash="${hostKey#/UI/HOSTS/}"
	hostHash="${hostHash%%/*}"
	local targetHostName="${_hostNameMap[$hostHash]:-}"
	if [[ -z "$targetHostName" ]]; then
		echo "	Hostname not found for host hash $hostHash."
		exit 0
	fi
	# Direct mode means subscribers bypass UG entirely, no encoder belongs in the loop
	KEYNAME="/HOSTS/$targetHostName/control/directMode"; read_etcd_global
	if [[ "$printvalue" == 1 ]]; then
		echo "	Source is in direct mode, no encoder claim needed."
		exit 0
	fi
	# Self-report iso-core score so peers can compare
	local isoCpu; isoCpu="$(sed -n 's/^ISOLATED_CPU=//p' /etc/wavelet.conf | tr -d '\"')"
	KEYNAME="/HOSTS/$hostNameSys/control/encoderScore"; KEYVALUE="${isoCpu:-0}"; write_etcd_global &
	get_hosts_in_group
	local candidate peerName peerScore bestName="" bestScore=-1
	for candidate in "${hostsInGroup[@]}"; do
		peerName="${_hostNameMap[$candidate]:-}"
		[[ -z "$peerName" ]] && continue
		KEYNAME="/HOSTS/$peerName/control/type"; read_etcd_global
		if [[ "$printvalue" != enc* && "$printvalue" != svr* ]]; then
			continue
		fi
		if [[ "$peerName" == "$hostNameSys" ]]; then
			peerScore="${isoCpu:-0}"
		else
			KEYNAME="/HOSTS/$peerName/control/encoderScore"; read_etcd_global
			peerScore="${printvalue:-0}"
		fi
		# Clients need >= 4 iso-cores; the server is always eligible as the fallback encoder
		if [[ "$peerName" == *"svr"* ]] || (( peerScore >= 4 )); then
			if (( peerScore > bestScore )) || [[ "$peerScore" == "$bestScore" && "$peerName" < "$bestName" ]]; then
				bestName="$peerName"; bestScore="$peerScore"
			fi
		fi
	done
	if [[ "$bestName" != "$hostNameSys" ]]; then
		echo "	Indirect source expected to be claimed by $bestName (score $bestScore), standing down."
		exit 0
	fi
	# Idle gate: an encoder already streaming should skip
	if systemctl --user is-active --quiet UltraGrid.Encoder.service; then
		echo "	Local encoder is busy, standing down."
		exit 0
	fi
	local claimKey="/UI/GROUPS/$groupHash/control/indirectSourceOwner"
	KEYDATA="mod(\"$claimKey\") = \"0\"

put \"$claimKey\" \"$hostNameSys\"

"
	write_etcd_txn
	KEYNAME="$claimKey"; read_etcd_global
	if [[ "$printvalue" != "$hostNameSys" ]]; then
		echo "	Client: $printvalue claimed indirect stream, skipping."
		exit 0
	fi
	KEYNAME="/HOSTS/$targetHostName/uv_encode_cmd/inputStream"; read_etcd_global
	echo "	Claimed indirect source on $targetHostName, launching encoder ingest."
	"$WAVELET_ENCODER_MOD" "inputHash=$etcdValue" "groupHash=$groupHash" "netDevIngest=$printvalue" &
	exit 0
}

check_reflector_subscription(){
	# Reflector subscription logic
	KEYNAME="/HOSTS/$hostNameSys/control/previousVideoSourceKey"; read_etcd_global; previousVideoSourceValue="$printvalue"
	KEYNAME="/UI/GROUPS/$groupHash/control/currentVideoSourceKey"; read_etcd_global; currentVideoSourceHash="${printvalue%%-*}"
	if [[ "$streamMode" == "ug" ]]; then
		echo "	Moving to an UltraGrid source, sending reflector subscription request"
		KEYNAME="/HOSTS/$hostNameSys/reflectorRequest"; KEYVALUE="$etcdValue"; write_etcd_global &
	else
		echo "	UltraGrid source, sending a reflector unsubscribe request"
		KEYNAME="/HOSTS/$hostNameSys/control/unsubRequest"; KEYVALUE="$previousVideoSourceValue"; write_etcd_global &
		return 0
	fi
	get_ipValue

	if [[ -z "$currentVideoSourceHash" ]]; then
		# This is technically an error state.
		# Assume everything is brand new, no reflector and static image by default.
		previousVideoSourceValue=1
	fi
	# We should have a source hash for our previous input
	if [[ "$previousVideoSourceValue" =~ ^[0-3]$ ]] || [[ "$etcdValue" == "$previousVideoSourceValue" ]]; then
		echo "	Moving from static video source or previous source is the same as current source."
	else
		# Is the previous source value an UltraGrid reflector?
		KEYNAME="/HOSTS/$hostNameSys/control/previousVideoSourceType"; read_etcd_global
		echo "	Previous video source type: $printvalue"
		if [[ "$printvalue" == "ug" ]]; then
			echo "	Previous video source is an UltraGrid source, checking reflector data"
			# Is it the SAME reflector?
			# need the host reflector for previous video source and current video source both!
			previousReflectorHost="$(cat /var/home/wavelet/config/previousReflectorHost)"
			KEYNAME="/HOSTS/$hostNameSys/control/currentUGReflectorHost"; read_etcd_global # Populated by orchestrator
			if [[ -n "$printvalue" ]] ; then
				# update this value to the current reflector host for future reference
				echo "		Reflector host updated to: $printvalue"
				echo "$printvalue" > /var/home/wavelet/config/previousReflectorHost
			else
				# ensure it's overwritten
				echo "	Reflector host set to null!"
				echo "" > /var/home/wavelet/config/previousReflectorHost
			fi

			if [[ "$previousReflectorHost" == "$printvalue" ]]; then
				echo "	Reflector host $previousReflectorHost the same as $printvalue, continuing.."
			else
				echo "	Reflector host has changed, issuing unsubscribe request.."
				KEYNAME="/HOSTS/$hostNameSys/control/unsubRequest"; KEYVALUE="$previousVideoSourceValue"; write_etcd_global &
				KEYNAME="/HOSTS/$hostNameSys/control/currentUGReflectorHost"; delete_etcd_key_global &
			fi
		else
			echo "	Previous source was NOT an UltraGrid reflector.."
		fi
	fi
}

reconstruct_configPayload(){
	local sourceHash
	local configPayload=""
	# Determine sourceHash
	if [[ -n "${firstRunState:-}" ]]; then
		sourceHash="${sourceHash:-$etcdValue}"
	else
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global
		local channelData="$printvalue"
		if [[ -z "$channelData" ]]; then
			channelData="1-1"
		fi
		sourceHash="${channelData##*-}"
	fi
	# Check if static input (0|1|2|3)
	if [[ "$sourceHash" =~ ^(0|1|2|3)$ ]]; then
		configPayload="type:static|active:0|subType:static|cmd:"
	else
		# Not a static input, default to UltraGrid network source payload
		configPayload="type:ug|active:1|subType:ug|cmd:"
		# Try to determine if it's direct NDI mode
		local hostSourceKey=""
		if [[ -n "${_inputDeviceMap[$sourceHash]:-}" ]]; then
			hostSourceKey="${_inputDeviceMap[$sourceHash]}"
		else
			# Search etcd for the input key if not in map
			local inputKeys
			inputKeys=$(etcdctl get /UI/HOSTS --prefix --keys-only | grep "/inputs/$sourceHash$")
			if [[ -n "$inputKeys" ]]; then
				hostSourceKey=$(echo "$inputKeys" | head -n1)
			fi
		fi
		if [[ -n "$hostSourceKey" ]]; then
			KEYNAME="$hostSourceKey"; read_etcd_global; hostSourceData="$printvalue"
			if [[ "$hostSourceData" == *"NDI"* ]] || [[ "$hostSourceData" == *"RTSP"* ]]; then
				local deviceHostName
				local hostIP="${hostSourceData%;*}"
				deviceHostName="${hostIP#*;}"
				hostIP="${hostIP%%;*}"
				deviceHostName="${deviceHostName%%;*}.$(dnsdomainname)"
				KEYNAME="/HOSTS/$deviceHostName/control/directMode"; read_etcd_global
				local directMode="$printvalue"
				if [[ "$directMode" == "1" ]]; then
					# Direct NDI mode: reconstruct full network payload
					KEYNAME="/HOSTS/$deviceHostName/subType"; read_etcd_global
					local decoderSubType="$printvalue"
					KEYNAME="/HOSTS/$deviceHostName/uv_stream_cmd/subscribeStream"; read_etcd_global
					local decoderSubscribecmd="$printvalue"
					if [[ -n "$decoderSubscribecmd" ]]; then
						configPayload="type:network|active:1|subType:$decoderSubType|cmd:$decoderSubscribecmd"
					fi
				fi
			fi
		fi
	fi
	echo "$configPayload"
}

run_decoder(){
	# Begins the decoder process
	# On run, the decoder should be able to lookup the primary video source for the group it resides within.
	# On UltraGrid sources, this means joining a reflector in order to get a video stream
	ugName="UltraGrid.Decoder.service"
	ugPath="/var/home/wavelet/.config/systemd/user"
	staticImageFile="/var/home/wavelet/config/staticImage.mp4"
	blankImageFile="/var/home/wavelet/config/blankImage.bmp"
	local printvalue; local display; local ugArgs; local tries; local inputs
	local display; local audio; local command; local keyValue; local blankStatus
	local streamMode; local externalArg; local activeFlag
	local videoSourceCmd; local videoSourceType; local videoSourceSubType; local configPayload
	source "/var/home/wavelet/config/$hostNameSys.conf"
	if [[ -f "/var/home/wavelet/config/firstrun_token" ]]; then
		# This is a new device and we need to reconstruct our config payload anyway
		KEYNAME="/UI/GROUPS/$groupHash/control/sourceHash"; read_etcd_global
		sourceHash="$printvalue"
		configPayload="$(reconstruct_configPayload)"
	fi
	KEYNAME="/HOSTS/$hostNameSys/control/videoSourceConfig"; read_etcd_global
	if [[ -z "$printvalue" ]]; then
		# We have an error and need to get a proper configPayload or build it from scratch here.
		# PLACEHOLDER:
		configPayload="$(reconstruct_configPayload)"
	else
		configPayload="$printvalue"
	fi
	if [[ -z "$configPayload" ]]; then
		# Final error and we stop trying here.
		msg="ERR: videoSourceConfig not found for $hostNameSys.  Exiting decoder run attempt!"
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="$msg"; write_etcd_global &
		echo "	$msg"
		exit 0
	fi
	# Parse the payload compound KV (Format: type:X|active:Y|subType:Z|cmd:W)
	videoSourceType="${configPayload##*type:}"
	videoSourceType="${videoSourceType%%|*}"
	activeFlag="${configPayload##*active:}"
	activeFlag="${activeFlag%%|*}"
	videoSourceSubType="${configPayload##*subType:}"
	videoSourceSubType="${videoSourceSubType%%|*}"
	videoSourceCmd="${configPayload##*cmd:}"
	if [[ -n "$videoSourceCmd" && "$videoSourceCmd" != "cmd:" ]]; then
		videoSourceCmd="$(base64 -d <<<"$videoSourceCmd")"
		# Strip trailing newline/CR that upstream echo/base64 encoding added
		while [[ "$videoSourceCmd" == *$'\n' ]] || [[ "$videoSourceCmd" == *$'\r' ]]; do
			videoSourceCmd="${videoSourceCmd%$'\n'}"
			videoSourceCmd="${videoSourceCmd%$'\r'}"
		done
		# Attempt to prevent command injection here with newline/carriage return.
		if [[ "$videoSourceCmd" == *$'\n'* || "$videoSourceCmd" == *$'\r'* ]]; then
            echo "ERR: videoSourceCmd contains newline, refusing to write unit"
            return 1
        fi
	fi
	echo "	Parsed videoSourceConfig - Type: $videoSourceType, SubType: $videoSourceSubType, Active: $activeFlag"
	echo "	Video Source Subtype: $videoSourceSubType"
   	if [[ "$etcdValue" =~ ^[0-3]$ ]] || [[ "${sourceHash:-}" =~ ^[0-3]$ && -n "${firstRunState:-}" ]]; then
   		# Static image - no subscription needed
   		streamMode="static"
   		channel="${etcdValue:-$sourceHash}"
   	elif [[ "$videoSourceSubType" == "NDI" ]] || [[ "$videoSourceSubType" == "RTSP" ]]; then
   		echo "	Checking video source type: $videoSourceCmd (explicit type: $videoSourceType)"
  		# Architectural note:
  		# Since we cannot reliably use excl_init to ensure unused devices aren't in the event loop,
  		# we must assume all inputs defined here in addition to the statics are live at all times.
   		# This places a processing burden on the clients even if it is just dropping frames.
   		# Therefore: we cannot simply additively append every encoder/source device
   		# on the entire system as a potential input,
   		# which may seem more efficient from the regen gap perspective.
   		# It may be possible to implement an input shim however?
		case "$videoSourceCmd" in
  			*ndi*)
  				externalArg+=("-t ug_input:5004") # Always keep a UG input to avoid unnecessary unit regen
   				externalArg+=("$videoSourceCmd") # NDI command referencing the specific ndi name/IP here
   				streamMode="ndi"
   				channel="5"
   				;;
   			*rtsp*)
   				externalArg+=("-t ug_input:5004")
   				externalArg+=("$videoSourceCmd")
   				streamMode="rtsp"
   				channel="5"
   				;;
   			*)
   				# Unknown type, fall back to UG only.
   				streamMode="ug"
   				channel="4"
   				externalArg+=("-t ug_input:5004")
   				;;
   		esac
   	else
   		echo "		Defaulting to UltraGrid source"
   		streamMode="ug"
   		channel="4"
   		externalArg+=("-t ug_input:5004")
   	fi
	check_reflector_subscription
	# Note that unless we had a proper VIDEO_SOURCE_CMD value, NDI won't (currently) be functional.
	# -t switcher:excl_init would be great for performance reasons, however it tends to hardlock the client machines
	# this means its not usable until modifications can be made under the hood in UltraGrid
	display=""
	inputs=()
	if [[ "$(nproc)" -le 4 ]]; then
		echo "	Launching without eager source init due to low CPU count"
		# UltraGrid needs some modifications to more reliably switch away from incoming net video streams
		# I'm looking into generating those patches
		inputs+=("-t switcher:excl_init")
	else
		inputs+=("-t switcher")
	fi
	inputs+=("-t testcard:pattern=blank")
	inputs+=("-t file:$staticImageFile:loop")
	inputs+=("-t testcard:pattern=smpte_bars")
	inputs+=("-t file:$blankImageFile:loop")
	inputs+=("${externalArg[@]}")
	display="-d vulkan:nodecorate:nocursor:tearing:fs"
	ugArgs=()
#	ugArgs+=("--tool uv") # required for AppImage
	ugArgs+=("${inputs[@]}")
	ugArgs+=("$display")
	ugArgs+=("${audio:-}")
	ugArgs+=("--control-port 6161")
	ugArgs+=("--param use-hw-accel")
	# This will only be necessary if we can't massage UltraGrid into performing
	# proper HW decode->SW decode functionality
	# ugArgs+=("--param force-ladv-decoder=$hwDecoderArg")
	ugArgs+=("--param gl-disable-10b")
	# append -VV to enable verbose logging
	# check for our image files, both must be present or the switcher will fail to launch.
	if [[ ! -f "$staticImageFile" ]]; then
		regenerate_staticImage
	fi
	if [[ ! -f "$blankImageFile" ]]; then
		regenerate_blankImage
	fi
	# check for an already running UG systemd unit
	if systemctl --user is-active UltraGrid.Decoder.service >/dev/null 2>&1; then
		if [[ "$(cat "$ugPath/$ugName")" == *"${externalArg[*]}"* ]]; then
			echo "	UGArgs match existing service, no regeneration needed"
		else
			# echo "		UGArgs do not match existing service, regeneration needed"
			regenerate_decoder_ugUnit
		fi
		# Proceed to setting the channel index since we have a running UG service.
	else
		regenerate_decoder_ugUnit
	fi
	# Finally check for the blankstatus flag
	echo "	Checking for blankStatus: $blankStatus"
	if [[ "$blankStatus" == "1" ]]; then
		if [[ "$hostNameSys" == *"svr"* ]]; then
			# The server does not perform video output.
			exit 0
		fi
		# we will ALAWYS set channel = 3
		echo "	Blank is enabled, setting blank display and updating host channelData control key with: $channel-$etcdValue"
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; KEYVALUE="$channel-$etcdValue"; write_etcd_global &
		channel="3"
		controlPortCmd="capture.data $channel"; netCat "6161" "$controlPortCmd" &
	else
		set_channelIndex
	fi
	if [[ -f "/var/home/wavelet/config/firstrun_token" ]]; then
		rm -f "/var/home/wavelet/config/firstrun_token"
	fi
}

set_channelIndex(){
	# We need to check to see if we need to send an unsubscribe request to a device
	# Note our context here is running as a decoder host, we can only read our own UI keys and group UI keys.
	controlPortCmd="capture.data $channel"; netCat "6161" "$controlPortCmd"
	echo "		Attempting to set UG decoder to channel: $channel" &
	# Finally, we discover and set our previousVideoSourceKey data now that we have successfully started our stream.
	# When the decoder next experiences a source state change, it will refer to the HOSTS previousVideoSourceKey data
	echo "		Writing host previous video source key: $etcdValue" &
	# This key tracks state so we know what to revert to if reveal/blank are enabled then turned off.
	KEYNAME="/HOSTS/$hostNameSys/control/channelData"; KEYVALUE="$channel-$etcdValue"; write_etcd_global &
	updatelocalConfig "channelData"
	KEYNAME="/HOSTS/$hostNameSys/control/previousVideoSourceKey"; KEYVALUE="$etcdValue"; write_etcd_global &
	updatelocalConfig "previousVideoSourceKey"
	KEYNAME="/HOSTS/$hostNameSys/control/previousVideoSourceType"; KEYVALUE="$streamMode"; write_etcd_global &
	updatelocalConfig "previousVideoSourceType"
	# Are we in UI mode?
	get_swaySocket
	if [[ -f "/var/home/wavelet/config/webui.enabled" ]]; then
		uiEnable_moveUGWindow
	else
		uiDisable_moveUGWindow
	fi
}

regenerate_decoder_ugUnit(){
	# Regenerates and starts the decoder display UG unit.
	# Check for existing input files
	if [[ ! -f $blankImageFile ]] || [[ ! -f $staticImageFile ]]; then
		regenerate_staticImage
		regenerate_blankImage
	fi
	# Invalidate sway cache since UG service is being restarted
	rm -f /var/home/wavelet/config/ug_con_id.cache
	# Generate the decoder process and start
	tries=0
	if ! start_ug; then
		echo "      Decoder failed to start, trying GL as fallback"
		display="-d gl:fs"
		ugArgs+=("$command")
		ugArgs+=("$display")
		ugArgs+=("$audio")
		ugArgs+=("--control-port 6161")
		ugArgs+=("--param-use-hw-accel")
		(( tries++ ))
		echo $tries > /var/home/wavelet/config/decoder_tries
		if ! start_ug; then
			echo "        Decoder failed in both Vulkan and GL modes!"
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE=5; write_etcd_global &
			return
		fi
	fi
	echo "        Decoder start successful!"
	KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE=0; write_etcd_global &
	rm -rf /var/home/wavelet/config/decoder_tries
	reapply_ug_window_state
	get_ipValue
}
regenerate_staticImage(){
	# Grab the staticImage from the server URL after regeneration
	if [[ "$etcdValue" == "0" ]]; then
		exit 0
	fi
	local attempt=1
	local max_attempts=3
	KEYNAME="/UI/GROUPS/$groupHash/control/staticImage"; read_etcd_global
	echo "        Downloading static image video loop for local playback from $printvalue.."

	# Validate etcd-supplied URL to prevent SSRF
	case "$printvalue" in
		https://"$hostNameSys"/*) ;;
		http://"$hostNameSys"/*) ;;
		http://localhost/|http://localhost:*/|http://127.0.0.1/|http://127.0.0.1:*/) ;;
		*)
			echo "ERR: Invalid static image URL"
			return 1
			;;
	esac

	# We just grab the mp4 loop direct from the webserver URL, including the sha256 hash
	while [[ $attempt -le $max_attempts ]]; do
		wget -O "/var/home/wavelet/config/staticImage.mp4" "$printvalue"
		wget -O "/var/home/wavelet/config/staticImage.sha256" "${printvalue%.mp4}.sha256"
		serverCheckSum="$(cat "/var/home/wavelet/config/staticImage.sha256" | cut -d' ' -f1)"
		# Todo try to replace with bash param expansion
		localCheckSum=$(sha256sum "/var/home/wavelet/config/staticImage.mp4" | cut -d' ' -f1)
		if [[ "$localCheckSum" != "$serverCheckSum" ]]; then
			echo "	ERR: static image hash mismatch!"
			(( attempt++ ))
			if [[ $attempt -gt $max_attempts ]]; then
				errorStatus="ERR: Unable to update static image selection, hash mismatch!"
				KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="$errorStatus"; write_etcd_global &
				echo "	$errorStatus"
				return 1
			fi
			sleep 1
		else
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="OK: Static image updated"
			write_etcd_global &
			echo "	$KEYVALUE"
			return 0
		fi
	done
}
regenerate_blankImage(){
  # Grab the staticImage and generate it correctly.
  echo "        Generating blank display slide.."
  local imageLabel
  rm -rf /var/home/wavelet/config/blankImage.bmp
  rm -rf /var/home/wavelet/config/blankImage.mp4
  if [[ "$hostNameSys" != *"dec"* ]]; then
	imageLabel="Encoder task running.  Un-blank to show video output."
  else
	imageLabel="This screen is intentionally blank."
  fi
  color="rgb(.2, .2, .2, 0)"
  backgroundcolor="rgb(.2, .2, .2, 0)"
  magick -size 1920x1080 -pointsize 50 -background "$color" -bordercolor "$backgroundcolor" \
	-gravity Center -fill white label:"$imageLabel" \
	-colorspace RGB /var/home/wavelet/config/blankImage.bmp
  ffmpeg \
	-fflags +genpts -loop 1 -i /var/home/wavelet/config/blankImage.bmp \
	-t 10 -c:v mjpeg -q:v 0 /var/home/wavelet/config/blankImage.mp4 2>/dev/null
  KEYNAME="/HOSTS/$hostNameSys/control/updateImage"; delete_etcd_key_global &
}

start_ug(){
	# Populates the UltraGrid.service
	# ug_args comes from run_decoder
	# The service requires systemd WATCHDOG=1 signals to continue running
	# These are generated by the wrapper script based off the UG executable's log output.
	# The unit is tuned to be very "impatient" so as to minimize video output disruption.
	local targetFile
	if [[ -f "/var/wavelet_ramfs/wavelet_ug_wrapper.sh" ]]; then
		targetFile="/var/wavelet_ramfs/wavelet_ug_wrapper.sh"
	else
		targetFile="/usr/local/bin/wavelet_ug_wrapper.sh"
	fi
	cat > "/home/wavelet/.config/systemd/user/$ugName" <<-EOF
		[Unit]
		Description=UltraGrid AppImage Wrapper
		After=network-online.target
		Wants=network-online.target

		[Service]
		Type=notify
		ExecStart=${targetFile} ${ugArgs[@]}
		StandardOutput=append:/tmp/ug_output.log
		StandardError=append:/tmp/ug_error.log
		Restart=on-failure
		RestartSec=2
		TimeoutStopSec=2s
		TimeoutStartSec=5s
		KillMode=mixed
		KillSignal=SIGTERM
		SendSIGKILL=yes
		FinalKillSignal=SIGKILL
		WatchdogSec=8s
		NotifyAccess=all
		# Ceiling for the UG child only
		# the wrapper process itself stays unpinned at normal priority.
		LimitRTPRIO=55
		LimitMEMLOCK=512M

		[Install]
		WantedBy=default.target
		EOF
	systemctl --user --no-block daemon-reload
	systemctl --user --force stop "$ugName"
	echo "		Waiting for UltraGrid.Decoder.service to become active..."
	if ! systemctl --user --no-block start "$ugName"; then
		echo "		Error: Failed to restart $ugName. Aborting channel switch."
		exit 0
	fi
	# Poll until active or timeout
	local timeout=30
	local count=0
	until [[ "$(systemctl --user is-active "$ugName")" == "active" ]] || [[ $count -ge $timeout ]]; do
		sleep .1
		((count++))
	done
	# This continues the same count timer
    if [[ $count -ge $timeout ]]; then
		echo "		Error: $ugName failed to become active within expected .5 seconds. Attempting to remediate.."
		timeout=30
		until [[ "$(systemctl --user is-active "$ugName")" == "active" ]] || [[ $count -ge $timeout ]]; do
			sleep .1
			(( count++ ))
		done
	fi
	return 0
}

# NDI sources mapfile management functions
update_ndi_sources_mapfile(){
	# Updates the NDI sources mapfile with current NDI sources for the group
	# Format: channelIndex:ndiSourceName:sourceHash
	local groupHash="$1"
	local mapfileContent=""
	# Clear the mapfile
	echo "" > "$NDI_SOURCES_MAPFILE"
	# Get all NDI sources in the group from etcd
	local ndiSources=()
	local index=1
	# Iterate through all hosts in the group to find NDI sources
	for hostHash in "${hostsInGroup[@]}"; do
		local hostKey="${_hostNameMap[$hostHash]:-}"
		if [[ -n "$hostKey" ]]; then
			# Check if this host has NDI inputs
			KEYNAME="/HOSTS/$hostKey/NDI_SOURCES"; read_etcd_global
			if [[ -n "$printvalue" ]]; then
				# Parse NDI sources from the key value
				IFS=';' read -ra sourceArray <<< "$printvalue"
				for source in "${sourceArray[@]}"; do
					if [[ -n "$source" ]]; then
						ndiSources+=("$index:$source:$hostHash")
						((index++))
					fi
				done
			fi
		fi
	done
	# Sort NDI sources to ensure consistent ordering across all clients
	IFS=$'\n' sortedNdiSources=($(sort <<<"${ndiSources[*]}")); unset IFS
	# Write sorted sources to mapfile
	for sourceEntry in "${sortedNdiSources[@]}"; do
		echo "$sourceEntry" >> "$NDI_SOURCES_MAPFILE"
	done
}

check_ndi_source_in_mapfile(){
	# Checks if a specific NDI source is already in the mapfile
	local ndiSource="$1"
	if [[ ! -f "$NDI_SOURCES_MAPFILE" ]]; then
		return 1
	fi
	# Search for the NDI source in the mapfile
	if grep -q ":$ndiSource:" "$NDI_SOURCES_MAPFILE"; then
		return 0
	else
		return 1
	fi
}

get_ndi_source_channel_index(){
	# Gets the channel index for a specific NDI source from the mapfile
	local ndiSource="$1"
	local channelIndex=""
	if [[ ! -f "$NDI_SOURCES_MAPFILE" ]]; then
		echo ""
		return 1
	fi
	# Extract the channel index for the given NDI source
	channelIndex=$(grep ":$ndiSource:" "$NDI_SOURCES_MAPFILE" | cut -d':' -f1)
	echo "$channelIndex"
}

get_hosts_in_group(){
	# Common function to return all the hosts in this group
	declare -A host_group_map
	# We may need to change this so we can structure an object, mapfile and parse it back
	hostsInGroup=()
	fullPrefixList=()
	KEYNAME="/UI/HOSTS/"; read_etcd_prefix_list
	while IFS= read -r line; do
		fullPrefixList+=("$line")
		if [[ "$line" == */control/GROUP ]]; then
			# Store this key, and get the value on the next iteration, then return both.
			local host_hash="${line#/UI/HOSTS/}"
			host_hash="${host_hash%/control/GROUP}"
			if [[ -z "$host_hash" ]]; then
				continue
			fi
			IFS= read -r next_line
			if [[ -n "$next_line" ]]; then
				# Process the key-value pair
				host_group_map["$host_hash"]="$next_line"
			fi
		elif [[ "$line" =~ ^/UI/HOSTS/[^/]+$ ]]; then
			# This is the hostname value line (the one right after /UI/HOSTS/{hash})
			local host_hash="${line#/UI/HOSTS/}"
			IFS= read -r next_line
			if [[ -n "$next_line" ]]; then
				_hostNameMap["$host_hash"]="$next_line"
			fi
		elif [[ "$line" == */inputs/* ]] && [[ ! "$line" =~ /inputs/.*devpath_lookup ]]; then
			# Store input device keys indexed by the last path component (the input hash)
			local inputKey="${line##*/}"
			IFS= read -r next_line
			if [[ -n "$next_line" ]]; then
				_inputDeviceMap["$inputKey"]="$line"
			fi
		fi
	done <<<"$printvalue"
	for host_hash in "${!host_group_map[@]}"; do
		if [[ "${host_group_map[$host_hash]}" == "$groupHash" ]]; then
			hostsInGroup+=("$host_hash")
			# echo "        Host hash ID: $host_hash is in the affected group!"
		fi
	done
	if [[ -z "${hostsInGroup[*]}" ]]; then
		echo "	No hosts located in group!  This could indicate an issue, or just the creation of a new group"
	fi
}

netCat(){
    # Simple function to submit data to netcat
    local port="${1:-6161}"
    local controlPortCmd="${2:-$controlPortCmd}"
#    echo "Port: $port, Command: $controlPortCmd"
    response=$(nc 127.0.0.1 "$port" <<<"$controlPortCmd");
    # "202 Accepted" = UltraGrid change upstream after a bugfix, we will accept both
    if [[ "$response" != *"202 Accepted"* && "$response" != *"200 OK"* ]]; then
    	echo "	Control Port exception: $response"
    fi
}

get_swaySocket(){
	swaySocket=""
	for sock in "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"/sway-ipc.*.sock; do
		if [[ -S "$sock" ]] && swaymsg -s "$sock" -t get_tree >/dev/null 2>&1; then
			swaySocket="$sock"
			break
		fi
	done
	if [[ -z "$swaySocket" ]]; then
		echo "	ERROR: No valid sway socket found, aborting UI toggle." >&2
		KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: UI Toggle failed"; write_etcd_global &
		return 1
	fi
	export swaySocket
}

# Find UltraGrid container ID by matching app_id, class, OR instance == "uv".
find_ug_con_id(){
	# Find UltraGrid container ID by matching app_id, class, OR instance == "uv".
    local cacheFile="/var/home/wavelet/config/ug_con_id.cache"
    if [[ -f "$cacheFile" ]]; then
        local cachedId
        cachedId="$(cat "$cacheFile")"
        if [[ -n "$cachedId" ]]; then
            # Use cached ID directly. If UG was restarted, the sway commands below will handle it gracefully.
            echo "$cachedId"
            return 0
        fi
    fi
    # Fetch and cache
    local ugId; local sortCommand
    sortCommand='recurse(.nodes[]?, .floating[]?) | select((.app_id == "uv") or (.window_properties.class == "uv")) | .id // empty'
    ugId="$(swaymsg -t get_tree -s "$swaySocket" | jq -r "$sortCommand")"
    if [[ -n "$ugId" ]]; then
        echo "$ugId" > "$cacheFile"
        echo "$ugId"
    else
        echo "	WARNING: UltraGrid container not found in sway tree." >&2
        return 1
    fi
}

# Returns 0 if the given con_id currently exists in the sway tree.
ug_window_exists(){
	swaymsg -t get_tree -s "$swaySocket" \
		| jq -r 'recurse(.nodes[]?, .floating[]?) | select((.app_id == "uv") or (.window_properties.class == "uv")) | .id // empty' \
		| grep -qx "$1"
}

banner_find_con_id(){
	# Find the banner in the sway tree
	swaymsg -t get_tree -s "$swaySocket" \
		| jq -r ".. | objects | select(.app_id? == \"$1\") | .id // empty" \
		| head -n1
}

banner_render(){
	# Renders a banner PNG
	local content="$1" fill="$2" stroke="$3" image="$4"
	local dims W H CW CH R path
	dims="$(magick -background none -fill white -pointsize "$BANNER_POINTSIZE" label:"$content" -format "%wx%h" info:)" \
		|| { echo "	ERR: banner text measurement failed." >&2; return 1; }
	W="${dims%x*}"; H="${dims#*x}"
	CW=$(( W + 2*BANNER_PAD ))
	CH=$(( H + 2*BANNER_PAD ))
	R="$BANNER_RADIUS"
	path="path 'M 0,0 L $((CW-R)),0 A $R,$R 0 0 1 $CW,$R L $CW,$((CH-R)) A $R,$R 0 0 1 $((CW-R)),$CH L 0,$CH Z'"
	magick -size "${CW}x${CH}" xc:none \
		-fill "$fill" -draw "$path" \
		-fill none -stroke "$stroke" -strokewidth 4 -draw "$path" \
		-stroke none -fill white -pointsize "$BANNER_POINTSIZE" -gravity center -annotate +0+0 "$content" \
		-define png:color-type=6 \
		"$image" || { echo "	ERR: banner image generation failed." >&2; return 1; }
	BANNER_WIDTH="$CW"; BANNER_HEIGHT="$CH"
}

banner_place(){
	# Waits for a banner window to map and  moves it appropriately.
	# Must be done in order
	local appId="$1" x="$2" y="$3" w="$4" h="$5"
	local conId waited=0 winRect
	while (( waited < 10 )); do
		conId="$(banner_find_con_id "$appId")"
		[[ -n "$conId" ]] && break
		sleep 1
		(( waited++ ))
	done
	if [[ -z "$conId" ]]; then
		echo "	ERROR: banner window ($appId) did not appear within ${waited}s."
		return 1
	fi
	swaymsg -s "$swaySocket" "[con_id=$conId] floating enable"    >/dev/null
	swaymsg -s "$swaySocket" "[con_id=$conId] border none"        >/dev/null
	swaymsg -s "$swaySocket" "[con_id=$conId] move position $x $y" >/dev/null
	swaymsg -s "$swaySocket" "[con_id=$conId] resize set $w $h"   >/dev/null
	swaymsg -s "$swaySocket" "[con_id=$conId] blur disable"       >/dev/null
	sleep 1
	winRect="$(swaymsg -s "$swaySocket" -t get_tree \
		| jq -r ".. | objects | select(.id? == $conId) | \"\(.window_rect.width)x\(.window_rect.height)\"" \
		| head -n1)"
	if [[ "$winRect" != "${w}x${h}" ]]; then
		echo "	Warning: $appId window_rect is ${winRect:-unknown}, re-asserting.."
		swaymsg -s "$swaySocket" "[con_id=$conId] floating enable"    >/dev/null
		swaymsg -s "$swaySocket" "[con_id=$conId] border none"        >/dev/null
		swaymsg -s "$swaySocket" "[con_id=$conId] resize set $w $h"   >/dev/null
		swaymsg -s "$swaySocket" "[con_id=$conId] blur disable"       >/dev/null
	fi
	echo "	Banner $appId placed at $x,$y ${w}x$h (con_id $conId)."
}

banner_activate(){
	# Reconfigure swayfx so we can display a transparent image over the UltraGrid window
	BANNER_IMAGE="/tmp/banner.png"
	BANNER_LS_IMAGE="/tmp/banner_ls.png"
	BANNER_APP_ID="waveletbanner"		# group content banner
	BANNER_LS_APP_ID="waveletbannerls"	# livestream notification banner
	BANNER_PAD=10
	BANNER_RADIUS=60
	BANNER_POINTSIZE=30
	BANNER_WIDTH=""
	BANNER_HEIGHT=""
	get_swaySocket || return 1
	# swayimg needs a Wayland display
	export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
	export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}"
	if [[ "$etcdKey" == *"liveStreamStatus" ]]; then
		# Livestream path: red notification banner
		local y=0
		y="$(swaymsg -s "$swaySocket" -t get_tree \
			| jq -r ".. | objects | select(.app_id? == \"$BANNER_APP_ID\") | .window_rect.height // empty" \
			| head -n1)"
		[[ "$y" =~ ^[0-9]+$ ]] || y=0
		banner_render "LIVESTREAM RUNNING" "rgba(255, 0, 0, 0.5)" "rgba(255, 0, 0, 0.85)" "$BANNER_LS_IMAGE" || return 1
		swaymsg -s "$swaySocket" "[app_id=\"$BANNER_LS_APP_ID\"] kill" >/dev/null 2>&1
		sleep 0.5
		echo "	Launching livestream banner.."
		nohup swayimg -a "$BANNER_LS_APP_ID" -S "$BANNER_WIDTH,$BANNER_HEIGHT" -P 0,"$y" \
			-e 'swayimg.viewer.set_window_background(0x00000000); swayimg.viewer.set_image_background(0x00000000)' \
			"$BANNER_LS_IMAGE" >/tmp/swayimg_ls.log 2>&1 &
		banner_place "$BANNER_LS_APP_ID" 0 "$y" "$BANNER_WIDTH" "$BANNER_HEIGHT"
		return 0
	fi
	# Banner path, below the livestream banner if it exists.
	if [[ ! -f "/var/home/wavelet/config/webui.enabled" ]]; then
		if pidof -x waybar >/dev/null 2>&1; then
			echo "	Killing waybar to free the bar strip.."
			pkill -x waybar
			sleep 1
		fi
		# Fullscreen disable, then tile UltraGrid edge to edge
		# UltraGrid will override any layer ordering in swayfx if left in fullscreen mode.
		local ugId
		ugId="$(find_ug_con_id)" || true
		if [[ -n "$ugId" ]] && ! ug_window_exists "$ugId"; then
			echo "	Warning: cached UltraGrid window ID stale, rediscovering.."
			rm -f "/var/home/wavelet/config/ug_con_id.cache"
			ugId="$(find_ug_con_id)" || true
		fi
		if [[ -n "$ugId" ]]; then
			swaymsg -s "$swaySocket" "[con_id=$ugId] fullscreen disable" >/dev/null
			swaymsg -s "$swaySocket" "[con_id=$ugId] floating disable" >/dev/null
			swaymsg -s "$swaySocket" "[con_id=$ugId] border none" >/dev/null
		else
			echo "	WARNING: UltraGrid window not found; banner will show over the desktop."
		fi
	fi
	# Content banner, driven by the group's bannerContent key.
	local content="WAVELET"
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerContent"; read_etcd_global
	content="${printvalue:-WAVELET}"
	content="${content//$'\r'/}"; content="${content//$'\n'/ }"
	banner_render "$content" "rgba(26, 86, 219, 0.5)" "rgba(26, 86, 219, 0.85)" "$BANNER_IMAGE" || return 1
	swaymsg -s "$swaySocket" "[app_id=\"$BANNER_APP_ID\"] kill" >/dev/null 2>&1
	sleep 0.5
	echo "	Launching content banner.."
	nohup swayimg -a "$BANNER_APP_ID" -S "$BANNER_WIDTH,$BANNER_HEIGHT" -P 0,0 \
		-e 'swayimg.viewer.set_window_background(0x00000000); swayimg.viewer.set_image_background(0x00000000)' \
		"$BANNER_IMAGE" >/tmp/swayimg.log 2>&1 &
	banner_place "$BANNER_APP_ID" 0 0 "$BANNER_WIDTH" "$BANNER_HEIGHT" || return 1
	echo "	Banner active."
}

banner_deactivate(){
	# Remove the content banner window
	# Set here so deactivate works without a prior activate in this process.
	BANNER_APP_ID="waveletbanner"
	get_swaySocket || return 0
	swaymsg -s "$swaySocket" "[app_id=\"$BANNER_APP_ID\"] kill" >/dev/null 2>&1
	if [[ -f "/var/home/wavelet/config/webui.enabled" ]]; then
		uiEnable_moveUGWindow
	else
		uiDisable_moveUGWindow
	fi
}

reapply_ug_window_state(){
	# Checks for an re-applies the correct UG window state once it is available.
	if [[ "$hostNameSys" == *"svr"* ]]; then
		return 0
	fi
	# if UI mode is off, fullscreen is the correct state
	if [[ ! -f "/var/home/wavelet/config/webui.enabled" ]]; then
		return 0
	fi
	get_swaySocket || return 1
	local cacheFile="/var/home/wavelet/config/ug_con_id.cache"
	local oldId; oldId="$(cat "$cacheFile" 2>/dev/null)"
	# The old window is gone with the old process; force rediscovery.
	rm -f "$cacheFile"
	local waited=0 ugId=""
	while (( waited < 30 )); do
		ugId="$(swaymsg -t get_tree -s "$swaySocket" \
			| jq -r 'recurse(.nodes[]?, .floating[]?) | select((.app_id == "uv") or (.window_properties.class == "uv")) | .id // empty' \
			| head -n1)"
		if [[ -n "$ugId" && "$ugId" != "$oldId" ]]; then
			break
		fi
		sleep 1
		(( waited++ ))
	done
	if [[ -z "$ugId" || "$ugId" == "$oldId" ]]; then
		echo "	No new UltraGrid window appeared within ${waited}s, skipping window state re-apply."
		return 1
	fi
	# Give sway a beat to finish mapping the new window before moving it.
	sleep 1
	echo "	Re-applying UI window state to new UltraGrid window (id $ugId).."
	uiEnable_moveUGWindow
}

uiEnable_moveUGWindow(){
    # Moves UltraGrid window when UI gets enabled.
    if [[ "$hostNameSys" == *"svr"* ]]; then
        echo "	Server does not have a UG window, skipping UI window move."
        return 0
    fi
    local workspace; local width; local height;local targetWidth; local targetHeight; local ugId
    local displayResolution
    local resCacheFile="/var/home/wavelet/config/display_resolution.cache"
    # Determines resolution, workspace and moves the UG window appropriately
    if [[ "$hostNameSys" == *"svr"* ]]; then
        elapsedBootTime="$(uptime | awk '{print $3}')"
        if [[ $elapsedBootTime -lt 3 ]]; then
            sleep 4
            workspace=1
        fi
    else
        workspace=2
    fi
    # Use cached display resolution if available
    if [[ -f "$resCacheFile" ]]; then
        displayResolution="$(cat "$resCacheFile")"
    else
        displayResolution="$(swaymsg -t get_outputs -s "$swaySocket" \
                | jq -r '.[] | select(.active == true) | "\(.rect.width)x\(.rect.height)"' | head -n1)"
        if [[ -n "$displayResolution" ]]; then
            echo "$displayResolution" > "$resCacheFile"
        fi
    fi
    if [[ -z "$displayResolution" ]]; then
        echo "	ERROR: Unable to determine display resolution!"
        KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: No display resolution"; write_etcd_global &
        return 1
    fi
    width="${displayResolution%x*}"
    height="${displayResolution#*x}"
    targetWidth=$(( width / 2 ))
    targetHeight=$(( height * 9 / 16 ))
    echo "	Disabling fullscreen and setting window float at $targetWidth x $targetHeight for UltraGrid container.."
    ugId="$(find_ug_con_id)" || return 0
    if [[ -z "$ugId" ]]; then
        echo "	ERROR: Unable to determine window ID for UltraGrid!!"
        KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: No UltraGrid sway window ID"; write_etcd_global &
        return 0
    fi
    # Verify UltraGrid window exists before issuing move commands and update the cached state if necessary
    if ! ug_window_exists "$ugId"; then
        echo "	Warning: cached UltraGrid window ID stale, rediscovering.."
        rm -f "/var/home/wavelet/config/ug_con_id.cache"
        ugId="$(find_ug_con_id)" || true
        if [[ -z "$ugId" ]] || ! ug_window_exists "$ugId"; then
            echo "	Warning: UltraGrid window no longer exists, skipping move commands."
            return 0
        fi
    fi
    swaymsg -s "$swaySocket" "[con_id=$ugId] floating enable" >/dev/null
    swaymsg -s "$swaySocket" "[con_id=$ugId] fullscreen disable" >/dev/null
    swaymsg -s "$swaySocket" "[con_id=$ugId] resize set $targetWidth $targetHeight" >/dev/null
    echo "	Moving UltraGrid container to workspace $workspace.."
    swaymsg -s "$swaySocket" "[con_id=$ugId] move container to workspace number $workspace" >/dev/null
    # Dock to the right edge so it sits beside the browser pane.  The old
    # hardcoded 1400 assumed a ~2800px-wide display and pushed the window
    # off-screen on single-output laptops.
    swaymsg -s "$swaySocket" "[con_id=$ugId] move position $(( width - targetWidth )) 0" >/dev/null
}

uiDisable_moveUGWindow(){
    local workspace; local width; local height; local ugId; local displayResolution; local noDecoderWindow
    local resCacheFile="/var/home/wavelet/config/display_resolution.cache"
    # Determines resolution, workspace and moves the UG window appropriately
    if [[ "$hostNameSys" == *"svr"* ]]; then
        echo "	This is the server, setting workspace to 1."
        workspace=1
        noDecoderWindow=1
    else
        echo "	This is a client, setting workspace to 2."
        workspace=2
    fi
    if [[ "$workspace" != 1 ]] && [[ $noDecoderWindow != 1 ]]; then
        # Use cached display resolution if available
        if [[ -f "$resCacheFile" ]]; then
            displayResolution="$(cat "$resCacheFile")"
        else
            displayResolution="$(swaymsg -t get_outputs -s "$swaySocket" \
                    | jq -r '.[] | select(.active == true) | "\(.rect.width)x\(.rect.height)"' | head -n1)"
            if [[ -n "$displayResolution" ]]; then
                echo "$displayResolution" > "$resCacheFile"
            fi
        fi
        if [[ -z "$displayResolution" ]]; then
            echo "	ERROR: Unable to determine display resolution!"
            KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: No display resolution"; write_etcd_global &
            return 1
        fi
        width="${displayResolution%x*}"
        height="${displayResolution#*x}"
        echo "	Got display resolution width: $width and height: $height"
        ugId="$(find_ug_con_id)" || return 0
        if [[ -z "$ugId" ]]; then
            echo "	ERROR: Unable to determine window ID for UltraGrid!!"
            KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: No UltraGrid sway window ID"; write_etcd_global &
            return 0
        fi
        if ! ug_window_exists "$ugId"; then
            echo "	Warning: cached UltraGrid window ID stale, rediscovering.."
            rm -f "/var/home/wavelet/config/ug_con_id.cache"
            ugId="$(find_ug_con_id)" || true
            if [[ -z "$ugId" ]] || ! ug_window_exists "$ugId"; then
                echo "	Warning: UltraGrid window no longer exists, skipping move commands."
                return 0
            fi
        fi
        echo "	Moving UltraGrid output container to workspace $workspace.."
        swaymsg -s "$swaySocket" "[con_id=$ugId] move container to workspace number $workspace" >/dev/null
        echo "	Resizing UltraGrid output container to fullscreen.."
        swaymsg -s "$swaySocket" "[con_id=$ugId] floating disable" >/dev/null
        swaymsg -s "$swaySocket" "[con_id=$ugId] resize set $width $height" >/dev/null
        swaymsg -s "$swaySocket" "[con_id=$ugId] fullscreen enable" >/dev/null
        # Switch sway back to workspace
        swaymsg -s "$swaySocket" "workspace $workspace" >/dev/null
    fi
}


event_get_config(){
	# Load this host's env vars from the conf file using flat key-value parsing
	configFile="/var/home/wavelet/config/$hostNameSys.conf"
	declare -A host_config
	if [[ ! -f "$configFile" ]]; then
		echo "	Warning: Config file $configFile not found, using defaults."
		return 1
	fi
	while IFS= read -r line; do
		line="${line//$'\r'/}"
		[[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
		[[ "$line" != *=* ]] && continue
        key="${line%%=*}"
        key="${key#export *}"
        value="${line#*=}"
        value="${value#\"}"
        value="${value%\"}"
		host_config["$key"]="$value"
	done <"$configFile"
	# Populate host configuration variables from the parsed host_config array
#	echo "	Host config data:"
#	for key in "${!host_config[@]}"; do
#		echo "		$key:	${host_config[$key]}"
#	done
	hostHash="${host_config[CLIENT_HOSTHASH]:-}"
	groupHash="${host_config[GROUP_HASH]:-}"
	hostType="${host_config[HOST_TYPE]:-}"
	serverHostname="${host_config[SERVER_HOSTNAME]:-}"
	clusterId="${host_config[CLUSTER_ID]:-}"
	primaryGroupHash="${host_config[PRIMARY_GROUPHASH]:-}"
	serverHostHash="${host_config[SERVER_HOSTHASH]:-}"
	hostIp="${host_config[HOST_IP]:-}"
	inputDevicePresent="${host_config[INPUT_DEVICE_PRESENT]:-}"
	modRevision="${host_config[MOD_REVISION]:-}"
	blankStatus="${host_config[blankStatus]:-}"
	channelData="${host_config[channelData]:-}"
}

update_config() {
	# Update the host config and then clean flag
	if [[ "$etcdValue" == 0 ]]; then
		exit 0
	fi
	configTemp="$(mktemp)"
	KEYNAME="/HOSTS/$hostNameSys/confHash"; read_etcd_global; confHash="$printvalue"
	KEYNAME="/HOSTS/$hostNameSys/conf"; read_etcd_global; configData="$printvalue"
	if [[ -z "$configData" ]]; then
		if [[ ! -f "$configFile" ]]; then
			echo "	ERR: No conf on disk or in etcd, cannot regenerate!"
			KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="ERR: CONFIG BOOTSTRAP FAILURE"; write_etcd_global &
			rm -f "$configTemp"
			exit 1
		fi
		local rebuildTemp newChecksum sourceRevision
		rebuildTemp="$(mktemp)"
		# Start from the current conf, identity keys included
		grep '^export ' "$configFile" > "$rebuildTemp"
		KEYNAME="/HOSTS/$hostNameSys/conf"; read_etcd_json_revision; sourceRevision="${printvalue:-0}"
		KEYNAME="/HOSTS/$hostNameSys/control/activeCodec"; read_etcd_global
		local codecSelection="$printvalue" codecCmdline=""
		if [[ -n "$codecSelection" ]]; then
			KEYNAME="/UI/GLOBALS/CODECS/$codecSelection"; read_etcd_global; codecCmdline="$printvalue"
		fi
		KEYNAME="/HOSTS/$hostNameSys/control/IP"; read_etcd_global
		local hostIpValue="$printvalue"
		KEYNAME="/HOSTS/$hostNameSys/control/blankStatus"; read_etcd_global
		local blankStatusValue="$printvalue"
		KEYNAME="/UI/GROUPS/$groupHash/control/bannerStatus"; read_etcd_global
		local bannerStatusValue="$printvalue"
		KEYNAME="/UI/GROUPS/$groupHash/control/liveStreamStatus"; read_etcd_global
		local liveStreamStatusValue="$printvalue"
		KEYNAME="/HOSTS/$hostNameSys/control/channelData"; read_etcd_global
		local channelDataValue="$printvalue"
		KEYNAME="/HOSTS/$hostNameSys/INPUT_DEVICE_PRESENT"; read_etcd_global
		local inputDevicePresentValue="$printvalue"
		local pair key val
		for pair in "HOST_IP:$hostIpValue" \
			"activeCodec:$codecSelection" \
			"codecCmdline:$codecCmdline" \
			"blankStatus:$blankStatusValue" \
			"bannerStatus:$bannerStatusValue" \
			"liveStreamStatus:$liveStreamStatusValue" \
			"channelData:$channelDataValue" \
			"INPUT_DEVICE_PRESENT:$inputDevicePresentValue" \
			"MOD_REVISION:$sourceRevision"; do
			key="${pair%%:*}"; val="${pair#*:}"
			[[ -z "$val" ]] && continue
			if grep -q "^export $key=" "$rebuildTemp"; then
				sed -i "s|^export $key=.*|export $key=\"$val\"|" "$rebuildTemp"
			else
				echo "export $key=\"$val\"" >> "$rebuildTemp"
			fi
		done
		# Atomic swap, then checksum + txn writeback so peers can verify the same artifact
		cat "$rebuildTemp" > "$configFile"
		newChecksum="$(sha256sum <"$configFile" | tr -d ' \t\n-')"
		local confPayload; confPayload="$(base64 -w0 "$configFile")"
		KEYDATA="
put \"/HOSTS/$hostNameSys/conf\" \"$confPayload\"
put \"/HOSTS/$hostNameSys/confHash\" \"$newChecksum\"

"
		write_etcd_txn "$KEYDATA"
		rm -f "$rebuildTemp" "$configTemp"
		echo "	Local conf regeneration complete, revision $sourceRevision, hash $newChecksum"
		exit 0
	fi
	# Decode base64 config data to temp file
	echo "$configData" | base64 -d > "$configTemp"
	# test config for data integrity
	checksum="$(sha256sum <"$configTemp" | tr -d ' \t\n-')"
	if [[ "$confHash" != "$checksum" ]]; then
		echo "	ERR:  Config file data integrity issue!"
		exit 0
	else
		# overwrite our configFile
		cat "$configTemp" > "$configFile"
	fi
	rm -f "$configTemp"
}


# File-input from USB media
# The mount itself is a system-side responsibility
# Userland locates and consumes the published mount after activity is registered from the system-side mount
LOOP_MEDIA_MOUNT_BASE="/run/media/wavelet"
LOOP_MEDIA_RAM_BASE="${LOOP_MEDIA_RAM_BASE:-/dev/shm}"
# Disk fallback tier for files too large for RAM
# sweep-on-remove plus sweep-on-add prevents files accumulating
LOOP_MEDIA_DISK_BASE="${LOOP_MEDIA_DISK_BASE:-/var/tmp}"
WAVELET_UID=1337
WAVELET_GID=1337

loop_health_report(){
	# Non-fatal informational healthStatus write (no desktop popup)
	KEYNAME="/HOSTS/$hostNameSys/control/healthStatus"; KEYVALUE="$1"; write_etcd_global &
	echo "	$1"
}

loop_pick_latest_video(){
	# Reads the newest video file at the top dir of the stick
	# No other files are read, symlinks and deeper dirs are ignored.
	local mountPoint="$1"
	local best="" bestMtime=-1 f m
	while IFS= read -r -d '' f; do
		m=$(stat -c %Y "$f" 2>/dev/null) || continue
		if (( m > bestMtime )); then
			bestMtime="$m"
			best="$f"
		fi
	done < <(find -P "$mountPoint" -maxdepth 1 -xdev -type f \
		\( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mkv' -o -iname '*.mxf' \
		   -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.ts' -o -iname '*.avi' \
		   -o -iname '*.wmv' -o -iname '*.mpg' -o -iname '*.mpeg' -o -iname '*.webm' \) \
		-print0 2>/dev/null)
	echo "$best"
}

LOOP_EVIDENCE_LOG="/var/home/wavelet/logs/file_sources.log"
loop_evidence_log(){
	# Append-only evidentiary text record of loop media events
	# could in future be modified to report to an upstream server
	local status="$1" hash="$2" file="$3" created="$4" fsuuid="$5" fstype="$6" serial="$7" dev="$8" mnt="$9" note="${10:-}"
	install -d -m 755 "$(dirname "$LOOP_EVIDENCE_LOG")" 2>/dev/null || true
	printf '%s | %s | hash=%s | file="%s" | created=%s | fsuuid=%s | fstype=%s | serial=%s | dev=%s | mount=%s%s\n' \
		"$(date --iso-8601=seconds)" "$status" "${hash:--}" "${file:--}" "${created:--}" \
		"${fsuuid:--}" "${fstype:--}" "${serial:--}" "$dev" "${mnt:--}" \
		"${note:+ | $note}" >> "$LOOP_EVIDENCE_LOG" 2>/dev/null || true
	# Visual feedback via mako in the event of a rejected file format / error
	local notificationMessage="${note//_/ }"
	case "$status" in
		REJECTED|MALICIOUS)
			[[ "$status" == "MALICIOUS" ]] && notificationMessage="malicious content $humanNote"
			notify-send -u critical -a "Wavelet" -r 9000 -t 15000 \
				-h string:x-mako-align:center \
				"ERROR: FILE REJECTED" "$notificationMessage" >/dev/null 2>&1 &
			;;
		ACCEPTED)
			notify-send -a "Wavelet" -r 9001 -t 5000 \
				-h string:x-mako-align:center \
				"FILE ACCEPTED" "${note#label=}" >/dev/null 2>&1 &
			;;
	esac
}

loop_media_process(){
	# Entry point for the "add" side.
	# Called with the block device node as $1.
	# The system side (udev + wavelet_usbmedia.sh) has already mounted it read-only under /run/media/wavelet/<label>
	local devnode="$1"
	local escaped="${devnode//\//_}"
	local mountPoint; mountPoint="$(findmnt -rn -S "$devnode" -o TARGET 2>/dev/null | head -1)"
	local ramDir="${LOOP_MEDIA_RAM_BASE}/wavelet_loopmedia_${escaped}"
	local mediaFile; local fileSize; local memAvailable; local shmAvailable; local required
	local fsType; local deviceHash; local deviceLabel; local interfaceEntry; local serial
	local ugFileCmd
	# Host-type gate: only encoders and the server can produce a Loop input.
	if [[ -z "${HOST_TYPE:-}" ]]; then
		KEYNAME="/HOSTS/$hostNameSys/control/type"; read_etcd_global; HOST_TYPE="$printvalue"
	fi
	case "$HOST_TYPE" in
		enc|svr) ;;
		*) echo "	Host type '$HOST_TYPE' cannot process loop media, noop."; return 0 ;;
	esac
	if [[ -z "$mountPoint" ]] || ! mountpoint -q "$mountPoint" 2>/dev/null; then
		echo "	ERR: system side has no mount for $devnode under $LOOP_MEDIA_MOUNT_BASE, aborting."
		generate_errorDisplay "ERR: LOOP MEDIA MOUNT MISSING"
		return 1
	fi
	mediaFile="$(loop_pick_latest_video "$mountPoint")"
	if [[ -z "$mediaFile" || ! -f "$mediaFile" ]]; then
		echo "	No video file at top level of $devnode (flat filesystem required), noop."
		loop_health_report "ERR: NO VIDEO FILE AT TOP LEVEL OF USB DEVICE"
		loop_evidence_log "REJECTED" "" "" "" \
			"$(blkid -o value -s UUID "$devnode" 2>/dev/null)" \
			"$(lsblk -no FSTYPE "$devnode" 2>/dev/null | tr -d ' ')" "" \
			"$devnode" "$mountPoint" "NO_VIDEO_FILE"
		return 1
	fi
	echo "	Newest video file: $mediaFile"
	# Evidence metadata: birth time when the filesystem exposes one (vfat usually
	# does not, hence the mtime fallback marker), plus the filesystem UUID of the
	# stick the file came from.
	local fileCreated fsUuid
	fileCreated="$(stat -c '%w' "$mediaFile" 2>/dev/null)"
	if [[ -z "$fileCreated" || "$fileCreated" == "-" ]]; then
		# vfat exposes no birth time; record mtime as the fallback, spaces
		# replaced so the log line stays one-field-per-value.
		fileCreated="NA_mtime=$(stat -c '%y' "$mediaFile" 2>/dev/null | cut -d. -f1 | tr ' ' '_')"
	fi
	fsUuid="$(blkid -o value -s UUID "$devnode" 2>/dev/null)"
	fsType="$(lsblk -no FSTYPE "$devnode" 2>/dev/null | tr -d ' ')"
	# udevadm info has no single-property filter (-p is --path!); grep the
	# property dump so the label stays clean and stable.
	serial="$(udevadm info --query=property --name="$devnode" 2>/dev/null | sed -n 's/^ID_SERIAL_SHORT=//p' | head -1)"
	[[ -n "$serial" ]] || serial="$(udevadm info --query=property --name="$devnode" 2>/dev/null | sed -n 's/^ID_SERIAL=//p' | head -1)"
	# RAM capacity check so we can ensure the file sits comfortably in RAM.
	fileSize=$(stat -c %s "$mediaFile" 2>/dev/null)
	if [[ -z "$fileSize" ]] || (( fileSize == 0 )); then
		loop_health_report "ERR: LOOP MEDIA FILE UNREADABLE OR EMPTY"
		return 1
	fi
	memAvailable=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
	shmAvailable=$(df -k --output=avail "$LOOP_MEDIA_RAM_BASE" 2>/dev/null | tail -1 | tr -d ' ')
	shmAvailable="${shmAvailable:-0}"
	(( shmAvailable > memAvailable )) && shmAvailable="$memAvailable"
	required=$(( fileSize / 1024 + 65536 ))   # 64 MiB safety margin (tmpfs pages + work headroom)
	# If we have a very large media file that exceeds available system RAM,
	# we use temp NV storage on the local machine as a fallback.
	local storageBase
	if (( shmAvailable >= required )); then
		storageBase="$LOOP_MEDIA_RAM_BASE"
	else
		echo "	WARN: file (${fileSize} bytes) exceeds available RAM/tmpfs (${shmAvailable} kB), falling back to disk."
		notify-send -u critical -a "Wavelet" -r 9002 -t 15000 \
			-h string:x-mako-align:center \
			"ERR: Filesize exceeds available memory" \
			"falling back to disk copy in /var/tmp" >/dev/null 2>&1 &
		local diskAvailable
		diskAvailable=$(df -k --output=avail "$LOOP_MEDIA_DISK_BASE" 2>/dev/null | tail -1 | tr -d ' ')
		diskAvailable="${diskAvailable:-0}"
		if (( diskAvailable < required )); then
			echo "	ERR: file (${fileSize} bytes) exceeds RAM (${shmAvailable} kB) and disk (${diskAvailable} kB)."
			loop_health_report "ERR: USB MEDIA EXCEEDS TOTAL AVAILABLE STORAGE FOR LOOP"
			loop_evidence_log "REJECTED" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "FILESIZE_EXCEEDS_TOTAL_AVAILABLE_STORAGE"
			notify-send -u critical -a "Wavelet" -r 9000 -t 15000 \
				-h string:x-mako-align:center \
				"ERR: Filesize exceeds total available storage" \
				"file is $(( fileSize / 1048576 )) MiB" >/dev/null 2>&1 &
			return 1
		fi
		storageBase="$LOOP_MEDIA_DISK_BASE"
	fi
	ramDir="${storageBase}/wavelet_loopmedia_${escaped}"
	# Copy to the selected storage tier
	rm -rf "$ramDir"
	install -d -m 700 "$ramDir" || { loop_health_report "ERR: MEDIA COPY FAILED"; return 1; }
	if ! cp --sparse=always "$mediaFile" "$ramDir/media" 2>/dev/null; then
		echo "	ERR: copy to RAM failed (may have been removed mid-copy)."
		rm -rf "$ramDir"
		loop_health_report "ERR: LOOP MEDIA RAM COPY FAILED"
		loop_evidence_log "REJECTED" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "MEDIA_COPY_FAILED"
		return 1
	fi
	local ramFile="$ramDir/media"
	# Clamscan the RAM copy.
	local scanRc=0
	clamscan --no-summary "$ramFile" >/dev/null 2>&1 || scanRc=$?
	if (( scanRc != 0 )); then
		rm -rf "$ramDir"
		if (( scanRc == 1 )); then
			echo "	CRITICAL: Malicious payload detected in $mediaFile"
			generate_errorDisplay "FATAL: SECURITY: MALICIOUS CONTENT ON USB DEVICE, NOOP"
			loop_evidence_log "MALICIOUS" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "CLAMSCAN_DETECTED"
		else
			echo "	ERROR: virus scanner unavailable (clamscan exit $scanRc), refusing media, NOOP."
			generate_errorDisplay "ERR: SECURITY: VIRUS SCANNER UNAVAILABLE, MEDIA REFUSED, NOOP"
			loop_evidence_log "REJECTED" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "SCANNER_UNAVAILABLE_rc=$scanRc"
		fi
		return 1
	fi
	# Format validation: ffprobe parse and smoke test at the file midpoint.
	if ! ffprobe -v error -show_entries format:stream -of csv "$ramFile" >/dev/null 2>&1; then
		echo "	ERR: ffprobe rejected $mediaFile"
		rm -rf "$ramDir"
		loop_health_report "ERR: FORMAT: VIDEO FILE FORMAT UNSUPPORTED"
		loop_evidence_log "REJECTED" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "FORMAT_REJECTED_PROBE"
		return 1
	fi
	if ! ffprobe -v error -select_streams v:0 -show_entries stream=codec_type,width,height -of csv "$ramFile" 2>/dev/null | grep -q "video"; then
		echo "	ERR: no usable video stream in $mediaFile"
		rm -rf "$ramDir"
		loop_health_report "ERR: FORMAT: VIDEO FILE FORMAT UNSUPPORTED"
		loop_evidence_log "REJECTED" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "FORMAT_NO_VIDEO_STREAM"
		return 1
	fi
	local duration; local seekPos
	duration="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$ramFile" 2>/dev/null | cut -d, -f1)"
	seekPos=0
	if [[ -n "$duration" ]] && (( $(echo "$duration > 20" | bc -l) )); then
		seekPos=$(echo "$duration / 2" | bc)
	fi
	# Integrity test decode 5s from the midpoint.  Never a full-file decode.
	if ! timeout 90 ffmpeg -v error -ss "$seekPos" -t 5 -i "$ramFile" -f null - >/dev/null 2>&1; then
		echo "	ERR: decode smoke test failed for $mediaFile"
		rm -rf "$ramDir"
		loop_health_report "ERR: FORMAT: VIDEO FILE FORMAT UNSUPPORTED"
		loop_evidence_log "REJECTED" "" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "DECODE_SMOKE_FAILED"
		return 1
	fi
	# Register the input
	# The filename itself is deliberately not shown on the button
	# it appears as the input's hover tooltip instead.
	# The extension is derived from the filename, so sanitize it to alphanumerics.
	local fileExt
	fileExt="${mediaFile##*.}"
	fileExt="${fileExt,,}"
	fileExt="${fileExt//[^a-z0-9]/}"
	(( ${#fileExt} > 10 )) && fileExt="${fileExt:0:10}"
	deviceLabel=".${fileExt:-vid}"
	# Path label stays stable, filesystem-safe and device-specific.
	local pathLabel="LOOP-${fsType:-RAW}:${serial:-noserial}"
	pathLabel="${pathLabel//[^[:alnum:]_-]/_}"
	# Hash of the validated RAM copy of the video file, prevents duplicates
	deviceHash="$(sha256sum "$ramFile" | awk '{print $1}')"
	# Packed format (USB-LOOP, 7 fields):
	#	HOSTNAME;LABEL;SOURCE PATH/LABEL;FILENAME;SHA256;DEVICE_TYPE_CLASS;DEVICE_TYPE
	local fileNameSafe="${mediaFile##*/}"
	fileNameSafe="${fileNameSafe//;/,}"
	interfaceEntry="$hostNameSys;$deviceLabel;$ramFile/$pathLabel;$fileNameSafe;$deviceHash;HOST;USB-LOOP"
	ugFileCmd="$(printf '%s' "-t file:${ramFile}" | base64 -w 0)"
	local BASEKEYNAME="/HOSTS/$hostNameSys"
	local KEYDATA="
put $BASEKEYNAME/inputs/$deviceHash \"$interfaceEntry\"
put $BASEKEYNAME/inputs/devpath_lookup/$deviceHash \"$mountPoint\"
put $BASEKEYNAME/inputs/hash_lookup$devnode \"$deviceHash\"
put $BASEKEYNAME/inputs/cmd$ramFile \"$ugFileCmd\"
put $BASEKEYNAME/inputs/$deviceHash/control/loopMode \"1\"
put $BASEKEYNAME/control/inputUpdate \"1\"
put $BASEKEYNAME/INPUT_DEVICE_PRESENT \"1\"
put $BASEKEYNAME/INPUT_DEVICE_NEW \"1\"

"
	local txnOut; txnOut="$(write_etcd_txn "$KEYDATA" 2>&1)"; local txnRc=$?
	if (( txnRc != 0 )) || [[ "$txnOut" == *"Error:"* ]]; then
		echo "	ERR: etcd registration txn failed (rc=$txnRc): $txnOut"
		loop_health_report "ERR: LOOP INPUT REGISTRATION FAILED"
		return 1
	fi
	sed -i 's/export INPUT_DEVICE_PRESENT="0"/export INPUT_DEVICE_PRESENT="1"/' "$configFile" 2>/dev/null
	KEYVALUE="1"
	updatelocalConfig "LOOPMODE_${ramFile//[^[:alnum:]]/_}"
	loop_health_report "NOTE: VIDEO FILE VALID, GENERATING INPUT"
	echo "	Loop input registered: $deviceHash from $ramFile"
	loop_evidence_log "ACCEPTED" "$deviceHash" "$mediaFile" "$fileCreated" "$fsUuid" "$fsType" "$serial" "$devnode" "$mountPoint" "label=$deviceLabel storage=$ramDir"
}

loop_media_remove(){
	# Remove the file media and etcd entries
	local devnode="$1"
	local escaped="${devnode//\//_}"
	local mountPoint; mountPoint="$(findmnt -rn -S "$devnode" -o TARGET 2>/dev/null | head -1)"
	local ramDir="${LOOP_MEDIA_RAM_BASE}/wavelet_loopmedia_${escaped}"
	local diskDir="${LOOP_MEDIA_DISK_BASE}/wavelet_loopmedia_${escaped}"
	local deviceHash; local BASEKEYNAME="/HOSTS/$hostNameSys"
	deviceHash="$(KEYNAME="$BASEKEYNAME/inputs/hash_lookup$devnode"; read_etcd_global; echo "$printvalue")"
	if [[ -n "$deviceHash" ]]; then
		echo "	Removing loop input $deviceHash for $devnode (mount: ${mountPoint:-gone})"
		# If this input is the group's active source, fall back to the Loop default (sourceHash 1).
		KEYNAME="$BASEKEYNAME/control/GROUP"; read_etcd_global; local currentGroup="$printvalue"
		if [[ -n "$currentGroup" ]]; then
			KEYNAME="/UI/GROUPS/$currentGroup/sourceHash"; read_etcd_global; local currentSource="$printvalue"
			if [[ "$currentSource" == "$deviceHash" ]]; then
				echo "	Currently active source removed, resetting group to Loop default."
				KEYNAME="/UI/GROUPS/$currentGroup/sourceHash"; KEYVALUE="1"; write_etcd_global &
			fi
		fi
		local KEYDATA="
del $BASEKEYNAME/inputs/$deviceHash --prefix
del $BASEKEYNAME/inputs/devpath_lookup/$deviceHash --prefix
del $BASEKEYNAME/inputs/hash_lookup$devnode --prefix
del $BASEKEYNAME/inputs/cmd${LOOP_MEDIA_RAM_BASE}/wavelet_loopmedia_${escaped}/media --prefix
del $BASEKEYNAME/inputs/cmd${LOOP_MEDIA_DISK_BASE}/wavelet_loopmedia_${escaped}/media --prefix
put $BASEKEYNAME/control/inputUpdate \"1\"
put $BASEKEYNAME/INPUT_DEVICE_NEW \"1\"

"
		local txnOut; txnOut="$(write_etcd_txn "$KEYDATA" 2>&1)"; local txnRc=$?
		if (( txnRc != 0 )) || [[ "$txnOut" == *"Error:"* ]]; then
			echo "	ERR: etcd deregistration txn failed (rc=$txnRc): $txnOut"
			loop_health_report "ERR: LOOP INPUT DEREGISTRATION FAILED"
		else
			echo "	Notified orchestrator; UI option will be pruned by compare_entries()."
			loop_evidence_log "REMOVED" "$deviceHash" "" "" "" "" "" "$devnode" "${mountPoint:--}" ""
		fi
	else
		echo "	No loop input hash found for $mountPoint, nothing to deregister."
	fi
	# Remove the copies in both storage tiers immediately
	rm -rf "$ramDir" "$diskDir"
	# drop any stale loop media dirs
	local staleBase staleDir
	for staleBase in "$LOOP_MEDIA_RAM_BASE" "$LOOP_MEDIA_DISK_BASE"; do
		for staleDir in "$staleBase"/wavelet_loopmedia_*; do
			[[ -e "$staleDir" ]] || continue
			# escaped devnode ("_dev_sda1") -> "/dev/sda1"
			local staleDev="${staleDir##*wavelet_loopmedia_}"
			staleDev="${staleDev//_//}"
			if ! findmnt -rn -S "$staleDev" >/dev/null 2>&1; then
				echo "	Cleaning orphaned loop media copy: $staleDir"
				rm -rf "$staleDir"
			fi
		done
	done
}

event_set_loopMode(){
	# Triggered by /UI/HOSTS/$hostHash/inputs/$inputHash/control/loopMode
	# Controls the client looping the selected encoder resource
	# If loop is off, the encoder requests a group reset to the group static image/loop option.
	echo "	Loop mode event: $etcdKey = $etcdValue"
	if [[ "$etcdValue" != "0" && "$etcdValue" != "1" ]]; then
		echo "	Invalid loopMode value '$etcdValue', noop."
		exit 0
	fi
	local inputHash="${etcdKey#/UI/HOSTS/}"
	inputHash="${inputHash#*/inputs/}"
	inputHash="${inputHash%%/*}"
	if [[ -z "$inputHash" || "$inputHash" == "$etcdKey" ]]; then
		echo "	ERR: could not parse input hash from $etcdKey"
		exit 0
	fi
	local entry
	KEYNAME="/HOSTS/$hostNameSys/inputs/$inputHash"; read_etcd_global
	entry="$printvalue"
	if [[ -z "$entry" || "$entry" != *"USB-LOOP"* ]]; then
		echo "	ERR: no USB-LOOP input $inputHash on this host, noop."
		exit 0
	fi
	# Packed format: HOSTNAME;LABEL;RAMFILE/PATHLABEL
	local deviceLabel devicePathFull devicePath pathLabel
	IFS=';' read -r _ deviceLabel devicePathFull _ _ <<<"$entry"
	devicePath="${devicePathFull%/*}"
	pathLabel="${devicePathFull##*/}"
	if [[ -z "$devicePath" || -z "$pathLabel" || "$devicePath" == "$devicePathFull" ]]; then
		echo "	ERR: could not parse media path from entry: $entry"
		exit 0
	fi
	KEYVALUE="$etcdValue"
	updatelocalConfig "LOOPMODE_${devicePath//[^[:alnum:]]/_}"
	local KEYDATA="
put /HOSTS/$hostNameSys/inputs/$inputHash/control/loopMode \"$etcdValue\"
put /HOSTS/$hostNameSys/INPUT_DEVICE_NEW \"1\"

"
	local txnOut; txnOut="$(write_etcd_txn "$KEYDATA" 2>&1)"; local txnRc=$?
	if (( txnRc != 0 )) || [[ "$txnOut" == *"Error:"* ]]; then
		echo "	ERR: loopMode update txn failed (rc=$txnRc): $txnOut"
		return 1
	fi
	echo "	Loop mode $etcdValue written to conf for $devicePath; encoder will regenerate on INPUT_DEVICE_NEW."
}


###
#
# Main
#
###


if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
	return 0
fi

exec >>/var/home/wavelet/logs/client.log 2>&1

start_timer
trap 'stop_timer "$timer_id_out"; echo "Total: ${timer_duration}s" >&2' EXIT

hostNameSys="$(hostname)"
etcdValue="$ETCD_WATCH_VALUE"
if [[ "$etcdValue" == \"*\" && "$etcdValue" == *\" ]]; then
	etcdValue="${etcdValue#\"}"
	etcdValue="${etcdValue%\"}"
fi
etcdKey="$ETCD_WATCH_KEY"
if [[ "$etcdKey" == \"*\" && "$etcdKey" == *\" ]]; then
	etcdKey="${etcdKey#\"}"
	etcdKey="${etcdKey%\"}"
fi

declare -A processing_group
declare -A _hostNameMap          # hostHash → hostname (populated by get_hosts_in_group)
declare -A _inputDeviceMap       # inputHash → /UI/HOSTS/{hash}/inputs/ key (populated by get_hosts_in_group)
sleepTimer=60

# NDI sources mapfile for lazy regeneration
NDI_SOURCES_MAPFILE="/var/home/wavelet/config/ndi_sources.map"

# Host configuration associative array (flat key-value format)
declare -A host_config
configFileExists=false

event_get_config

case "$@" in
	*SVR*)
		detect_operation_server;;
	*HOST*)
		detect_operation;;
	*RUN*)
		firstRunState="true"
		touch "/var/home/wavelet/config/firstrun_token"
		wavelet_run;; # This is the initial encoder setup so we must ensure videoSource is set
esac