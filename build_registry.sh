#!/bin/bash
# This sets up our local wavelet server registry
# Then copies all the wavelet stuff to the registry and maintains it as a local cache so we can avoid Gb's of downloads in the lab
#

RED="\033[0;31m"
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
NC="\033[0m"

# FCOS stream.  F45+ is bootc-era.  MUST be passed as the 3rd argument:
# stable | testing | next  (validated in Main, below).
# export FCOS_STREAM

USE_BOOTC="${USE_BOOTC:-1}"

# Max attempts for any single build/pull/push before we give up
MAX_RETRIES="${MAX_RETRIES:-3}"

# ClamAV definition freshness
CVD_FRESH_HOURS="${CVD_FRESH_HOURS:-24}"
# Set FORCE_CVD_UPDATE=1 to bypass the freshness check entirely.
FORCE_CVD_UPDATE="${FORCE_CVD_UPDATE:-0}"

# DeckLink RPM build freshness (default 6 months)
DECKLINK_FRESH_HOURS="${DECKLINK_FRESH_HOURS:-4320}"
# Set FORCE_DECKLINK_BUILD=1 to bypass the freshness check entirely.
FORCE_DECKLINK_BUILD="${FORCE_DECKLINK_BUILD:-0}"

ETCD_SOURCE="quay.io/coreos/etcd:v3.7.2"

fatal_container_error(){
    # STDOUT error
    echo -e "${RED}"
    echo -e "	FATAL: container '$1' could not be $2 after ${MAX_RETRIES} attempts."
    echo -e "	No installation can proceed without it.  Fix the underlying issue"
    echo -e "	(e.g. build log at $waveletdir/logs/build_registry_$1.log) and rerun."
    echo -e "${NC}"
    exit 1
}

retry_container_op(){
    # $1 = operation name (verb), $2 = image target, $3 = function to call, rest = args
    local verb="$1" image="$2" fn="$3"
    shift 3
    local attempt
    for (( attempt=1; attempt <= MAX_RETRIES; attempt++ )); do
        if "$fn" "$@"; then
            return 0
        fi
        if (( attempt < MAX_RETRIES )); then
            echo -e "${YELLOW}	Retrying ($attempt/$MAX_RETRIES) to $verb $image..${NC}"
        fi
    done
    fatal_container_error "$image" "$verb"
}

export_container_image(){
    local imageTarget="$1"
    # Get registry address
    local registry_addr
    registry_addr="${REGISTRY_ADDR:-$(hostname -f)}"
    local registry_url="$registry_addr:5000"
    echo -e "\n	Exporting $imageTarget to registry $registry_url"
    # Stamp a push-time epoch into the image annotations for freshness checks
    if podman image exists "localhost/$imageTarget"; then
        buildah config --annotation "wavelet.pushed=$(date +%s)" "localhost/$imageTarget" 2>/dev/null || \
            echo "		(note: could not stamp push-time annotation)"
    fi
    # Tag and push
    if podman tag "localhost/$imageTarget" "$registry_addr/$imageTarget:latest"; then
        if podman push --format oci "localhost/$imageTarget" "$registry_url/$imageTarget:latest"; then
            echo -e "${GREEN}		Successfully pushed $imageTarget${NC}"
            # Remove local localhost/ image to avoid doubling storage in local podman storage
            # since the registry now holds the image
            podman rmi "localhost/$imageTarget" >/dev/null 2>&1
            return 0
        else
            echo -e "${RED}		Failed to push $imageTarget${NC}"
            return 1
        fi
    else
        echo -e "${RED}		Failed to tag $imageTarget${NC}"
        return 1
    fi
}

pull_from_registry(){
    # Ensure the LAN registry's copy of $imageTarget also exists in the LOCAL podman store.
    local imageTarget="$1"
    local registry_addr
    registry_addr="${REGISTRY_ADDR:-$(hostname -f)}"
    local registry_url="$registry_addr:5000"
    local ref="localhost/$imageTarget"
    local local_digest reg_digest
    local_digest="$(podman image inspect --format '{{index .Digest}}' "$ref" 2>/dev/null)"
    # Resolve the registry's current digest for the tag (OCI manifest first, docker fallback).
    reg_digest="$(curl -skI -H "Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
        "https://${registry_url}/v2/${imageTarget}/manifests/latest" 2>/dev/null \
        | awk 'tolower($1)=="docker-content-digest:"{print $2}' | tr -d '\r')"

    if [[ -n "$local_digest" && "$local_digest" == "$reg_digest" ]]; then
        echo -e "${GREEN}	$imageTarget already in sync with registry (digest $local_digest).${NC}"
        return 0
    fi
    echo "	Pulling $imageTarget from registry into local podman store.."
    if podman pull --tls-verify=false "$registry_url/$imageTarget:latest" >> "$waveletdir/logs/build_registry_$imageTarget.log" 2>&1; then
        podman tag "$registry_url/$imageTarget:latest" "$ref"
        return 0
    fi
    echo -e "${RED}		Failed to pull $imageTarget from registry.${NC}"
    retry_container_op "build" "$imageTarget" build_container_image "$imageTarget" "$containerFile" "$env"
    return 1
}

rebuild_container_image(){
    # Ensure $imageTarget in the LAN registry.  We use this to generate a FULL ISO + in LAN deployment mode.
    # To save drive space, local storage should contain working copies only.
    # Not applicable to STANDALONE mode deployment
    local imageTarget="$1"
    local containerFile="$2"
    local env="$3"
    if [[ "${FORCE_BUILD:-0}" == "1" ]]; then
        retry_container_op "build" "$imageTarget" build_container_image "$imageTarget" "$containerFile" "$env"
        return $?
    fi
    local registry_addr
    registry_addr="${REGISTRY_ADDR:-$(hostname -f)}"
    local registry_url="$registry_addr:5000"
    local ref="localhost/$imageTarget"

    local local_digest local_pushed local_exists=0
    if podman image inspect "$ref" >/dev/null 2>&1; then
        local_exists=1
        local_digest="$(podman image inspect --format '{{index .Digest}}' "$ref" 2>/dev/null)"
        local_pushed="$(podman image inspect --format '{{index .Annotations "wavelet.pushed"}}' "$ref" 2>/dev/null)"
    fi
    local manifest reg_digest reg_pushed reg_exists=0
    manifest="$(curl -sk -H "Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
        "https://${registry_url}/v2/${imageTarget}/manifests/latest" 2>/dev/null)"
    if echo "$manifest" | grep -q "schemaVersion"; then
        reg_exists=1
        reg_pushed="$(echo "$manifest" | jq -r '.annotations["wavelet.pushed"] // empty' 2>/dev/null)"
        # Resolve the registry's actual digest for the tag.
        reg_digest="$(curl -skI -H "Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
            "https://${registry_url}/v2/${imageTarget}/manifests/latest" 2>/dev/null \
            | awk 'tolower($1)=="docker-content-digest:"{print $2}' | tr -d '\r')"
    fi
    # Neither copy exists anywhere -> must build from scratch.
    if (( ! local_exists && ! reg_exists )); then
        echo -e "	$imageTarget not found locally or in registry; building."
        retry_container_op "build" "$imageTarget" build_container_image "$imageTarget" "$containerFile" "$env"
        return $?
    fi
    # Local-only: we built/pulled it here but never pushed -> newest wins, export it.
    if (( local_exists && ! reg_exists )); then
        echo -e "${GREEN}	$imageTarget exists locally only; pushing to registry.${NC}"
        retry_container_op "push" "$imageTarget" export_container_image "$imageTarget"
        return $?
    fi
}

