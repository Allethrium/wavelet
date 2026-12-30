#!/usr/bin/bash

wv_stage() {
	local msg="WAVELET INSTALLER: $1${2:+ $2}"
	echo "$msg"
	if command -v systemd-cat >/dev/null 2>&1; then
		printf '%s\n' "$msg" | systemd-cat -t wavelet-installer 2>/dev/null
	fi
	return 0
}

WV_DISPLAY_PID=""
WV_ORIG_VT=""
WV_ORIG_PRINTK=""
# Set to 1 on the client
WV_CLIENT=0
# Optional --role passthrough for the progress display.
WV_DISPLAY_ROLE=""

# Install wallclock
WV_T0="$(awk '/^btime /{print $2; exit}' /proc/stat 2>/dev/null)"
[[ "$WV_T0" =~ ^[0-9]+$ ]] || WV_T0="$(date +%s)"
WV_PERSIST_START="/var/roothome/.wavelet_install_start"

wv_find_part_by_content() {
	# $1 = install device, $2 = marker path
	local dev="$1" marker="$2" p mpoint
	for p in $(lsblk -rno name,type "$dev" 2>/dev/null | awk '$2=="part"{print $1}'); do
		mpoint="$(mktemp -d)"
		if mount -o ro "/dev/$p" "$mpoint" 2>/dev/null; then
			if [[ -e "$mpoint/$marker" ]]; then
				umount "$mpoint" 2>/dev/null
				rmdir "$mpoint" 2>/dev/null
				printf '%s' "$p"
				return 0
			fi
			umount "$mpoint" 2>/dev/null
		fi
		rmdir "$mpoint" 2>/dev/null
	done
	return 1
}

wv_persist_install_start() {
	# Persist the wall-clock counter
	local root_part boot_part rootmnt bootmnt f injected=0
	udevadm settle --timeout=30 >/dev/null 2>&1
	partprobe "$install_device" >/dev/null 2>&1 || true
	# Prefer the filesystem labels coreos-installer writes with a fallback
	root_part="$(lsblk -no name,partlabel -lp "$install_device" 2>/dev/null | awk '$2=="root"{print $1; exit}')"
	boot_part="$(lsblk -no name,partlabel -lp "$install_device" 2>/dev/null | awk '$2=="boot"{print $1; exit}')"
	[[ -n "$root_part" ]] || root_part="$(wv_find_part_by_content "$install_device" "etc/os-release" || true)"
	[[ -n "$boot_part" ]] || boot_part="$(wv_find_part_by_content "$install_device" "loader/entries" || true)"
	rootmnt="$(mktemp -d)"; bootmnt="$(mktemp -d)"
	if [[ -n "$root_part" ]] && mount -o rw "/dev/$root_part" "$rootmnt" 2>/dev/null; then
		if printf 'WAVELET_INSTALL_START=%s\n' "$WV_T0" > "$rootmnt$WV_PERSIST_START"; then
			echo "	Persisted install start time (T0=$WV_T0) to $WV_PERSIST_START."
		else
			echo "	WARNING: could not write $WV_PERSIST_START on the new rootfs." >&2
		fi
		umount "$rootmnt" 2>/dev/null
	else
		echo "	WARNING: root partition of $install_device not found; install start time not persisted." >&2
	fi
	if [[ -n "$boot_part" ]] && mount -o rw "/dev/$boot_part" "$bootmnt" 2>/dev/null; then
		for f in "$bootmnt"/loader/entries/*.conf; do
			[[ -f "$f" ]] || continue
			grep -q "systemd.show_status" "$f" && continue
			if grep -qE '^options ' "$f"; then
				sed -i -E 's/^(options .*)$/\1 systemd.show_status=0/' "$f"
				injected=1
				echo "	Injected systemd.show_status=0 into ${f##*/}:"
				sed -nE 's/^(options .*)$/		\1/p' "$f"
			else
				echo "	WARNING: ${f##*/} has no 'options' line; show_status karg NOT injected." >&2
			fi
		done
		if (( ! injected )); then
			echo "	WARNING: no BLS entry carries systemd.show_status=0; the systemd job line" >&2
			echo "	may flicker against the progress bar on install boots." >&2
		fi
		umount "$bootmnt" 2>/dev/null
	else
		echo "	WARNING: /boot partition not found; systemd status line may flicker on later boots." >&2
	fi
	rmdir "$rootmnt" "$bootmnt" 2>/dev/null
	return 0
}
wv_mirror_tty1() {
	# Mirror output to tty1 so the spinner VT stays clean.  Skipped if tee is absent.
	[[ -w /dev/tty1 ]] || return 0
	command -v tee >/dev/null 2>&1 || return 0
	exec > >(tee /dev/tty1) 2>&1
}
wv_pick_vt() {
	# First VT that exists, is not the active one, and has no session on it.
	local n active
	active="$(fgconsole 2>/dev/null)" || active=""
	for n in 2 3 4 5 6 7; do
		[[ -e "/dev/tty$n" ]] || continue
		[[ "$n" == "$active" ]] && continue
		if command -v fuser >/dev/null 2>&1; then
			fuser -s "/dev/tty$n" 2>/dev/null && continue
		elif [[ -n "$(ps -t "tty$n" -o pid= 2>/dev/null)" ]]; then
			continue
		fi
		printf '%s' "$n"
		return 0
	done
	return 1
}
wv_display_start() {
	# Start the progress display on its own VT, then switch to it.
	local unit="$1"; shift
	local disp="" cand vt
	for cand in "$@"; do
		if [[ -f "$cand" ]]; then disp="$cand"; break; fi
	done
	if [[ -z "$disp" ]]; then
		echo "	Progress display not available; continuing without it."
		return 0
	fi
	if ! vt="$(wv_pick_vt)"; then
		echo "	No free VT for the progress display; continuing without it."
		return 0
	fi
	local -a disp_extra=()
	[[ -n "$WV_DISPLAY_ROLE" ]] && disp_extra=(--role "$WV_DISPLAY_ROLE")
	# Quiet the kernel console for the duration of the display
	WV_ORIG_PRINTK="$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null)"
	[[ "$WV_ORIG_PRINTK" =~ ^[0-9]+$ ]] && echo 1 > /proc/sys/kernel/printk 2>/dev/null
	setsid /usr/bin/bash "$disp" --unit "$unit" "${disp_extra[@]}" </dev/null >"/dev/tty$vt" 2>&1 &
	WV_DISPLAY_PID=$!
	disown "$WV_DISPLAY_PID" 2>/dev/null
	sleep 1
	WV_ORIG_VT="$(fgconsole 2>/dev/null)"
	chvt "$vt" 2>/dev/null || echo "	Could not switch to tty$vt; display output is on /dev/tty$vt."
	echo "	Progress display started on tty$vt (unit: $unit)."
}
wv_display_stop() {
	# Stop the progress display
	[[ -n "$WV_DISPLAY_PID" ]] && kill "$WV_DISPLAY_PID" 2>/dev/null
	WV_DISPLAY_PID=""
	# Restore the kernel console loglevel.
	if [[ "$WV_ORIG_PRINTK" =~ ^[0-9]+$ ]]; then
		echo "$WV_ORIG_PRINTK" > /proc/sys/kernel/printk 2>/dev/null
		WV_ORIG_PRINTK=""
	fi
	# Hand the console back to the VT holding the shell or rescue prompt.
	if [[ -n "$WV_ORIG_VT" ]]; then
		chvt "$WV_ORIG_VT" 2>/dev/null
		WV_ORIG_VT=""
	fi
}

