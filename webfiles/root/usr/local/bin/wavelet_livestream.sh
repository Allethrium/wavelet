#!/bin/bash
# Livestream script
# This module corresponds to the livestream option under advanced settings on the webui.
# It should only be launched on a "free" encoder with enough computational resources to
# stream performantly, that election is handled by the orchestrator


# Etcd Interaction hooks (calls wavelet_etcd_interaction.sh, which more intelligently handles security layer functions as necessary)
ETCDINTERACTIONHOOKS=""
if [[ -f "/var/wavelet_ramfs/etcd_interaction_hooks.sh" ]]; then
	source "/var/wavelet_ramfs/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/var/wavelet_ramfs/etcd_interaction_hooks.sh"
else
	source "/usr/local/bin/etcd_interaction_hooks.sh"
	ETCDINTERACTIONMOD="/usr/local/bin/etcd_interaction_hooks.sh"
fi

banner_generate(){
	# Watermarks any active banners from the group output into the livestream
	local content fill="rgba(26, 86, 219, 0.5)"
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerContent"; read_etcd_global
	content="$printvalue"
	[[ -z "$content" || "$content" == "null" ]] && content="WAVELET"
	content="${content//$'\r'/}"; content="${content//$'\n'/ }"
	local dims W H CW CH R=60
	dims="$(magick -background none -fill white -pointsize 30 label:"$content" -format "%wx%h" info:)"
	W="${dims%x*}"; H="${dims#*x}"
	CW=$(( W + 20 )); CH=$(( H + 20 ))
	magick -size "${CW}x${CH}" xc:none \
		-fill "$fill" \
		-draw "path 'M 0,0 L $((CW-R)),0 A $R,$R 0 0 1 $CW,$R L $CW,$((CH-R)) A $R,$R 0 0 1 $((CW-R)),$CH L 0,$CH Z'" \
		-fill white -pointsize 30 -gravity center -annotate +0+0 "$content" \
		-define png:color-type=6 \
		/tmp/livestream_banner.png
}

event_livestream(){
	# Livestreaming is now set per group, so we first need this hosts group hash
	KEYNAME="/UI/HOSTS/$hostHash/control/GROUP"; read_etcd_global; groupHash="$printvalue"
	KEYNAME="/UI/GROUPS/$groupHash/control/liveStreamStatus"; read_etcd_global
	if [[ "$printvalue" != "1" ]]; then
		exit 0
	fi
	# Livestream cannot run without the livestream banner visible
	KEYNAME="/UI/GROUPS/$groupHash/control/bannerStatus"; read_etcd_global
	if [[ "$printvalue" != "1" ]]; then
		echo "Banner is not visible, refusing to livestream (privacy gate)."
		exit 1
	fi
	KEYNAME="/UI/GROUPS/$groupHash/control/liveStreamData"; read_etcd_global
	liveStreamURL="${printvalue%%;*}"
	liveStreamKey="${printvalue#*;}"
	if [[ -z "$liveStreamURL" ]]; then
		echo "There is no livestream URL populated.  Exiting."
		exit 0
	fi
	if [[ -z "$liveStreamKey" ]]; then
		echo "There is no livestream API key populated.  We can continue here if we know the service doesn't require an API key."
	fi
	banner_generate
	# Run FFMPEG direct from server with appropriate settings;
	call_ffmpeg
}

call_ffmpeg(){
	# Pull the SDP from the local reflector
	# we can afford latency on the livestream better than in UltraGrid
	local pushIP="${serverIP:-127.0.0.1}"
	ffmpeg -protocol_whitelist tcp,udp,http,rtp,file -i "http://${pushIP}:8554/ug.sdp" \
		-loop 1 -i /tmp/livestream_banner.png \
		-filter_complex "[0:v][1:v]overlay=0:0[v]" -map "[v]" -map "0:a?" \
		-c:v libx264 -g 25 -preset fast -b:v 4096k -c:a aac -ar 44100 \
		-f flv "rtmp://${liveStreamURL}/${liveStreamKey}"
}

hostNameSys=$(hostname)
hostNamePretty=$(hostnamectl --pretty)

exec >/home/wavelet/livestreaming.log 2>&1
event_livestream