build_container_image(){
    local imageTarget="$1"
    local containerFile="$2"
    local env="$3"
    # Prepare --env arguments
    local podman_env_args=()
    if [[ -n "$env" ]]; then
        for e in $env; do
            podman_env_args+=("--env" "$e")
        done
    fi
    echo -e "\n	Building container: $imageTarget"
    local registry_addr="${REGISTRY_ADDR:-$(hostname -f)}"
    build_args+=("--build-arg" "REGISTRY=$registry_addr:5000")
    # Consumed only by Containerfile.decklink
    local layer_mode="rpm-ostree"
    (( USE_BOOTC )) && layer_mode="bootc"
    build_args+=("--build-arg" "OVERLAY_SUFFIX=${OVERLAY_SUFFIX:-}")
    build_args+=("--build-arg" "BASE_TAG=coreos_overlay_client${OVERLAY_SUFFIX:-}")
    build_args+=("--build-arg" "LAYER_MODE=$layer_mode")
    if podman build -t "localhost/$imageTarget" \
    	--network=host \
        "${podman_env_args[@]}" \
        "${build_args[@]}" \
        -v="$waveletdir/webfiles/root/home/wavelet/containerfiles:/mount:z" \
        -f "$waveletdir/webfiles/root/home/wavelet/containerfiles/$containerFile" \
        "$waveletdir/webfiles/root/home/wavelet/containerfiles" \
        >> "$waveletdir/logs/build_registry_$imageTarget.log" 2>&1; then
        echo -e "$GREEN	Built $imageTarget successfully${NC}"
        # Export to registry
        export_container_image "$imageTarget"
        return $?
    else
        echo -e "${RED}		Failed to build $imageTarget${NC}"
        return 1
    fi
    unset build_args
}

pull_registry_images(){
	# Sets vars for appropriate package sources and places them in the wavelet server's local registry
	local registry_addr
	registry_addr="$(hostname -f)"
	local registry_url="$registry_addr:5000"
	podman image prune -f >/dev/null 2>&1
#	podman untag "localhost/$imageTarget"
	sourceList=()
  	sourceList+=("$ETCD_SOURCE")
	sourceList+=("quay.io/coreos/coreos-installer:release")
	sourceList+=("registry.fedoraproject.org/fedora:latest")
	sourceList+=("docker.io/library/nginx:alpine")
	# php:fpm currently has issues, locking to specific version 8.2
	# pecl depreciated, uses PIE now, however other build issues re; PIE
	sourceList+=("docker.io/library/php:8.2-fpm")
	sourceList+=("docker.io/redis:latest")
	sourceList+=("docker.io/library/httpd")
	sourceList+=("docker.io/library/registry")
	sourceList+=("quay.io/freeipa/freeipa-server:fedora-45")
	# Work through our container image list, pull and tag to wavelet server registry
	for source in "${sourceList[@]}"; do
		sourceShort="${source##*/}"
		sourceName="${sourceShort%%:*}"
		echo "	Processing container base image: ${source%%:*}"
		podman pull "$source"
		podman tag "$sourceShort" "localhost/${sourceName}" >> "$waveletdir/logs/build_registry.log"
		export_container_image "$sourceName"
	done
}

generate_self_signed_certs(){
	# Generate self-signed CA and server certificates for the deployment server
	echo "	Generating self-signed CA and server certificates for HTTPD..."
	mkdir -p "$HOME/.config/var/ssl/certs"
	mkdir -p "$HOME/.config/var/ssl/private"
	# Generate CA private key and certificate
	openssl genrsa -out "$HOME/.config/var/ssl/private/ca.key" 2048 2>/dev/null
	openssl req -x509 -new -nodes -key "$HOME/.config/var/ssl/private/ca.key" \
		-sha256 -days 3650 -out "$HOME/.config/var/ssl/certs/ca.crt" \
		-subj "/C=US/ST=State/L=City/O=Wavelet/OU=Deployment/CN=Wavelet Deployment CA" 2>/dev/null
	# Generate server private key and certificate signing request
	openssl genrsa -out "$HOME/.config/var/ssl/private/server.key" 2048 2>/dev/null
	local server_host="$(hostname)"
	# Determine server IP address for SAN (fallback to 192.168.1.252 if not available)
	if [[ -z "$ip" ]]; then
		ip=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | grep -v '127.0.0.1' | head -n 1)
	fi
	if [[ -z "$ip" ]]; then
		ip="192.168.1.252"
	fi
	openssl req -new -key "$HOME/.config/var/ssl/private/server.key" \
		-out "$HOME/.config/var/ssl/private/server.csr" \
		-subj "/C=US/ST=State/L=City/O=Wavelet/OU=Deployment/CN=${server_host}" 2>/dev/null
	# Create extensions file for server certificate with DNS and IP SANs
	# This allows us to support ignition where DNS isn't yet available in the deployment environment
	cat > "$HOME/.config/var/ssl/private/server.ext" <<-EOF
		[ v3_ext ]
		subjectAltName = DNS:${server_host},IP:${ip}
		basicConstraints = CA:FALSE
		keyUsage = digitalSignature, keyEncipherment
		extendedKeyUsage = serverAuth
	EOF
	# Generate server certificate signed by our CA
	openssl x509 -req -in "$HOME/.config/var/ssl/private/server.csr" \
		-CA "$HOME/.config/var/ssl/certs/ca.crt" -CAkey "$HOME/.config/var/ssl/private/ca.key" \
		-CAcreateserial -out "$HOME/.config/var/ssl/certs/server.crt" -days 3650 -sha256 \
		-extfile "$HOME/.config/var/ssl/private/server.ext" -extensions v3_ext 2>/dev/null
	# Ensure CA.crt is available via this httpd server as a file
	# It is injected to the server ignition as a local file by install_wavelet_server.sh
	mkdir -p "$HOME/.config/var/www/ssl"
	cp "$HOME/.config/var/ssl/certs/ca.crt" "$HOME/.config/var/www/ssl/ca.crt"
	echo -e "	Certificates generated successfully:"
	echo -e "	CA Certificate: $HOME/.config/var/ssl/certs/ca.crt"
	echo -e "	Server Certificate: $HOME/.config/var/ssl/certs/server.crt"
	echo -e "	Server Private Key: $HOME/.config/var/ssl/private/server.key"
}