# This script is a modification of that provided on:
# https://dustymabe.com/2020/04/04/automating-a-custom-install-of-fedora-coreos/
# It attempts to detect common block devices and configure the initial automation live installer for that device.

# 11/2026 Update - we now handle the ignition customization pass here

install_operatingSystem() {
    if (( WV_CLIENT )); then
        wv_stage 0x41 "Preparing live installer"
    else
        wv_stage 0x04 "Locating target disk"
    fi
    # Dynamically detect which device to install to.
    nvme=$(lsblk -o name -lpn | grep "/dev/nvme" | head -n 1)
    sata=$(lsblk -o name -lpn | grep "/dev/sd" | head -n 1)
    mmcblk=$(lsblk -o name -lpn | grep "/dev/mmcblk" | head -n 1)
    if [[ -b "$nvme" ]]; then
            install_device="$nvme"
            echo -e "NVME Device discovered!"
        elif [[ -b "$sata" ]]; then
            install_device="$sata"
            echo -e "SATA Device discovered!"
        elif [[ -b "$mmcblk" ]]; then
            install_device="$mmcblk"
            echo -e "EMMC Flash device discovered!"
        else
            echo -e "NO device discovered! Installation cannot continue."
            wv_stage 0xFE "No target disk discovered"
            exit 1
    fi
    echo -e "\nInstalling to $install_device"
    echo -e "IP address is: $(hostname -I)"
    if (( WV_CLIENT )); then
        wv_stage 0x42 "Writing Wavelet to disk"
    else
        wv_stage 0x05 "Writing Wavelet to disk"
    fi
    if ! coreos-installer install --ignition="$ignition_file" "$install_device"; then
        echo -e "ERROR: coreos-installer failed! System will NOT reboot." >&2
        wv_stage 0xFE "coreos-installer failed"
        exit 1
    else
        # Stamp the install-wide start time
        wv_persist_install_start
        # Force the NEXT boot onto the installed disk so the machine cannot loop
        # back into PXE/USB after reboot.
        if (( WV_CLIENT )); then
            wv_stage 0x43 "Configuring boot handoff"
        else
            wv_stage 0x06 "Configuring boot handoff"
        fi
        if ! set_efi_bootnext; then
            echo -e "${RED}
	######################################################
	#  INSTALL SUCCEEDED, BUT EFI BOOT HANDOFF FAILED.  #
	#  Power off, REMOVE THE USB MEDIA, then boot the   #
	#  installed disk (or select it from the boot menu). #
	######################################################${NC}" >&2
            # Never sleep blindly for minutes: at an unattended console that just
            # looks like a hang.  Short abortable window, then reboot regardless -
            # the install itself succeeded either way.
            echo -e "Rebooting in 15s (Ctrl-C drops you back to inspect the system)..." >&2
            sleep 15
        else
            echo -e "Installation successful. Rebooting into installed system..."
            sleep 5
        fi
        wv_stage 0xFF "Installation complete"
    	/usr/bin/systemctl --no-block reboot
    fi
}

