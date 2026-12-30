#!/bin/bash
# Runs RPM-OStree overlay to install the package layer and extract/generate any wavelet-specific settings and files.
# Should be one of the first things to run on initial boot in place of a more commonly used direct systemd unit.
# All wavelet modules are deployed on all devices from the tarball

# If a server, we go on to wavelet_install_services
# If a client, we go on to wavelet_install_client

RED="\033[0;31m"
GREEN="\033[0;32m"
NC="\033[0m"

wv_stage() {
	local msg="WAVELET INSTALLER: $1${2:+ $2}"
	echo "$msg"
	if command -v systemd-cat >/dev/null 2>&1; then
		printf '%s\n' "$msg" | systemd-cat -t wavelet-installer 2>/dev/null
	fi
	return 0
}

WV_DISPLAY_PID=""
WV_ORIG_PRINTK=""
WV_ORIG_VT=""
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
	# Starts the progress display on its own VT, then switches to it.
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
	WV_ORIG_PRINTK="$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null)"
	[[ "$WV_ORIG_PRINTK" =~ ^[0-9]+$ ]] && echo 1 > /proc/sys/kernel/printk 2>/dev/null
	setsid /usr/bin/bash "$disp" --unit "$unit" </dev/null >"/dev/tty$vt" 2>&1 &
	WV_DISPLAY_PID=$!
	disown "$WV_DISPLAY_PID" 2>/dev/null
	WV_ORIG_VT="$(fgconsole 2>/dev/null)"
	sleep 1
	chvt "$vt" 2>/dev/null || echo "	Could not switch to tty$vt; display output is on /dev/tty$vt."
	echo "	Progress display started on tty$vt (unit: $unit)."
}
wv_display_stop() {
	# Stops the progress display
	[[ -n "$WV_DISPLAY_PID" ]] && kill "$WV_DISPLAY_PID" 2>/dev/null
	if [[ "$WV_ORIG_PRINTK" =~ ^[0-9]+$ ]]; then
		echo "$WV_ORIG_PRINTK" > /proc/sys/kernel/printk 2>/dev/null
		WV_ORIG_PRINTK=""
	fi
	# Hand the console back to the VT holding the shell or rescue prompt.
	if [[ -n "$WV_ORIG_VT" ]]; then
		chvt "$WV_ORIG_VT" 2>/dev/null
		WV_ORIG_VT=""
	fi
	return 0
}

detect_self(){
	# This might be of use if we need some custom kernels or decide to start building addition ostree overlays
	# platform=$(dmidecode | grep "Manufacturer" | cut -d ':' -f 2 | head -n 1)
	echo "Hostname is $hostNameSys"
	case "$hostNameSys" in
		dec*)
			echo -e "I am a client \n" && echo -e "Provisioning system as a wavelet client.."
			event_decoder
			;;
		svr*)
			echo -e "I am a Server. Proceeding..."
			event_server
			;;
		*)
			echo -e "This device Hostname is not set appropriately, exiting \n" && exit 0
			;;
	esac
}

event_decoder(){
	# First we'd need to determine our architecture.
	event_clientHostName
	arch="$(uname -m)"
	case "$arch" in
		"x86_64")
			echo -e "		AMD64 architecture, running base install..\n"
			rpm_overlay_install_client
			;;
		"aarch64")
			echo -e "		aarch64 architecture, switching to ARM ostree.."
			rpm_ostree_ARM
			;;
		"riscv64")
			echo -e "		RISC-V architecture, switching to RISCV ostree.."
			rpm_ostree_RISCV
			;;
		*)
			echo -e "		Architecture unsupported, exiting..\n"
			;;
	esac
}

event_clientHostName(){
	if [[ "$(hostname)" == "decX.$DOMAIN" ]]; then
		echo -e "	I am a Decoder, and my hostname needs to be randomized. \n"
	else
		echo -e "	This device Hostname is not set appropriately, exiting \n"
		exit 0
	fi
	echo "	Setting decoder hostname as well as 'Pretty' label to the same value."
	echo "	The Pretty label will be utilized on the webUI and may change."
	echo "	The stable hostname is for domain enrollment, and should remain stable after initial configuration."
	newhostname="dec$(tr -dc 'a-z0-9' < /dev/urandom | head -c 4).wavelet.allethrium"
	hostnamectl hostname "$newhostname"
	hostnamectl --pretty hostname "$newhostname"
}

set_ethernet_mtu(){
	# Jumbo packets for faster file transfer
	for interface in $(nmcli con show | grep ethernet | awk '{print $3}'); do
			nmcli con mod "$interface" mtu 9000
	done
}

prepare_host(){
	# Shared first-boot preparation$1 = wavelet tarball name, $2 = wavelet_keys csv.
	wv_stage 0x11 "Preparing host"
	# Set timezone correctly for locale
	echo "Setting timezone to appropriate locale."
	echo "Please ensure other devices (switch, AP, network video sources) are correctly set to either use NTP for the server."
	timeZone="${TIME_ZONE:-America/New_York}"
	timedatectl set-timezone "$timeZone"
	# Generate remaining files from wavelet_keys.csv - note wavelet_keys differs in content if server bootstrap or client.
	echo "Processing inline file generation.."
	if ! generate_files "$2"; then
		echo "ERROR: generate_files failed!"
		return 1
	fi
	# Systemd early unit to set plymouth theme next boot
	# This is failable so it won't generate error messages and is guaranteed to only try once.
	cat > "/etc/systemd/system/set-plymouth-theme.service" <<-EOF
		[Unit]
		Description=Set Plymouth Boot Theme
		Before=plymouth-start.service
		DefaultDependencies=no
		Conflicts=shutdown.target
		After=local-fs.target

		[Service]
		Type=oneshot
		ExecStart=-/usr/bin/plymouth-set-default-theme spinfinity
		RemainAfterExit=yes
		ExecStartPost=/bin/systemctl disable set-plymouth-theme.service

		[Install]
		WantedBy=sysinit.target
	EOF
	systemctl daemon-reload
	systemctl enable set-plymouth-theme.service
	# Defines the git tarball we use to populate /usr/local/bin with our modules
	# Extract wavelet files from the included tar
	echo "Extracting wavelet packages.."
	if ! install_packages "$1"; then
		echo "ERROR: install_packages failed!"
		return 1
	fi
	if ! chown -R wavelet:wavelet /var/home/wavelet; then
		echo "ERROR: chown of /var/home/wavelet failed!"
		return 1
	fi
	return 0
}

