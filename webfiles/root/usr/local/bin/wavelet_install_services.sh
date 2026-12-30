#!/bin/bash
# This runs as a systemd unit on the SECOND boot on the SERVER ONLY
# It then proceeds to configure dependencies, then reboots
# Most of the wavelet modules and directory configuration incl. permissions that doesn't fit elsewhere is also handled here

# Source the wavelet configuration
if [[ -f "/etc/wavelet.conf" ]]; then
    source "/etc/wavelet.conf"
fi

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

install_ug_depends(){
	# This is lifted from the UltraGrid project with a couple of tweaks for CoreOS/my purposes
	# Needs to run as root after the second reboot, since it requires some of the coreos overlay features to be available.
	cd "/var/home/wavelet/setup" || return
	install_cineform(){
		# CineForm SDK
		git clone https://github.com/gopro/cineform-sdk
		cd cineform-sdk || return
		# Broken command: git apply "$curdir/0001-CMakeList.txt-remove-output-lib-name-force-UNIX.patch"
		# removed mkdir build && cd build too
		cmake -DBUILD_TOOLS=OFF
		cmake --build . --parallel "$(nproc)"
		cmake --install .
		cd "/var/home/wavelet/setup" || return
	}
	install_libaja(){
		#Install libAJA Library
		#Setting driver=ON breaks because I think it expects a card with valid S/N to be present.
		#Leaving this in here in the event it becomes relevant.
		git clone https://github.com/aja-video/libajantv2.git && \
		cmake -DAJANTV2_DISABLE_DEMOS=ON  -DAJANTV2_DISABLE_DRIVER=ON \
		-DAJANTV2_DISABLE_TOOLS=ON  -DAJANTV2_DISABLE_TESTS=ON \
		-DAJANTV2_BUILD_SHARED=ON \
		-DCMAKE_BUILD_TYPE=Release -Blibajantv2/build -Slibajantv2 && \
		cmake --build libajantv2/build --config Release -j "$(nproc)" && \
		sleep 2 && \
		sudo cmake --install libajantv2/build
		cd "/var/home/wavelet/setup" || return
	}
	install_live555(){
		# Live555
		git clone https://github.com/xanview/live555/; cd live555 || return
		# Ensure DNO_STD_LIB is set otherwise compilation will fail
		sed -i 's|-D_FILE_OFFSET_BITS=64 -fPIC|-D_FILE_OFFSET_BITS=64 -fPIC -DNO_STD_LIB|g' "/var/home/wavelet/setup/live555/config.linux-with-shared-libraries"
		./genMakefiles linux-with-shared-libraries
		make -j "$(nproc)"
		make install
		cd "/var/home/wavelet/setup" || return
	}
	#install_libaja
	#install_cineform
	#install_live555
	cd /var/home/wavelet/setup || return
}

etcd_create_roles(){
	# Certificates should already be generated from wavelet_install_hardening
	sed -i "s|svrIP|$SVR_IP|g" "/etc/etcd.yaml.conf"
	sed -i "s|svrHostName|$SVR_HOSTNAME|g" "/etc/etcd.yaml.conf"
	mkdir -p /etc/etcd; mv "/etc/etcd.yaml.conf" "/etc/etcd/etcd.conf"
	echo "	Waiting for etcd service to spin up.."
	until systemctl start etcd-quadlet.service; do
		sleep .1
	done
	# RunOnce for server provisioning, creates etcd roles.
	echo -e "\n	Calling etcd_interaction to generate etcd authentication and roles..\n"
	# Ensure decoder ignition template is copied
	cp "/var/home/wavelet/config/decoder_custom.yml" "/var/home/wavelet/http/ignition/"
	/usr/local/bin/wavelet_etcd_management.sh "generate_etcd_core_roles"
}

generate_tftpboot() {
	local max_retries=3
	local retry_count=${1:-0}
	# The Containerfile will generate an output direct to /var/lib/tftpboot with a populated set of UEFI secure boot files.
	# Note that the shim may only load if the client host's BIOS/EFI is set to OS:Other -
	# the shim may not work with the microsoft defaults on some machines without complaints.
	# -privileged is used here to allow the container to access network/boot files and generate the tftpboot directory structure.
	# This is necessary for the tftpboot generation process but should be documented as a security consideration.
	if [[ "$retry_count" -ge "$max_retries" ]]; then
		echo "	ERR: TFTPboot generation failed after $max_retries attempts, aborting."
		return 1
	fi
	# FULL_ISO: all container images were podman-loaded from the install media
	# during first boot and pushed into the local registry.  Do not build or
	# fetch from an external registry - just run the already-present image.
	if [[ "$DEPLOYMENT_MODE" == "FULL" ]]; then
		echo "	FULL_ISO: running preloaded tftpboot image from local storage.."
		if podman run --privileged --security-opt label=disable -v /var/lib:/tmp/ "localhost/tftpboot"; then
			echo "	TFTPboot directory generated! Continuing.."
			return 0
		else
			echo "	ERR:  issue running preloaded tftpboot image.  Attempting again.."
			(( retry_count++ ))
			generate_tftpboot "$retry_count"
			return $?
		fi
	elif [[ "$DEPLOYMENT_MODE" == "LAN" ]]; then
		echo "	Pulling prebuilt container image from LAN registry server.."
		# Try the deployment registry, then our own local registry, then local storage
		local tftp_refs=()
		[[ -n "$DEPLOYMENT_REGISTRY" ]] && tftp_refs+=("$DEPLOYMENT_REGISTRY/tftpboot")
		tftp_refs+=("$(hostname):5000/tftpboot" "localhost/tftpboot")
		local tftp_ref
		for tftp_ref in "${tftp_refs[@]}"; do
			echo "	Trying tftpboot image: $tftp_ref"
			if podman run --privileged --security-opt label=disable -v /var/lib:/tmp/ "$tftp_ref"; then
				echo "	TFTPboot directory generated! Continuing.."
				return 0
			fi
			echo "	ERR:  issue running $tftp_ref, trying next source.."
		done
		echo "	ERR:  all tftpboot sources failed.  Attempting to build tftpboot container image and execute locally.."
		(( retry_count++ ))
		generate_tftpboot "$retry_count"
		return $?
	else
		echo "	Building tftpboot container image and executing.."
		if podman build --tag localhost/tftpboot -f /var/home/wavelet/containerfiles/Containerfile.tftpboot "/var/home/wavelet/containerfiles"; then
			podman run --privileged --security-opt label=disable -v /var/lib:/tmp/ "localhost/tftpboot"
			return 0
		else
			# This cannot be a failable step
			echo "	TFTPboot generation failed!  Attempting again!"
			(( retry_count++ ))
			generate_tftpboot "$retry_count"
			return $?
		fi
	fi
	# Grub aarch64 boot option (just here as placeholder)
	# curl http://ports.ubuntu.com/ubuntu-ports/dists/focal/main/uefi/grub2-arm64/current/grubnetaa64.efi.signed \
	# -o /var/lib/tftpboot/grubnetaa64.efi.signed
}