set_efi_bootnext(){
    # Attempt handing the firmware off to the freshly installed disk.
    if ! command -v efibootmgr >/dev/null 2>&1; then
        echo -e "${RED}	efibootmgr not available - cannot set BootNext.${NC}" >&2
        return 1
    fi
    # coreos-installer has only just written the partition table; the by-partlabel
    # symlink is created asynchronously by udev and may not exist yet.
    udevadm settle --timeout=30 >/dev/null 2>&1
    partprobe "$install_device" >/dev/null 2>&1 || true
    local esp_line esp_part esp_num esp_uuid
    esp_line="$(lsblk -no name,number,partlabel -lp "$install_device" 2>/dev/null | awk '$3=="EFI-SYSTEM"{print $1, $2; exit}')"
    esp_part="$(awk '{print $1}' <<< "$esp_line")"
    esp_num="$(awk '{print $2}' <<< "$esp_line")"
    [[ -n "$esp_part" ]] && esp_uuid="$(blkid -s PARTUUID -o value "$esp_part" 2>/dev/null || true)"
    if [[ -z "$esp_part" || -z "$esp_uuid" ]]; then
        echo -e "${RED}	ERROR: could not resolve the installed ESP on $install_device.
	BootNext not set; remove the USB media before next boot attempt.${NC}" >&2
        lsblk -o name,label,partlabel,partuuid "$install_device" >&2 || true
        return 1
    fi
    echo -e "	Installed ESP: $esp_part (partition $esp_num, PARTUUID $esp_uuid)"
    # Both textual representations the firmware may have written into NVRAM.
    local uuid_upper="${esp_uuid^^}"
    local swapped=""
    swapped="$(efi_mixed_endian_guid "$uuid_upper")"
    local efv next_entry
    efv="$(efibootmgr -v 2>/dev/null)"
    if [[ -n "$swapped" ]]; then
        next_entry="$(printf '%s\n' "$efv" | grep -i -m1 -e "$uuid_upper" -e "$swapped" | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p')"
    else
        next_entry="$(printf '%s\n' "$efv" | grep -i -m1 -e "$uuid_upper" | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p')"
    fi
    # No NVRAM entry points at the installed ESP yet - create one.
    if [[ -z "$next_entry" ]]; then
        echo -e "	No existing NVRAM boot entry for the installed ESP - creating one.."
        local loader="" esp_mount
        esp_mount="$(mktemp -d)"
        if mount -o rw "$esp_part" "$esp_mount" 2>/dev/null; then
            # Prefer the signed Fedora shim chain, then the removable-media
            # fallback loader (present on FCOS ESPs), then plain grub.
            if   [[ -f "$esp_mount/EFI/fedora/shim.efi" ]];  then loader='\EFI\fedora\shim.efi'
            elif [[ -f "$esp_mount/EFI/BOOT/BOOTX64.EFI" ]]; then loader='\EFI\BOOT\BOOTX64.EFI'
            elif [[ -f "$esp_mount/EFI/fedora/grub.efi" ]];  then loader='\EFI\fedora\grub.efi'
            fi
            umount "$esp_mount" 2>/dev/null
        else
            echo -e "${RED}	WARNING: could not mount the installed ESP to pick a loader path.${NC}" >&2
        fi
        rmdir "$esp_mount" 2>/dev/null
        if [[ -z "$loader" || -z "$esp_num" ]]; then
            echo -e "${RED}	ERROR: no usable UEFI loader found on the installed ESP - cannot
	create an NVRAM boot entry.  The firmware will not boot the new disk
	unless it is selected manually.  Remove the install media.${NC}" >&2
            return 1
        fi
        local created
        if ! created="$(efibootmgr --create --disk "$install_device" --part "$esp_num" --label "Wavelet" --loader "$loader" 2>&1)"; then
            echo -e "${RED}	ERROR: efibootmgr --create failed:${NC}" >&2
            printf '		%s\n' "$created" >&2
            return 1
        fi
        printf '	%s\n' "$created"
        next_entry="$(printf '%s\n' "$created" | sed -n 's/.*Boot\([0-9A-Fa-f]\{4\}\) created.*/\1/p' | head -n1)"
        if [[ -z "$next_entry" ]]; then
            echo -e "${RED}	ERROR: NVRAM entry created but its number could not be parsed
	from efibootmgr output.${NC}" >&2
            return 1
        fi
        echo -e "	Created Boot$next_entry -> $loader"
    fi
    # Put the installed disk first in BootOrder, keeping the other entries after it.
    local bootorder new_order="$next_entry" entry
    bootorder="$(efibootmgr 2>/dev/null | sed -n 's/^BootOrder: //p')"
    for entry in ${bootorder//,/ }; do
        [[ -z "$entry" ]] && continue
        [[ "${entry^^}" == "${next_entry^^}" ]] && continue
        new_order="$new_order,$entry"
    done
    local ok=0
    if efibootmgr --bootnext "$next_entry" >/dev/null 2>&1; then
        echo -e "	EFI BootNext set to Boot$next_entry (installed disk)."
        ok=1
    else
        echo -e "${RED}	WARNING: failed to set EFI BootNext (firmware may boot the wrong device).${NC}" >&2
    fi
    if efibootmgr --bootorder "$new_order" >/dev/null 2>&1; then
        echo -e "	EFI BootOrder now: $new_order"
        ok=1
    else
        echo -e "${RED}	WARNING: could not persist BootOrder; with the USB left in place the
	next reboot may return to the installer.${NC}" >&2
    fi
    # Show what actually landed in NVRAM so the console log proves the handoff.
    efibootmgr 2>/dev/null | sed -n 's/^BootOrder/	BootOrder/p' >&2 || true
    [[ $ok -eq 1 ]] && return 0
    return 1
}

efi_mixed_endian_guid(){
    local uuid="$1" g1 g2 g3 g4 g5
    IFS='-' read -r g1 g2 g3 g4 g5 <<< "$uuid"
    [[ -z "$g5" ]] && return 1
    local sw1 sw2 sw3
    sw1="$(printf '%s' "$g1" | sed -E 's/(..)(..)(..)(..)/\4\3\2\1/')"
    sw2="$(printf '%s' "$g2" | sed -E 's/(..)(..)/\2\1/')"
    sw3="$(printf '%s' "$g3" | sed -E 's/(..)(..)/\2\1/')"
    printf '%s-%s-%s-%s-%s\n' "$sw1" "$sw2" "$sw3" "$g4" "$g5"
}

mount_conf(){
    conf_dir="/mnt/conf"
    local conf_label="${CONF_PART_LABEL:-CONF}"
    conf_dev="$(blkid -L "$conf_label" 2>/dev/null || true)"
    if [[ -z "$conf_dev" ]]; then
        conf_dev="$(lsblk -o name,label -lpn | awk -v l="$conf_label" '$2==l {print $1; exit}')"
    fi
    if [[ -z "$conf_dev" ]]; then
        echo -e "${RED}	ERROR: No partition labelled '$conf_label' found.${NC}" >&2
        exit 1
    fi
    mkdir -p "$conf_dir"
    if ! mountpoint -q "$conf_dir"; then
        if ! mount -o rw "$conf_dev" "$conf_dir"; then
            echo -e "${RED}	ERROR: Could not mount $conf_dev on $conf_dir.${NC}" >&2
            exit 1
        fi
    fi
}

read_conf_partition(){
    wv_stage 0x02 "Reading install configuration"
    echo "Mounting configuration partition, and searching for configuration file.."
    local confs conf_file
    mount_conf
    echo "	Mount located, contents: "
    ls -laht /mnt/conf
    # set logging on the configuration dir
    # Collect any .conf files; if several exist, select the most recently modified.
    mapfile -t confs < <(find "$conf_dir" -maxdepth 1 -name '*.conf' -type f 2>/dev/null)
    if [[ ${#confs[@]} -eq 0 ]]; then
        echo -e "${RED}	ERROR: No .conf file found on $conf_dev.${NC}" >&2
        exit 1
    fi
    conf_file="$(printf '%s\n' "${confs[@]}" | xargs ls -t 2>/dev/null | head -n1)"
    echo "	Sourcing latest configuration file: $conf_file"
    source "$conf_file"
    if [[ "$completeTools" == 1 ]]; then
    	# We have missing tools in our env
    	for t in "${missingToolsArray[@]}"; do
    		if command -v "/mnt/conf/bin/$t" >/dev/null 2>&1; then
				echo "	Tool $t available"
				[ -x "/mnt/conf/bin/$t" ] && ln -sf "/mnt/conf/bin/$t" "/usr/local/bin/$t"
			else
				echo "	Tools $i is still missing or, unexecutable.  Check install environment for that tool."
			fi
    	done
    fi
}

configure_ignition(){
	# Most of this formerly lived in install_wavelet_server.sh, and customizes the ignition files.
	wv_stage 0x03 "Building system configuration"
	local startDir; startDir="$(pwd)"
	scratchDir="$(mktemp -d)"
	cd "$scratchDir" || { echo -e "${RED}ERROR: could not enter scratch dir $scratchDir.${NC}" >&2; exit 1; }
	# Copy the base templates and their supporting `local:` files from the conf partition.
	echo -e "\n	Copying base ignition files for customization.."
	local conf_files=(
		automated_client_installer.yml
		ignition_server.yml
		ignition_decoder.yml
		ca.crt
		MOK.der
		# STANDALONE builds the DeckLink layer locally and needs the private key.
		MOK.priv
	)
	local bin_files=(
    	bin/wavelet_install_packages.sh
		bin/wavelet_installer_display.sh
	)
	local required_conf_files=(
		ignition_server.yml
		ignition_decoder.yml
		automated_client_installer.yml
		MOK.der
	)
	[[ "${DEPLOYMENT_MODE:-}" == "FULL" ]] && required_conf_files+=(server_full.yml)
	local missing=() f
	for f in "${required_conf_files[@]}"; do
		[[ -f "/mnt/conf/$f" ]] || missing+=("/mnt/conf/$f")
	done
	for f in "${bin_files[@]}"; do
		[[ -f "/mnt/conf/$f" ]] || missing+=("/mnt/conf/$f")
	done
	if [[ ${#missing[@]} -gt 0 ]]; then
		echo -e "${RED}	ERROR: CONF partition is missing required file(s):${NC}" >&2
		printf '		%s\n' "${missing[@]}" >&2
		echo -e "${RED}	Regenerate the install media, or copy them onto CONF.${NC}" >&2
		exit 1
	fi
	for f in "${conf_files[@]}"; do
		if [[ -f "/mnt/conf/$f" ]]; then
			cp "/mnt/conf/$f" "$scratchDir/$f"
		fi
	done
	for f in "${bin_files[@]}"; do
		cp "/mnt/conf/$f" "$scratchDir/${f#bin/*}"
	done
	# Copy automated_coreos_deployment.sh to the scratchdir
	cp "/usr/local/bin/automated_coreos_deployment.sh" "$scratchDir/automated_coreos_deployment.sh"
	cp "/mnt/conf/ignition_decoder.yml" "$scratchDir/decoder_custom.yml"
	# Use absolute paths so the deployment-mode functions are independent of CWD.
	INPUTFILES="$scratchDir/server_custom.yml $scratchDir/decoder_custom.yml"
    # Here, we properly configure the server_custom.yml ignition file with our conf settings.
	case $DEPLOYMENT_MODE in
		FULL)	full_deployment;;
		STANDALONE)	cp "/mnt/conf/ignition_server.yml" "$scratchDir/server_custom.yml"; standalone_deployment;;
		LAN) cp "/mnt/conf/ignition_server.yml" "$scratchDir/server_custom.yml"; lan_deployment;;
		*) echo "	ERR: No deployment mode specified!  Failing installation."; exit 0;;
	esac
	# We must have MOK.der in the conf file
	if [[ ! -f "$scratchDir/MOK.der" ]]; then
		echo -e "${RED}	ERROR: MOK.der missing from CONF.  Regenerate the install media.${NC}" >&2
		exit 1
	fi
	# MOK enrollment password.
	if [[ -z "${MOK_PASSWORD:-}" ]]; then
		echo -e "${RED}	ERROR: MOK_PASSWORD not set in installer conf - defaulting to 'testlab123'.
	This is the MokManager prompt password on every provisioned host; set MOK_PASSWORD= properly.${NC}" >&2
		MOK_PASSWORD="testlab123"
	fi
	# Common ignition blocks shared between all variants
	init_users_yaml
	users=("wavelet-root" "wavelet")
	if [[ -z "$ROOT_PASSWORD" ]]; then
		echo "${RED}	ERROR: wavelet-root password defaulting to 'testlab123' - please ensure this is changed!"
		ROOT_PASSWORD="testlab123"
	fi
	if [[ -z "$WAVELET_PASSWORD" ]]; then
		echo "${RED}	ERROR: wavelet password defaulting to 'testlab123' - please ensure this is changed!"
		WAVELET_PASSWORD="testlab123"
	fi
	for user in "${users[@]}"; do
		if [[ $user == "wavelet-root" ]]; then
			/mnt/conf/bin/mkpasswd --method=yescrypt "${ROOT_PASSWORD}" > "${user}.pw.secure" || \
				{ echo -e "${RED}ERROR: mkpasswd failed for ${user} (empty password?).${NC}" >&2; exit 1; }
		else
			/mnt/conf/bin/mkpasswd --method=yescrypt "${WAVELET_PASSWORD}" > "${user}.pw.secure" || \
				{ echo -e "${RED}ERROR: mkpasswd failed for ${user} (empty password?).${NC}" >&2; exit 1; }
		fi
		ssh-keygen -t ed25519 -C "${user}@wavelet.allethrium" -N '' <<< $'\ny' >/dev/null 2>&1
		cp users_yaml "${user}_yaml.yml"
		if generate_user_yaml "${user}"; then
			echo "User YAML block generated."
		else
			echo "${RED}	ERR:  Could not generate valid YAML for user $user!"
			exit 1
		fi
		input_files_arr=(${INPUTFILES})
		for file in "${input_files_arr[@]}"; do
			[ -f "$file" ] || { echo "Warning: $file missing"; continue; }
			awk -v ins="${user}_yaml.yml" '/#ADD_USER_YAML_HERE/{while ((getline l < ins) > 0) print l; close(ins); print; next}1' \
				"${file}" > tmp && mv tmp "${file}"
			grep -q "name: ${user}" "${file}" || {
				echo -e "${RED}ERROR: failed to inject user '${user}' into ${file}.${NC}" >&2
				exit 1
			}
		done
	done
	# All users injected - drop the now-redundant marker so the YAML stays clean.
	for file in ${INPUTFILES}; do
		[ -f "$file" ] && sed -i "/#ADD_USER_YAML_HERE/d" "$file"
	done
	# Generate wavelet.conf, the core system configuration file.  This is not the same as the installer conf file.
	# TODO - do we want to calculate the subnet here or just guess?
    # Generate the /etc/wavelet.conf file, this is injected into ignition in all modes.
    # DNS policy per mode (server DNS always first, once freeIPA/BIND is up):
    #   STANDALONE: external resolver specified or scanned at image build time
    #   LAN:        the deployment gateway forwards DNS (or EXT_DNS if configured)
    #   FULL:       fully offline; server-internal only (EXT_DNS as fallback if configured)
    # EXT_DNS, when configured, is the global system fallback in every mode.
    if [[ -z "${EXT_DNS:-}" ]]; then
        EXT_DNS="$(sed -nE 's/.*[[:space:]]wavelet_ext_dns=([^[:space:]]+).*/\1/p' /proc/cmdline | awk '{print $1}')"
    fi
    case "${DEPLOYMENT_MODE:-}" in
        STANDALONE) : "${SVR_DNS:=${EXT_DNS:-9.9.9.9}}"; RESOLV_FALLBACK="$SVR_DNS"; KARG_DNS="$SVR_DNS";;
        LAN)        : "${SVR_DNS:=$SVR_GW}";             RESOLV_FALLBACK="${EXT_DNS:-$SVR_GW}";  KARG_DNS="${EXT_DNS:-$SVR_GW}";;
        FULL)       : "${SVR_DNS:=$SVR_IP}";             RESOLV_FALLBACK="${EXT_DNS:-}";         KARG_DNS="${EXT_DNS:-}";;
        *)          : "${SVR_DNS:=$SVR_GW}";             RESOLV_FALLBACK="$SVR_GW";  KARG_DNS="${EXT_DNS:-$SVR_GW}";;
    esac
    echo "	DNS policy (${DEPLOYMENT_MODE}): SVR_DNS=$SVR_DNS fallback='${RESOLV_FALLBACK:-none}'"
    echo "	Generating wavelet.conf for server.."
	cat > "$scratchDir/wavelet.conf" <<-EOF
		DOMAIN=$DOMAIN
		SVR_IP=$SVR_IP
		SVR_GW=$SVR_GW
		# DNS is updated during install_hardening.sh, where the domain controller is spun up.
		SVR_DNS=$SVR_DNS
		EXT_DNS=${EXT_DNS:-}
		SVR_HOSTNAME=svr.$DOMAIN
		TIME_ZONE=America/New_York
		DEVELOPER_MODE=$DEVELOPER_MODE
		# Wifi settings for specific AP MAC (BSSID) and Name (SSID)
		ENABLE_WIFI=$ENABLE_WIFI
		WIFI_SSID=$WIFI_SSID
		WIFI_BSSID=$WIFI_BSSID
		WIFI_IPADDR=$WIFI_IP_ADDR
		# If an external registry is available, populate here.  Implies external HTTPD server on port 8080 also.
		DEPLOYMENT_REGISTRY=$DEPLOYMENT_REGISTRY
		DEPLOYMENT_IP=$DEPLOYMENT_IP
		# This refers to the server's registry.
		REGISTRY=$SVR_IP
		# Additional system build state flags
		UG_BUILD_TYPE=$UG_BUILD_TYPE
		UG_VERSION=${UG_VERSION:-1.10.0}
		# Bootc flag used by wavelet_install_packages.sh at first boot.
		# Must match the install-media FCOS stream (next/F45 = 1, stable/F44 = 0).
		USE_BOOTC=$USE_BOOTC
		UNATTENDED_INSTALL=0
		DEPLOYMENT_MODE=$DEPLOYMENT_MODE
		# MokManager enrollment password
		MOK_PASSWORD="$MOK_PASSWORD"
		# Optional Blackmagic DeckLink layer.
		ENABLE_BLACKMAGIC=${ENABLE_BLACKMAGIC:-0}
	EOF
	echo "	Generating wavelet_keys.csv.."
	resolvContent="nameserver ${SVR_IP}"
	if [[ -n "$RESOLV_FALLBACK" ]]; then
		resolvContent+="\\nameserver ${RESOLV_FALLBACK}"
	fi
	# Build WiFi entries only if WiFi mode is enabled
	wifiEntries=""
	if [[ "${ENABLE_WIFI:-0}" == "1" ]]; then
		echo "	Generating Wi-Fi entries.."
		wifiEntries="file,/var/home/wavelet-root/config/wifi_adminuser,0640,true,,,WIFI_ADMIN_USER=${WIFI_DEVICE_USER}\nWIFI_ADMIN_PW=${WIFI_DEVICE_PASSWORD}\nWIFI_IPADDR=${WIFI_IP_ADDR}"
	else
		echo "	Disabling Wi-Fi mode.."
	fi
	cat > "$scratchDir/wavelet_keys.csv" <<-EOF
		type,path,mode,overwrite,owner,group,content
		file,/etc/systemd/logind.conf.d/inhibit-suspend.conf,0644,,,,[Login]\nHandleLidSwitch=ignore
		file,/var/secrets/ipaadmpw.secure,0600,true,,,${DOMAIN_ADMIN_PASSWORD:-DomainAdminPasswordGoesHere}
		${wifiEntries}
		file,/etc/resolv.conf,0644,true,,,${resolvContent}
		file,/etc/hostname,0644,true,,,svr.${DOMAIN:-wavelet.allethrium}
		file,/etc/hosts,0664,true,,,127.0.0.1      localhost localhost.localdomain localhost4 localhost4.localdomain4\n::1            localhost localhost.localdomain localhost6 localhost6.localdomain6\n${SVR_IP}  svr.${DOMAIN:-wavelet.allethrium}  svr
		dir,/var/home/wavelet/.config,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/.config/systemd,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/.config/systemd/user,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/.config/systemd/user/default.target.wants,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/config,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/etcd,0700,,wavelet,wavelet,
		dir,/var/home/wavelet/.ssh/secrets,0700,,wavelet,wavelet,
		dir,/var/containers/registry,0700,,wavelet,wavelet,
		dir,/var/home/wavelet/http,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/http-php/html,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/.local/share/containers/storage/volumes,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/http-php/nginx,0755,,wavelet,wavelet,
		dir,/var/home/wavelet/http/ignition,0755,,wavelet,wavelet,
		dir,/var/home/wavelet-root/config,0755,,wavelet-root,wavelet-root,
		dir,/var/home/wavelet-root/.ssh/secrets,0700,,wavelet-root,wavelet-root,
		dir,/var/roothome/logs,0700,,wavelet-root,wavelet-root,
		dir,/var/lib/tftpboot,0755,,root,root,
		dir,/etc/etcd,0700,,root,root,
		dir,/etc/systemd/resolved.conf.d,0755,,root,root,
		dir,/etc/ssh/ssh_config.d,0755,,root,root,
		dir,/usr/local/backgrounds/sway,0755,,root,root,
		dir,/var/lib/systemd/linger/wavelet,0755,,root,root,
		dir,/var/lib/systemd/linger/wavelet-root,0755,,root,root,
	EOF
	subnet="${SUBNET:-255.255.255.0}"
	# The ignition template bakes in kargs for faster booting
	# These need to be replaced by automated_coreos_deployment.sh
	local karg_dns_field=""
	if [[ -n "$KARG_DNS" ]]; then
		karg_dns_field=":${KARG_DNS}"
	fi
	# network link has limited time <5s to come up
	local new_karg="ip=${SVR_IP}::${SVR_GW}:${subnet}:svr.${DOMAIN:-wavelet.allethrium}::none${karg_dns_field} rd.net.timeout.carrier=5 rd.net.timeout.ifup=5"
	# Stop networkmanager from hanging the entire spinup process for minutes
	if [[ "${DEPLOYMENT_MODE:-}" != "STANDALONE" ]]; then
		new_karg+=" rd.systemd.mask=NetworkManager-wait-online-initrd.service rd.net.dhcp.retry=0"
	fi
	echo "	Applying kernel args: ${new_karg}"
	sed -i -E "s|ip=192\\.168\\.1\\.32::192\\.168\\.1\\.1:255\\.255\\.255\\.0:[^ ]*::none|${new_karg}|g" ${INPUTFILES}
	if ! grep -qF "${SVR_IP}::${SVR_GW}:${subnet}" ${INPUTFILES}; then
		echo -e "${RED}ERROR: kernel arg substitution failed - template ip= karg not found in ${INPUTFILES}.${NC}" >&2
		exit 1
	fi
	# Transpile ONLY the server template to ignition.
	echo "	Transpiling server_custom.yml to ignition with butane.."
	/mnt/conf/bin/butane --pretty --files-dir "$scratchDir" server_custom.yml --output "$scratchDir/server.ign" \
		|| { echo -e "${RED}ERROR: butane failed on server_custom.yml.${NC}" >&2; exit 1; }
	ignition_file="$scratchDir/server.ign"
	echo -e "\n${GREEN} ***Customization complete, ignition file generated at ${ignition_file}..*** \n${NC}"
	cd "$startDir" || echo -e "${RED}WARNING: could not restore working directory $startDir.${NC}" >&2
}