stage_full_iso_media(){
	# FULL_ISO_MODE=1 (wavelet.conf, full ISO builds only).
    # All provisioning data lives on the install USB's "wavelet-offline" partition
    # Stages the media and hands off to downstream modules.
	local FULL_ISO_MEDIA="$1"
	if [[ ! -e "/dev/disk/by-label/wavelet-offline" ]]; then
		echo "	ERROR: FULL_ISO_MODE set but no wavelet-offline partition found!"
		return 1
	fi
	mkdir -p "$FULL_ISO_MEDIA"
	if ! mount -o ro /dev/disk/by-label/wavelet-offline "$FULL_ISO_MEDIA"; then
		echo "	ERROR: mount of wavelet-offline partition failed!"
		return 1
	fi
	echo "	Mounted $FULL_ISO_MEDIA; contents:"
	ls -laR "$FULL_ISO_MEDIA"
	if [[ -f "$FULL_ISO_MEDIA/wavelet_files.tar.gz" ]]; then
		echo "	Copying wavelet tarball from install media.."
		if ! cp -f "$FULL_ISO_MEDIA/wavelet_files.tar.gz" "/var/$packageTarball"; then
			echo "	ERROR: failed to copy wavelet tarball to /var/$packageTarball!"
			umount "$FULL_ISO_MEDIA"
			return 1
		fi
	else
		echo "	ERROR: $FULL_ISO_MEDIA/wavelet_files.tar.gz not found on install media!"
		umount "$FULL_ISO_MEDIA"
		return 1
	fi
	# AppImage + RPMs: copied to the paths the tarball/containerfiles expect.
	if [[ -f "$FULL_ISO_MEDIA/UltraGrid.AppImage" ]]; then
		echo "	Copying UltraGrid AppImage from install media.."
		cp "$FULL_ISO_MEDIA/UltraGrid.AppImage" "/usr/local/bin/UltraGrid.AppImage"
		chmod 0755 "/usr/local/bin/UltraGrid.AppImage"
	else
		echo "	WARNING: UltraGrid.AppImage not found on install media, skipping."
	fi
	if ls "$FULL_ISO_MEDIA"/rpms/*.rpm >/dev/null 2>&1; then
		mkdir -p "/var/home/wavelet/containerfiles/rpms"
		cp "$FULL_ISO_MEDIA"/rpms/*.rpm "/var/home/wavelet/containerfiles/rpms/" || true
		echo "	Copied RPMs from install media:"
		ls -l "/var/home/wavelet/containerfiles/rpms/"
	else
		echo "	WARNING: no RPMs found on install media (rpms/ dir)."
	fi
	# ClamAV definitions
	if ls "$FULL_ISO_MEDIA"/clamav/*.cvd >/dev/null 2>&1; then
		echo "	Caching ClamAV definitions from install media to /var/lib/clamav.."
		mkdir -p /var/lib/clamav
		cp -f "$FULL_ISO_MEDIA"/clamav/* /var/lib/clamav/ || echo "	WARNING: failed to cache ClamAV definitions!"
		chmod 0644 /var/lib/clamav/* 2>/dev/null
		chown -R clamupdate:clamupdate /var/lib/clamav 2>/dev/null || true
	else
		echo "	WARNING: no clamav/ dir on install media - scanner defs must come from elsewhere."
	fi
	local archive name retry
	for archive in "$FULL_ISO_MEDIA"/images/*.oci.tar; do
		[[ -f "$archive" ]] || continue
		name="$(basename "$archive" .oci.tar)"
		echo "	Loading $name from install media.."
		retry=1
		while (( retry <= 3 )); do
			if podman load -i "$archive"; then
				echo "	Successfully loaded $name (attempt $retry)."
				break
			fi
			echo "	podman load attempt $retry failed for $name, retrying.."
			sleep 5
			retry=$((retry + 1))
		done
		if (( retry > 3 )); then
			echo "	ERROR: failed to load $name after 3 attempts!"
			umount "$FULL_ISO_MEDIA"
			return 1
		fi
	done
	echo "	Images loaded into local store:"
	podman images --format '{{.Repository}}:{{.Tag}}' | grep '^localhost/' || echo "	WARNING: no localhost/ images present after load!"
	echo "	NOTE: leaving $FULL_ISO_MEDIA mounted so pull_registry_images can fall back to it."
	return 0
}

full_iso_install(){
	logfile="/var/home/wavelet/logs/offline_install.log"
	(
		echo "Running with args: $1, $2"
		mkdir -p /var/log/wavelet
		echo "===== full_iso_install START $(date -Is) host=$(hostname) DEVELOPER_MODE=${DEVELOPER_MODE:-unset} USE_BOOTC=${USE_BOOTC:-unset} ====="
		wv_stage 0x10 "Loading offline media"
		local FULL_ISO_MEDIA="/mnt/wavelet-offline"
		if ! stage_full_iso_media "$FULL_ISO_MEDIA"; then
			return 1
		fi
		FULL_ISO_ACTIVE=1
		echo "	Offline media staged; install USB may be removed now."
		if ! prepare_host "$1" "$2"; then
			echo "	ERROR: prepare_host failed!"
			return 1
		fi
		if ! provision_server; then
			echo "	ERROR: provision_server failed!"
			return 1
		fi
		return 0
	) >> "$logfile" 2>&1
	local rc=$?
	# Safety net: pull_registry_images unmounts the media on the happy path;
	# make sure an earlier failure doesn't leave it mounted.
	if mountpoint -q /mnt/wavelet-offline 2>/dev/null; then
		umount /mnt/wavelet-offline || true
	fi
	if (( rc != 0 )); then
		echo "===== full_iso_install FAILED (rc=$rc) $(date -Is) — see $logfile =====" | tee -a "$logfile"
	else
		echo "===== full_iso_install COMPLETE $(date -Is) — see $logfile =====" | tee -a "$logfile"
	fi
	return "$rc"
}

install_overlay_image(){
	# Ensure the client overlay image is in local storage.
	local image="coreos_overlay_client${OVERLAY_SUFFIX}"
	local ref
	if [[ "${FULL_ISO_ACTIVE:-0}" == "1" ]]; then
		if ! podman image exists "localhost/${image}:latest"; then
			echo "	ERROR: ${image} not found in local storage!"
			return 1
		fi
		echo "	Overlay image present in local storage."
		OVERLAY_SRC_REF="localhost/${image}:latest"
	elif [[ "${DEPLOYMENT_MODE:-}" == "STANDALONE" ]]; then
		# The OCI container layers are built directly during standalone mode
		local server_image="coreos_overlay_server${OVERLAY_SUFFIX}"
		local client_cf="Containerfile.coreos.overlay.client"
		local server_cf="Containerfile.coreos.overlay.server"
		if [[ "${USE_BOOTC:-0}" == "1" ]]; then
			client_cf="Containerfile.bootc.coreos.overlay.client"
			server_cf="Containerfile.bootc.coreos.overlay.server"
		fi
		# STANDALONE builds RPM packages from scratch
		if ! build_ffmpeg_rpms; then
			echo "	ERROR: failed to build FFmpeg RPMs!"
			return 1
		fi
		# build_container_image retries internally until its deadline.
		if ! build_container_image "$image" "$client_cf"; then
			echo "	ERROR: failed to build ${image}!"
			return 1
		fi
		if ! build_container_image "$server_image" "$server_cf"; then
			echo "	ERROR: failed to build ${server_image}!"
			return 1
		fi
		if [[ -n "$DECKLINK_SUFFIX" ]]; then
			local dl_image="coreos_overlay_client${OVERLAY_SUFFIX}${DECKLINK_SUFFIX}"
			if ! ls /var/home/wavelet/containerfiles/rpms/kmod-decklink-*.rpm >/dev/null 2>&1; then
				echo "	ERROR: ENABLE_BLACKMAGIC=1 but no kmod-decklink RPM in"
				echo "	/var/home/wavelet/containerfiles/rpms/ - cannot build ${dl_image}."
				echo "	Obtain the Blackmagic Desktop Video sources and run the"
				echo "	Containerfile.build-desktopvideo build, then re-run the install."
				return 1
			fi
			if ! build_container_image "$dl_image" "Containerfile.decklink"; then
				echo "	ERROR: failed to build ${dl_image}!"
				return 1
			fi
		fi
		echo "	Overlay images built locally."
		OVERLAY_SRC_REF="localhost/${image}:latest"
	else
		pull_overlay "$image" || return 1
		# The pulled ref depends on which pull_overlay attempt succeeded; pick
		# whichever local ref actually exists.
		OVERLAY_SRC_REF="${image}:latest"
		for ref in "${image}:latest" "${oci_registry}/${image}:latest" "${DEPLOYMENT_REGISTRY:-${REGISTRY}}:5000/${image}:latest"; do
			if podman image exists "$ref"; then
				OVERLAY_SRC_REF="$ref"
				break
			fi
		done
	fi
	return 0
}

provision_server(){
	# Unified server bootstrap
	cd "/root" || return 1
	rm .bashrc .bash_profile; cp /etc/skel/{.bashrc,.bash_profile} .
	cd "/var/home/wavelet-root" || return 1
	rm .bashrc .bash_profile; cp /etc/skel/{.bashrc,.bash_profile} .
	# Server can only be x86.
	# I haven't had access to another platform with video hardware support + enough number crunching power to do the task.
	# Set my pretty hostname
	if ! hostnamectl set-hostname "$SVR_HOSTNAME" --pretty; then
		echo "	ERROR: failed to set hostname!"
		return 1
	fi

	# Make etcd datadir and copy nonsecure yaml to conf file, and update with server IP address.
	mkdir -p "/var/lib/etcd-data"
	# Generate and enable systemd units
	# Therefore, they will start on next boot, run, and disable themselves
	cat > "/etc/systemd/system/wavelet_install_services.service" <<-EOF
		[Unit]
		Description=Install Server additional services
		After=multi-user.target

		[Service]
		Type=oneshot
		ExecStart=/usr/bin/bash -c 'set -o pipefail; /usr/local/bin/wavelet_install_services.sh 2>&1 | /usr/bin/tee /dev/tty1'
		StandardOutput=journal
		StandardError=journal
		ExecStartPost=systemctl disable wavelet_install_services.service

		[Install]
		WantedBy=multi-user.target
	EOF
	echo "	Generated wavelet_install_services.service systemd unit."

	# RPM Ostree and container infra setup
	# We will check for an external registry first, and build local images only if it does not exist.
	echo "OCI Container image setup"
	wv_stage 0x13 "Checking container registry"
	# First we check and generate our registry value
	if ! check_registry; then
		echo "	ERROR: check_registry failed!"
		return 1
	fi
	echo "	check_registry complete (oci_registry=$oci_registry externalReg=${externalReg:-unset})."
	if ! setup_registry_quadlet; then
		echo "	ERROR: setup_registry_quadlet failed!"
		return 1
	fi
	echo "	setup_registry_quadlet complete."
	wv_stage 0x14 "Pulling container images"
	if ! pull_registry_images; then
		echo "	ERROR: pull_registry_images failed!"
		return 1
	fi
	echo "	pull_registry_images complete."
	# Pull these images in serial as they are heavy (FULL ISO: verify local copy)
	wv_stage 0x15 "Installing overlay image"
	if ! install_overlay_image; then
		echo "	ERROR: overlay image installation failed!"
		return 1
	fi
	if ! podman tag "$OVERLAY_SRC_REF" "$hostNameSys/coreos_overlay_client${OVERLAY_SUFFIX}"; then
		echo "	ERROR: podman tag of coreos_overlay_client${OVERLAY_SUFFIX} failed!"
		return 1
	fi
	if ! podman push "$hostNameSys/coreos_overlay_client${OVERLAY_SUFFIX}" "$hostNameSys:5000/coreos_overlay_client${OVERLAY_SUFFIX}"; then
		echo "	ERROR: podman push of coreos_overlay_client${OVERLAY_SUFFIX} failed!"
		return 1
	fi
	echo "	Pushed $hostNameSys/coreos_overlay_client${OVERLAY_SUFFIX} to local registry."
	if [[ -n "$DECKLINK_SUFFIX" ]]; then
		local dl_image="coreos_overlay_client${OVERLAY_SUFFIX}${DECKLINK_SUFFIX}"
		local dl_src="" dl_ref
		for dl_ref in "localhost/${dl_image}:latest" \
				"${oci_registry}/${dl_image}:latest" \
				"${DEPLOYMENT_REGISTRY:-${REGISTRY}}:5000/${dl_image}:latest"; do
			if podman image exists "$dl_ref"; then
				dl_src="$dl_ref"
				break
			fi
		done
		if [[ -z "$dl_src" ]]; then
			echo "	ERROR: ENABLE_BLACKMAGIC=1 but ${dl_image} is not available"
			echo "	in local storage or any registry - cannot provision DeckLink clients!"
			return 1
		fi
		if ! podman tag "$dl_src" "$hostNameSys/${dl_image}"; then
			echo "	ERROR: podman tag of ${dl_image} failed!"
			return 1
		fi
		if ! podman push "$hostNameSys/${dl_image}" "$hostNameSys:5000/${dl_image}"; then
			echo "	ERROR: podman push of ${dl_image} failed!"
			return 1
		fi
		echo "	Pushed $hostNameSys/${dl_image} to local registry."
	fi
	# Remove nameserver karg if it exists
	# bootc-era: rpm-ostree kargs is unavailable on bootc systems
	if [[ "${USE_BOOTC:-0}" != "1" ]] && rpm-ostree kargs | grep -q 'nameserver'; then
		echo "	Removing nameserver karg.."
		rpm-ostree kargs --delete nameserver
	else
		echo "	No nameserver karg present (or bootc), skipping karg cleanup."
	fi
	wv_stage 0x16 "Applying system layer"
	if ! rpm_overlay_install_server; then
		echo "	ERROR: rpm_overlay_install_server failed!"
		return 1
	fi
	echo "	rpm_overlay_install_server complete."

	# wavelet_install_services.service will complete the root portion of the server spinup
	if ! systemctl enable wavelet_install_services.service; then
		echo "	ERROR: failed to enable wavelet_install_services.service!"
		return 1
	fi

	wv_stage 0x17 "Finalizing server files"
	# Copy wavelet_files to the webserver and generate the expected sha512 hash value.
	# Determine tarball filename from git branch
	# Destination is always wavelet_files.tar.gz
	local waveletFiles_sha512
	if ! cp "/var/wavelet_files.tar.gz" "/var/home/wavelet/http/ignition/wavelet_files.tar.gz"; then
		echo "	ERROR: failed to copy $packageTarball to webserver directory!"
		return 1
	fi
	if ! cp "/usr/local/bin/wavelet_install_packages.sh" "/var/home/wavelet/http/ignition/"; then
		echo "	ERROR: failed to copy wavelet_install_packages.sh to webserver directory!"
		return 1
	fi
	# Decoder ignitions pull this from the webserver alongside the installer script.
	if ! cp "/usr/local/bin/wavelet_installer_display.sh" "/var/home/wavelet/http/ignition/"; then
		echo "	WARNING: failed to copy wavelet_installer_display.sh to webserver directory!"
	fi
	waveletFiles_sha512="$(sha512sum <"/var/home/wavelet/http/ignition/wavelet_files.tar.gz" | cut -d ' ' -f 1)"
	echo "	wavelet_files.tar.gz sha512: $waveletFiles_sha512"
	if ! echo "$waveletFiles_sha512" > "/var/secrets/waveletFiles_sha512.txt"; then
		echo "	ERROR: failed to write /var/secrets/waveletFiles_sha512.txt!"
		return 1
	fi
	# Ensure only root and wavelet-root can read the secrets dir
	chown -R root:wavelet-root "/var/secrets"
	chmod 0750 "/var/secrets"; chmod 0640 /var/secrets/*
	if set_ethernet_mtu; then
		echo "	set_ethernet_mtu complete."
	else
		echo "	WARNING: set_ethernet_mtu returned non-zero."
	fi
	return 0
}

event_server(){
	if ! provision_server; then
		echo "ERROR: server provisioning failed!"
		wv_stage 0xFE "Server provisioning failed"
		exit 1
	fi
#	# ── DIAGNOSTICS: final state check before reboot ──
#	echo "=== PRE-REBOOT DIAGNOSTIC: rpm-ostree status ==="
#	rpm-ostree status --json 2>&1
#	echo "=== PRE-REBOOT DIAGNOSTIC: ostree admin status ==="
#	ostree admin status 2>&1
#	echo "=== PRE-REBOOT DIAGNOSTIC: /boot/loader/entries ==="
#	cat /boot/loader/entries/*.conf 2>&1
#	echo "=== END PRE-REBOOT DIAGNOSTICS ==="
#	sync
#	echo "Installation completed, restarting server.."
	wv_stage 0xFF "Installation complete - configuring services next boot"
	systemctl reboot
}

setup_registry_quadlet(){
	# This sets up our local wavelet server registry
	# Fully qualify the image reference: a bare "Image=registry" resolves via
	# unqualified-search-registries to docker.io, which cannot work offline
	# (FULL ISO) and is wasteful when the image is already in local storage.
	local registryImage="registry:latest"
	if [[ "${FULL_ISO_ACTIVE:-0}" == "1" || "$externalReg" == "0" ]]; then
		registryImage="localhost/registry:latest"
	elif [[ "$externalReg" == "1" ]]; then
		registryImage="${oci_registry}/registry:latest"
	else
		# STANDALONE mode
		podman pull docker.io/library/registry:latest
	fi
	cat > "/etc/containers/systemd/registry.container" <<-EOF
		[Unit]
        Description=Wavelet container registry
		After=network-online.target
		Wants=network-online.target

		[Container]
		ContainerName=registry
		Image=$registryImage
		AutoUpdate=local
		Network=host
		Environment=REGISTRY_LOG_LEVEL=info
		Environment=OTEL_TRACES_EXPORTER=none
		Volume=/var/containers/registry:/var/lib/registry/:z

		[Service]
		Restart=always

		[Install]
		WantedBy=multi-user.target
	EOF
	mkdir -p "/var/containers/registry"
	systemctl daemon-reload && systemctl start registry.service
	# Give the registry a moment to come up, then verify with a short retry loop
	# instead of a single fixed sleep.
	local attempt=1
	local registry_ok=0
	while (( attempt <= 6 )); do
		sleep 5
		if curl -sf "http://$SVR_HOSTNAME:5000/v2"; then
			registry_ok=1
			break
		fi
		echo "Registry not answering yet (attempt $attempt/6), retrying.."
	done
	if (( registry_ok == 1 )); then
		echo "Registry running, continuing.."
	else
		echo "ERROR: Registry down!  Cannot continue!"
		systemctl status registry.service --no-pager || true
		return 1
	fi
}

check_registry(){
	# Branch directly on the deployment mode:
	#   FULL       - images are already podman-loaded locally by full_iso_mode()
	#   STANDALONE - no deployment registry exists; pull from the internet
	#   LAN        - pull from the deployment registry at DEPLOYMENT_IP
	case "${DEPLOYMENT_MODE:-}" in
		FULL)
			echo "	FULL_ISO install: images loaded from install media, local-only registry."
			# setup_registry_quadlet will reference localhost/registry:latest
			if ! podman image exists "localhost/registry:latest"; then
				echo "	ERROR: registry image (localhost/registry:latest) not in local storage!"
				return 1
			fi
			oci_registry="svr.$DOMAIN"
			externalReg=0
			;;
		STANDALONE)
			echo "	Standalone deployment: no deployment registry, pulling from the internet."
			oci_registry="svr.$DOMAIN"
			externalReg=0
			# First boot may not have DNS/routing yet
			local pull_deadline=$(( SECONDS + 300 ))
			local pull_attempt=1
			while true; do
				if podman pull "docker.io/library/registry"; then
					break
				fi
				if (( SECONDS >= pull_deadline )); then
					echo "	ERROR: failed to pull registry image from docker.io after ${pull_attempt} attempts (~5min)!"
					return 1
				fi
				echo "	Registry pull attempt ${pull_attempt} failed (no DNS/route yet?), retrying in 15s.."
				pull_attempt=$((pull_attempt + 1))
				sleep 15
			done
			# setup_registry_quadlet references localhost/registry:latest
			podman tag "docker.io/library/registry:latest" "localhost/registry:latest" 2>/dev/null || true
			echo "Standalone: registry image local, oci_registry set to: $oci_registry"
			echo "Container images will be pulled from internet; overlay images will be built locally."
			;;
		LAN)
			echo "	Deployment server is defined in wavelet.conf, utilizing external registry.."
			# Define the LAN registry conf
			cat > "/etc/containers/registries.conf.d/11-lan.conf" <<-EOF
				[[registry]]
				prefix = "lan.$DOMAIN"
				location = "${DEPLOYMENT_IP}:5000"
				insecure = false
			EOF
			# The server registry is "temporarily" insecure as it only works locally
			cat > "/etc/containers/registries.conf.d/10-wavelet.conf" <<-EOF
				[[registry]]
				prefix = "svr.$DOMAIN"
				location = "$(hostname):5000"
				insecure = true
			EOF
			oci_registry="lan.$DOMAIN"
			externalReg=1
			if ! podman pull "$oci_registry/registry"; then
				echo "	ERROR: failed to pull registry image from $oci_registry!"
				return 1
			fi
			echo "Pulling OCI client image from external registry to local registry, oci_registry set to: $oci_registry"
			echo "Container images will be pulled from external registry"
			;;
		*)
			echo "	ERROR: DEPLOYMENT_MODE is unset or unknown ('${DEPLOYMENT_MODE:-}'); cannot determine registry path!"
			return 1
			;;
	esac
	return 0
}

sync_registry_image(){
	# Ensure one image is present locally under a localhost/ name and pushed to local registry.
	local source="$1"
	local timeout=300
	local max_retries=5
	local retry shortSource
	# Normalize to the short image name regardless of how the source is spelled
	# (FULL: "etcd" or "localhost/etcd"; LAN: "lan.example/etcd:latest"; internet:
	# "quay.io/coreos/etcd:v3.7.2").
	shortSource="${source##*/}"
	shortSource="${shortSource%%:*}"
	if podman image exists "localhost/$shortSource"; then
		echo "	localhost/$shortSource already exists locally, continuing.."
	else
		echo "Starting pull for $source"
		retry=1
		# First boot DNS can take a few minutes to come up; be patient.
		while (( retry <= max_retries )); do
			if timeout $timeout podman pull "$source"; then
				break
			fi
			echo "Pull attempt $retry failed for $source. Retrying in 15 seconds..."
			sleep 15
			retry=$((retry + 1))
		done
		if (( retry > max_retries )); then
			echo "ERROR: Failed to pull $source after $max_retries attempts"
			return 1
		fi
	fi
	echo "Pushing container $source to $hostNameSys:5000/$shortSource"
	retry=1
	while (( retry <= max_retries )); do
		if timeout $timeout podman push "$source" "$hostNameSys:5000/$shortSource"; then
			break
		fi
		echo "Push attempt $retry failed for $hostNameSys:5000/$shortSource. Retrying in 5 seconds..."
		sleep 5
		retry=$((retry + 1))
	done
	if (( retry > max_retries )); then
		echo "ERROR: Failed to push $source after $max_retries attempts"
		return 1
	fi
	return 0
}