fedora_gpg_import() {
	# Imports Fedora GPG signing keys for CoreOS image verification.
	# These are the official Fedora release keys used to sign Fedora CoreOS
	# PXE images. The keyring is stored persistently for re-use.
	# If a keyring is bundled on the install media (FULL/offline mode) it is
	# imported from there first, so this works with no internet access.
	local keyring_dir="/var/home/wavelet/config/gpg"
	local keyring="$keyring_dir/fedora-coreos.gpg"
	mkdir -p "$keyring_dir"
	# Check if keyring already has usable keys
	if [[ -f "$keyring" ]] && gpg --no-default-keyring --keyring="$keyring" --list-keys 2>/dev/null | grep -q '^pub'; then
		return 0
	fi
	# Work in a writable tmpdir in all cases: gpg may create lock/scratch files,
	# and the FULL-mode media key sits on a read-only (ro) mount.
	local media_key="$1"
	local tmpdir
	tmpdir="$(mktemp -d)"
	local keyfile="$tmpdir/fedora.gpg"
	if [[ -n "$media_key" && -f "$media_key" ]]; then
		echo "	Using Fedora GPG signing key from install media: $media_key"
		cp -f "$media_key" "$keyfile"
	else
		echo "	Downloading Fedora GPG signing key from fedoraproject.org..."
		if ! curl -fsSL --retry 3 --retry-delay 5 \
			-o "$keyfile" \
			"https://fedoraproject.org/fedora.gpg"; then
			echo "  ERR: Failed to download Fedora GPG key for signature verification!"
			rm -rf "$tmpdir"
			return 1
		fi
	fi
	# Import into keyring format usable by gpgv
	if ! gpg --no-default-keyring --keyring="$keyring" --import "$keyfile" 2>/dev/null; then
		echo "  ERR: Failed to import Fedora GPG key into keyring!"
		rm -rf "$tmpdir"
		return 1
	fi
	rm -rf "$tmpdir"
	echo "  Fedora GPG key imported successfully for CoreOS image verification."
	return 0
}