# User setup
init_users_yaml() {
	# Ensure nothing adds TABS in the cat command below, YAML won't transpile correctly without indentation being entirely spaces.
	cat <<EOF > "users_yaml"
    - name: USERNAMEGOESHERE
      password_hash: PASSWORDGOESHERE
      groups:
        #- GROUPGOESHERE
      ssh_authorized_keys:
        - PUBKEYGOESHERE
      home_dir: /home/USERHOMEDIR
EOF
}

ca_data_yaml() {
	cat <<EOF > "ca_data_yaml"
ignition:
  security:
    tls:
      certificate_authorities:
        # This is only for the server deploying against a local httpd/registry.
        - local: ca.crt
          verification:
            hash: ${caHash}
EOF
	# We do not need hash verification again here because if it were bad, ignition would fail with the CA above.
	cat <<EOF > "ca_file_yaml"
    - path: /etc/docker/certs.d/${DEPLOYMENT_IP}:5000/ca.crt
      mode: 0755
      contents:
        local: ca.crt
EOF
}

generate_user_yaml(){
	local name; local password_hash; local ssh_authorized_keys
	local uid
	name=$1
	uid=""
	password_hash="$(cat "${name}.pw.secure")"
	ssh_authorized_keys="$(cat "${name}-ssh.pub")"
	user_yaml="${name}_yaml.yml"
	if [[ "${name}" = "wavelet-root" ]]; then
	# echo -e "\n	wavelet-root user, setting UID to 9337"
		uid="9337"
		group1="wheel"
		group2="sudo"
		sed -i "s|#- GROUPGOESHERE|- $group1\n        #- GROUPGOESHERE|" "${user_yaml}"
		sed -i "s|#- GROUPGOESHERE|- $group2\n        #- GROUPGOESHERE|" "${user_yaml}"
	elif [[ "${name}" = "wavelet" ]]; then
	# echo -e "\n	wavelet user, setting UID to 1337"
		uid="1337"
	elif [[ "${name}" = "wavelet-present" ]]; then
	# echo -e "\n	wavelet user, setting UID to 1337"
		uid="1338"
	else
		# reset uid
		uid=""
		return 1
	fi
	if [[ -n ${uid} ]]; then
		echo -e
		sed -i "s|USERNAMEGOESHERE|USERNAMEGOESHERE\n      uid: $uid|" "${user_yaml}"
	fi
	# We use a pipe instead of a / here, because the pubkeys and passwords hashes may contain a / and therefore escape the rest of the data.
	# echo -e " 	Working on user ${name}\n"
	sed -i "s|#ADD_USER_YAML_HERE|""|" "${user_yaml}"
	sed -i "s|PASSWORDGOESHERE|$password_hash|" "${user_yaml}"
	sed -i "s|PUBKEYGOESHERE|$ssh_authorized_keys|" "${user_yaml}"
	sed -i "s|USERNAMEGOESHERE|$name|" "${user_yaml}"
	sed -i "s|USERHOMEDIR|$name|" "${user_yaml}"
}