verify_coreos_iso(){
	# Verify the Fedora CoreOS live ISO against the detached signature (.sig)
	local iso="$1"
	local www_dir="$2"
	local sig="$iso.sig"

	if [[ ! -f "$sig" ]]; then
		echo -e "${RED}	No signature file $sig found for $(basename "$iso"), refusing to serve an unverified ISO!${NC}"
		return 1
	fi
	local fedora_keyring
	fedora_keyring="$(get_fedora_keyring)" || {
		echo -e "${RED}	Failed to obtain the Fedora GPG keyring for ISO verification.${NC}"
		return 1
	}
	# Verify the detached signature against the ISO.  A good signature from the Fedora release key is required
	echo "	Verifying $(basename "$iso") signature against the Fedora release key.."
	if ! gpg --verify "$sig" "$iso" 2>&1 | grep -q "Good signature"; then
		echo -e "${RED}	FAILED: signature verification for $(basename "$iso") did not report a good signature.${NC}"
		return 1
	fi
	echo -e "${GREEN}	Signature verified OK for $(basename "$iso") (key: $(gpg --verify "$sig" "$iso" 2>&1 | grep -oP 'from "\K[^"]+' | head -n1)).${NC}"
	return 0
}

get_fedora_keyring(){
	# Ensure the Fedora GPG keyring file is present and print its path.
	local fedora_keyring="$HOME/.config/var/ssl/fedora.gpg"
	if [[ ! -f "$fedora_keyring" ]]; then
		mkdir -p "$HOME/.config/var/ssl"
		if ! curl -fsSL "https://fedoraproject.org/fedora.gpg" -o "$fedora_keyring"; then
			return 1
		fi
	fi
	echo "$fedora_keyring"
	return 0
}

is_valid_ultragrid_appimage(){
	local file="$1"
	[[ -f "$file" ]] || return 1
	# Check that this is an appropriate executable
	[[ "$(head -c 4 "$file" 2>/dev/null)" == "$(printf '\x7fELF')" ]] || return 1
	# Test UltraGrid for > ~150mb size, sometimes wget can produce a 9 byte file and break everything.
	local size
	size="$(stat -c %s "$file" 2>/dev/null || stat -f %z "$file" 2>/dev/null)"
	[[ -n "$size" ]] && (( size >= 50000000 )) || return 1
	return 0
}

configure_httpd(){
  # Spins up an HTTPD server which will provide the coreos images
	echo "	Generating Apache Podman container and systemd service file"
	mkdir -p "$HOME/.config/var/www"
	mkdir -p "$HOME/.config/var/lib/httpd"
	cat > "$HOME/.config/var/lib/httpd/httpd.conf" << EOF
# minimized apache server config for local cache server
ServerRoot "/usr/local/apache2"
Listen 8080
LoadModule mpm_event_module modules/mod_mpm_event.so
LoadModule authn_file_module modules/mod_authn_file.so
LoadModule authn_core_module modules/mod_authn_core.so
LoadModule authz_host_module modules/mod_authz_host.so
LoadModule authz_groupfile_module modules/mod_authz_groupfile.so
LoadModule authz_user_module modules/mod_authz_user.so
LoadModule authz_core_module modules/mod_authz_core.so
LoadModule access_compat_module modules/mod_access_compat.so
LoadModule auth_basic_module modules/mod_auth_basic.so
LoadModule cache_module modules/mod_cache.so
LoadModule cache_disk_module modules/mod_cache_disk.so
LoadModule cache_socache_module modules/mod_cache_socache.so
LoadModule socache_shmcb_module modules/mod_socache_shmcb.so
LoadModule reqtimeout_module modules/mod_reqtimeout.so
LoadModule filter_module modules/mod_filter.so
LoadModule mime_module modules/mod_mime.so
LoadModule log_config_module modules/mod_log_config.so
LoadModule env_module modules/mod_env.so
LoadModule headers_module modules/mod_headers.so
LoadModule setenvif_module modules/mod_setenvif.so
LoadModule version_module modules/mod_version.so
LoadModule ssl_module modules/mod_ssl.so
LoadModule http2_module modules/mod_http2.so
LoadModule unixd_module modules/mod_unixd.so
LoadModule status_module modules/mod_status.so
LoadModule autoindex_module modules/mod_autoindex.so
LoadModule dir_module modules/mod_dir.so
LoadModule alias_module modules/mod_alias.so
LoadModule rewrite_module modules/mod_rewrite.so

<IfModule unixd_module>
User www-data
Group www-data
</IfModule>

ServerAdmin you@example.com
ServerName localhost

Protocols h2c http/1.1
H2Upgrade on
H2Push on
H2PushPriority * after
<IfModule mpm_event_module>
    StartServers             3
    MinSpareThreads         25
    MaxSpareThreads         75
    ThreadsPerChild         25
    MaxRequestWorkers      150
    MaxConnectionsPerChild   0
</IfModule>

<IfModule cache_module>
    CacheIgnoreNoLastMod On
    CacheDirLevels       2
    CacheDirLength       2
</IfModule>

<Directory />
    AllowOverride none
    Require all denied
</Directory>

DocumentRoot "/usr/local/apache2/htdocs"
<Directory "/usr/local/apache2/htdocs">
    Options Indexes FollowSymLinks
    AllowOverride None
    Require all granted
</Directory>

<IfModule dir_module>
    DirectoryIndex index.html
</IfModule>

<Files ".ht*">
    Require all denied
</Files>
ErrorLog /proc/self/fd/2
LogLevel warn

<IfModule log_config_module>
    LogFormat "%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-Agent}i\"" combined
    LogFormat "%h %l %u %t \"%r\" %>s %b" common
    <IfModule logio_module>
      LogFormat "%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-Agent}i\" %I %O" combinedio
    </IfModule>
    CustomLog /proc/self/fd/1 common
</IfModule>

<IfModule alias_module>
    ScriptAlias /cgi-bin/ "/usr/local/apache2/cgi-bin/"
</IfModule>

<Directory "/usr/local/apache2/cgi-bin">
    AllowOverride None
    Options None
    Require all granted
</Directory>

<IfModule headers_module>
    RequestHeader unset Proxy early
</IfModule>

<IfModule mime_module>
    TypesConfig conf/mime.types
    AddType application/x-compress .Z
    AddType application/x-gzip .gz .tgz
</IfModule>
MaxRanges unlimited
EnableMMAP on
EnableSendfile on
# Configure mod_proxy_html to understand HTML4/XHTML1
<IfModule proxy_html_module>
Include conf/extra/proxy-html.conf
</IfModule>

# Secure (SSL/TLS) connections
SSLRandomSeed startup file:/dev/urandom 512
Listen 8443 https
SSLCipherSuite HIGH:MEDIUM:!SSLv3:!kRSA
SSLProxyCipherSuite HIGH:MEDIUM:!SSLv3:!kRSA
SSLHonorCipherOrder on
SSLProtocol all -SSLv3
SSLProxyProtocol all -SSLv3
SSLPassPhraseDialog  builtin
SSLSessionCache        "shmcb:/usr/local/apache2/logs/ssl_scache(512000)"
SSLSessionCacheTimeout  300
SSLEngine on
SSLCertificateFile "/etc/pki/tls/certs/server.crt"
SSLCertificateKeyFile "/etc/pki/tls/private/server.key"
SSLCertificateChainFile "/etc/pki/tls/certs/ca.crt"
EOF
	podman pull docker.io/library/httpd:latest
	cat > "$HOME/.config/containers/systemd/httpd.container" <<-EOF
		[Unit]
		Description=HTTPD Quadlet
		After=local-fs.target

		[Container]
		ContainerName=httpd
		Image=httpd:latest
		Network=host
		Volume=%h/.config/var/www:/usr/local/apache2/htdocs:ro,z
		Volume=%h/.config/var/lib/httpd/httpd.conf:/usr/local/apache2/conf/httpd.conf:ro,z
		Volume=%h/.config/var/ssl/certs/server.crt:/etc/pki/tls/certs/server.crt:ro,z
		Volume=%h/.config/var/ssl/private/server.key:/etc/pki/tls/private/server.key:ro,z
		Volume=%h/.config/var/ssl/certs/ca.crt:/etc/pki/tls/certs/ca.crt:ro,z
		Tmpfs=/run
		Tmpfs=/tmp
		Exec=httpd-foreground

		[Service]
		Restart=always
		RestartSec=5

		[Install]
		# Start by default on boot
		WantedBy=default.target
	EOF
	echo -e "\n	Apache Podman container generated, service has been enabled in systemd, starting service now..\n"
	# Note we don't specify a firewall zone here, but could add detection logic?
	podman pull docker.io/library/httpd:latest
	systemctl --user daemon-reload; systemctl --user restart httpd.service
	# We can use this to generate some of our wavelet files and deploy them from a local httpd server instead of internet.
	echo "Test" > "$HOME/.config/var/www/test.txt"
	sleep 2
	# Do a curl test here to ensure we have expected output
	cmd="$(curl -k "https://$(hostname):8443/test.txt" 2>/dev/null)"
	if [[ "$cmd" == "Test" ]]; then
		echo "	Hostname Test successful, HTTPD server is running!"
	else
		echo "	HTTPD server is not functional, check container and firewall settings!"
		exit 1
	fi
	cmd="$(curl -k "https://${ip}:8443/test.txt" 2>/dev/null)"
	if [[ "$cmd" == "Test" ]]; then
		echo "	IP SAN HTTPD Test successful"
	else
		echo "	HTTPD server is not functional with IP address, TLS connections using anything other than hostname may fail!"
	fi
	echo "	Downloading UltraGrid AppImages (patched Continuous, and current targeted upstream release)"
	local ug_cont="$HOME/.config/var/www/UltraGrid-continuous-x86_64.AppImage"
	if ! is_valid_ultragrid_appimage "$ug_cont"; then
		# No valid cached copy.  Only download if the remote is actually good.
		local ug_tmp="$ug_cont.tmp"
		curl -fsSL --max-time 300 -o "$ug_tmp" \
			https://github.com/armelvil/UltraGrid/releases/download/continuous/UltraGrid-continuous-x86_64.AppImage && \
			is_valid_ultragrid_appimage "$ug_tmp" && {
				mv -f "$ug_tmp" "$ug_cont"
				chmod +x "$ug_cont"
				echo -e "${GREEN}	Downloaded valid UltraGrid continuous AppImage.${NC}"
			} || {
				rm -f "$ug_tmp"
				echo -e "${RED}	UltraGrid continuous build not available (no published release); skipped.${NC}"
			}
	else
		echo -e "${GREEN}	Keeping existing valid UltraGrid continuous AppImage (remote has no published release).${NC}"
	fi
	wget -nc -P "$HOME/.config/var/www" https://github.com/CESNET/UltraGrid/releases/download/v1.10.1/UltraGrid-1.10.1-x86_64.AppImage
	# The install media must match the target stream passed as the 3rd arg.
	# The PXE boot set (kernel/initrd/rootfs) derived from the ISO uses the official sig files,
	# the extracted artefacts are byte-identical.
	REGISTRY_REF="quay.io/coreos/coreos-installer:latest"
	local fcos_stream="$FCOS_STREAM"
	local www_dir="$HOME/.config/var/www"
	local iso
	# Download the baremetal ISO (needed for the initial install media).
	podman run --security-opt label=disable \
		--pull=always \
		--rm \
		-v "$www_dir":/data -w /data \
		"$REGISTRY_REF" download -s "$fcos_stream" -a x86_64 -p metal -f iso
	local stream_iso_url
	stream_iso_url="$(curl -s "https://builds.coreos.fedoraproject.org/streams/${fcos_stream}.json" \
		| jq -r '.architectures.x86_64.artifacts.metal.formats.iso.disk.location')"
	if [[ -z "$stream_iso_url" ]]; then
		echo -e "${RED}	Could not resolve current ${fcos_stream} ISO URL from stream metadata!${NC}"
		return 1
	fi
	iso="$www_dir/$(basename "$stream_iso_url")"
	if [[ ! -f "$iso" ]]; then
		echo -e "${RED}	Expected ISO not found after download: $iso${NC}"
		return 1
	fi
	# Verify the ISO against its detached signature before we derive the PXE files.
	# or missing signature.
	if ! verify_coreos_iso "$iso" "$www_dir"; then
		return 1
	fi
	echo "	Deriving CoreOS PXE boot files from $(basename "$iso").."
	local extract_dir
	extract_dir="$(mktemp -d)"
	if podman run --security-opt label=disable --rm \
			-v "$extract_dir":/data -w /data \
			-v "$www_dir":/www:ro \
			"$REGISTRY_REF" iso extract pxe "/www/$(basename "$iso")"; then
		local base
		base="$(basename "$iso" .iso)"
		base="${base%-live-iso.x86_64}"   # -> fedora-coreos-<version>
		mv "$extract_dir"/${base}-live-iso.x86_64-vmlinuz \
		   "$www_dir/${base}-live-kernel.x86_64"
		mv "$extract_dir"/${base}-live-iso.x86_64-initrd.img \
		   "$www_dir/${base}-live-initramfs.x86_64.img"
		mv "$extract_dir"/${base}-live-iso.x86_64-rootfs.img \
		   "$www_dir/${base}-live-rootfs.x86_64.img"
		rm -rf "$extract_dir"
		echo "	Fetching detached .sig files for the derived PXE boot files.."
		local fedora_keyring
		fedora_keyring="$(get_fedora_keyring)" || {
			echo -e "${RED}	Failed to obtain the Fedora GPG keyring for PXE .sig verification.${NC}"
			return 1
		}
		local sig_urls
		sig_urls="$(curl -s "https://builds.coreos.fedoraproject.org/streams/${fcos_stream}.json" \
			| jq -r '.architectures.x86_64.artifacts.metal.formats.pxe | to_entries[] | .value.signature')"
		if [[ -z "$sig_urls" ]]; then
			echo -e "${RED}	Could not read PXE .sig URLs from stream metadata for ${fcos_stream}!${NC}"
			return 1
		fi
		local sig_url
		local expected_name
		while IFS= read -r sig_url; do
			expected_name="$(basename "$sig_url" .sig)"
			if [[ "$expected_name" != "${base}-live-kernel.x86_64" \
			   && "$expected_name" != "${base}-live-initramfs.x86_64.img" \
			   && "$expected_name" != "${base}-live-rootfs.x86_64.img" ]]; then
				echo -e "	Skipping .sig for $expected_name: version does not match derived base ${base}."
				continue
			fi
			# Download the sig and verify it matches the derived file (gpgv).
			if ! curl -fsSL "$sig_url" -o "$www_dir/$expected_name.sig"; then
				echo -e "${RED}	Failed to download .sig $sig_url${NC}"
				return 1
			fi
			if ! gpgv --keyring="$fedora_keyring" "$www_dir/$expected_name.sig" "$www_dir/$expected_name" >/dev/null 2>&1; then
				echo -e "${RED}	Downloaded .sig for $expected_name does NOT verify against the derived file!${NC}"
				return 1
			fi
			echo -e "${GREEN}	OK: ${expected_name}.sig verified for derived $expected_name.${NC}"
		done <<< "$sig_urls"
		echo -e "${GREEN}	Derived PXE boot files (with .sig) from ISO into $www_dir.${NC}"
	else
		echo -e "${RED}	Failed to derive PXE boot files from ISO!${NC}"
		rm -rf "$extract_dir"
		return 1
	fi
	local stream_base
	stream_base="$(basename "$iso" .iso)"
	stream_base="${stream_base%-live-iso.x86_64}"   # -> fedora-coreos-<version>
	echo "	Pruning stale cached CoreOS images (keeping ${stream_base}).."
	pruned=0
	local f
	for f in "$www_dir"/fedora-coreos-*-live-*; do
		[[ -e "$f" ]] || continue
		# Keep files that belong to the current stream's base version.
		if [[ "$(basename "$f")" == "${stream_base}"-live-* ]]; then
			continue
		fi
		rm -f "$f" "${f}.sig"
		pruned=1
	done
	if (( pruned )); then
		echo -e "${GREEN}	Removed stale CoreOS image files; only ${stream_base} remains cached.${NC}"
	fi
}

