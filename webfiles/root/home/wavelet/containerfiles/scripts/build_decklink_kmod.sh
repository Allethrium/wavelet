#!/bin/bash
# build_decklink_kmod.sh - turn a downloaded Blackmagic Desktop Video artifact into kernel-matched RPMs
#
# Runs inside Containerfile.build-desktopvideo
#
# output:
#   kmod-decklink-<ver>.rpm
#       The compiled module(s), pinned to the image kernel via
#       `Requires: kernel = <kver>`.  This is the piece that must never drift.
#
#   desktopvideo-userspace-<ver>.rpm
#       libDeckLinkAPI.so, DesktopVideoHelper, firmware blobs, udev rules,
#       man pages - everything the vendor RPM ships minus the DKMS scripts.
#       No toolchain, no %post dkms.
#

set -euo pipefail

VENDOR_DIR=""
OUTPUT_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --vendor)     VENDOR_DIR="$2"; shift 2 ;;
        --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

[[ -n "$VENDOR_DIR" && -n "$OUTPUT_DIR" ]] || {
    echo "usage: $0 --vendor DIR --output-dir DIR" >&2; exit 2; }
[[ -d "$VENDOR_DIR" ]] || { echo "vendor dir not found: $VENDOR_DIR" >&2; exit 2; }
mkdir -p "$OUTPUT_DIR"

KERNEL_VERSION="$(ls /lib/modules 2>/dev/null | sort -V | tail -n1 || true)"
if [[ -z "$KERNEL_VERSION" ]]; then
    echo "FATAL: no kernel tree under /lib/modules." >&2
    echo "       Install kernel-devel-matched in the build stage BEFORE this script." >&2
    exit 1
fi
echo "[decklink] image kernel: $KERNEL_VERSION"

KDIR="/usr/src/kernels/$KERNEL_VERSION"
[[ -d "$KDIR" ]] || KDIR="/lib/modules/$KERNEL_VERSION/build"
[[ -d "$KDIR" ]] || {
    echo "FATAL: no kernel build tree for $KERNEL_VERSION." >&2
    echo "       kernel-devel-matched is what guarantees this matches the image." >&2
    exit 1
}



WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PAYLOAD="$WORK/payload"
mkdir -p "$PAYLOAD"

# Pick the vendor artifact by content
artifact=""
for candidate in "$VENDOR_DIR"/*; do
    [[ -f "$candidate" ]] || continue
    base="$(basename "$candidate")"
    case "$base" in
        *.ref|*.sha256) continue ;;
        Blackmagic_Desktop_Video*|desktopvideo*) ;;
        *) continue ;;
    esac
    mime="$(file -b --mime-type "$candidate")"
    case "$mime" in
        application/gzip|application/x-tar|application/x-gzip|application/x-rpm)
            artifact="$candidate"
            break
            ;;
    esac
done
[[ -n "$artifact" ]] || {
    echo "FATAL: no usable Desktop Video artifact (gzip/tar/rpm) in $VENDOR_DIR" >&2
    echo "       contents: $(ls -A "$VENDOR_DIR" 2>/dev/null | tr '\n' ' ')" >&2
    exit 1
}
echo "[decklink] artifact: $(basename "$artifact")"

EXTRACT="$WORK/extract"
mkdir -p "$EXTRACT"
case "$(file -b --mime-type "$artifact")" in
    application/gzip|application/x-tar|application/x-gzip)
        tar -xf "$artifact" -C "$EXTRACT" \
            --wildcards '*/rpm/x86_64/desktopvideo-*.x86_64.rpm' 2>/dev/null || true
        ;;
    application/x-rpm)
        cp "$artifact" "$EXTRACT/"
        ;;
    *)
        echo "FATAL: unrecognized artifact type: $(file -b "$artifact")" >&2; exit 1 ;;
esac

vendor_rpm="$(find "$EXTRACT" -name 'desktopvideo-*.x86_64.rpm' ! -name '*gui*' | head -n1 || true)"
[[ -n "$vendor_rpm" ]] || {
    echo "FATAL: no x86_64 desktopvideo RPM inside the artifact." >&2
    echo "       Did you download the SDK, or an aarch64/deb build?" >&2
    exit 1
}