verify_coreos_signatures() {
	# Verifies downloaded CoreOS PXE images against their detached .sig files
	# using gpgv. Corrupted/mismatched files are removed so the caller can retry.
	# $2 is optional: a Fedora GPG keyring bundled on the install media (FULL mode).
	local verify_dir="$1"
	local media_key="$2"
	local keyring="/var/home/wavelet/config/gpg/fedora-coreos.gpg"
	if [[ ! -f "$keyring" ]] || ! gpg --no-default-keyring --keyring="$keyring" --list-keys 2>/dev/null | grep -q '^pub'; then
		if ! fedora_gpg_import "$media_key"; then
			echo "  ERR: Cannot verify CoreOS image signatures -- Fedora GPG key unavailable."
			echo "  ERR: Supply chain verification disabled for this run."
			return 0
		fi
	fi
	local all_valid=0
	local verified_count=0
	for sigfile in "$verify_dir"/*.sig; do
		[[ -f "$sigfile" ]] || continue
		local datafile="${sigfile%.sig}"
		if [[ ! -f "$datafile" ]]; then
			echo "  WARN: Signature file $(basename "$sigfile") has no matching data file, skipping."
			continue
		fi
		echo "  Verifying signature: $(basename "$datafile")..."
		if gpgv --keyring="$keyring" "$sigfile" "$datafile"; then
			echo "    OK: $(basename "$datafile") -- signature valid."
			(( verified_count++ ))
		else
			echo "    FAIL: $(basename "$datafile") -- signature INVALID! Removing corrupted file."
			# Only removable if the source is writable; FULL mode mounts media read-only.
			if [[ -w "$verify_dir" ]]; then
				rm -f "$datafile" "$sigfile"
			else
				echo "    WARN: $(basename "$datafile") is on read-only media, cannot remove."
			fi
			all_valid=1
		fi
	done
	if [[ "$verified_count" -eq 0 ]] && [[ "$all_valid" -eq 0 ]]; then
		echo "  WARN: No CoreOS .sig files found to verify. Supply chain check skipped."
		echo "  WARN: Falling back to file existence check only."
		return 0
	fi
	if [[ "$all_valid" -ne 0 ]]; then
		echo "  ERR: One or more CoreOS image signature checks FAILED."
		echo "  ERR: Corrupted files removed; re-download will be attempted."
		return 1
	fi
	echo "  All available CoreOS image signatures verified successfully."
	return 0
}

resolve_coreos_installer_image(){
	# Pick a resolvable coreos-installer image.
	# Branch strictly on DEPLOYMENT_MODE: confs like wavelet_homelab.conf set
	# DEPLOYMENT_REGISTRY/DEPLOYMENT_IP even in STANDALONE mode, and inferring
	# LAN from those fields sends us hunting for a deployment server that isn't there.
	local candidates=()
	if [[ "${DEPLOYMENT_MODE:-}" == "FULL" ]]; then
		candidates+=("localhost/coreos-installer:latest")
	elif [[ "${DEPLOYMENT_MODE:-}" == "LAN" ]]; then
		# LAN: the deployment registry is reachable via DEPLOYMENT_IP mapping
		[[ -n "${DEPLOYMENT_REGISTRY:-}" ]] && candidates+=("${DEPLOYMENT_REGISTRY}/coreos-installer:latest")
		candidates+=("$(hostname):5000/coreos-installer:latest")
	else
		# STANDALONE (and unset): pull_registry_images staged the installer image
		# in local storage as quay.io/coreos/coreos-installer:release.  Expose it
		# under localhost/coreos-installer:latest so we never depend on DNS or
		# registry reachability to run the installer.
		local src
		for src in "quay.io/coreos/coreos-installer:release" \
			"$(hostname):5000/coreos-installer:release" \
			"${SVR_IP:-}:5000/coreos-installer:release"; do
			[[ -n "$src" && "$src" != ":5000/coreos-installer:release" ]] || continue
			if podman image exists "$src"; then
				podman tag "$src" "localhost/coreos-installer:latest" 2>/dev/null
				break
			fi
		done
	fi
	candidates+=("$(hostname -f 2>/dev/null)/coreos-installer:latest" "localhost/coreos-installer:latest")
	local ref
	for ref in "${candidates[@]}"; do
		[[ -n "$ref" ]] || continue
		if podman image exists "$ref"; then
			echo "$ref"
			return 0
		fi
	done
	# Nothing local: accept the first candidate and let podman resolve it
	# through registries.conf (IP-based in LAN mode).
	echo "${candidates[0]}"
}

pull_coreos_files() {
	# Acquires all the container layers either pre-built or constructs them locally.
	dir="/var/home/wavelet/setup"
	mkdir -p "/var/home/wavelet/http/pxe"
	# The single source artifact in every mode is the CoreOS live ISO.  Each
	# branch below obtains that one ISO from its source, then we converge on a
	# single "iso extract pxe" step to derive the boot files.
	local iso_path=""
	if [[ "$DEPLOYMENT_MODE" == "FULL" ]]; then
		# All provisioning data lives on the install USB "wavelet-offline" partition
		local media="/mnt/wavelet-offline"
		local media_dev="/dev/disk/by-label/wavelet-offline"
		if [[ ! -e "$media_dev" ]]; then
			echo "  ERR: FULL deployment mode set but no wavelet-offline partition found!"
			echo "  ERR: Ensure the install USB is still plugged in.  Aborting CoreOS image setup."
			return 1
		fi
		mkdir -p "$media"
		if ! mountpoint -q "$media"; then
			if ! mount -o ro "$media_dev" "$media"; then
				echo "  ERR: mount of $media_dev failed!"
				return 1
			else
				echo "	INFO: Media USB offline partition mounted at: $media"
			fi
		fi
		# Verify the bundled CoreOS live ISO against its detached signature,
		# using the Fedora keyring staged on the same media (offline-safe).
		if ! verify_coreos_signatures "$media/iso" "$media/iso/fedora.gpg"; then
			echo "  ERR: CoreOS ISO signature verification failed, aborting."
			umount "$media" 2>/dev/null || true
			return 1
		fi
		local iso
		iso="$(find "$media/iso" -maxdepth 1 -name '*.iso' 2>/dev/null | sort -V | tail -n1)"
		if [[ -z "$iso" ]]; then
			echo "  ERR: No CoreOS live ISO found in $media/iso!"
			umount "$media" 2>/dev/null || true
			return 1
		fi
		echo "	FULL_ISO: using CoreOS live ISO from install media."
		# Copy the ISO into the writable setup dir so the shared extract step can
		# read it (the offline media is mounted read-only).
		iso_path="$dir/$(basename "$iso")"
		cp "$iso" "$iso_path"
	elif [[ "$DEPLOYMENT_MODE" == "LAN" ]]; then
		# We are running a deployment from a deployment server, build_registry.sh stages the
		# ISO into the httpd www root, so we only ever fetch that one file.
		# Never fall through to the internet in LAN mode.  Mode-only check:
		# homelab confs set DEPLOYMENT_IP/DEPLOYMENT_REGISTRY even in STANDALONE.
		if [[ -z "$DEPLOYMENT_IP" ]]; then
			echo "  ERR: LAN deployment mode set but DEPLOYMENT_IP is not defined in wavelet.conf!"
			echo "  ERR: Cannot fetch CoreOS ISO without the LAN httpd server. Aborting."
			return 1
		fi
		# The CA cert is optional
		local curl_tls_opts=()
		if cp "/etc/docker/certs.d/$DEPLOYMENT_IP:5000/ca.crt" "/var/home/wavelet/config/deployment_ca.crt" 2>/dev/null; then
			caCertLocation="/var/home/wavelet/config/deployment_ca.crt"
			curl_tls_opts=(--cacert "$caCertLocation")
		else
			echo "  WARN: no ca.crt for $DEPLOYMENT_IP:5000 found, using -k (LAN-only self-signed cert)."
			curl_tls_opts=(--insecure)
		fi
		HTTPD_SERVER="https://$DEPLOYMENT_IP:8443"
		echo "	Pulling CoreOS live ISO from LAN httpd server: $HTTPD_SERVER"
		# Find the newest live-iso in the httpd root listing.
		local iso_name="" listing="" http_try=0
		while (( http_try < 5 )); do
			http_try=$(( http_try + 1 ))
			if ! listing="$(curl "${curl_tls_opts[@]}" -sf --connect-timeout 10 "$HTTPD_SERVER")"; then
				echo "	WARN: LAN httpd server $HTTPD_SERVER not reachable (attempt $http_try/5), retrying.."
				sleep 10
				continue
			fi
			iso_name="$(printf '%s\n' "$listing" | sed -n 's/.*href="\([^"]*\)".*/\1/p' | grep -E 'fedora-coreos-.*-live-iso\.x86_64\.iso$' | sort -V | tail -n1)"
			if [[ -n "$iso_name" ]]; then
				break
			fi
			echo "	WARN: no live ISO in $HTTPD_SERVER listing (attempt $http_try/5), retrying.."
			sleep 10
		done
		if [[ -z "$iso_name" ]]; then
			echo "  ERR: No CoreOS live ISO found on LAN httpd server $HTTPD_SERVER!"
			return 1
		fi
		echo "	Downloading ISO: $HTTPD_SERVER/$iso_name"
		rm -f "$dir/$iso_name"
		if ! curl "${curl_tls_opts[@]}" -sf -o "$dir/$iso_name" "$HTTPD_SERVER/$iso_name"; then
			echo "  ERR: Failed to download CoreOS live ISO from LAN server!"
			return 1
		fi
		# Fetch the detached signature for the ISO and verify it
		if ! curl "${curl_tls_opts[@]}" -sf -o "$dir/$iso_name.sig" "$HTTPD_SERVER/$iso_name.sig"; then
			rm -f "$dir/$iso_name.sig"
			echo "  WARN: Could not fetch .sig for $iso_name from LAN server."
		fi
		iso_path="$dir/$iso_name"
		# Verify the LAN-downloaded ISO against its detached signature.  Use the
		# Fedora keyring (imported from the config dir, or fetched if absent).
		if [[ -f "$dir/$iso_name.sig" ]]; then
			if ! verify_coreos_signatures "$dir"; then
				echo "  ERR: CoreOS ISO verification failed, clearing download state for retry."
				rm -f "$iso_path" "$iso_path.sig"
				iso_path=""
				return 1
			fi
		else
			echo "  WARN: No .sig for $iso_name, skipping ISO signature verification."
		fi
	else
		echo "	Downloading CoreOS live ISO from internet sources.."
		# This can fail, hence gets it's own function with a retry.
		# We need to "jog" DNS resolution
		ping -c 4 quad9.org
		# Download the ISO (signature verification enabled by default).
		local installer_image
		installer_image="$(resolve_coreos_installer_image)"
		podman run --security-opt label=disable --pull=always --rm -v "$dir":/data -w /data \
			"$installer_image" download -s stable -a x86_64 -p metal -f iso
		iso_path="$(find "$dir" -maxdepth 1 -name 'fedora-coreos-*-live-iso.x86_64.iso' | sort -V | tail -n1)"
	fi
	# Converge: extract the PXE boot files from the ISO we have on hand.
	# coreos-installer is not idempotent here, so clear any stale extracted files.
	rm -f "$dir"/fedora-coreos-*-vmlinuz \
	      "$dir"/fedora-coreos-*-initrd.img \
	      "$dir"/fedora-coreos-*-rootfs.img
	local installer_image
	installer_image="$(resolve_coreos_installer_image)"
	local extract_tmp
	extract_tmp="$(mktemp -d)"
	if podman run --security-opt label=disable --rm \
			-v "$extract_tmp":/data -w /data \
			-v "$dir":/www:ro \
			"$installer_image" iso extract pxe "/www/$(basename "$iso_path")"; then
		# iso extract pxe emits:
		# 	*-live-iso.x86_64-vmlinuz
		# 	*-initrd.img
		# 	*-rootfs.img
		local base
		base="$(basename "$iso_path" .iso)"
		base="${base%-live-iso.x86_64}"   # -> fedora-coreos-<version>
		kernel="$dir/${base}-live-kernel.x86_64"
		rootfs="$dir/${base}-live-rootfs.x86_64.img"
		initrd="$dir/${base}-live-initramfs.x86_64.img"
		mv "$extract_tmp"/${base}-live-iso.x86_64-vmlinuz   "$kernel"
		mv "$extract_tmp"/${base}-live-iso.x86_64-initrd.img "$initrd"
		mv "$extract_tmp"/${base}-live-iso.x86_64-rootfs.img "$rootfs"
		rm -rf "$extract_tmp"
	else
		rm -rf "$extract_tmp"
		echo "  ERR: coreos-installer iso extract pxe failed!"
		kernel=""; rootfs=""; initrd=""
		# Fall through so the retry logic below can re-run.
	fi
	# Check the generated files exist before we publish them.
	if [[ ! -f "$kernel" || ! -f "$rootfs" || ! -f "$initrd" ]]; then
		if [[ "$DEPLOYMENT_MODE" == "STANDALONE" ]] && (( attempt < 9 )); then
			echo "	Files missing! failing and retrying.."
			attempt=$(( attempt + 1 ))
			pull_coreos_files || return 1
		else
			echo "  ERR: CoreOS PXE boot files missing after $(( attempt + 1 )) attempt(s)!"
			echo "  ERR: Without kernel/rootfs/initrd this server cannot PXE boot clients. Aborting."
			return 1
		fi
	fi
	# Serve the PXE files from both the tftp and http roots.
	cp "$kernel" "$rootfs" "$initrd" /var/home/wavelet/http/pxe/ || return 1
	cp "$kernel" "$rootfs" "$initrd" /var/lib/tftpboot/ || return 1
	chown -R wavelet:wavelet "/var/home/wavelet/http/pxe"
	coreosVersion="$(find $dir/*fedora* | head -n 1)"
	coreosVersion="${coreosVersion##*coreos-}"
	coreosVersion="${coreosVersion%%-live*}"
	if [[ -z "$coreosVersion" ]]; then
		echo "  ERR: Could not determine CoreOS version from $dir; aborting."
		return 1
	fi
	echo "Pulled files: kernel=${kernel##*/} rootfs=${rootfs##*/} initrd=${initrd##*/}"
	return 0
}