get_registry_reference(){
	local image_name="$1"
	local registry_addr="${REGISTRY_ADDR:-$(hostname -f)}"
	# Try registry address first
	output="$(curl -sk https://$(hostname -f):5000/v2/_catalog | jq)"
	echo -e "	Available registry images:\n$output"
	if [[ "$output" != *"coreos-installer"* ]]; then
		echo "$(hostname -f):5000/$image_name"
	else
		echo "$(hostname -f):5000/$image_name"
	fi
}

get_registry_for_push(){
    local registry_addr
	# Use hostname command to get proper hostname
	registry_addr="$(hostname)"
	# Fallback to non lo if hostname fails
	if ! ping -c 1 "$registry_addr" &>/dev/null; then
		registry_addr="$(hostname -I | awk '{print $1}')"
	fi
    # Quick connectivity test
	if curl -sk -q "https://$(hostname -f):5000/v2"; then
		echo -e "${GREEN}	Registry running and responding to curl!${NC}"
		hostname -f
		return 0
	else
		echo -e "${RED}	Registry not responding, restarting and trying again..${NC}"
		systemctl --user restart registry.service
		sleep 2
		configure_registry
	fi
}

build_ffmpeg_rpm(){
    local ffmpeg_dir="$waveletdir/webfiles/root/home/wavelet/containerfiles"
    local output_dir="$HOME/.config/var/www/rpms"
    local containerfile="Containerfile.build-ffmpeg-$ffmpeg_version"
    # Bootc pathway (>=F45): build against the matching Fedora release so the
    # RPMs land as fc45+ and the bootc overlay COPY globs resolve.
    if (( USE_BOOTC )); then
        containerfile="${containerfile}-fc${FCOS_VERSION}"
    fi
    local image_name="ffmpeg-builder"
    echo -e "\n${GREEN}Building FFmpeg $ffmpeg_version RPM...${NC}"
    mkdir -p "$output_dir"
    # Build the builder image
    #         --security-opt label=disable \
    if ! podman build \
        -t "localhost/$image_name" \
        -f "$ffmpeg_dir/$containerfile" \
        "$ffmpeg_dir" \
        >> "$waveletdir/logs/build_registry_ffmpeg.log" 2>&1; then
        echo -e "${RED}Failed to build FFmpeg builder image — check build_registry_ffmpeg.log${NC}"
        return 1
    fi
    # The containerfile already copies RPMs to /output/rpms inside the image.
    # Create a container from the image, copy the /output/rpms directory to the host, then remove the container.
    local container_name="ffmpeg-builder-run"
    if ! podman create --name "$container_name" --security-opt label=disable "localhost/$image_name" >> "$waveletdir/logs/build_registry_ffmpeg.log" 2>&1; then
        echo -e "${RED}Failed to create FFmpeg builder container — check build_registry_ffmpeg.log${NC}"
        podman rmi -f "localhost/$image_name" >/dev/null 2>&1 || true
        return 1
    fi
    if ! podman cp "$container_name:/output/rpms/." "$output_dir" >> "$waveletdir/logs/build_registry_ffmpeg.log" 2>&1; then
        echo -e "${RED}Failed to copy FFmpeg RPMs from container — check build_registry_ffmpeg.log${NC}"
        podman rm -f "$container_name" >/dev/null 2>&1
        podman rmi -f "localhost/$image_name" >/dev/null 2>&1 || true
        return 1
    fi
    # Clean up the container and the builder image
    podman rm -f "$container_name" >/dev/null 2>&1
    podman rmi -f "localhost/$image_name" >/dev/null 2>&1 || true
    # List copied RPMs for verification
    echo -e "${GREEN}Copied RPMs to $output_dir:${NC}"
    ls -la "$output_dir"/*.rpm 2>/dev/null || echo "No RPMs found in $output_dir"
    echo -e "${GREEN}FFmpeg RPMs available at http://$(hostname -f):8080/rpms/${NC}"
}

generate_mok_cert(){
    # Global MOK for all servers/clients deployed from this bench
    local mok_dir="$HOME/.config/var/ssl/mok"
    mkdir -p "$mok_dir" "$HOME/.config/var/www"
    if [[ -f "$mok_dir/MOK.der" ]]; then
        echo -e "${GREEN}	Reusing existing MOK: $mok_dir/MOK.der${NC}"
    else
        echo -e "${GREEN}	Generating MOK certificate...${NC}"
        # codeSigning plus the module-signing OID, per lkml.org/lkml/2015/8/26/741
        cat > "$mok_dir/openssl.cnf" <<'EOF'
[ req ]
distinguished_name      = req_distinguished_name
x509_extensions         = v3_ca
string_mask             = utf8only

[ req_distinguished_name ]

[ v3_ca ]
subjectKeyIdentifier    = hash
authorityKeyIdentifier  = keyid:always,issuer
basicConstraints        = critical,CA:FALSE
extendedKeyUsage        = codeSigning,1.3.6.1.4.1.2312.16.1.2
EOF
        openssl req -config "$mok_dir/openssl.cnf" \
            -subj "/CN=Wavelet DeckLink Module Signing Key" \
            -new -x509 -newkey rsa:2048 -nodes -days 36500 -outform DER \
            -keyout "$mok_dir/MOK.priv" -out "$mok_dir/MOK.der" || return 1
        rm -f "$mok_dir/openssl.cnf"
        chmod 0600 "$mok_dir/MOK.priv"
    fi
    cp "$mok_dir/MOK.der" "$HOME/.config/var/www/MOK.der"
    sha256sum "$HOME/.config/var/www/MOK.der" | awk '{print $1}' > "$HOME/.config/var/www/MOK.der.sha256"
    chmod 0644 "$HOME/.config/var/www/MOK.der" "$HOME/.config/var/www/MOK.der.sha256"
    systemctl --user restart httpd.service 2>/dev/null || true
    echo -e "	MOK certificate served at https://$(hostname -f):8443/MOK.der"
}

stage_clamav_definitions(){
    # Stage ClamAV signature databases
    local clam_dir="$HOME/.config/var/www/clamav"
    local base_url="https://database.clamav.net"
    local files=(main.cvd daily.cvd bytecode.cvd)
    local f attempt delay ok
    mkdir -p "$clam_dir" || return 1
    # Skip the download entirely when we already have fresh CVD files
    local force_update="$FORCE_CVD_UPDATE"
    local fresh_hours="$CVD_FRESH_HOURS"
    local staged_utc="$clam_dir/staged_utc"
    if (( ! force_update )) && [[ -f "$staged_utc" ]]; then
        local staged_epoch now_epoch age_hours
        staged_epoch=$(date -d "$(cat "$staged_utc")" +%s 2>/dev/null) || staged_epoch=0
        now_epoch=$(date +%s)
        age_hours=$(( (now_epoch - staged_epoch) / 3600 ))
        # Also verify all three files exist, are non-empty, and pass magic check
        local all_valid=1
        for f in "${files[@]}"; do
            if [[ ! -s "$clam_dir/$f" ]] || [[ "$(head -c 11 "$clam_dir/$f")" != "ClamAV-VDB:" ]]; then
                all_valid=0
                break
            fi
        done
        if (( all_valid )) && (( age_hours < fresh_hours )); then
            echo -e "${GREEN}	ClamAV definitions are fresh (${age_hours}h old, threshold ${fresh_hours}h) - skipping download.${NC}"
            echo -e "	Served at https://$(hostname -f):8443/clamav/"
            return 0
        fi
        echo -e "${YELLOW}	ClamAV definitions are stale (${age_hours}h old, threshold ${fresh_hours}h) - will re-download.${NC}"
    fi
    # Official path first
    #   https://docs.clamav.net/appendix/CvdPrivateMirror.html
    if command -v cvd &>/dev/null; then
        echo -e "${GREEN}	Staging ClamAV definitions into $clam_dir via cvdupdate ..${NC}"
        cvd config set --dbdir "$clam_dir" >/dev/null 2>&1 || true
        if cvd update; then
            local missing=0
            for f in "${files[@]}"; do
                [[ -s "$clam_dir/$f" ]] || { echo -e "${RED}	cvdstage incomplete - $f missing.${NC}"; missing=1; }
            done
            if (( ! missing )); then
                (cd "$clam_dir" && sha256sum "${files[@]}" > sha256sums)
                date -u +%Y-%m-%dT%H:%M:%SZ > "$staged_utc"
                chmod 0644 "$clam_dir"/*.cvd "$clam_dir/sha256sums" "$staged_utc"
                echo -e "${GREEN}	ClamAV definitions staged: $(du -sh "$clam_dir" | cut -f1) total.${NC}"
                echo -e "	Served at https://$(hostname -f):8443/clamav/"
                return 0
            fi
        else
            echo -e "${YELLOW}	cvdstage update failed - falling back to direct download.${NC}"
        fi
    fi
    echo -e "${GREEN}	Staging ClamAV definitions into $clam_dir ..${NC}"
    for f in "${files[@]}"; do
        # NOTE: database.clamav.net 403s both HEAD requests and the default
        # curl User-Agent - use GET with a ClamAV-style UA.
        ok=0
        for (( attempt=1; attempt <= MAX_RETRIES; attempt++ )); do
            if curl -fsSL \
                    --connect-timeout 15 \
                    --speed-limit 1024 --speed-time 30 \
                    --max-time 900 \
                    -A "ClamAV/1.4.0" \
                    -o "$clam_dir/$f.tmp" \
                    "$base_url/$f"; then
                ok=1
                break
            fi
            rm -f "$clam_dir/$f.tmp"
            if (( attempt < MAX_RETRIES )); then
                # Exponential backoff (15s, 30s, ...) + jitter for 429s.
                delay=$(( (15 * 2 ** (attempt - 1)) + RANDOM % 5 ))
                echo -e "\t$f: attempt $attempt/${MAX_RETRIES} failed (likely 429 rate-limit) - retrying in ${delay}s.."
                sleep "$delay"
            fi
        done
        if (( ! ok )); then
            echo -e "${RED}	Failed to download $f from $base_url after ${MAX_RETRIES} attempts.${NC}"
            rm -f "$clam_dir/$f.tmp"
            return 1
        fi
        # Valid CVDs begin with the 'ClamAV-VDB:' magic string
        if [[ "$(head -c 11 "$clam_dir/$f.tmp")" != "ClamAV-VDB:" ]]; then
            echo -e "${RED}	$f failed the 'ClamAV-VDB:' magic check - not a definition database.${NC}"
            rm -f "$clam_dir/$f.tmp"
            return 1
        fi
        mv "$clam_dir/$f.tmp" "$clam_dir/$f"
        echo "	Staged $f ($(du -h "$clam_dir/$f" | cut -f1))"
    done
    (cd "$clam_dir" && sha256sum "${files[@]}" > sha256sums)
    date -u +%Y-%m-%dT%H:%M:%SZ > "$clam_dir/staged_utc"
    chmod 0644 "$clam_dir"/*.cvd "$clam_dir/sha256sums" "$clam_dir/staged_utc"
    echo -e "${GREEN}	ClamAV definitions staged: $(du -sh "$clam_dir" | cut -f1) total.${NC}"
    echo -e "	Served at https://$(hostname -f):8443/clamav/"
}

build_desktopvideo_rpm(){
    # Built FROM the client overlay.
    # Emits kmod-decklink + desktopvideo-userspace into the shared rpms cache for Containerfile.decklink to consume.
    local cf_dir="$waveletdir/webfiles/root/home/wavelet/containerfiles"
    local output_dir="$HOME/.config/var/www/rpms"
    local image_name="desktopvideo-builder"
    local containerfile="Containerfile.build-desktopvideo"
    local force_rebuild="$FORCE_DECKLINK_BUILD"
    local fresh_hours="$DECKLINK_FRESH_HOURS"
    local vendor_dir="$cf_dir/vendor"
    local vendor_tgz
    vendor_tgz="$(ls "$vendor_dir"/Blackmagic_Desktop_Video_Linux_*.tar.tar 2>/dev/null | head -1)"
    if [[ -z "$vendor_tgz" ]]; then
        echo -e "${RED}	No Blackmagic tarball in $vendor_dir - skipping DeckLink layer.${NC}"
        return 1
    fi
    # Check for both required RPMs
    local kmod_rpm dv_rpm
    kmod_rpm="$(ls "$output_dir"/kmod-decklink-*.rpm 2>/dev/null | head -1)"
    dv_rpm="$(ls "$output_dir"/desktopvideo-userspace-*.rpm 2>/dev/null | head -1)"
    if (( ! force_rebuild )) && [[ -f "$kmod_rpm" ]] && [[ -f "$dv_rpm" ]]; then
        # Check age of the RPMs
        local kmod_age dv_age oldest_age
        kmod_age=$(( $(date +%s) - $(stat -c %Y "$kmod_rpm") ))
        dv_age=$(( $(date +%s) - $(stat -c %Y "$dv_rpm") ))
        oldest_age=$(( kmod_age > dv_age ? kmod_age : dv_age ))
        local oldest_hours=$(( oldest_age / 3600 ))
        if (( oldest_hours < fresh_hours )); then
            echo -e "${GREEN}	DeckLink RPMs are fresh (${oldest_hours}h old, threshold ${fresh_hours}h) - skipping build.${NC}"
            echo -e "	kmod: $(basename "$kmod_rpm")"
            echo -e "	userspace: $(basename "$dv_rpm")"
            
            # Copy them to cf_dir/rpms so Containerfile.decklink can consume them
            cp "$output_dir"/kmod-decklink-*.rpm "$cf_dir/rpms/" 2>/dev/null || true
            cp "$output_dir"/desktopvideo-userspace-*.rpm "$cf_dir/rpms/" 2>/dev/null || true
            return 0
        fi
        echo -e "${YELLOW}	DeckLink RPMs are stale (${oldest_hours}h old, threshold ${fresh_hours}h) - will rebuild.${NC}"
    fi
    echo -e "\n${GREEN}Building Blackmagic Desktop Video RPMs...${NC}"
    mkdir -p "$output_dir"
    if ! podman build \
        -t "localhost/$image_name" \
        --network=host \
        --build-arg "REGISTRY=${REGISTRY_ADDR:-$(hostname -f)}:5000" \
        --build-arg "BASE_TAG=coreos_overlay_client${OVERLAY_SUFFIX:-}" \
        --build-arg "LAYER_MODE=$([[ ${USE_BOOTC:-0} -eq 1 ]] && echo bootc || echo rpm-ostree)" \
        --secret "id=mok_priv,src=$HOME/.config/var/ssl/mok/MOK.priv" \
        --secret "id=mok_der,src=$HOME/.config/var/ssl/mok/MOK.der" \
        -f "$cf_dir/$containerfile" \
        "$cf_dir" \
        >> "$waveletdir/logs/build_registry_desktopvideo.log" 2>&1; then
        echo -e "${RED}	Failed to build Desktop Video builder - check build_registry_desktopvideo.log${NC}"
        return 1
    fi
    local container_name="desktopvideo-builder-run"
    if ! podman create --name "$container_name" --security-opt label=disable \
        "localhost/$image_name" \
        >> "$waveletdir/logs/build_registry_desktopvideo.log" 2>&1; then
        echo -e "${RED}	Failed to create Desktop Video builder container${NC}"
        podman rmi -f "localhost/$image_name" >/dev/null 2>&1 || true
        return 1
    fi
    if ! podman cp "$container_name:/output/rpms/." "$output_dir" \
        >> "$waveletdir/logs/build_registry_desktopvideo.log" 2>&1; then
        echo -e "${RED}	Failed to copy Desktop Video RPMs out of builder${NC}"
        podman rm -f "$container_name" >/dev/null 2>&1 || true
        podman rmi -f "localhost/$image_name" >/dev/null 2>&1 || true
        return 1
    fi
    podman rm -f "$container_name" >/dev/null 2>&1 || true
    podman rmi -f "localhost/$image_name" >/dev/null 2>&1 || true
    cp "$output_dir"/kmod-decklink-*.rpm "$cf_dir/rpms/" 2>/dev/null || true
    cp "$output_dir"/desktopvideo-userspace-*.rpm "$cf_dir/rpms/" 2>/dev/null || true
    ls -la "$cf_dir/rpms"/{kmod-decklink,desktopvideo-userspace}-*.rpm 2>/dev/null \
        || echo -e "${RED}	No DeckLink RPMs produced${NC}"
}

configure_registry(){
	# Sets up the registry
	mkdir -p "$HOME/.config/containers/registries.conf.d/"
	mkdir -p "$HOME/.config/containers/systemd/registry/data"
 	arg="docker.io/library/registry:3"
 	cat > "$HOME/.config/containers/systemd/registry.container" <<-EOF
		[Unit]
		Description=Wavelet container registry
		After=network-online.target
		Wants=network-online.target

		[Container]
		ContainerName=registry
		Image=$arg
		AutoUpdate=local
		Network=host
		# Needed to supress trace error logspam
		Environment=REGISTRY_LOG_LEVEL=info
		Environment=OTEL_TRACES_EXPORTER=none
		Environment=REGISTRY_HTTP_ADDR=0.0.0.0:5000
		Environment=REGISTRY_HTTP_TLS_CERTIFICATE=/certs/server.crt
		Environment=REGISTRY_HTTP_TLS_KEY=/certs/server.key
		Volume=%h/.config/containers/systemd/registry/data:/var/lib/registry:z
		Volume=%h/.config/var/ssl/certs/server.crt:/certs/server.crt:z
		Volume=%h/.config/var/ssl/private/server.key:/certs/server.key:z

		[Service]
		Restart=always

		[Install]
		WantedBy=multi-user.target
	EOF
 	cat > "$HOME/.config/containers/registries.conf.d/01-local-registry.conf" <<-EOF
		unqualified-search-registries = ["$ip:5000"]

		[[registry]]
		prefix = "$ip:5000"
		location = "$ip:5000"

		[[registry.mirror]]
		location = "docker.io"

		[[registry.mirror]]
		location = "quay.io"

		[[registry.mirror]]
		location = "registry.fedoraproject.org"
	EOF
	podman system migrate
	# Create directory for registry certificates
	mkdir -p "$HOME/.config/containers/certs.d/$(hostname -f):5000"
	cp "$HOME/.config/var/ssl/certs/ca.crt" "$HOME/.config/containers/certs.d/$(hostname -f):5000/ca.crt"
	systemctl --user daemon-reload && systemctl --user restart registry.service
	sleep 2
	if curl -sk -q "https://$(hostname -f):5000/v2"; then
		echo -e "${GREEN}	Registry running and responding to curl!${NC}"
		test_podman_registry || exit 1
	else
		echo -e "${RED}	Registry not responding, restarting and trying again..${NC}"
		systemctl --user restart registry.service
		sleep 2
		configure_registry
	fi
}

test_podman_registry() {
    local registry_addr
    registry_addr="${REGISTRY_ADDR:-$(hostname -f)}"
    local ref="${registry_addr}:5000/nonexistent:latest"
    echo -e "${YELLOW}	Testing Podman registry connectivity with ${ref}...${NC}"
    local output
    output=$(podman pull "$ref" 2>&1)
    if echo "$output" | grep -qiE "manifest unknown|not found|unauthorized"; then
        echo -e "${GREEN}	Podman can talk to the registry.${NC}"
        return 0
    else
        echo -e "${RED}	Podman registry test failed: ${output}${NC}"
        return 1
    fi
}

check_firewall_ports() {
    echo "	Firewall ports needed (run as root or use ufw/firewall-cmd as user):"
    echo "  	5000/tcp,udp - Registry"
    echo "  	8080/tcp     - HTTPD (http)"
    echo "  	8443/tcp     - HTTPD (https)"
    echo "  	5355/udp     - LLMNR/DNS-SD"
}

check_required_packages(){
    # Check for required packages/tools needed for the build process
    local missing_packages=()

    # Check for required commands
    local required_commands=("podman" "openssl" "curl" "wget" "jq" "systemctl")
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" &> /dev/null; then
            missing_packages+=("$cmd")
        fi
    done

    if [[ ${#missing_packages[@]} -gt 0 ]]; then
        echo -e "${RED}	Error: The following required packages/commands are missing:${NC}"
        for pkg in "${missing_packages[@]}"; do
            echo -e "  - $pkg"
        done
        echo -e "${RED}	Please install the required packages and try again.${NC}"
        echo -e "${GREEN}	On Fedora/RHEL/CentOS: dnf install podman openssl curl wget jq createrepo_c${NC}"
        echo -e "${GREEN}	On Ubuntu/Debian: apt-get install podman openssl curl wget jq createrepo-c${NC}"
        exit 1
    else
        echo -e "${GREEN}	All required packages and commands are available.${NC}"
    fi
}

detect_fcos_version(){
    # Detects the FCOS major version of the stream in $FCOS_STREAM by reading
    # VERSION_ID from /etc/os-release inside the stream's container image.
    local fcos_image="quay.io/fedora/fedora-coreos:${FCOS_STREAM}"
    # Log lines go to stderr so the caller's $(...) capture stays clean.
    echo "	Detecting FCOS version of stream '${FCOS_STREAM}' (image: $fcos_image).." >&2
    # Pull the image if not present
    podman pull "$fcos_image" >/dev/null 2>&1
    # Try to get the version from /etc/os-release by running a container
    local fcos_version
    fcos_version=$(podman run --rm "$fcos_image" cat /etc/os-release 2>/dev/null | grep ^VERSION_ID= | cut -d= -f2 | tr -d '"')
    if [[ -z "$fcos_version" ]]; then
        echo -e "${RED}	Could not detect FCOS version for stream '${FCOS_STREAM}'.${NC}" >&2
        exit 1
    fi
    # Keep the full version (e.g. "45.20261010.1.1") for the log; major only
    # (e.g. "45") for the caller.
    echo "	Detected FCOS stream '${FCOS_STREAM}' = version $fcos_version" >&2
    fcos_version="${fcos_version%%.*}"
    echo "$fcos_version"
}


#####
#
# Main
#
#####


if [[ -z "${1:-}" ]]; then
	echo "	Wavelet registry build usage:"
	echo "	./build_registry.sh <path-to-wavelet-git> <registry-IP-address> <fcos-stream: stable|testing|next>"
	exit 1
fi
if [[ "$1" == */ ]]; then
  echo "    Removing trailing / from directory arg"
  waveletdir="${1%/*}"