pull_registry_images() {
	# Sets vars for appropriate container sources, push to the server registry once present.
	local sourceList=()
	local max_parallel=4
	if [[ "${FULL_ISO_ACTIVE:-0}" == "1" ]]; then
		echo "FULL_ISO install: pushing media-loaded images into local registry.."
	    sourceList+=("etcd")
	    sourceList+=("coreos-installer")
	    sourceList+=("fedora")
	    sourceList+=("nginx")
	    sourceList+=("php")
	    sourceList+=("redis")
	    sourceList+=("httpd")
	    sourceList+=("registry")
	    sourceList+=("freeipa-server")
	    sourceList+=("coreos_overlay_client${OVERLAY_SUFFIX}")
	    sourceList+=("coreos_overlay_server${OVERLAY_SUFFIX}")
	    if [[ -n "$DECKLINK_SUFFIX" ]]; then
		    sourceList+=("coreos_overlay_client${OVERLAY_SUFFIX}${DECKLINK_SUFFIX}")
	    fi
	    sourceList+=("tftpd")
	    sourceList+=("tftpboot")
	    sourceList+=("isc-kea")
	    sourceList+=("radiusd")
	    sourceList+=("php-fpm-redis")
	    # full_iso_install deliberately leaves the media mounted so this
	    # fallback works if an image failed the earlier load pass.
	    local media="/mnt/wavelet-offline"
	    local container
	    if ! mountpoint -q "$media" 2>/dev/null; then
	    	media=""
	    fi
	    local loadedList=()
	    for container in "${sourceList[@]}";do
			if podman image exists "localhost/$container"; then
				echo "	$container exists in localhost, continuing.."
				loadedList+=("localhost/$container")
			else
				echo "	WARNING: localhost/$container not in local store, checking offline media for file match.."
				if [[ -n "$media" && -f "$media/images/$container.oci.tar" ]]; then
					echo "	Loading $container from offline media.."
					if podman load -i "$media/images/$container.oci.tar"; then
						echo "	Successfully loaded $container from media."
						loadedList+=("localhost/$container")
					elif [[ "$container" == *"etcd"* ]]; then
						# etcd container tagging is particularly stubborn
						echo "	Load failed; attempting etcd retag fallback.."
						if podman load -i "$media/images/$container.oci.tar" && podman tag quay.io/coreos/etcd:v3.7.2 localhost/etcd:latest && podman image exists "localhost/etcd:latest"; then
							loadedList+=("localhost/etcd")
						else
							echo "	ERROR: etcd retag fallback failed for $container, skipping."
							return 1
						fi
					else
						echo "	ERROR: failed to load $container from media, skipping."
						return 1
					fi
				else
					echo "	WARNING: no media match for $container, skipping."
					return 1
				fi
			fi
		done
		sourceList=("${loadedList[@]}")
		if [[ ${#sourceList[@]} -eq 0 ]]; then
			echo "	ERROR: no images available to push to local registry!"
			return 1
		fi
		echo "	Sources confirmed in local podman storage from offline media, proceeding.."
	elif [[ "$externalReg" == "0" ]]; then
		echo "Pulling container images from internet sources.."
		# note some of these still have specific tags that don't work with :latest or no tag spec
		sourceList+=("quay.io/coreos/etcd:v3.7.2")
		sourceList+=("quay.io/coreos/coreos-installer:release")
		sourceList+=("registry.fedoraproject.org/fedora:latest")
		sourceList+=("docker.io/library/nginx:alpine")
		sourceList+=("docker.io/library/php:fpm")
		sourceList+=("docker.io/library/redis:latest")
		sourceList+=("docker.io/library/httpd")
		sourceList+=("quay.io/freeipa/freeipa-server:fedora-45")
		sourceList+=("registry.fedoraproject.org/fedora:45")
	else
		echo "An external registry is configured! Pulling sources from: $oci_registry"
		sourceList+=("${oci_registry}/etcd:latest")
		sourceList+=("${oci_registry}/coreos-installer:latest")
		sourceList+=("${oci_registry}/fedora:latest")
		sourceList+=("${oci_registry}/nginx:latest")
		sourceList+=("${oci_registry}/php-fpm-redis:latest") # PHP-FPM customized with redis package
		sourceList+=("${oci_registry}/redis:latest")
		sourceList+=("${oci_registry}/httpd:latest")
		sourceList+=("${oci_registry}/tftpboot")
		sourceList+=("${oci_registry}/isc-kea")
		sourceList+=("${oci_registry}/tftpd")
		sourceList+=("${oci_registry}/freeipa-server")
		sourceList+=("${oci_registry}/radiusd")
		if [[ -n "$DECKLINK_SUFFIX" ]]; then
			sourceList+=("${oci_registry}/coreos_overlay_client${OVERLAY_SUFFIX}${DECKLINK_SUFFIX}")
		fi
	fi

	# Run up to max_parallel pulls/pushes at a time and propagate failures:
	# bare "wait" only ever returns 0, so backgrounded failures were silently
	# swallowed before.  Track PIDs and check each one.
	local -a pids=()
	local source pid failed=0
	for source in "${sourceList[@]}"; do
		sync_registry_image "$source" &
		pids+=($!)
		if (( ${#pids[@]} >= max_parallel )); then
			for pid in "${pids[@]}"; do
				if ! wait "$pid"; then
					echo "ERROR: background sync failed for a container image (pid $pid)"
					failed=1
				fi
			done
			pids=()
		fi
	done
	for pid in "${pids[@]}"; do
		if ! wait "$pid"; then
			echo "ERROR: background sync failed for a container image (pid $pid)"
			failed=1
		fi
	done
	# Media is no longer needed once every image is confirmed/pushed.
	if [[ "${FULL_ISO_ACTIVE:-0}" == "1" ]] && mountpoint -q /mnt/wavelet-offline 2>/dev/null; then
		umount /mnt/wavelet-offline && echo "	Unmounted /mnt/wavelet-offline." || echo "	WARNING: umount of /mnt/wavelet-offline failed (continuing)."
	fi
	if (( failed != 0 )); then
		return 1
	fi
	return 0
}

build_container_image(){
	local imageTarget="$1"
	local containerFile="$2"
	local env="$3"
	echo -e "\n	Building container: $imageTarget"
	# Build
	count=$((count + 1 ))
	# The bootc server layer builds derives from the already build client layer to save bandwidth
	local -a build_args=()
	if [[ "$containerFile" == *"bootc.coreos.overlay.server" ]]; then
		build_args+=(--build-arg "REGISTRY=containers-storage:localhost")
	fi
	if [[ "$containerFile" == *"decklink"* ]]; then
		local dl_layer_mode="rpm-ostree"
		[[ "${USE_BOOTC:-0}" == "1" ]] && dl_layer_mode="bootc"
		build_args+=(--build-arg "REGISTRY=containers-storage:localhost" \
			--build-arg "BASE_TAG=coreos_overlay_client${OVERLAY_SUFFIX}" \
			--build-arg "LAYER_MODE=$dl_layer_mode")
	fi
	# Builds pull multi-GB base layers
	# Retry logic for potential DNS / dial issues.
	local build_deadline=$(( SECONDS + 2700 ))
	local build_attempt=1
	while true; do
		if podman build --security-opt label=disable -t "localhost/$imageTarget" \
			--network=host \
			${env:+--env "$env"} \
			${build_args[@]+"${build_args[@]}"} \
			-v="/var/home/wavelet/containerfiles:/mount:z" \
			-f "/var/home/wavelet/containerfiles/${containerFile}" \
			"/var/home/wavelet/containerfiles" \
			>> "./build_registry.log" 2>&1; then
			echo -e "${GREEN}Built $imageTarget successfully${NC}"
			break
		fi
		if (( SECONDS >= build_deadline )); then
			echo -e "${RED}		Failed to build $imageTarget after ${build_attempt} attempts (~45min), giving up!${NC}"
			return 1
		fi
		echo -e "${RED}		Build attempt ${build_attempt} for $imageTarget failed, retrying in 20s (see build_registry.log)${NC}"
		build_attempt=$((build_attempt + 1))
		sleep 20
	done
	# Export to registry.
	# A failed push is non-fatal at this juncture because it's re-attempted later.
	if [[ "$imageTarget" == *"server"* ]];then
	  echo "    Built coreos_overlay_server OCI layer locally, leaving in local containers_storage.."
	else
	  export_container_image "$imageTarget" || echo "	WARNING: early push of $imageTarget failed (registry not up yet?); re-pushing after registry startup."
	fi
	return 0
}

export_container_image(){
	local imageTarget="$1"
	local registry_hostname
	registry_hostname=$SVR_HOSTNAME
	local registry_url="$registry_hostname:5000"
	echo -e "\n	Exporting $imageTarget to registry $registry_url"
	if podman push --format oci \
	    "localhost/$imageTarget" \
	    "$registry_url/$imageTarget:latest"; then
		echo -e "${GREEN}Successfully pushed $imageTarget${NC}"
		podman image prune -f >/dev/null 2>&1
		return 0
	else
		echo -e "${RED}Failed to push $imageTarget${NC}"
		return 1
	fi
}

build_ffmpeg_rpms(){
	# STANDALONE builds the FFmpeg RPMs from scratch
	local ffmpeg_version="7.1.4"
	local cf_dir="/var/home/wavelet/containerfiles"
	local out_dir="$cf_dir/rpms"
	local fcos_version="44"
	local containerfile="Containerfile.build-ffmpeg-${ffmpeg_version}"
	# Bootc pathway builds against the matching Fedora release (fc45).
	if [[ "${USE_BOOTC:-0}" == "1" ]]; then
		fcos_version="45"
		containerfile="${containerfile}-fc${fcos_version}"
	fi
	# Already present (e.g. rerun after partial failure)?  Nothing to do.
	if ls "$out_dir"/ffmpeg-${ffmpeg_version}-*.fc${fcos_version}.x86_64.rpm >/dev/null 2>&1; then
		echo "	FFmpeg RPMs (fc${fcos_version}) already present, skipping build."
		return 0
	fi
	mkdir -p "$out_dir"
	echo "	Building FFmpeg ${ffmpeg_version} RPMs from scratch (fc${fcos_version}).."
	local build_deadline=$(( SECONDS + 5400 ))
	local attempt=1
	local built=0
	while (( attempt <= 5 && SECONDS < build_deadline )); do
		if podman build --network=host \
			-t "localhost/ffmpeg-builder" \
			-f "$cf_dir/$containerfile" \
			"$cf_dir" \
			>> "./build_ffmpeg.log" 2>&1; then
			built=1
			break
		fi
		echo "	FFmpeg builder build attempt $attempt failed, retrying in 20s (see build_ffmpeg.log).."
		attempt=$((attempt + 1))
		sleep 20
	done
	if (( built != 1 )); then
		echo "	ERROR: failed to build FFmpeg builder image!"
		return 1
	fi
	# Extract the RPMs from the builder image.
	local cname="ffmpeg-builder-run"
	podman rm -f "$cname" >/dev/null 2>&1 || true
	if ! podman create --name "$cname" --security-opt label=disable "localhost/ffmpeg-builder" >> "./build_ffmpeg.log" 2>&1; then
		echo "	ERROR: failed to create FFmpeg builder container!"
		podman rmi -f "localhost/ffmpeg-builder" >/dev/null 2>&1 || true
		return 1
	fi
	if ! podman cp "$cname:/output/rpms/." "$out_dir" >> "./build_ffmpeg.log" 2>&1; then
		echo "	ERROR: failed to copy FFmpeg RPMs out of builder container!"
		podman rm -f "$cname" >/dev/null 2>&1 || true
		podman rmi -f "localhost/ffmpeg-builder" >/dev/null 2>&1 || true
		return 1
	fi
	podman rm -f "$cname" >/dev/null 2>&1 || true
	podman rmi -f "localhost/ffmpeg-builder" >/dev/null 2>&1 || true
	if ! ls "$out_dir"/ffmpeg-${ffmpeg_version}-*.fc${fcos_version}.x86_64.rpm >/dev/null 2>&1; then
		echo "	ERROR: FFmpeg RPMs missing from $out_dir after extraction!"
		return 1
	fi
	echo "	FFmpeg RPMs built and available in $out_dir."
	return 0
}

rpm_ostree_ARM(){
	echo "not yet implemented"
	exit 0
}

rpm_ostree_RISCV(){
	echo "not yet implemented"
	exit 0
}

pull_overlay(){
	# This is required because the initial pull often fails
	local image_name="$1"
	local retry=1
	local max_retries=5
	  echo "Attempting to pull overlay image: $image_name"
	while (( retry <= max_retries )); do
		# Try with registry hostname first
		if timeout 480 podman pull "$oci_registry/$image_name"; then
			echo "Successfully pulled $image_name from $oci_registry"
			return 0
		fi
		echo "Pull attempt $retry failed for $oci_registry/$image_name"
		# Try with IP address and explicit port as fallback
    	local registry_ip="${DEPLOYMENT_REGISTRY:-${REGISTRY}}"
    	if timeout 480 podman pull "$registry_ip:5000/$image_name"; then
			echo "Successfully pulled $image_name using IP fallback: $registry_ip:5000"
			return 0
		fi
		if (( retry < max_retries )); then
			echo "Pull failed. Retrying in $retry seconds... (attempt $retry of $max_retries)"
			sleep "$retry"
		fi
		retry=$((retry + 1))
	done
	echo "ERROR: Failed to pull $image_name after $max_retries attempts"
	return 1
}

rpm_overlay_install_server(){
	echo "Rebasing server to OCI container image"
	echo -e "\n	Current rpm-ostree status:"
	rpm-ostree status
	echo -e "\n	Current bootc status: "
	bootc status
	echo "Running in SELinux context: $sel_context)"
	# We are not using GPG signing for our ostree commits, so we still use ostree-unverified-image in the refspec
	# Given even a deployment server here is largely ephemeral,
	# a GPG sig is "correct" but overkill, as we aren't doing mass deployments.
	if [[ "$externalReg" == "0" ]]; then
		echo "	Rebasing from local containers-storage..."
		if [[ "${USE_BOOTC:-0}" == "1" ]]; then
			echo "	Using bootc path.."
			# We must briefly disable SELinux here or bootc will fail in every instance.  I have yet to find a workaround.
			setenforce 0
			bootc switch --transport containers-storage "localhost/coreos_overlay_server${OVERLAY_SUFFIX}:latest"
			setenforce 1
		else
			echo "	Using rpm-ostree path..."
			rpm-ostree rebase "ostree-unverified-image:containers-storage:localhost/coreos_overlay_server${OVERLAY_SUFFIX}:latest"
		fi
	else
		storage="$oci_registry"
		echo "	Rebasing from registry: $storage..."
		if [[ "${USE_BOOTC:-0}" == "1" ]]; then
			# Dan, I'm so sorry.
			setenforce 0
			bootc switch --transport registry "$storage/coreos_overlay_server${OVERLAY_SUFFIX}:latest"
			setenforce 1
		else
			rpm-ostree rebase "ostree-unverified-image:registry:$storage/coreos_overlay_server${OVERLAY_SUFFIX}"
		fi
	fi
	if [[ "${USE_BOOTC:-0}" != "1" ]]; then
		# bootc-era: initramfs is baked into the overlay image itself
		# (Containerfile.bootc.coreos.overlay.client, 'bootc initramfs --enable')
		rpm-ostree initramfs enable
	fi
}

rpm_overlay_install_client(){
	# Pulls the client overlay and installs it.  For obvious reasons, client only.
	oci_registry="$SVR_IP:5000"
	wv_stage 0x41 "Locating install server"
	echo "Installing via container and applying as ostree overlay.."
	until ping -c 1 "$SVR_HOSTNAME"; do
		sleep .1
	done
	# add the svr host entry for early DNS resolution
	echo "$SVR_IP $SVR_HOSTNAME" > /etc/hosts
	cat > /etc/containers/registries.conf.d/10-wavelet.conf <<- EOF
		[[registry]]
		prefix = "$SVR_HOSTNAME"
		location = "$SVR_HOSTNAME:5000"
	EOF
	# Ensure the ca.crt is added to the expected docker folder
	mkdir -p "/etc/containers/certs.d/$SVR_HOSTNAME:5000"
	cp "/var/home/wavelet/config/ca.crt" "/etc/containers/certs.d/$SVR_HOSTNAME:5000/ca.crt"
	chmod 0644 "/etc/containers/certs.d/$SVR_HOSTNAME:5000/ca.crt"
	# ENABLE_BLACKMAGIC=1 selects the DeckLink layer over the base client overlay.
	local client_image="coreos_overlay_client${OVERLAY_SUFFIX}${DECKLINK_SUFFIX}"
	wv_stage 0x42 "Installing client system layer"
	echo "	Pulling from $REGISTRY/$client_image"
	local switch_ok=0
	if [[ "${USE_BOOTC:-0}" == "1" ]]; then
		setenforce 0
		bootc switch --transport registry "$SVR_HOSTNAME/$client_image:latest" && switch_ok=1
		setenforce 1
	else
		rpm-ostree rebase "ostree-unverified-image:registry:$SVR_HOSTNAME/$client_image" && switch_ok=1
	fi
	if (( ! switch_ok )); then
		echo "	ERROR: overlay switch to $client_image failed!"
		wv_stage 0xFE "Client overlay switch failed"
		if [[ -n "$DECKLINK_SUFFIX" ]]; then
			echo "	ENABLE_BLACKMAGIC=1 is set but the server registry does not appear to"
			echo "	serve $client_image.  Verify build_registry.sh ran with"
			echo "	ENABLE_BLACKMAGIC=1 and pushed the DeckLink layer."
		fi
		exit 1
	fi
	echo "RPM package updates completed, finishing installer task.."
	echo "Generating client install service systemd entry.."
	cat > "/etc/systemd/system/wavelet_install_client.service" <<-EOF
		[Unit]
		Description=Install Client Dependencies
		ConditionPathExists=!/var/client_install.complete
		Wants=network-online.target
		After=multi-user.target network-online.target

		[Service]
		Type=oneshot
		ExecStartPre=/usr/bin/bash -c 'sleep 3'
		ExecStart=/usr/bin/bash -c '/usr/local/bin/wavelet_install_client.sh'

		[Install]
		WantedBy=multi-user.target
	EOF
	echo -e "Client install service will run on next reboot to populate wavelet modules and configure networking."
	systemctl daemon-reload
	systemctl enable wavelet_install_client.service
	# Final step in the FIRST boot.
	wv_stage 0x43 "Finalizing client first boot"
	# remember to reset permissions or we get root logfiles
	chown wavelet:wavelet -R "/var/home/wavelet"
	# We need to now reboot so our OCI layer becomes active
	wv_stage 0xFF "Client layer applied - client setup next boot"
	systemctl reboot
}

install_packages(){
	# Decompresses wavelet .tar.gz to appropriate dirs
	wv_stage 0x12 "Extracting wavelet packages"
	# Arg is always the name of the wavelet archive, set from ignition systemd declaration
	echo -e "Installing packages and additional files.."
	/usr/bin/mkdir -p /var/wavelet_root
	if [[ ! -f "/var/$1" ]]; then
		echo "ERROR:  File /var/$1 does not exist!"
		exit 1
	fi

	/usr/bin/tar -xf "/var/$1" --strip-components=3 -C /var/wavelet_root --overwrite
	/usr/bin/cp -r /var/wavelet_root/etc/* /etc/
	/usr/bin/cp -r /var/wavelet_root/usr/local/bin/* /usr/local/bin/
	/usr/bin/cp -r /var/wavelet_root/home/* /var/home/

	# BashRC
	/usr/bin/cp -r /var/wavelet_root/etc/skel/.* /var/home/wavelet/
	/usr/bin/cp -r /var/wavelet_root/etc/skel/.* /var/home/wavelet-root/
	/usr/bin/cp -r /var/wavelet_root/etc/skel/.* /var/roothome/

	# SELinux haveged module
	/usr/bin/mkdir -p /var/lib/wavelet/selinux
	haveged_pp=$(/usr/bin/find /var/wavelet_root -name "my-haveged.pp" -type f | head -n 1)
	if [[ -n "$haveged_pp" ]]; then
		/usr/bin/cp -f "$haveged_pp" /var/lib/wavelet/selinux/my-haveged.pp
		/usr/sbin/semodule -i /var/lib/wavelet/selinux/my-haveged.pp
	fi

	# SELinux DesktopVideo module
	desktopvideo_pp=$(/usr/bin/find /var/wavelet_root -name "wavelet_desktopvideo.pp" -type f | head -n 1)
	if [[ -n "$desktopvideo_pp" ]]; then
		/usr/bin/cp -f "$desktopvideo_pp" /var/lib/wavelet/selinux/wavelet_desktopvideo.pp
		/usr/sbin/semodule -i /var/lib/wavelet/selinux/wavelet_desktopvideo.pp
	fi
	# DesktopVideoHelper daemon
	if [[ -x /usr/lib64/blackmagic/DesktopVideo/DesktopVideoHelper ]]; then
		/usr/sbin/restorecon /etc/systemd/system/DesktopVideoHelper.service 2>/dev/null || true
		/usr/bin/systemctl enable --now DesktopVideoHelper.service
	fi

	# Polkit rules
	# Note we want to preserve the tabs in the polkit rules for readability
	if [[ "$1" == *"decoder" ]]; then
		echo "	Adding client-specific rules.."
		cat > "/etc/polkit-1/rules.d/1339-wavelet-hostname.rules" <<EOF
polkit.addRule(function(action, subject) {
	if ((action.id == \"org.freedesktop.systemd1.manage-units\" &&
	subject.user == \"wavelet\")) {
		polkit.log(\"action=\" + action)
		polkit.log(\"subject=\" + subject)
		polkit.log(\"unit=\"+action.lookup(\"unit\"))
		polkit.log(\"verb=\"+action.lookup(\"verb\"))
		if (action.lookup(\"unit\") == \"decoderhostname.service\") {
			var verb = action.lookup(\"verb\");
			if (verb == \"start\" || verb == \"stop\" || verb == \"restart\" || verb == \"enable\" || verb == \"disable\") {
				polkit.log(\"returning YES\")
				return polkit.Result.YES;
			}
		}
	}
});
EOF
		chmod 0644 "/etc/polkit-1/rules.d/1339-wavelet-hostname.rules"
		cat > "/etc/polkit-1/rules.d/1340-wavelet-screencast.rules" <<EOF
polkit.addRule(function(action, subject) {
	if ((action.id == "org.freedesktop.systemd1.manage-units" &&
	subject.user == "wavelet")) {
		var unit = action.lookup("unit");
		if (unit && (unit.indexOf("wavelet-wpa@") == 0 ||
		             unit.indexOf("wavelet-sinkctl@") == 0)) {
			var verb = action.lookup("verb");
			if (verb == "start" || verb == "stop" || verb == "restart") {
				return polkit.Result.YES;
			}
		}
	}
});
EOF
		chmod 0644 "/etc/polkit-1/rules.d/1340-wavelet-screencast.rules"
		cat > "/etc/polkit-1/rules.d/49-wavelet-hostnamectl.rules" << EOF
polkit.addRule(function(action, subject) {
	if (action.id == \"org.freedesktop.hostname1.set-static-hostname\") {
		if (subject.user == \"wavelet\") {
			return polkit.Result.YES;
		}
	}
	polkit.log(\"returning NO\")
});
EOF
		chmod 0644 "/etc/polkit-1/rules.d/49-wavelet-hostnamectl.rules"
		cat > "/etc/polkit-1/rules.d/1336-systemd-getty.rules" << EOF
polkit.addRule(function(action, subject) {
	if ((action.id == "org.freedesktop.systemd1.manage-units" &&
	subject.user == "wavelet")) {
		polkit.log("action=" + action)
		polkit.log("subject=" + subject)
		polkit.log("unit="+action.lookup("unit"))
		polkit.log("verb="+action.lookup("verb"))
		if (action.lookup("unit") == "getty@tty1.service") {
			var verb = action.lookup("verb");
			if (verb == "restart") {
				polkit.log("returning YES")
				return polkit.Result.YES;
			}
		}
	}
});
EOF
		chmod 0644 "/etc/polkit-1/rules.d/1336-systemd-getty.rules"
		echo -e "	Client-specific rules generated.."
	fi

	# Common rules and polkit files
	cat > "/etc/polkit-1/rules.d/9337-wavelet.rules" << EOF
polkit.addRule(function(action, subject) {
	if ((action.id == "org.freedesktop.systemd1.manage-units" &&
		subject.user == "wavelet-root")) {
			polkit.log("action=" + action)
			polkit.log("subject=" + subject)
			polkit.log("unit="+action.lookup("unit"))
			polkit.log("verb="+action.lookup("verb"))
			if (action.lookup("unit") == "etcd-quadlet.service") {
				var verb = action.lookup("verb");
				if (verb == "start" || verb == "stop" || verb == "restart" || verb == "enable" || verb == "disable") {
					polkit.log("returning YES")
					return polkit.Result.YES;
				}
			}
	}
});
EOF
	chmod 0644 "/etc/polkit-1/rules.d/9337-wavelet.rules"

	cat > "/etc/polkit-1/rules.d/1338-wavelet-wifi.rules" << EOF
polkit.addRule(function(action, subject) {
  if (( action.id == "org.freedesktop.NetworkManager.wifi.scan" ||
	action.id == "org.freedesktop.NetworkManager.settings.modify.hostname" ||
	action.id == "org.freedesktop.NetworkManager.settings.modify.own" ||
	action.id == "org.freedesktop.NetworkManager.settings.modify.system" ||
	action.id == "org.freedesktop.NetworkManager.network-control" ||
	action.id == "org.freedesktop.NetworkManager.reload" ||
	action.id == "org.freedesktop.NetworkManager.Settings.ReloadConnections" ||
	action.id == "org.freedesktop.NetworkManager.Settings.modify" ||
	action.id == "org.freedesktop.NetworkManager.enable-disable-wifi" ||
	action.id == "org.freedesktop.NetworkManager.enable-disable-network" ) &&
	(subject.user == "wavelet" || subject.user == "wavelet-root"))
	{
	  return polkit.Result.YES;
	}
});
EOF
	chmod 0644 "/etc/polkit-1/rules.d/1338-wavelet-wifi.rules"
	cat > "/etc/polkit-1/rules.d/51-systemd-resolved.rules" <<EOF
polkit.addRule(function(action, subject) {
  if ((action.id == "org.freedesktop.resolve1") &&
	subject.user == "wavelet") {
	  return polkit.Result.YES;
	}
});
EOF
	chmod 0644 "/etc/polkit-1/rules.d/51-systemd-resolved.rules"
	cat > "/etc/polkit-1/rules.d/51-reboot.rules" <<EOF
polkit.addRule(function(action, subject) {
  if ((action.id == "org.freedesktop.reboot" &&
	subject.user == "wavelet")) {
	  return polkit.Result.YES;
	}
});
EOF
	chmod 0644 "/etc/polkit-1/rules.d/51-reboot.rules"
	# USB detection rule
	cat > "/etc/udev/rules.d/80-wavelet-encoder.rules" << EOF
ACTION=="add", SUBSYSTEM=="usb", ENV{ID_USB_INTERFACES}==":0e*:*", \
    TAG+="systemd", ENV{UDEV_DB_RAN_ALREADY}!="1", \
    ENV{SYSTEMD_USER_WANTS}+="wavelet_detectv4l@%E{DEVNAME}.service", ENV{UDEV_DB_RAN_ALREADY}="1"

ACTION=="remove", SUBSYSTEM=="video4linux", ENV{DEVNAME}=="/dev/video*", \
    RUN+="/usr/local/bin/wavelet_detectv4l.sh remove %E{DEVNAME}"
EOF
	chmod 0644 "/etc/udev/rules.d/80-wavelet-encoder.rules"
	# USB media rule for file playback functionality.
	cat > "/etc/udev/rules.d/81-wavelet-loopmedia.rules" << EOF
ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_PATH}=="*usb*", \\
    ENV{ID_FS_TYPE}!="", TAG+="systemd", \\
    ENV{SYSTEMD_WANTS}+="wavelet-usbmedia@%k.service"

ACTION=="remove", SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_PATH}=="*usb*", \\
    RUN+="/usr/local/bin/wavelet_usbmedia.sh cleanup %k"
EOF
	chmod 0644 "/etc/udev/rules.d/81-wavelet-loopmedia.rules"
	# Other files
	mkdir -p /var/home/wavelet/http/
	cat > "/var/home/wavelet/http/.htaccess" <<-EOF
		Options +Indexes
		<Limit GET POST>
		order deny,allow
		deny from all
		allow from 192.168.1.0/24
		</Limit>
		IndexIgnore tabele_remote.php
		IndexIgnore demo.txt
		IndexIgnore functions.php
		IndexIgnore config.php
	EOF
	chmod 0664 "/var/home/wavelet/http/.htaccess"
	mkdir -p /etc/ssh/sshd_config.d/
	cat > "/etc/ssh/sshd_config.d/30-ed25519-only.conf" <<-EOF
		PubkeyAcceptedKeyTypes ssh-ed25519-cert-v01@openssh.com,ssh-ed25519
	EOF
	chmod 0644 "/etc/ssh/sshd_config.d/30-ed25519-only.conf"
	cat > "/etc/ssh/sshd_config.d/20-enable-passwords.conf" <<-EOF
		# Fedora CoreOS disables SSH password login by default.
		# Enable it.
		# This file must sort before 40-disable-passwords.conf
		PasswordAuthentication yes
	EOF
	echo "" > "/etc/modprobe.d/i915.conf"
	chmod 0644 "/etc/modprobe.d/i915.conf"
	cat > "/etc/sysctl.d/90-sysrq.conf" <<-EOF
		# As per UG Team
		# Increase the read-buffer space allocatable
		net.ipv4.tcp_mem = 1000000 2000000 83886080
		net.ipv4.tcp_rmem = 8192 4194394 83886080
		net.ipv4.udp_mem = 8388608 12582912 83886080
		net.core.rmem_default = 83886080
		net.core.rmem_max = 83886080
		net.core.netdev_max_backlog = 2000
		net.ipv4.ip_unprivileged_port_start=53
		net.ipv4.tcp_congestion_control = bbr
		net.core.netdev_max_backlog = 5000
		net.ipv4.tcp_mtu_probing = 1
		# Increase the write-buffer-space allocatable
		net.ipv4.tcp_wmem = 8192 4194394 83886080
		# does not exist?
		# net.ipv4.udp_wmem = 8388608 12582912 83886080
		net.core.wmem_default = 83886080
		net.core.wmem_max = 83886080
		# NUMA Balancing
		kernel.numa_balancing=0
		# Reduce network latency
		net.core.somaxconn = 65535
		net.ipv4.tcp_low_latency = 1
		net.ipv4.tcp_max_syn_backlog = 65535
		net.ipv4.tcp_sack = 1
		net.ipv4.tcp_fack = 1
		net.ipv4.tcp_window_scaling = 1
		net.ipv4.tcp_timestamps = 1
		net.ipv4.tcp_fastopen = 3
		# intel gpu
		dev.i915.perf_stream_paranoid=0
		kernel.sysrq = 0
		# Memory management for high throughput
		vm.swappiness = 1
		vm.dirty_ratio = 15
		vm.dirty_background_ratio = 5
		vm.vfs_cache_pressure = 50
		# Filesystem openfiles
		fs.file-max = 1048576
		fs.nr_open = 1048576
		# Paging
		vm.page-cluster = 0
		vm.dirty_writeback_centisecs = 1500
		vm.dirty_expire_centisecs = 1500
	EOF
	# This makes using etcdctl for troubleshooting somewhat less painful
	cat > "/etc/profile.d/etcdctl.sh" <<-EOF
		#!/bin/bash
		export ETCDCTL_ENDPOINTS=https://$SVR_HOSTNAME:2379
		export ETCDCTL_CACERT=/etc/ipa/ca.crt
	EOF
	chmod 0644 "/etc/profile.d/etcdctl.sh"
	chmod 0644 "/etc/sysctl.d/90-sysrq.conf"
	chmod 0644 "/etc/ssh/sshd_config.d/20-enable-passwords.conf"
	mkdir -p /usr/local/backgrounds/sway/
	/usr/bin/cp "/var/wavelet_root/usr/local/backgrounds/sway/wavelet_test.png" "/usr/local/backgrounds/sway/"
	chmod 0644 "/usr/local/backgrounds/sway/wavelet_test.png"
	/usr/bin/chmod 0755 "/usr/local/bin"
	/usr/bin/chown wavelet:wavelet "/var/home/wavelet"
	/usr/bin/chown wavelet-root:wavelet-root "/var/home/wavelet-root"
	# Add empty rdma files to suppress startup warnings
	touch /etc/rdma/modules/{infiniband.conf,rdma.conf,roce.conf}
}

generate_files(){
	# Smaller files can be generated from wavelet_keys
	while IFS=',' read -r type path mode overwrite owner group content; do
		[[ "$type" == "type" ]] && continue  # Skip header
			# Create parent directories
			mkdir -p "$(dirname "$path")" 2>/dev/null
			# Test for file or dir and create them.
		if [[ "$type" == "file" ]]; then
			echo -e "$content" > "$path"
			[[ "$mode" != "" ]] && chmod "$mode" "$path"
				[[ "$overwrite" == "true" ]] && echo "Overwritten: $path"
		elif [[ "$type" == "dir" ]]; then
			mkdir -p "$path"
			[[ "$mode" != "" ]] && chmod "$mode" "$path"
		fi
		# Set ownership (skip if empty or root)
		[[ "$owner" != "" && "$owner" != "root" ]] && chown "$owner:$group" "$path" 2>/dev/null
	done < "$1"
	return 0
}


#####
#
# Main
#
#####


# Create directories for wavelet configuration
echo "Creating additional directories.."
mkdir -p /etc/wavelet
mkdir -p /var/log/wavelet
chown wavelet:wavelet /var/log/wavelet
mkdir -p /var/home/wavelet/logs
exec >/var/home/wavelet/logs/installer.log 2>&1
systemctl disable zincati.service --now
hostNameSys="$(hostname)"
source "/etc/wavelet.conf"
if [[ "${USE_BOOTC:-0}" == "1" ]]; then
	OVERLAY_SUFFIX="_bootc"
else
	OVERLAY_SUFFIX=""
fi
DECKLINK_SUFFIX=""
if [[ "${ENABLE_BLACKMAGIC:-0}" == "1" ]]; then
	DECKLINK_SUFFIX="_decklink"
	echo "	ENABLE_BLACKMAGIC=1 - DeckLink overlay layer enabled."
fi

# Console progress display
wv_display_start "wavelet_installer.service" "/usr/local/bin/wavelet_installer_display.sh"
trap 'wv_display_stop' EXIT

# FULL ISO MODE: all provisioning data lives on the install USB's
# "wavelet-offline" partition.
if [[ "${DEPLOYMENT_MODE:-0}" == "FULL" ]] && [[ $(hostname) == *"svr"* ]]; then
	echo "	running offline install path.."
	if ! full_iso_install "$1" "$2"; then
		echo "	FULL install failed!  See /var/home/wavelet/logs/offline_install.log"
		wv_stage 0xFE "Offline install failed"
		exit 1
	fi
	echo "	FULL install complete."
	systemctl reboot
else
	echo "	offline install only runs on the server, continuing..."
fi

# This is the LAN deployment registry (from config file)
registry="${DEPLOYMENT_REGISTRY:-${REGISTRY}}"

if ! prepare_host "$1" "$2"; then
	echo "ERROR: prepare_host failed!"
	wv_stage 0xFE "Host preparation failed"
	exit 1
fi

detect_self