standalone_deployment(){
	# The server will download everything from the internet in the next stage.
	echo "	STANDALONE deployment mode selected."
	local gh_branch="master"
	[[ "${DEVELOPER_MODE:-0}" == "1" ]] && gh_branch="armelvil-working"
	echo "	Standalone wavelet tarball source: ${gh_branch} branch tarball (no formal release yet)"
	sed -i "s|https://github.com/Allethrium/wavelet/archive/refs/heads/master.tar.gz|https://github.com/Allethrium/wavelet/archive/refs/heads/${gh_branch}.tar.gz|g" $INPUTFILES
}

lan_deployment(){
	# Inject CA for LAN httpd/registry into server ignition.
	if [[ -f "$scratchDir/ca.crt" ]]; then
		# Compute SHA256 hash of the CA certificate for the ignition verification block.
		caHash="sha256-$(sha256sum "$scratchDir/ca.crt" | cut -d' ' -f1)"
		# Replace placeholders in server ignition file for certificateAuthorities
		ca_data_yaml
    	ca_data="$(cat "$scratchDir/ca_data_yaml")"
    	awk -vca_block="$ca_data" '/# Comment_tag_CA/{print ca_block;next}1' \
    		"$scratchDir/server_custom.yml" > "$scratchDir/tmp" && mv "$scratchDir/tmp" "$scratchDir/server_custom.yml"
    	sed -i "s|https://DEPLOYMENT_SERVER/ca.crt|https://$DEPLOYMENT_IP:8080/ca.crt|g" "$scratchDir/server_custom.yml"
    	ca_file="$(cat "$scratchDir/ca_file_yaml")"
    	awk -vca_file="$ca_file" '/    # Deployment server CA goes here/{print ca_file;next}1' \
    		"$scratchDir/server_custom.yml" > "$scratchDir/tmp" && mv "$scratchDir/tmp" "$scratchDir/server_custom.yml"
		rm -f "$scratchDir/ca_data_yaml" "$scratchDir/ca_file_yaml"
	fi
	# Github names the .tar as the branch name, however locally or on LAN deployment, we always use wavelet_files.tar.gz
	sed -i "s|https://github.com/Allethrium/wavelet/archive/refs/heads/master.tar.gz|https://${DEPLOYMENT_IP%%:*}:8443/wavelet_files.tar.gz|g" $INPUTFILES
	# Set UltraGrid to local LAN server, which ought to have both builds if build_registry.sh worked as it should.
	sed -i "s|https://github.com/CESNET/UltraGrid/releases/download/v1.10.5/UltraGrid-1.10.5-x86_64.AppImage|https://${DEPLOYMENT_IP%%:*}:8443/UltraGrid-continuous-x86_64.AppImage|g" $INPUTFILES
}