generate_coreos_image() {
	###
	# OLD METHOD - CoreOS Spinup w/ Ignition resulting in multiple redundant downloads from RPM sources etc.
	#	Advantages		-	Works reliably
	#	Disadvantages	-	requires multiple installation steps
	###
	# Remove custom-initramfs if already exists
	rm -rf /var/home/wavelet/pxe/custom-initramfs.img
	# Obtain the CoreOS live ISO and extract the PXE boot files from it
	# (the unified convergence point for all deployment modes).
	attempt=0
	if ! pull_coreos_files; then
		wv_stage 0xFE "CoreOS PXE files unavailable"
		echo "  ERR: CoreOS files did not pull; PXE service would be non-functional. Aborting."
		return 1
	fi
	if ! cp /var/home/wavelet/config/automated_client_installer.yml ./; then
		echo "  ERR: Could not stage automated_client_installer.yml; decoders cannot image. Aborting."
		return 1
	fi
	if ! butane --pretty ./automated_client_installer.yml --output automated_installer.ign; then
		echo "  ERR: Butane failed to transpile automated_client_installer.yml; decoders cannot image. Aborting."
		return 1
	fi
	cp ./automated_installer.ign /var/home/wavelet/http/ignition/automated_installer.ign || return 1
	cp /usr/local/bin/wavelet_install_client.sh /var/home/wavelet/http/ignition || return 1
	# Customize for PXE boot automation
	# Ref https://coreos.github.io/coreos-installer/customizing-install/
	# DustyMabe to the rescue! https://dustymabe.com/2020/04/04/automating-a-custom-install-of-fedora-coreos/
	# automated_installer.ign is preconfigured by the wavelet_installer during initial setup process
	# Generate filenames and Modify grub2.cfg menu option

	# Copy boot images to both tftp and http server - NOTE /home/wavelet/pxe and /home/wavelet/http/pxe are NOT the same dirs!
	# Copy IP CA Cert so that it is available to the decoders on spinup (this should be changed once we enable HTTPS for apache!)
	# Generate the ignition file for the automated Live Installer, then generate the initial ignition file
	# Files required;
	#		automated_client_installer.yml (FCCT/Butane YML config for initial boot)
	#		automated_coreos_deployment.sh (HDD Detection script)
	#		decoder.ign (should be pre-provisioned from initial setup script prior to installing the server)
	# TODO - https implementation, does Grub even support this?
	configURL="http://$SVR_HOSTNAME:8080/ignition/automated_installer.ign"
	# The boot process now calls an initial coreOS Live image
	# This has an automation process burned in with a custom ignition file.
	# The enrollment and provision passwords are random
	# They are injected into the decoder ignition after the etcd management process has generated core users/roles.
	# Note we don't use HTTPS here as it's unlikely that the UEFI firmware booting this will trust our self-signed certificate,
	# so we leave http enabled
	# Because we are working (very) locally, and not passing secrets at this point, it isn't so much of a big deal.
	coreOShttpEntry="menuentry  'Decoder FCOS V.${coreosVersion} HTTP live boot' --class fedora --class gnu-linux --class gnu --class os {
echo -e '\nLoading CoreOS kernel...'
linuxefi (http,$(hostname):8080)/pxe/${kernel##*/} coreos.live.rootfs_url=http://$SVR_HOSTNAME:8080/pxe/${rootfs##*/} ignition.firstboot ignition.platform.id=metal ignition.config.url=${configURL} systemd.show_status=0
echo 'Loading Fedora CoreOS initial ramdisk...'
initrdefi (http,$(hostname):8080)/pxe/${initrd##*/}
echo 'Booting Fedora CoreOS...'
}"
}

configure_tftpboot(){
    # Generate pxelinux config (for BIOS/legacy)
    cat > "/var/lib/tftpboot/pxelinux.cfg/default" <<-EOF
		DEFAULT pxeboot
		PROMPT 0
		TIMEOUT 150
		LABEL pxeboot
		KERNEL ${kernel##*/}
		INITRD ${initrd##*/},${rootfs##*/}
		APPEND coreos.inst.ignition.config.url=${configURL} systemd.show_status=0
		IPAPPEND 2
	EOF
	# Generate grub.cfg (for UEFI)
	cat > "/var/lib/tftpboot/grub.cfg" <<EOF
function load_video {
    insmod all_video
}
load_video
set gfxpayload=keep
insmod gzio
insmod part_gpt
insmod ext2
insmod chain
insmod regexp
set default=2
set timeout=3
menuentry 'EFI Firmware System Setup' 'uefi-firmware' {
    fwsetup
}
menuentry 'Reboot' {
    reboot
}
${coreOShttpEntry}
# Legacy PXE (Syslinux) fallback
menuentry 'Legacy PXE (Syslinux)' {
    insmod pxelinux
    pxelinux
}
EOF
	# Ensure correct files exist in the tftpboot rootdir
	cp /var/lib/tftpboot/EFI/fedora/{grubx64.efi,grubia32.efi,mmx64.efi,shimx64.efi,shim.efi} /var/lib/tftpboot/
    # Copy configs to HTTP server
    cp /var/lib/tftpboot/grub.cfg "/var/home/wavelet/http/pxe/"
    cp /var/lib/tftpboot/EFI/fedora/{grubx64.efi,grubia32.efi,mmx64.efi,shimx64.efi,shim.efi} "/var/home/wavelet/http/pxe/"
    cp "/var/lib/tftpboot/pxelinux.cfg/default" "/var/home/wavelet/http/pxe/pxelinux.cfg/"
}

generate_wavelet_userspace_services(){
	# Generates the wavelet_build.service, which launches upon UI restart
	file="/home/wavelet/.config/systemd/user/wavelet_build.service"
	local targetFile
	if [[ -f "/var/wavelet_ramfs/wavelet_build.sh" ]]; then
		targetFile="/var/wavelet_ramfs/wavelet_build.sh"
	else
		targetFile="/usr/local/bin/wavelet_build.sh"
	fi
	cat > "$file" <<-EOF
		[Unit]
		Description=Wavelet Initial Setup Service
		After=network-online.target etcd-quadlet.service sway-session.target
		Wants=network-online.target sway-session.target

		[Service]
		Type=oneshot
		ExecStart=${targetFile}

		[Install]
		WantedBy=sway-session.target
	EOF
	chown wavelet:wavelet "$file"; chmod 0644 "$file"
	file="/home/wavelet/.config/systemd/user/wavelet_init.service"
	targetFile=""
	if [[ -f "/var/wavelet_ramfs/wavelet_init.sh" ]]; then
		targetFile="/var/wavelet_ramfs/wavelet_init.sh"
	else
		targetFile="/usr/local/bin/wavelet_init.sh"
	fi
	cat > "$file" <<-EOF
		[Unit]
		Description=Wavelet Initial Start Service
		After=network-online.target etcd-quadlet.service sway-session.target
		Wants=network-online.target sway-session.target

		[Service]
		Type=oneshot
		ExecStart=${targetFile}

		[Install]
		WantedBy=sway-session.target
	EOF
  chown wavelet:wavelet "$file"; chmod 0644 "$file"
}

generate_decoder_ignition(){
	# Generates the decoder ignition with wavelet_decoder_keys.csv
	# Ensure the CA & conf file is available for injection into the decoder.ign
	cp "/etc/ipa/ca.crt" "/var/home/wavelet/config/"
	cp "/etc/wavelet.conf" "/var/home/wavelet/config/"
	# Generate the CA sha256 hash
	caHash="$(sha256sum <"/etc/ipa/ca.crt" | tr -d '[:space:]-')"
	cat > /var/home/wavelet/config/wavelet_decoder_keys.csv <<-EOF
		type,path,mode,overwrite,owner,group,content
		file,/etc/systemd/logind.conf.d/inhibit-suspend.conf,0644,,,[Login]\nHandleLidSwitch=ignore
		file,/etc/zincati/config.d/90-disable-auto-updates.toml,0644,,,[updates]\nenabled = false
		file,/etc/hosts,0664,true,,,127.0.0.1	localhost localhost.localdomain localhost4 localhost4.localdomain4\n::1	localhost localhost.localdomain localhost6 localhost6.localdomain6\n$SVR_IP	$SVR_HOSTNAME	${SVR_HOSTNAME%%.*}
		dir,/home/wavelet/config,0755,,wavelet,wavelet,
		dir,/home/wavelet/.ssh/secrets,0755,,wavelet,wavelet,
		dir,/home/wavelet/.config,0755,,wavelet,wavelet,
		dir,/home/wavelet/.config/systemd,0755,,wavelet,wavelet,
		dir,/home/wavelet/.config/systemd/user,0755,,wavelet,wavelet,
		dir,/home/wavelet/.config/systemd/user/default.target.wants,0755,,wavelet,wavelet,
		dir,/home/wavelet-root/.ssh/secrets,0755,,wavelet-root,wavelet-root,
		dir,/home/wavelet-root/config,0755,,wavelet-root,wavelet-root,
		dir,/etc/systemd/resolved.conf.d,0755,,,root,
		dir,/var/lib/systemd/linger/wavelet,0755,,,root,
		dir,/var/lib/systemd/linger/wavelet-root,0755,,,root,
	EOF
	echo -e "  \nRegenerating decoder.ign with enrollment and provision credentials.."
	sed -i "s|#hostname#|$DOMAIN|g" /var/home/wavelet/config/decoder_custom.yml
	# Add the verification hash
	sed -i "s|wavelet_dc1_caHash|sha256-$caHash|g" /var/home/wavelet/config/decoder_custom.yml
	# Embed the expected SHA512 hash of the wavelet archive.  wavelet_installer_update should alter this value on new git pulls.
	#sed -i "s|#waveletFilesVerificationHash|sha512-$(cat /var/secrets/waveletFiles_sha512.txt)|g" /var/home/wavelet/config/decoder_custom.yml
	butane --pretty --files-dir "/var/home/wavelet/config/" "/var/home/wavelet/config/decoder_custom.yml" \
		--output "/var/home/wavelet/http/ignition/decoder.ign"
	cp "/home/wavelet/config/automated_coreos_deployment.sh" "/var/home/wavelet/http/ignition/"
	chown -R wavelet:wavelet "/var/home/wavelet/http"
}

# ClamAV definition seeding (offline-safe)
CLAMAV_DB_DIR="/var/lib/clamav"
CLAMAV_FILES=(main.cvd daily.cvd bytecode.cvd)
CLAMAV_SEED_AGE_DAYS=9999

clamav_verify_set(){
	# checksum + magic validation of a staged set.
	local dir="$1" f
	for f in sha256sums "${CLAMAV_FILES[@]}"; do
		[[ -s "$dir/$f" ]] || return 1
	done
	(cd "$dir" && sha256sum -c sha256sums >/dev/null 2>&1) || return 1
	for f in "${CLAMAV_FILES[@]}"; do
		[[ "$(head -c 11 "$dir/$f")" == "ClamAV-VDB:" ]] || return 1
	done
	return 0
}

clamav_seed_from_dir(){
	# clamav_seed_from_dir
	local dir="$1" f epoch
	clamav_verify_set "$dir" || { echo "	[clamav] Definition set in $dir failed verification."; return 1; }
	mkdir -p "$CLAMAV_DB_DIR"
	local owner="root" group="root"
	getent passwd clamupdate >/dev/null 2>&1 && { owner="clamupdate"; group="clamupdate"; }
	chown "$owner:$group" "$CLAMAV_DB_DIR"
	chmod 0755 "$CLAMAV_DB_DIR"
	for f in "${CLAMAV_FILES[@]}"; do
		[[ "$dir/$f" == "$CLAMAV_DB_DIR/$f" ]] || install -o "$owner" -g "$group" -m 0644 "$dir/$f" "$CLAMAV_DB_DIR/$f" || return 1
	done
	CLAMAV_SEED_AGE_DAYS=9999
	if [[ -s "$dir/staged_utc" ]]; then
		epoch="$(date -u -d "$(cat "$dir/staged_utc")" +%s 2>/dev/null)"
		[[ -n "$epoch" ]] && CLAMAV_SEED_AGE_DAYS=$(( ( $(date -u +%s) - epoch ) / 86400 ))
	fi
	# Mirror onto our webroot so clients can pull the same set.
	if [[ -d /var/home/wavelet/http ]]; then
		mkdir -p /var/home/wavelet/http/clamav
		for f in sha256sums staged_utc "${CLAMAV_FILES[@]}"; do
			[[ -f "$dir/$f" ]] && cp -f "$dir/$f" /var/home/wavelet/http/clamav/
		done
		chown -R wavelet:wavelet /var/home/wavelet/http/clamav
		chmod 0644 /var/home/wavelet/http/clamav/* 2>/dev/null
		echo "	[clamav] Definitions available to clients at https://${SVR_HOSTNAME:-<server>}:8443/clamav/ (server copy age: ${CLAMAV_SEED_AGE_DAYS}d)."
	fi
	echo "	[clamav] Seeded $(du -sh "$CLAMAV_DB_DIR" | cut -f1) (server copy age: ${CLAMAV_SEED_AGE_DAYS}d)."
	return 0
}

clamav_fetch_set(){
	# pull a staged set from httpd root, verify it, and install
	local base="$1"; shift
	local tls=("$@") tmp f
	echo "	[clamav] Trying $base"
	tmp="$(mktemp -d /tmp/clamav-seed.XXXXXX)" || return 1
	if ! curl "${tls[@]}" -sf --connect-timeout 10 -o "$tmp/sha256sums" "$base/sha256sums"; then
		echo "	[clamav] No staged definition set at $base (no sha256sums manifest)."
		rm -rf "$tmp"
		return 1
	fi
	curl "${tls[@]}" -sf --connect-timeout 10 -o "$tmp/staged_utc" "$base/staged_utc" 2>/dev/null || true
	for f in "${CLAMAV_FILES[@]}"; do
		if ! curl "${tls[@]}" -sf --connect-timeout 60 -o "$tmp/$f" "$base/$f"; then
			echo "	[clamav] Incomplete set at $base (missing $f)."
			rm -rf "$tmp"
			return 1
		fi
	done
	if ! clamav_verify_set "$tmp"; then
		echo "	[clamav] Verification FAILED for set from $base - refusing."
		rm -rf "$tmp"
		return 1
	fi
	clamav_seed_from_dir "$tmp"
	rm -rf "$tmp"
}

seed_clamav_definitions(){
	# STANDALONE: internet is guaranteed here, go straight to the source.
	if [[ "${DEPLOYMENT_MODE:-}" == "STANDALONE" ]]; then
		echo "	[clamav] STANDALONE deployment - pulling definitions directly from database.clamav.net."
		freshclam
		return $?
	fi

	local seeded=0
	# FULL: defs were cached to /var/lib/clamav during first boot
	#    (stage_full_iso_media) because the install USB may be gone by now.
	if [[ "${DEPLOYMENT_MODE:-}" == "FULL" ]] && clamav_seed_from_dir "$CLAMAV_DB_DIR"; then
		seeded=1
	fi
	# LAN: httpd staged by build_registry.sh at DEPLOYMENT_IP
	if (( ! seeded )) && [[ -n "${DEPLOYMENT_IP:-}" ]]; then
		local tls=() ca
		for ca in "/etc/docker/certs.d/${DEPLOYMENT_IP}:5000/ca.crt" \
		          "/var/home/wavelet/config/deployment_ca.crt"; do
			[[ -f "$ca" ]] && { tls=(--cacert "$ca"); break; }
		done
		(( ${#tls[@]} )) || tls=(--insecure)
		clamav_fetch_set "https://${DEPLOYMENT_IP}:8443/clamav" "${tls[@]}" && seeded=1
	fi
	# FALLBACK: try freshclam anyway
	if (( ! seeded )); then
		echo "	[clamav] No usable staged definitions - attempting direct freshclam (only works with internet).."
		if freshclam; then
			echo "	[clamav] freshclam updated definitions successfully."
			return 0
		fi
		echo "	[clamav] ERROR: freshclam failed - host is offline and no staged definitions were available."
		echo "	[clamav] ERROR: clamscan will fail closed (media rejection: SCANNER_UNAVAILABLE) until this is resolved."
		return 1
	fi
	# STALE: Best-effort refresh
	if (( CLAMAV_SEED_AGE_DAYS > ${CLAMAV_STALE_DAYS:-7} )); then
		echo "	[clamav] WARN: server-side definitions are ${CLAMAV_SEED_AGE_DAYS}d old - attempting freshclam refresh."
		freshclam || echo "	[clamav] WARN: freshclam refresh failed (offline?); keeping staged set."
	fi
	return 0
}

coreos_systemd_fix(){
	# Fix AVAHI, otherwise NDI won't function correctly
	# https://www.linuxfromscratch.org/blfs/view/svn/basicnet/avahi.html
	mkdir -p "/var/lib/avahi/services" && mkdir -p "/run/avahi-daemon"
	cat > "/etc/dbus-1/system.d/org.freedesktop.avahi.conf" << EOF
<!DOCTYPE busconfig PUBLIC
		  "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
		  "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <!-- Only root or user avahi can own the Avahi service -->
  <policy user="avahi">
	<allow own="org.freedesktop.Avahi"/>
  </policy>
  <policy user="root">
	<allow own="org.freedesktop.Avahi"/>
  </policy>
  <!-- Allow anyone to invoke methods on Avahi server, except SetHostName -->
  <policy context="default">
	<allow send_destination="org.freedesktop.Avahi"/>
	<allow receive_sender="org.freedesktop.Avahi"/>
	<deny send_destination="org.freedesktop.Avahi"
		  send_interface="org.freedesktop.Avahi.Server" send_member="SetHostName"/>
  </policy>
  <!-- Allow everything, including access to SetHostName to users of the group "adm" -->
  <policy group="adm">
	<allow send_destination="org.freedesktop.Avahi"/>
	<allow receive_sender="org.freedesktop.Avahi"/>
  </policy>
  <policy user="root">
	<allow send_destination="org.freedesktop.Avahi"/>
	<allow receive_sender="org.freedesktop.Avahi"/>
  </policy>
</busconfig>
EOF
	groupadd -fg 84 avahi && useradd -c "Avahi Daemon Owner" -d /run/avahi-daemon -u 84 -g avahi -s /bin/false avahi
	groupadd -fg 86 netdev
	# seems to work after two attempts
	systemctl start avahi-daemon.service
	systemctl restart avahi-daemon.service
	systemctl enable gssproxy.service --now
	# no.wifi is a mode flag, set via configuration
	systemctl enable avahi-daemon
	systemctl enable avahi-daemon.service --now
	echo -e " Dependencies Installation completed..\n"
	systemctl set-default graphical.target
}


wavelet_isolation_prompt(){
    # Opt-out flag in /etc/wavelet.conf (ISO_PROMPT=0)
    local logName="/var/roothome/logs/isolation_prompt.log"
    mkdir -p "$(dirname "$logName")"; touch "$logName"
    if [[ "${UNATTENDED_INSTALL}" != "1" ]]; then
        echo "	ISO_PROMPT=0 set in wavelet.conf, skipping isolation prompt." >> "$logName"
        return 0
    fi
    local timeout="${ISO_PROMPT_TIMEOUT:-600}"
    # Talk directly to the console so the prompt is visible on tty1 even
    # though this script's stdout is redirected to a log.
    {
        echo ""
        echo "================================================================"
        echo "  WAVELET NETWORK ISOLATION CHECKPOINT"
        echo "================================================================"
        echo ""
        echo "  Wavelet is about to start its own DHCP, DNS and identity"
        echo "  services (FreeIPA)."
        echo ""
        echo "  IMPORTANT:  This machine must now be connected to its OWN"
        echo "  isolated switch/network segment - NOT the corporate LAN."
        echo ""
        echo "  If this machine is still plugged into the corporate network,"
        echo "  UNPLUG IT NOW and connect it to the dedicated wavelet switch"
        echo "  or isolated VLAN drop."
        echo ""
        echo "  When ready, type:  UNDERSTAND"
        echo ""
        echo "  (Proceeding automatically in $(( timeout / 60 )) minutes if"
        echo "   no input is received.)"
        echo "================================================================"
    } > /dev/tty1 2>/dev/null || true
    echo "	Isolation prompt displayed on console, waiting up to ${timeout}s for confirmation.." >> "$logName"
    local answer=""
    if read -t "$timeout" -r -p "" answer < /dev/tty1 2>/dev/null; then
        answer="${answer,,}"
    else
        echo "	No input received within ${timeout}s, proceeding automatically." >> "$logName"
        return 0
    fi
    case "$answer" in
        UNDERSTAND)
            echo "	Engineer confirmed network isolation, proceeding with hardening." >> "$logName"
            return 0
            ;;
        n|no)
            echo "	Engineer requested wait - prompting again.." >> "$logName"
            wavelet_isolation_prompt
            ;;
        *)
            echo "	Unrecognized input '$answer', re-prompting.." >> "$logName"
            wavelet_isolation_prompt
            ;;
    esac
}


#####
#
# Main
#
#####


exec >"/var/home/wavelet/logs/services.log" 2>&1

# Set server hostname for network sense.  
sed -i "s|hostnamegoeshere|\"$(hostname)\"|g" "/usr/local/bin/wavelet_network_sense.sh"
mkdir -p "/var/home/wavelet/setup"

if vim --help >/dev/null 2>&1; then
	echo "	Packages are available, Container overlay succeeded, continuing to install dependencies.."
else
	echo "	Required packages are not available, installation has failed!  Please see logs/installer.log to troubleshoot."
	wv_stage 0xFE "Service layer packages missing"
	exit 1
fi

if [[ "$PXE_COMPLETE" == 1 ]]; then
	exit 0
fi

# Console progress display
wv_display_start "wavelet_install_services.service" "/usr/local/bin/wavelet_installer_display.sh"
trap 'wv_display_stop' EXIT
wv_stage 0x21 "Preparing service configuration"

# Enable entropy daemon for quicker CA generation during hardening
# Haveged is installed in the client layer, so is available on all wavelet devices.
# We need to ensure we have an SElinux context here
# REF: https://github.com/fedora-selinux/selinux-policy/issues/3206
# Install pre-compiled haveged SELinux policy module to allow entropyd_t to create files in tmpfs_t
mkdir -p /var/lib/wavelet/selinux
if [[ -f "/var/lib/wavelet/selinux/my-haveged.pp" ]]; then
    semodule -i "/var/lib/wavelet/selinux/my-haveged.pp"
fi
systemctl enable haveged --now

# DesktopVideo SELinux module
if [[ -f "/var/lib/wavelet/selinux/wavelet_desktopvideo.pp" ]]; then
    semodule -i "/var/lib/wavelet/selinux/wavelet_desktopvideo.pp"
fi
if [[ -x /usr/lib64/blackmagic/DesktopVideo/DesktopVideoHelper ]]; then
    restorecon /etc/systemd/system/DesktopVideoHelper.service 2>/dev/null || true
    systemctl enable --now DesktopVideoHelper.service
fi

# Wavelet modules are now preprovisioned on both the server and clients, and processed in the installer script
# So we don't need to handle them here.
# This function is largely inactive now, since the appImage provides its own libraries on pinned versions.
install_ug_depends

echo "	Setting wavelet homedir permissions.."
chmod g+s "/var/home/wavelet"
setfacl -dm u:wavelet:rwx "/var/home/wavelet"
setfacl -dm g:wavelet:rwx "/var/home/wavelet"
setfacl -dm o::rx "/var/home/wavelet"

# We setup etcd core roles from root, since the etcd root pw should be accessible only from that user.
# We need to create logging files for these accounts.
mkdir -p "/var/home/root/logs"
mkdir -p "/var/home/wavelet-root/logs"
chown -R wavelet-root:wavelet-root "/var/home/wavelet-root/"

# Generate TFTPBOOT folder along with appropriate entries for our populated boot options
# We can run this in a parallel subshell as it's independent of the hardening process
(
	echo "	Generating PXE and UEFI/HTTPS Boot infrastructure in subshell.."
	mkdir -p "/var/lib/tftpboot/pxelinux.cfg"
	mkdir -p "/var/home/wavelet/http/pxe/pxelinux.cfg/"
	mkdir -p "/var/home/wavelet/pxe" && cd "/var/home/wavelet/pxe" || exit 1
	mkdir -p "/var/lib/tftpboot"
	chmod +x {/var/home/wavelet/pxe,/var/home/wavelet/http,/var/home/wavelet/http/pxe}
	wv_stage 0x22 "Building PXE boot infrastructure"
	if ! generate_tftpboot; then
		echo "	ERR: TFTPboot generation failed, aborting PXE infrastructure setup."
		exit 1
	fi
	wv_stage 0x23 "Generating CoreOS client image"
	if ! generate_coreos_image; then
		echo "	ERR: CoreOS image generation failed, aborting PXE infrastructure setup."
		exit 1
	fi
	if ! configure_tftpboot; then
		echo "	ERR: TFTPboot configuration failed, aborting PXE infrastructure setup."
		exit 1
	fi
	# We don't need tftp files to be executable, maybe not even writable..
	find "/var/lib/tftpboot" -type f -print0 | xargs -0 chmod 644
	# Restore SElinux contexts or we will get an AVC denial when DHCP attempts to serve tftp requests
	restorecon -Rv "/var/lib/tftpboot" >/dev/null 2>&1
	# Copy EFI files to http pxe
	if ! cp -R /var/lib/tftpboot/* "/var/home/wavelet/http/pxe"; then
		echo "	ERR: Copying EFI files to http pxe failed, aborting PXE infrastructure setup."
		exit 1
	fi
	if ! cp "/etc/wavelet.conf" "/var/home/wavelet/http/ignition/wavelet.conf"; then
		echo "	ERR: Copying wavelet.conf to ignition failed, aborting PXE infrastructure setup."
		exit 1
	fi
	if ! coreos_systemd_fix; then
		echo "	ERR: CoreOS systemd fix failed, aborting PXE infrastructure setup."
		exit 1
	fi
	if ! chown -R wavelet:wavelet "/var/home/wavelet/http"; then
		echo "	ERR: Setting http ownership failed, aborting PXE infrastructure setup."
		exit 1
	fi
	echo "	PXE infrastructure setup completed successfully."
) &
PXE_SUBPID=$!

HARDENING_SUBPID=0
(
	wv_stage 0x24 "Installing security layer"
	# TODO - this is critical and doesn't currently work.  why?
	if [[ ! -f "/var/unattend.flag" ]]; then echo "	Waiting for network isolation confirmation on console (logs in: /var/roothome/logs/isolation_prompt.log).."
		if ! wavelet_isolation_prompt; then
			echo "	ERR: Isolation prompt failed, aborting DC provisioning."
			exit 1
		fi
	fi
	# Setup Domain Controller, PKI and provision service principals
	echo "	Calling hardening module to install security layer in subshell.."
	echo "	logs in: /var/roothome/logs/hardening.log"
	if ! /usr/local/bin/wavelet_install_hardening.sh > /dev/null 2>&1; then
		echo "	ERR: Hardening module failed, aborting DC provisioning."
		exit 1
	fi
	# Enable provision watcher for ETCD user RBAC as well as the domain enrollment watcher for generating our initial domain join OTP.
	if ! machinectl shell wavelet-root@ "$(which bash)" \
		-c "/usr/local/bin/wavelet_configure_radius.sh server"; then
		echo "	ERR: Configuring RADIUS failed."
		exit 1
	fi
	# Reload systemd daemon and reload registry to cut down on trace logspam
	if ! systemctl daemon-reload; then
		echo "	ERR: Systemd daemon-reload failed."
		exit 1
	fi
	if ! systemctl restart registry.service; then
		echo "	ERR: Restarting registry.service failed."
		exit 1
	fi
	# RADIUS seems to have some issues unless manually restarted
	if ! machinectl shell wavelet-root@ "$(which bash)" \
		-c "systemctl --user restart freeradius.service"; then
		echo "	ERR: Restarting freeradius.service failed."
		exit 1
	fi
	if [[ -f "/etc/pki/tls/certs/etcd.crt" ]]; then
		echo "	ETCD Certificate available, continuing to generate ETCD users and roles.."
		if ! etcd_create_roles; then
			echo "	ERR: ETCD roles creation failed."
			exit 1
		fi
	else
		echo "	Etcd cert not available, DC provisioning has encountered a fatal error!"
		echo "	Hardening log is available at:  /var/roothome/logs/"
		echo "	Please also check IPA logs in /var/freeipa-data/var/log/ for more information"
		exit 1
	fi
	if ! machinectl shell wavelet-root@ "$(which bash)" \
		-c "systemctl --user daemon-reload && systemctl --user enable wavelet_provision.service wavelet_enrollment_watcher.service wavelet_deprovision_watcher.service --now"; then
		echo "	ERR: Enabling provision watcher services failed."
		exit 1
	fi
	echo "	DC provisioning completed successfully."
) &
HARDENING_SUBPID=$!

# Wait for PXE subshell to complete and check its status
wait $PXE_SUBPID
PXE_EXIT_STATUS=$?
if [[ "$PXE_EXIT_STATUS" -ne 0 ]]; then
	echo "	ERR: PXE infrastructure setup subshell failed with exit status $PXE_EXIT_STATUS!"
	wv_stage 0xFE "PXE infrastructure setup failed"
	exit 1
fi

# Wait for hardening subshell to complete and check its status
if [[ "$HARDENING_SUBPID" -gt 0 ]]; then
	wait "$HARDENING_SUBPID"
	HARDENING_EXIT_STATUS="$?"
	if [[ $HARDENING_EXIT_STATUS -ne 0 ]]; then
		echo "	ERR: DC provisioning subshell failed with exit status $HARDENING_EXIT_STATUS!"
		wv_stage 0xFE "Security layer provisioning failed"
		exit 1
	fi
fi

wv_stage 0x25 "Completing service configuration"
echo "	Regenerating decoder ignition files and keys.."
if ! generate_decoder_ignition; then
	wv_stage 0xFE "Decoder ignition generation failed"
	echo "  ERR: Decoder ignition generation failed; clients could not image. Aborting."
	exit 1
fi

# These two steps require the subshell processes to have completed
cp "/etc/ipa/ca.crt" "/var/home/wavelet/http/ignition" || {
	wv_stage 0xFE "Decoder ignition generation failed"
	echo "  ERR: Could not stage ca.crt for decoders. Aborting."
	exit 1
}
# MOK certificate, this serves the client machines during their provisioning process.
if [[ -f "/var/lib/blackmagic/MOK.der" ]]; then
	cp "/var/lib/blackmagic/MOK.der" "/var/home/wavelet/http/ignition/"
	sha256sum "/var/home/wavelet/http/ignition/MOK.der" | awk '{print $1}' > "/var/home/wavelet/http/ignition/MOK.der.sha256"
fi

# Set PXE_COMPLETE=1 flag in wavelet.conf only after successful completion
echo "PXE_COMPLETE=1" >> "/etc/wavelet.conf"

# Final permission pass for the webroot folders
chown -R wavelet:wavelet "/var/home/wavelet/"
chown -R wavelet-root:wavelet-root "/var/home/wavelet-root"
chown -R kea:root "/var/lib/tftpboot"
# Add read +traverse
chmod -R a+rX "/var/home/wavelet/http" "/var/home/wavelet/http-php"
chmod a+x "/var/home/wavelet" "/var/home/wavelet/http" "/var/home/wavelet/http/pxe" 2>/dev/null || true
# Files should not be executable
find "/var/home/wavelet/http/" "/var/home/wavelet/http-php/" -type f -print0 | xargs -0 -r chmod 644
# Restore SELinux labels
restorecon -R "/var/home/wavelet/http" "/var/home/wavelet/http-php" "/var/home/wavelet/config" >/dev/null 2>&1 || true
echo -e "	PXE bootable images completed and populated in http serverdir, client provisioning should now be available..\n"
# Clean up
rm -rf "/var/home/wavelet/pxe"

# Generate base layer virus checking and ensure everything is up to date
if ! seed_clamav_definitions; then
    echo "  WARN: ClamAV definition seeding failed - clamscan will fail closed until defs are available."
fi
# Rkhunter doesn't expect proper coreos directories so that might be more problematic here.  The propupd function would be nice, however.

# Generate UltraGrid squashfs dir so we don't need to worry about FUSE for some uses (reflector/hd-rum-translator)
mkdir -p "/usr/local/bin/ultragrid" && cd "/usr/local/bin/ultragrid" || exit 1
/usr/local/bin/UltraGrid.AppImage --appimage-extract >/dev/null
echo "	Extracted AppImage contents available in /usr/local/bin/ultragrid/squashfs-root/"
echo "	to invoke call the AppRun binary from this location or the /var/wavelet_ramfs dir"

# Generate the persistent ramdisk
mkdir -p "/var/wavelet_ramfs"
cat > "/etc/systemd/system/var-wavelet_ramfs.mount" <<-EOF
	[Unit]
	Description=Wavelet system ramdisk (tmpfs) for UltraGrid binaries

	[Mount]
	What=tmpfs
	Where=/var/wavelet_ramfs
	Type=tmpfs
	# Mount options:
	#   size=1G     - cap at 1GiB (1073741824 bytes); tmpfs reports actual used
	#   mode=0755   - directory permissions after mount
	#   defaults    - standard mount options
	#   nosuid      - ignore setuid/setgid bits (security)
	#   nodev       - block creation of device files
	#   noatime     - avoid atime updates (reduces writes)
	Options=size=1G,nosuid,nodev,noatime,mode=0755

	[Install]
	WantedBy=multi-user.target
EOF
# Smaller ramfs mount for the wavelet user (wrapper files)
cat > "/etc/systemd/system/var-home-wavelet-ramfs.mount" <<-EOF
	[Unit]
	Description=Wavelet user ramdisk (tmpfs) for ephemeral scripts

	[Mount]
	What=tmpfs
	Where=/var/home/wavelet/ramfs
	Type=tmpfs
	Options=size=1M,nodev,noatime,mode=0755,uid=1337,gid=1337

	[Install]
	WantedBy=multi-user.target
EOF
cat > "/etc/systemd/system/wavelet_copyfiles.service" <<-EOF
	[Unit]
	Description=Copies binaries from /usr/local/bin to ramdisk
	After=var-wavelet_ramfs.mount
	Wants=var-wavelet_ramfs.mount

	[Service]
	ExecStart=/usr/bin/bash -c 'cp -a /usr/local/bin/* /var/wavelet_ramfs/'

	[Install]
	WantedBy=multi-user.target
EOF
# System-side USB media handling.
cat > "/etc/systemd/system/wavelet-usbmedia@.service" <<-EOF
	[Unit]
	Description=System-side USB media mount for /dev/%i

	[Service]
	Type=oneshot
	RemainAfterExit=no
	# Must outlive the userland processing unit (wavelet_loopmedia@, 900s) or a
	# long scan would be SIGKILLed mid-copy.
	TimeoutStartSec=960
	ExecStart=/usr/local/bin/wavelet_usbmedia.sh mount %i
	# Bounded mount lifetime: always release the stick after processing settles,
	# including failure/timeout/kill paths.  Hostile filesystem images are only
	# engaged by the kernel while actively scanning.
	ExecStopPost=/usr/local/bin/wavelet_usbmedia.sh release %i
EOF
cat > "/etc/systemd/system/wavelet-usbmedia-cleanup@.service" <<-EOF
	[Unit]
	Description=System-side USB media release for /dev/%i

	[Service]
	Type=oneshot
	RemainAfterExit=no
	ExecStart=/usr/local/bin/wavelet_usbmedia.sh cleanup %i
EOF
systemctl daemon-reload
systemctl enable --now var-wavelet_ramfs.mount var-home-wavelet-ramfs.mount wavelet_copyfiles.service

# Generate wavelet_build.service
generate_wavelet_userspace_services

# Enable initramfs
if [[ "${USE_BOOTC:-0}" != "1" ]]; then
	# bootc-era: initramfs is baked into the overlay image
	rpm-ostree initramfs --enable
fi

# Add wavelet user to groups for hw acceleration
usermod -a -G render wavelet
usermod -a -G video wavelet

# Modify the Firefox policies.json
sed -i "s|https://localhost|https://$SVR_HOSTNAME|g" "/etc/firefox/policies/policies.json"

# Remove the wavelet_installer.service arg from the kmscon autologin dropin.
# FCOS45 moves the default terminal from getty/VT to kmscon, so the dropin lives under kmsconvt@tty1.service.d.

# Note we do not daemon-reload here as we care about it getting picked up next boot for the first operational bootcycle.
sed -i 's/^Description=Wait for wavelet packages to install before starting autologin/Description=Login to account automatically/' /etc/systemd/system/kmsconvt@tty1.service.d/autologin-core.conf
sed -i '/^After=wavelet_installer.service$/d' /etc/systemd/system/kmsconvt@tty1.service.d/autologin-core.conf
# enable for next boot
systemctl enable kmsconvt@tty1.service

# Restart kmsconvt@tty1 to reload UI and start userland build process, which will run under the WAVELET user
# Boot 1 injected systemd.show_status=0
# This prevents the systemd job line competing with the progress display
if command -v rpm-ostree >/dev/null 2>&1; then
	rpm-ostree kargs --delete=systemd.show_status=0 >/dev/null 2>&1 || true
else
	sed -i -E 's/ systemd\.show_status=0//' /boot/loader/entries/*.conf 2>/dev/null || true
fi
# Show the completion frame on the console briefly before the terminal switches under it.
wv_stage 0xFF "Installation complete"
sleep 4
systemctl restart kmsconvt@tty1