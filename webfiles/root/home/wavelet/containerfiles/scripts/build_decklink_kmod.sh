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

VENDOR_MODULES=(blackmagic blackmagic_io snd_blackmagic_io)
DKMS_MODULE="blackmagic"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PAYLOAD="$WORK/payload"
mkdir -p "$PAYLOAD"

artifact="$(find "$VENDOR_DIR" -maxdepth 1 -type f \
    \( -iname 'Blackmagic_Desktop_Video*' -o -iname 'desktopvideo*' \) \
    ! -name '*.sha256' | head -n1 || true)"
[[ -n "$artifact" ]] || { echo "FATAL: no Desktop Video artifact in $VENDOR_DIR" >&2; exit 1; }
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

dv_version="$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$vendor_rpm" 2>/dev/null || true)"
[[ -n "$dv_version" ]] || dv_version="${DESKTOPVIDEO_VERSION:-0}"
echo "[decklink] driver version: $dv_version"

dkms_conf="$(find "$PAYLOAD" -name dkms.conf -print -quit 2>/dev/null || true)"
[[ -n "$dkms_conf" ]] || {
    echo "FATAL: vendor RPM contained no dkms.conf - this is not the driver package." >&2
    exit 1; }

srcdir="$(dirname "$dkms_conf")"
echo "[decklink] DKMS source: ${srcdir#$PAYLOAD}"

export KERNEL_VERSION
dkms_status=0
dkms add    -m "$DKMS_MODULE" -v "$dv_version" -p "$srcdir" >/dev/null 2>&1 || true
dkms build  -m "$DKMS_MODULE" -v "$dv_version" -k "$KERNEL_VERSION" || dkms_status=$?

if (( dkms_status != 0 )); then
    echo "[decklink] WARN: dkms build failed against $KERNEL_VERSION." >&2
    echo "[decklink]        If this is an IBT/CET failure, note that ibt=off is a" >&2
    echo "[decklink]        RUNTIME karg - it does not affect the build.  See the" >&2
    echo "[decklink]        overlay containerfile for the image kargs requirement." >&2
    exit 1
fi

built_tree="/var/lib/dkms/$DKMS_MODULE/$dv_version"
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
for m in "${VENDOR_MODULES[@]}"; do
    # dkms build output is uncompressed, and a compressed .ko cannot be signed.
    ko="$(find "$built_tree" -name "${m}.ko" -print -quit 2>/dev/null || true)"
    if [[ -n "$ko" ]]; then
        install -D -m 0644 "$ko" "$mod_dir/lib/modules/$KERNEL_VERSION/extra/${m}.ko"
        signed="$mod_dir/lib/modules/$KERNEL_VERSION/extra/${m}.ko"
        "$sign_file" sha256 "$MOK_PRIV" "$WORK/mok.pem" "$signed" || exit 1
        echo "[decklink] signed ${m}.ko"
        # Refuse to package a module that cannot load on this kernel.
        # vermagic is "<release> SMP mod_unload .." - only field 1 is the release.
        vm="$(modinfo -F vermagic "$signed" 2>/dev/null | awk '{print $1}')"
        if [[ -n "$vm" && "$vm" != "$KERNEL_VERSION" ]]; then
            echo "FATAL: ${m}.ko targets $vm, image kernel is $KERNEL_VERSION." >&2
            exit 1
        fi
        echo "[decklink] built ${m}.ko (vermagic $vm OK)"
        found=$((found+1))
    else
        echo "[decklink] note: ${m}.ko not produced by this driver version"
    fi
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

# Ensure kernel version  consistency
Requires:       kernel = $KERNEL_VERSION

%description
Blackmagic DeckLink modules ($(${VENDOR_MODULES[0]} ${VENDOR_MODULES[1]} ${VENDOR_MODULES[2]})),
rebuilt against kernel $KERNEL_VERSION from the vendor Desktop Video DKMS source.

%files
%defattr(-,root,root,-)
/lib/modules/$KERNEL_VERSION/extra/

%posttrans
/bin/true
SPEC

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

# vendor udev rules
if [[ -f "$USER/etc/udev/rules.d/55-blackmagic.rules" ]]; then
    mkdir -p "$USER/lib/udev/rules.d"
    install -m 0644 "$USER/etc/udev/rules.d/55-blackmagic.rules" \
        "$USER/lib/udev/rules.d/55-blackmagic.rules"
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
%post scripts and the /usr/src tree removed, because on an image-mode OS the
module is built at IMAGE BUILD time against a pinned kernel.

%files
%defattr(-,root,root,-)
%{_libdir}/libDeckLink*
%{_libdir}/blackmagic
%{_bindir}/DesktopVideoUpdateTool
%{_bindir}/BlackmagicFirmwareUpdater
%{_libdir}/udev/rules.d/55-blackmagic.rules
%{_mandir}/man1/*

%posttrans
/bin/true
SPEC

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
     kernel command line carries  ibt=off.  That is a deployment karg, so it
     belongs in the image kargs, not in this script.
NOTE