else
  waveletdir="$1"
fi
if [[ ! -d "$waveletdir" ]]; then
  echo "	Wavelet path not found: $waveletdir (relative to $(pwd))"
  exit 1
fi
# Resolve to an absolute path: podman -v mounts reject relative host paths.
# The ARGUMENT may be relative; what we store internally must not be.
if [[ ! "$waveletdir" = /* ]]; then
  waveletdir="$(cd "$waveletdir" && pwd)"
fi
mkdir -p "$waveletdir/logs"
exec >"$waveletdir/logs/build_registry.log" 2>&1

MAX_IMAGE_AGE_DAYS="${MAX_IMAGE_AGE_DAYS:-30}"

if [[ "$(hostname)" == "localhost" ]]; then
	echo -e "${RED}Your machine seems to be called localhost"
	echo -e "This will result in possible hostname issues."
	echo -e "Please rename your system to something unique using hostnamectl or by editing /etc/hostname before proceding.${NC}"
fi

# shellcheck disable=SC2199
if [[ -z "${@}" ]]; then
	echo "	Wavelet registry build usage:"
	echo "	./build_registry.sh <path-to-wavelet-git> <registry-IP-address> <fcos-stream: stable|testing|next>"
	exit 1
fi

# FCOS stream is now a required 3rd argument.
case "${3:-}" in
  stable|testing|next)
    FCOS_STREAM="$3"
    ;;
  *)
    echo -e "${RED}	Missing or invalid FCOS stream argument: '$3'${NC}"
    echo "	Usage: ./build_registry.sh <path-to-wavelet-git> <registry-IP-address> <fcos-stream: stable|testing|next>"
    exit 1
    ;;
esac
export FCOS_STREAM

echo "  Container build and pull logs are available in the generated logfiles, in the execution dir."

if [[ -n $2 ]]; then
  echo "  Setting registry IP to user definition!"
  echo "  If you have a server with multiple NICs and specified an IP, ensure you have added an entry in /etc/hosts"
  ip="$2"
else
  ip=$(hostname -I | cut -d " " -f 1)
fi

if [[ -z "$waveletdir" ]]; then
  echo "This script will not run without providing the path to the wavelet install directory!"
  exit 1
fi

generate_self_signed_certs

# Check for required packages
check_required_packages

configure_registry
configure_httpd
# Registry seems problematic unless restarted twice?
systemctl --user restart registry.service

stage_clamav_definitions || {
    echo -e "${RED}ClamAV staging failed - LAN/FULL hosts will seed via freshclam fallback only.${NC}"
}

# Detect the FCOS version of the CHOSEN stream (not a hardcoded threshold -
# stable will eventually roll onto bootc-era Fedora releases itself).
FCOS_VERSION=$(FCOS_STREAM="$FCOS_STREAM" detect_fcos_version)

# Bootc-era FCOS uses dnf-based bootc Containerfiles instead of rpm-ostree.
# Override with USE_BOOTC=0/1 to force either pathway.
USE_BOOTC="${USE_BOOTC:-}"
if [[ -z "$USE_BOOTC" ]]; then
    if (( FCOS_VERSION >= 45 )); then
        USE_BOOTC=1
    else
        USE_BOOTC=0
    fi
fi
if (( USE_BOOTC )); then
    echo -e "${GREEN}	FCOS ${FCOS_VERSION} (${FCOS_STREAM}) detected - using bootc Containerfiles.${NC}"
else
    echo -e "	FCOS ${FCOS_VERSION} (${FCOS_STREAM}) detected - using rpm-ostree Containerfiles.${NC}"
fi
# Bootc overlays are labeled distinctly so both generations can coexist in
# the registry (docs/UPDATE_TO_BOOTC.md).
OVERLAY_SUFFIX=""
if (( USE_BOOTC )); then
    OVERLAY_SUFFIX="_bootc"
fi

# Build the FFMPEG 7.1.4 package
# ffmpeg_version currently @ 7.1.4 until NDI compatibility/ABI issues resolved with 8.1
ffmpeg_version="7.1.4"

# Check if FFmpeg RPMs already exist to avoid needlessly rebuilding
output_dir="$HOME/.config/var/www/rpms"

echo "	FCOS Version: $FCOS_VERSION"
echo "	ffmpeg version: $ffmpeg_version"
if [[ -f "$output_dir/ffmpeg-$ffmpeg_version-1.fc$FCOS_VERSION.x86_64.rpm" ]] && [[ -f "$output_dir/ffmpeg-libs-$ffmpeg_version-1.fc$FCOS_VERSION.x86_64.rpm" ]]; then
    echo -e "${GREEN}	FFmpeg $ffmpeg_version RPMs already exist in $output_dir, skipping build.${NC}"
else
    build_ffmpeg_rpm
fi

# Copy FFmpeg RPMs to containerfiles build context for local override
ffmpeg_rpms_dir="$waveletdir/webfiles/root/home/wavelet/containerfiles/rpms"
mkdir -p "$ffmpeg_rpms_dir"
cp "$output_dir"/ffmpeg-${ffmpeg_version}-*.fc${FCOS_VERSION}.x86_64.rpm "$ffmpeg_rpms_dir/" 2>/dev/null || true
cp "$output_dir"/ffmpeg-libs-${ffmpeg_version}-*.fc${FCOS_VERSION}.x86_64.rpm "$ffmpeg_rpms_dir/" 2>/dev/null || true

# Build the OCI container layers for the client, then utilize that as a base for the server layer.
# Check if containers already exist in registry before building.
# On bootc FCOS (>=45) use the dnf-based bootc Containerfiles with baked initramfs,
# tagged with a _bootc suffix so they coexist with rpm-ostree-era images.
if (( USE_BOOTC )); then
    rebuild_container_image "coreos_overlay_client${OVERLAY_SUFFIX}" "Containerfile.bootc.coreos.overlay.client"
    rebuild_container_image "coreos_overlay_server${OVERLAY_SUFFIX}" "Containerfile.bootc.coreos.overlay.server"
else
    rebuild_container_image "coreos_overlay_client${OVERLAY_SUFFIX}" "Containerfile.coreos.overlay.client"
    rebuild_container_image "coreos_overlay_server${OVERLAY_SUFFIX}" "Containerfile.coreos.overlay.server"
fi

# Build additional container images.  Many of these had to be from-scratch due to limitations in the official containers.

# Optional Blackmagic DeckLink layer.
# This assumes that the installation engineer has placed the Blackmagic source files in $vendor_dir
ENABLE_BLACKMAGIC="${ENABLE_BLACKMAGIC:-}"
if [[ -z "$ENABLE_BLACKMAGIC" ]]; then
    # The global system conf (/etc/wavelet.conf, injected on provisioned hosts)
    # takes precedence over the repo-local wavelet*.conf samples.
    for _c in /etc/wavelet.conf "$waveletdir"/wavelet*.conf; do
        [[ -f "$_c" ]] || continue
        _v="$(grep -E '^[[:space:]]*ENABLE_BLACKMAGIC[[:space:]]*=' "$_c" | tail -1 | cut -d= -f2 | tr -d ' \"')"
        [[ -n "$_v" ]] && { ENABLE_BLACKMAGIC="$_v"; break; }
    done
fi
unset _c _v
generate_mok_cert || {
    echo -e "${RED}	MOK generation failed - install media will not carry a MOK.${NC}"
}
if [[ "${ENABLE_BLACKMAGIC:-0}" == "1" ]]; then
    echo -e "\n${GREEN}	ENABLE_BLACKMAGIC=1 - building optional DeckLink layer.${NC}"
    if [[ ! -f "$HOME/.config/var/ssl/mok/MOK.der" ]]; then
        echo -e "${RED}	No bench MOK available - the DeckLink layer will be unsigned.${NC}"
    fi
    cf_dir="$waveletdir/webfiles/root/home/wavelet/containerfiles"
    vendor_dir="$cf_dir/vendor"
    mkdir -p "$vendor_dir"
	# The vendor tarball (~2.1GB) is downloaded and placed in vendor/ by hand
	if ! ls "$vendor_dir"/Blackmagic_Desktop_Video_Linux_*.tar.tar >/dev/null 2>&1; then
		echo -e "${RED}	No Blackmagic tarball in $vendor_dir - skipping DeckLink layer.${NC}"
		echo -e "${RED}	can be acquired at: https://www.blackmagicdesign.com/support/family/capture-and-playback ${NC}"
		echo -e "${RED} Please download, place in $vendor_dir, then try registry setup. ${NC}"
	else
		if build_desktopvideo_rpm; then
			rebuild_container_image "coreos_overlay_client${OVERLAY_SUFFIX}_decklink" "Containerfile.decklink"
		else
			echo -e "${RED}	DeckLink RPM build failed - see build_registry_desktopvideo.log${NC}"
		fi
	fi
else
    echo -e "\n${GREEN}	DeckLink layer not enabled (ENABLE_BLACKMAGIC != 1) - skipping.${NC}"
fi

rebuild_container_image "tftpd" "Containerfile.tftpd"
rebuild_container_image "tftpboot" "Containerfile.tftpboot"
rebuild_container_image "isc-kea" "Containerfile.isc-kea"
rebuild_container_image "radiusd" "Containerfile.radiusd"
rebuild_container_image "php-fpm-redis" "Containerfile.php-fpm-redis"

pull_registry_images
echo -e "${GREEN}	Registry base images generated and stored in the registry on this host."
echo "	Wavelet setup can be configured to utilize this registry by defining -reg=$(hostname) via install_wavelet_server.sh"
echo "	This is so that the wavelet installer may download the application tarball${NC}"
check_firewall_ports