full_deployment(){
    # Full (offline) deployment.  Wire the offline loader configuration into the ignition YAML
    echo "	Generating full-mode ignition.."
    # Copy the full-mode template over the server template; its contents already
    # point at the offline tarball and CA rather than remote URLs.
    if [[ -f "/mnt/conf/server_full.yml" ]]; then
        cp "/mnt/conf/server_full.yml" "$scratchDir/server_custom.yml"
    else
        echo -e "${RED}	ERROR: /mnt/conf/server_full.yml not found; cannot build full-mode ignition.${NC}" >&2
        exit 1
    fi
    # DEPLOYMENT_REGISTRY must be set to the local server as in standalone generation
    # this is because the OCI archives are all copied in from USB.
    DEPLOYMENT_REGISTRY="svr.$DOMAIN"
}

test_tools(){
	# Small function to test for necessary tools
	wv_stage 0x01 "Checking installer tools"
	completeTools=1
	missingToolsArray=()
	toolsArray=(
		sed
		mount
		butane
		tar
		gzip
		mkpasswd
		ssh-keygen
		coreos-installer
	)
    for i in "${toolsArray[@]}"; do
        if command -v "$i" >/dev/null 2>&1; then
            echo "	Tool $i available"
        else
            echo "	ERROR:  Critical tool, $i, is unavailable!" >&2
            completeTools=0
            missingToolsArray+=("$i")
        fi
    done
	echo "	Tool tests completed, missing tools will be appended from conf partition, continuing boot."
}