# Extract the vendor payload (do NOT run its scripts).
(cd "$PAYLOAD" && rpm2cpio "$vendor_rpm" | cpio -idm --quiet)

# Informational only - the packaging version is taken from dkms.conf below
# (the RPM RELEASE "a3" would produce "16.6-a3", illegal in an RPM Version).
vendor_rpm_version="$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$vendor_rpm" 2>/dev/null || true)"
echo "[decklink] vendor RPM version: $vendor_rpm_version"

# The vendor RPM ships TWO DKMS trees (blackmagic and blackmagic-io), each
# with its own dkms.conf.  Iterate all of them.
dkms_confs="$(find "$PAYLOAD" -name dkms.conf -print | sort)"
[[ -n "$dkms_confs" ]] || {
    echo "FATAL: vendor RPM contained no dkms.conf - this is not the driver package." >&2
    exit 1; }

export KERNEL_VERSION
dkms_version=""
while IFS= read -r dkms_conf; do
    srcdir="$(dirname "$dkms_conf")"
    # Module name and version comes from dkms.conf, NOT from the RPM
    # VERSION-RELEASE the RPM says "16.6-a3" but dkms.conf says "16.6a3",
    m_name="$(sed -n 's/^PACKAGE_NAME="\([^"]*\)".*/\1/p' "$dkms_conf" | head -n1)"
    m_ver="$(sed -n 's/^PACKAGE_VERSION="\([^"]*\)".*/\1/p' "$dkms_conf" | head -n1)"
    [[ -n "$m_name" && -n "$m_ver" ]] || {
        echo "FATAL: cannot parse PACKAGE_NAME/PACKAGE_VERSION from $dkms_conf" >&2
        exit 1; }
    sed -i '/^POST_BUILD=/d; /^POST_INSTALL=/d' "$dkms_conf"
    dst="/usr/src/${m_name}-${m_ver}"
    rm -rf "$dst"
    cp -a "$srcdir" "$dst"
    echo "[decklink] DKMS source: ${srcdir#$PAYLOAD} -> $dst"
    if ! dkms add -m "$m_name" -v "$m_ver"; then
        echo "FATAL: dkms add failed for $m_name/$m_ver" >&2
        exit 1
    fi
    if ! dkms build -m "$m_name" -v "$m_ver" -k "$KERNEL_VERSION"; then
        echo "[decklink] WARN: dkms build failed against $KERNEL_VERSION." >&2
        echo "[decklink]        If this is an IBT/CET failure, note that ibt=off is a" >&2
        echo "[decklink]        RUNTIME karg - it does not affect the build.  See the" >&2
        echo "[decklink]        overlay containerfile for the image kargs requirement." >&2
        exit 1
    fi
    dkms_modules+=("$m_name:$m_ver")
    # RPM version for the kmod/userspace packages
    [[ -n "$dkms_version" ]] || dkms_version="$m_ver"
done <<< "$dkms_confs"

(( ${#dkms_modules[@]} > 0 )) || { echo "FATAL: no DKMS modules registered." >&2; exit 1; }
# Re-derive the packaging version from dkms.conf (see comment above).
dv_version="$dkms_version"
echo "[decklink] packaging version: $dv_version"
mod_dir="$WORK/mod"
mkdir -p "$mod_dir/lib/modules/$KERNEL_VERSION/extra"

# Signing key arrives as a build secret
MOK_PRIV="${MOK_PRIV:-/run/secrets/mok_priv}"
MOK_DER="${MOK_DER:-/run/secrets/mok_der}"
[[ -f "$MOK_PRIV" && -f "$MOK_DER" ]] || {
    echo "FATAL: no MOK key/cert - modules would be rejected under Secure Boot." >&2
    exit 1
}
sign_file="/usr/src/kernels/$KERNEL_VERSION/scripts/sign-file"
[[ -x "$sign_file" ]] || sign_file="$(find /usr/src/kernels -name sign-file -type f -print -quit 2>/dev/null || true)"
[[ -n "$sign_file" ]] || { echo "FATAL: kernel scripts/sign-file not found." >&2; exit 1; }
# sign-file wants PEM, the MOK is DER.
openssl x509 -inform DER -in "$MOK_DER" -outform PEM -out "$WORK/mok.pem" || exit 1

found=0
for entry in "${dkms_modules[@]}"; do
    m_name="${entry%%:*}"; m_ver="${entry##*:}"
    built_tree="/var/lib/dkms/$m_name/$m_ver"
    # Module names use hyphens (blackmagic-io, snd_blackmagic-io)
    while IFS= read -r ko; do
        m="$(basename "$ko")"; m="${m%.ko.xz}"; m="${m%.ko}"
        signed="$mod_dir/lib/modules/$KERNEL_VERSION/extra/${m}.ko"
        if [[ "$ko" == *.xz ]]; then
            xz -dc "$ko" > "$signed" || exit 1
        else
            install -D -m 0644 "$ko" "$signed" || exit 1
        fi
        "$sign_file" sha256 "$MOK_PRIV" "$WORK/mok.pem" "$signed" || exit 1
        # Hard-verify the appended signature actually exists.
        if [[ "$(modinfo -F sig_id "$signed" 2>/dev/null)" != "PKCS#7" ]]; then
            echo "FATAL: ${m}.ko not signed after sign-file." >&2
            exit 1
        fi
        echo "[decklink] signed ${m}.ko (sig_id PKCS#7 verified)"
        # Refuse to package a module that cannot load on this kernel.
        # vermagic is "<release> SMP mod_unload .." - only field 1 is the release.
        vm="$(modinfo -F vermagic "$signed" 2>/dev/null | awk '{print $1}')"
        if [[ -n "$vm" && "$vm" != "$KERNEL_VERSION" ]]; then
            echo "FATAL: ${m}.ko targets $vm, image kernel is $KERNEL_VERSION." >&2
            exit 1
        fi
        echo "[decklink] built ${m}.ko (vermagic $vm OK)"
        found=$((found+1))
    done < <(find "$built_tree" \( -name '*.ko' -o -name '*.ko.xz' \) -type f 2>/dev/null)
done
(( found > 0 )) || { echo "FATAL: no modules built." >&2; exit 1; }

cd "$mod_dir"
tar -cf "$WORK/kmod.tar" lib
cat > "$WORK/kmod.spec" <<SPEC
Name:           kmod-decklink
Version:        ${dv_version}
Release:        1%{?dist}
Summary:        Blackmagic DeckLink kernel modules for the Wavelet image
License:        Proprietary
URL:            https://www.blackmagicdesign.com/support/download/
Source0:        kmod-decklink-%{version}.tar

# rpmbuild's find-debuginfo rewrites .ko files and destroys the appended PKCS#7 MOK signature
# brp-strip would also touch them
%define _binary_debuginfo_exclude /lib/modules/*
%define __brp_strip %{nil}

# Ensure kernel version consistency.
Requires:       kernel-core-uname-r = $KERNEL_VERSION

%description
Blackmagic DeckLink modules (blackmagic, blackmagic-io, snd_blackmagic-io),
rebuilt against kernel $KERNEL_VERSION from the vendor Desktop Video DKMS source.

%install
mkdir -p %{buildroot}
tar -xf "%{_sourcedir}/kmod-decklink-%{version}.tar" -C %{buildroot}

%files
%defattr(-,root,root,-)
/lib/modules/$KERNEL_VERSION/extra/

%posttrans
/bin/true
SPEC

# rpmbuild only sees sources staged under _topdir/SOURCES.
mkdir -p "$WORK/rpmk/SOURCES"
install -m 0644 "$WORK/kmod.tar" "$WORK/rpmk/SOURCES/kmod-decklink-${dv_version}.tar"
rpmbuild --define "_topdir $WORK/rpmk" --define "_tmppath $WORK/tmpk" \
         -bb "$WORK/kmod.spec"
cp "$(find "$WORK/rpmk" -name 'kmod-decklink-*.rpm' | head -1)" "$OUTPUT_DIR/"

USER="$WORK/userspace"
mkdir -p "$USER"
# Everything except the DKMS source tree (that is build-time only) and the GUI.
(cd "$PAYLOAD" && tar -cf - \
    --exclude='./usr/src' \
    --exclude='./usr/lib/systemd/system/DesktopVideoHelper.service' \
    .) | (cd "$USER" && tar -xf -)

# vendor udev rules - stage under /usr/lib
if [[ -f "$USER/etc/udev/rules.d/55-blackmagic.rules" ]]; then
    mkdir -p "$USER/usr/lib/udev/rules.d"
    install -m 0644 "$USER/etc/udev/rules.d/55-blackmagic.rules" \
        "$USER/usr/lib/udev/rules.d/55-blackmagic.rules"
    rm -f "$USER/etc/udev/rules.d/55-blackmagic.rules"
    echo "[decklink] moved udev rules to /usr/lib/udev/rules.d (image-managed)"
fi

rm -rf "$USER/etc"

(cd "$USER" && tar -cf "$WORK/user.tar" .)
cat > "$WORK/user.spec" <<SPEC
Name:           desktopvideo-userspace
Version:        ${dv_version}
Release:        1%{?dist}
Summary:        Blackmagic Desktop Video userspace (no DKMS, no toolchain)
License:        Proprietary
URL:            https://www.blackmagicdesign.com/support/download/
Source0:        desktopvideo-userspace-%{version}.tar
Requires:       kmod-decklink = ${dv_version}

%description
Userspace half of Blackmagic Desktop Video: libDeckLinkAPI, DesktopVideoHelper,
firmware blobs, udev rules.  Repackaged from the vendor RPM with the DKMS
post-install scripts and the /usr/src tree removed, because on an image-mode
OS the module is built at IMAGE BUILD time against a pinned kernel.

%install
mkdir -p %{buildroot}
tar -xf "%{_sourcedir}/desktopvideo-userspace-%{version}.tar" -C %{buildroot}

%files
%defattr(-,root,root,-)
%{_libdir}/libDeckLink*
%{_libdir}/blackmagic
%{_bindir}/DesktopVideoUpdateTool
%{_bindir}/BlackmagicFirmwareUpdater
%{_prefix}/lib/udev/rules.d/55-blackmagic.rules
%{_mandir}/man1/*

%posttrans
/bin/true
SPEC

mkdir -p "$WORK/rpmu/SOURCES"
install -m 0644 "$WORK/user.tar" "$WORK/rpmu/SOURCES/desktopvideo-userspace-${dv_version}.tar"
rpmbuild --define "_topdir $WORK/rpmu" --define "_tmppath $WORK/tmpu" \
         --define '_unpackaged_files_terminate_build 0' \
         -bb "$WORK/user.spec"
cp "$(find "$WORK/rpmu" -name 'desktopvideo-userspace-*.rpm' | head -1)" "$OUTPUT_DIR/"

echo "[decklink] built:"
ls -la "$OUTPUT_DIR"/*.rpm

cat <<'NOTE'

[decklink] TWO CAVEATS:

  1. Secure Boot.  Per the vendor ReadMe, the modules must be signed with an
     enrolled MOK.  The vendor RPM tried to generate and enroll one at install
     time, which cannot happen on an image-mode OS.  Generate the MOK per-host
     at first boot (Ignition/systemd oneshot) and sign with it - do NOT bake a
     key into the image the way the old surface containerfile did.
     BMD_NO_SECUREBOOT=1 disables the vendor's own signing path.

  2. IBT/CET.  Vendor ReadMe "Known Issues": on Intel 11th-gen+ with kernels
     >= 5.18 (Fedora 40+) this module fails to load with
     "Missing ENDBR" / "kernel BUG at arch/x86/kernel/cet.c:102" unless the
     kernel command line carries the karg ibt=off.
NOTE