main(){
    # Mount CONF first so the display can be launched before any stage marker is emitted.
    mount_conf
    wv_mirror_tty1
    trap 'wv_display_stop' EXIT
    wv_display_start "automated_coreos_deployment.service" \
        "/mnt/conf/bin/wavelet_installer_display.sh" \
        "/usr/local/bin/wavelet_installer_display.sh"
    # Ensure tools are available during the initial configuration process
    test_tools
    # Acquire the configuration file from the conf partition, and configure ignition.
    read_conf_partition
    configure_ignition
    # Finally, install to the detected permanent storage on this system:
    install_operatingSystem
}


####
#
# Main
#
####


RED="\033[0;31m"
GREEN="\033[0;32m"
NC="\033[0m"


for i in "$@"; do
		case "$i" in
			client)
				# For a normal client spinup, we are called with "client" arg, and run here.
				ignition_file="/home/decoder.ign"
				WV_CLIENT=1
				WV_DISPLAY_ROLE="decoder"
				trap 'wv_display_stop' EXIT
				wv_display_start "automated_coreos_deployment.service" \
					"/mnt/conf/bin/wavelet_installer_display.sh" \
					"/usr/local/bin/wavelet_installer_display.sh"
				install_operatingSystem
				;;
			*)
				main
				;;
	esac
done