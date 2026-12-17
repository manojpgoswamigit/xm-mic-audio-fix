#!/usr/bin/env bash
# ==============================================================================
# xm - Bluetooth headset meeting helper  (PipeWire / WirePlumber / BlueZ)
# ==============================================================================
# Fixes the classic Linux problem where Classic Bluetooth audio headsets (Sony
# WH-1000XM2-XM6, WF-1000XM3-XM6 earbuds, and other A2DP + HFP/HSP models) glitch
# or lose their microphone the moment you join a Teams / Zoom / WebRTC meeting.
#
# The audio path is model-agnostic: every standard headset exposes the same
# PipeWire bluez_card / headset-head-unit / a2dp-sink profiles. Model names are
# used only for display, never to decide how to switch audio. LE Audio/LC3 BAP
# profiles are a separate connection mode and are not part of this switch.
#
# WHY IT BREAKS
#   - A2DP/LDAC (great music quality) has NO microphone channel.
#   - When a meeting needs the mic, the system must switch to HFP/HSP (mSBC).
#   - By default WirePlumber auto-flips to HFP the instant any app probes the
#     mic -> repeated mid-call renegotiation = "audio cuts out many times".
#   - On some headsets (notably the XM5) that switch can also die halfway,
#     leaving a silent-but-"connected" mic = "people can't hear me".
#
# THE FIX (this tool + the companion WirePlumber config 51-bt-calls.conf)
#   - The config disables the auto-switching.
#   - This command lets YOU switch ONCE, deliberately, before the meeting,
#     and provides a rescue for a dead mic link.
#
# Requires: pipewire + wireplumber + bluez (pactl, bluetoothctl), parec, python3
# Safe: only changes the Bluetooth card profile / reconnects the device.
# ==============================================================================

set -euo pipefail

APP_NAME="xm"
WP_CONF="${HOME}/.config/wireplumber/wireplumber.conf.d/51-bt-calls.conf"

# ------------------------------------------------------------------------------
# Dependency helpers
# ------------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

require() {
    local missing=() c
    for c in "$@"; do
        have "$c" || missing+=("$c")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Missing required commands: ${missing[*]}" >&2
        echo "Install the PipeWire/BlueZ tools for your distribution (see README)." >&2
        exit 1
    fi
}

json_str() {
    # Escape a value for a single-line JSON string.
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    s=${s//$'\r'/ }
    printf '%s' "$s"
}

# ------------------------------------------------------------------------------
# Helpers - all auto-detect the connected Bluetooth headset card / MAC
# ------------------------------------------------------------------------------
# True when a standalone PulseAudio daemon is running or answering pactl
# (e.g. pulled in as a dependency, replacing pipewire-pulse). It owns no bluez
# cards and shares the socket with PipeWire, so profile switches fail at random.
pulseaudio_conflict() {
    pidof -q pulseaudio && return 0
    ! timeout 3 pactl info 2>/dev/null | grep -q '^Server Name:.*PipeWire'
}

PULSE_HINT="PulseAudio is answering instead of PipeWire. Run: sudo pacman -S pipewire-pulse (accept removing pulseaudio), then log out and back in."

cards_list() {
    have pactl || return 0
    timeout 3 pactl list cards 2>/dev/null || true
}

card_from_dump() {
    [ -n "$1" ] || return 0
    awk '/^[ \t]*Name: bluez_card/{sub(/.*Name: /,""); print; exit}' <<< "$1"
}

profile_from_dump() {
    [ -n "$1" ] && [ -n "$2" ] || return 0
    awk -v c="$2" '
        $0 ~ "Name: "c {f=1}
        f && /Active Profile:/ {sub(/.*Active Profile: /,""); print; exit}
    ' <<< "$1"
}

mac_from_dump() {
    [ -n "$1" ] && [ -n "$2" ] || return 0
    awk -v c="$2" '
        $0 ~ "Name: "c {f=1}
        f && /api.bluez5.address/ {sub(/.*= *"/,""); sub(/".*/,""); print; exit}
    ' <<< "$1"
}

desc_from_dump() {
    [ -n "$1" ] && [ -n "$2" ] || return 0
    awk -v c="$2" '
        $0 ~ "Name: "c {f=1}
        f && /device.description/ {sub(/.*= "/,""); sub(/".*/,""); print; exit}
    ' <<< "$1"
}

codec_from_dump() {
    [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] || return 0
    awk -v c="$2" -v p="$3" '
        $0 ~ "Name: "c {f=1}
        f && $0 ~ "^[ \t]*"p":" {
            sub(/^[ \t]*/,"")
            if (match($0, /codec [^),]*/)) {
                print substr($0, RSTART + 6, RLENGTH - 6)
            }
            exit
        }
    ' <<< "$1"
}

profile_state() {
    case "$1" in
        headset-head-unit*) echo "hfp"   ;;
        a2dp-sink*)         echo "a2dp"  ;;
        off|"")             echo "off"   ;;
        *)                  echo "error" ;;
    esac
}

find_card() {
    have pactl || return 1
    local c
    c=$(timeout 3 pactl list cards short 2>/dev/null | awk '/bluez_card/{print $2; exit}' || true)
    if [ -z "$c" ]; then
        if pulseaudio_conflict; then
            echo "No Bluetooth audio card found. $PULSE_HINT" >&2
        else
            echo "No Bluetooth audio card found. Is your headset connected?" >&2
        fi
        return 1
    fi
    printf '%s\n' "$c"
}

# Print the MAC of the first audio device in `bluetoothctl devices` output.
# Headsets, earbuds and speakers expose standard BlueZ audio UUIDs or an
# audio-* icon; HID peripherals (mice, keyboards) do not. No model names.
bluetooth_audio_mac() {
    local mac info
    while read -r _ mac _; do
        [ -n "$mac" ] || continue
        info=$(timeout 2 bluetoothctl info "$mac" 2>/dev/null) || continue
        if printf '%s\n' "$info" \
            | grep -Eq 'UUID: (Headset|Handsfree|Audio Sink|Audio Source)|Icon: audio-'; then
            printf '%s\n' "$mac"
            return 0
        fi
    done
    return 1
}

find_mac() {
    local include_paired="${1:-0}" mac=""
    if have pactl; then
        mac=$(timeout 3 pactl list cards 2>/dev/null \
            | awk '/bluez_card/{f=1} f && /api.bluez5.address/ {sub(/.*= *"/,""); sub(/".*/,""); print; exit}' || true)
    fi
    if [ -n "$mac" ]; then
        printf '%s\n' "$mac"
        return 0
    fi

    # Fallback when the card is not in pactl (headset asleep, just reconnecting,
    # or a different Bluetooth stack). Prefer a connected audio device; only
    # scan paired devices for explicit reconnect/status commands.
    have bluetoothctl || return 0
    mac=$(timeout 3 bluetoothctl devices Connected 2>/dev/null \
        | bluetooth_audio_mac || true)
    if [ -z "$mac" ] && [ "$include_paired" = "1" ]; then
        mac=$(timeout 3 bluetoothctl devices 2>/dev/null \
            | bluetooth_audio_mac || true)
    fi
    [ -n "$mac" ] && printf '%s\n' "$mac"
    return 0
}

current_profile() {
    local card; card=$(find_card) || return 1
    timeout 3 pactl list cards 2>/dev/null | awk -v c="$card" '
        $0 ~ "Name: "c {f=1}
        f && /Active Profile:/ {sub(/.*Active Profile: /,""); print; exit}
    ' || true
}

bluez_device_info() {
    [ -n "$1" ] && have bluetoothctl || return 0
    timeout 2 bluetoothctl info "$1" 2>/dev/null || true
}

# Human name of the headset, from BlueZ when possible, else from the card.
device_name() {
    local mac name card
    if [ "$#" -ge 2 ]; then
        name=$(awk -F': ' '/^[[:space:]]*Name:/{print $2; exit}' <<< "$2")
        card=$1
    else
        mac=$(find_mac 1 2>/dev/null) || mac=""
        name=$(bluez_device_info "$mac" | awk -F': ' '/^[[:space:]]*Name:/{print $2; exit}')
        card=""
        [ -n "$name" ] || card=$(find_card 2>/dev/null) || card=""
    fi
    if [ -n "$name" ]; then
        printf '%s\n' "$name"
    elif [ -n "$card" ]; then
        timeout 2 pactl list cards 2>/dev/null | awk -v c="$card" '
            $0 ~ "Name: "c {f=1}
            f && /device.description/ {sub(/.*= "/,""); sub(/".*/,""); print; exit}
        ' || true
    fi
    return 0
}

# Codec of the active profile (LDAC, AAC, SBC, SBC-XQ, mSBC, CVSD ...).
active_codec() {
    local card prof
    card=$(find_card 2>/dev/null) || return 0
    prof=$(current_profile 2>/dev/null) || return 0
    [ -n "$prof" ] || return 0
    timeout 2 pactl list cards 2>/dev/null | awk -v c="$card" -v p="$prof" '
        $0 ~ "Name: "c {f=1}
        f && $0 ~ "^[ \t]*"p":" {
            sub(/^[ \t]*/,"")
            if (match($0, /codec [^),]*/)) {
                s = substr($0, RSTART + 6, RLENGTH - 6)
                print s
            }
            exit
        }
    ' || true
}

mic_source() {
    have pactl || return 0
    timeout 3 pactl list sources short 2>/dev/null | awk '/bluez_input/{print $2; exit}' || true
}

device_connected() {
    have bluetoothctl || return 0
    local mac
    mac=$(find_mac 2>/dev/null) || mac=""
    [ -n "$mac" ] || return 0
    timeout 2 bluetoothctl info "$mac" 2>/dev/null | awk '/Connected:/{print $2; exit}' || true
}

wait_for_mic_source() {
    local tries="${1:-8}" delay="${2:-0.5}" i=0
    while [ "$i" -lt "$tries" ]; do
        if [ -n "$(mic_source)" ]; then
            return 0
        fi
        sleep "$delay"
        i=$((i+1))
    done
    return 1
}

list_card_profiles() {
    local card; card=$(find_card 2>/dev/null) || return 0
    timeout 2 pactl list cards 2>/dev/null | awk -v c="$card" '
        $0 ~ "Name: "c {f=1}
        f && /^[ \t]*Profiles:/ {inp=1; next}
        f && /Active Profile:/ {inp=0}
        f && inp && /^[ \t]+[a-z0-9_-]+: / {
            sub(/^[ \t]+/,""); sub(/:.*/,""); print "  " $0
        }
    ' || true
}

# Best-effort: BlueZ only exports Battery1 when the headset advertises it.
battery_level() {
    local mac="$1" v path
    [ -n "$mac" ] || return 0
    local bluez
    if [ "$#" -ge 2 ]; then
        bluez=$2
    else
        bluez=$(bluez_device_info "$mac")
    fi
    v=$(awk -F'[()]' '/Battery Percentage/{print $2; exit}' <<< "$bluez")
    if [ -n "$v" ]; then
        printf '%s\n' "$v"
        return 0
    fi
    have busctl || return 0
    path=$(timeout 2 busctl --system tree org.bluez 2>/dev/null \
        | tr -d ' │├└─' \
        | awk -v m="dev_${mac//:/_}" '$0 ~ m"$" {print; exit}' || true)
    [ -n "$path" ] || return 0
    v=$(timeout 2 busctl --system get-property org.bluez "$path" \
        org.bluez.Battery1 Percentage 2>/dev/null | awk '{print $2; exit}' || true)
    [ -n "$v" ] && printf '%s\n' "$v"
    return 0
}

# ------------------------------------------------------------------------------
# Volume - the headset's own speaker (sink) and microphone (source), never the
# system default device. PipeWire names them after the card's address:
#   bluez_card.AA_BB_..  ->  bluez_output.AA_BB_...N  /  bluez_input.AA_BB_...N
# (older stacks use AA:BB:.. in node names)
# Only an exact address match counts: with the headset's node missing (Music
# has no mic, standby has neither) a second Bluetooth device must never be
# picked instead.
# ------------------------------------------------------------------------------
headset_node() {   # $1 = sink | source, $2 = card (optional, saves a lookup)
    have pactl || return 0
    local kind="$1" card="${2:-}" prefix addr
    case "$kind" in
        sink)   prefix=bluez_output ;;
        source) prefix=bluez_input ;;
        *)      return 0 ;;
    esac
    [ -n "$card" ] || card=$(find_card 2>/dev/null) || return 0
    addr=${card#bluez_card.}
    # Address with underscores (current PipeWire) or colons (older stacks),
    # optionally followed by a ".N" / ".profile" suffix.
    timeout 3 pactl list "${kind}s" short 2>/dev/null \
        | awk -v p="$prefix.$addr" -v c="$prefix.${addr//_/:}" '
            $2 ~ /\.monitor$/ { next }
            $2 == p || $2 == c || index($2, p".") == 1 || index($2, c".") == 1 { print $2; exit }
        ' || true
}

# Volume of a node in percent (front-left channel), empty when unknown.
node_volume() {   # $1 = sink | source, $2 = node name
    [ -n "$2" ] || return 0
    timeout 2 pactl "get-$1-volume" "$2" 2>/dev/null \
        | awk 'match($0, /[0-9]+%/) { print substr($0, RSTART, RLENGTH - 1); exit }' || true
}

# "yes" / "no", empty when unknown.
node_muted() {   # $1 = sink | source, $2 = node name
    [ -n "$2" ] || return 0
    timeout 2 pactl "get-$1-mute" "$2" 2>/dev/null \
        | awk '/Mute:/ { print $2; exit }' || true
}

# "Label: 54%" or "Label: 54% (muted)"; fails when the level is unknown.
print_volume_line() {   # $1 = sink | source, $2 = node, $3 = label
    local vol
    vol=$(node_volume "$1" "$2")
    [ -n "$vol" ] || return 1
    if [ "$(node_muted "$1" "$2")" = "yes" ]; then
        echo "$3 ${vol}% (muted)"
    else
        echo "$3 ${vol}%"
    fi
}

# xm volume / xm mic-volume
#   (none)          print the current level
#   0-100 | N%      set an absolute level (values above 100 are capped)
#   +N | -N         nudge the level, kept inside 0-100
#   mute | unmute | toggle
volume_command() {   # $1 = sink | source, $2 = argument (optional)
    local kind="$1" arg="${2:-}" node label cur level
    if [ "$kind" = "sink" ]; then label="Speaker"; else label="Mic"; fi

    node=$(headset_node "$kind")
    if [ -z "$node" ]; then
        if [ "$kind" = "source" ] && [ "$(machine_status)" = "a2dp" ]; then
            echo "The headset mic only exists in the Call profile. Run: $APP_NAME call" >&2
        else
            echo "No headset ${label,,} found. Is your headset connected?" >&2
        fi
        return 1
    fi

    case "$arg" in
        "")
            print_volume_line "$kind" "$node" "$label:" \
                || { echo "Could not read the ${label,,} volume." >&2; return 1; }
            return 0
            ;;
        mute)   timeout 3 pactl "set-$kind-mute" "$node" 1      || return 1; echo "$label muted";   return 0 ;;
        unmute) timeout 3 pactl "set-$kind-mute" "$node" 0      || return 1; echo "$label unmuted"; return 0 ;;
        toggle)
            timeout 3 pactl "set-$kind-mute" "$node" toggle || return 1
            if [ "$(node_muted "$kind" "$node")" = "yes" ]; then
                echo "$label muted"
            else
                echo "$label unmuted"
            fi
            return 0
            ;;
        +[0-9]*|-[0-9]*)
            [[ "${arg%\%}" =~ ^[+-][0-9]{1,3}$ ]] || { echo "Not a volume step: $arg" >&2; return 2; }
            cur=$(node_volume "$kind" "$node")
            [ -n "$cur" ] || { echo "Could not read the ${label,,} volume." >&2; return 1; }
            arg=${arg%\%}
            if [ "${arg:0:1}" = "-" ]; then
                level=$(( cur - 10#${arg:1} ))
            else
                level=$(( cur + 10#${arg:1} ))
            fi
            ;;
        [0-9]*)
            [[ "${arg%\%}" =~ ^[0-9]{1,3}$ ]] || { echo "Not a volume level: $arg (use 0-100)" >&2; return 2; }
            level=$(( 10#${arg%\%} ))
            ;;
        *)
            echo "Unknown volume option: $arg (use 0-100, +N, -N, mute, unmute or toggle)" >&2
            return 2
            ;;
    esac

    [ "$level" -lt 0 ]   && level=0
    [ "$level" -gt 100 ] && level=100
    timeout 3 pactl "set-$kind-volume" "$node" "${level}%" || {
        echo "Could not set the ${label,,} volume." >&2
        return 1
    }
    echo "$label volume: ${level}%"
}

wait_for_card() {
    local i=0
    while [ "$i" -lt 20 ]; do
        if timeout 1 pactl list cards short 2>/dev/null | grep -q 'bluez_card'; then
            return 0
        fi
        sleep 0.5
        i=$((i+1))
    done
    return 1
}

# ------------------------------------------------------------------------------
# Machine-readable status (used by the KDE Plasma widget).
#   Prints EXACTLY ONE token and ALWAYS exits 0, so the widget can never end up
#   parsing an error message, a stack trace or a half-written line:
#     a2dp   - headset connected, hi-fi profile (music, no mic)
#     hfp    - headset connected, hands-free profile (mic + speaker)
#     off    - headset connected, audio profile standby / off
#     none   - no Bluetooth audio card (headset off / disconnected)
#     error  - dependency missing or the stack could not be queried
# Must stay fast: it is polled every couple of seconds by the panel applet.
# ------------------------------------------------------------------------------
machine_status() {
    have pactl || { echo "error"; return 0; }

    local cards card prof
    cards=$(cards_list)
    card=$(card_from_dump "$cards")
    if [ -z "$card" ]; then
        # Card not in pactl. Check if a Bluetooth audio device is connected
        # without spawning pulseaudio_conflict or a second pactl list cards.
        local mac conn
        if have bluetoothctl; then
            mac=$(timeout 3 bluetoothctl devices Connected 2>/dev/null \
                | bluetooth_audio_mac || true)
            if [ -n "$mac" ]; then
                conn=$(timeout 2 bluetoothctl info "$mac" 2>/dev/null | awk '/Connected:/{print $2; exit}' || true)
                if [ "$conn" = "yes" ]; then
                    echo "off"
                    return 0
                fi
            fi
        fi
        echo "none"
        return 0
    fi

    prof=$(profile_from_dump "$cards" "$card")
    profile_state "$prof"
}

profile_label() {
    case "$1" in
        headset-head-unit*) echo "HFP call profile, mic + speaker" ;;
        a2dp-sink*)         echo "A2DP music profile, no mic" ;;
        off|"")             echo "standby" ;;
        *)                  echo "$1" ;;
    esac
}

print_info_json() {
    local cards="" state card="" prof="" mac="" name="" codec="" mic="" battery="" conn="" wp bluez=""
    if have pactl; then
        cards=$(cards_list)
        card=$(card_from_dump "$cards")
    fi

    if [ -n "$card" ]; then
        prof=$(profile_from_dump "$cards" "$card")
        state=$(profile_state "$prof")
        mac=$(mac_from_dump "$cards" "$card")
        codec=$(codec_from_dump "$cards" "$card" "$prof")
    fi

    if [ -z "$mac" ] && have bluetoothctl; then
        mac=$(timeout 3 bluetoothctl devices Connected 2>/dev/null \
            | bluetooth_audio_mac || true)
        if [ -z "$mac" ]; then
            mac=$(timeout 3 bluetoothctl devices 2>/dev/null \
                | bluetooth_audio_mac || true)
        fi
    fi

    bluez=$(bluez_device_info "$mac")
    conn=$(awk '/Connected:/{print $2; exit}' <<< "$bluez")

    if [ -z "$card" ]; then
        if ! have pactl; then
            state="error"
        elif [ "$conn" = "yes" ]; then
            state="off"
        else
            state="none"
        fi
    fi

    name=$(awk -F': ' '/^[[:space:]]*Name:/{print $2; exit}' <<< "$bluez")
    if [ -z "$name" ] && [ -n "$card" ]; then
        name=$(desc_from_dump "$cards" "$card")
    fi
    battery=$(battery_level "$mac" "$bluez")
    case "$battery" in
        ''|*[!0-9]*) battery="" ;;
    esac
    if [ -f "$WP_CONF" ]; then wp=true; else wp=false; fi

    local sink="" src="" spk_vol="" spk_mute="" mic_vol="" mic_mute=""
    if [ -n "$card" ]; then
        sink=$(headset_node sink "$card")
        src=$(headset_node source "$card")
        mic="$src"
    fi
    spk_vol=$(node_volume sink "$sink")
    spk_mute=$(node_muted sink "$sink")
    mic_vol=$(node_volume source "$src")
    mic_mute=$(node_muted source "$src")

    printf '{"state":"%s","profile":%s,"codec":%s,"device":%s,"mac":%s,' \
        "$(json_str "$state")" \
        "$([ -n "$prof" ]   && printf '"%s"' "$(json_str "$prof")"   || printf 'null')" \
        "$([ -n "$codec" ]  && printf '"%s"' "$(json_str "$codec")"  || printf 'null')" \
        "$([ -n "$name" ]   && printf '"%s"' "$(json_str "$name")"   || printf 'null')" \
        "$([ -n "$mac" ]    && printf '"%s"' "$(json_str "$mac")"    || printf 'null')"
    printf '"mic":%s,"connected":%s,"wp_config":%s,"battery":%s,' \
        "$([ -n "$mic" ] && printf 'true' || printf 'false')" \
        "$([ "$conn" = "yes" ] && printf 'true' || printf 'false')" \
        "$wp" \
        "$([ -n "$battery" ] && printf '%s' "$battery" || printf 'null')"
    printf '"speaker_volume":%s,"speaker_muted":%s,"mic_volume":%s,"mic_muted":%s}\n' \
        "$(json_int "$spk_vol")" "$(json_bool "$spk_mute")" \
        "$(json_int "$mic_vol")" "$(json_bool "$mic_mute")"
}

json_int() {
    case "$1" in ''|*[!0-9]*) printf 'null' ;; *) printf '%d' "$((10#$1))" ;; esac
}

json_bool() {
    case "$1" in yes) printf 'true' ;; no) printf 'false' ;; *) printf 'null' ;; esac
}

print_info_human() {
    local state card prof mac name codec mic
    state=$(machine_status)
    card=$(find_card 2>/dev/null) || card=""
    prof=$(current_profile 2>/dev/null) || prof=""
    mac=$(find_mac 1 2>/dev/null) || mac=""
    name=$(device_name)
    codec=$(active_codec)
    mic=$(mic_source)

    if [ -n "$name" ]; then
        if [ -n "$mac" ]; then
            echo "Device:  $name ($mac)"
        else
            echo "Device:  $name"
        fi
    fi
    if [ "$state" = "none" ]; then
        echo "State:   none (headset not connected)"
    elif [ "$state" = "error" ]; then
        echo "State:   error (could not read the audio profile)"
    else
        echo "State:   $state ($(profile_label "$prof"))"
    fi
    [ -n "$prof" ]  && echo "Profile: $prof"
    [ -n "$codec" ] && echo "Codec:   $codec"
    if [ -n "$mic" ]; then
        echo "Mic:     available ($mic)"
    else
        echo "Mic:     not available in this profile"
    fi
    if [ -f "$WP_CONF" ]; then
        echo "Config:  xm WirePlumber drop-in installed"
    else
        echo "Config:  WirePlumber defaults (auto-switching on)"
    fi
    local battery; battery=$(battery_level "$mac")
    [ -n "$battery" ] && echo "Battery: ${battery}%"
    if [ -n "$card" ]; then
        print_volume_line sink   "$(headset_node sink "$card")"   "Speaker:" || true
        print_volume_line source "$(headset_node source "$card")" "Mic vol:" || true
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Microphone self-test
#   human: prints progress + VERDICT line (unchanged behaviour)
#   --json: stdout is ONLY a JSON object, progress goes to stderr
# ------------------------------------------------------------------------------
run_mic_test() {
    local mode="${1:-human}" live_file="${2:-}"
    require pactl parec python3

    local prof src
    prof=$(current_profile 2>/dev/null) || prof=""
    src=$(mic_source)

    if [ -z "$src" ]; then
        if [ "$mode" = "json" ]; then
            printf '{"ok":false,"error":"no-mic-source","verdict":"error","label":"NO MIC","levels":[]}\n'
        else
            echo "No headset mic source found; run '$APP_NAME call' first." >&2
        fi
        return 1
    fi

    if [ "$mode" = "json" ]; then
        echo "Recording 5s from $src ..." >&2
    else
        case "$prof" in
            headset-head-unit*) : ;;
            *) echo "NOTE: not in a mic-capable profile ($prof). Run '$APP_NAME call' first." ;;
        esac
        echo "Recording 5s from $src - TALK NOW (say a few sentences)..."
    fi

    python3 - "$mode" "$live_file" "$src" <<'PY'
import array
import json
import math
import os
import select
import subprocess
import sys
import time

mode = sys.argv[1]
live_path = sys.argv[2]
source = sys.argv[3]

sample_rate = 48000
bar_count = 50
chunk_samples = sample_rate // 10          # 100 ms per live level
chunk_bytes = chunk_samples * 2            # s16le

# Read parec directly instead of recording to a file first, so each 100 ms
# chunk can be published to the live sidecar while the five seconds are still
# running. One process owns the microphone; the widget only polls the file.
# A low server-side latency is what makes parec deliver 100 ms chunks while
# the test is running. With parec's default buffer the whole recording arrives
# in a burst near the end, which looks like a frozen waveform.
proc = subprocess.Popen(
    ["parec", "--rate=48000", "--channels=1", "--format=s16le",
     "--latency-msec=50", "-d", source],
    stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,
    bufsize=0,
)

live = None
if live_path:
    try:
        live = open(live_path, "w", buffering=1, encoding="utf-8")
    except OSError:
        # A writable sidecar is a UI convenience, never a reason to fail a test.
        live = None

levels = []
peak = 0
samples = 0
pending = b""
deadline = time.monotonic() + 6.0   # five seconds recorded, one second slack

try:
    fd = proc.stdout.fileno()
    while len(levels) < bar_count and time.monotonic() < deadline:
        remaining = deadline - time.monotonic()
        ready, _, _ = select.select([fd], [], [], min(0.25, remaining))
        if not ready:
            continue

        block = os.read(fd, chunk_bytes - len(pending))
        if not block:
            break
        pending += block

        while len(pending) >= chunk_bytes and len(levels) < bar_count:
            raw, pending = pending[:chunk_bytes], pending[chunk_bytes:]
            audio = array.array("h")
            audio.frombytes(raw)
            p = max((abs(x) for x in audio), default=0)
            peak = max(peak, p)
            samples += len(audio)

            if p > 0:
                db = 20 * math.log10(p / 32768.0)
                level = max(0.0, min(1.0, (db + 60.0) / 60.0))
            else:
                level = 0.0
            levels.append(round(level, 3))
            if live is not None:
                live.write(f"{level:.3f}\n")
finally:
    if live is not None:
        live.close()
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            proc.kill()

# The final JSON contract is always 50 bars, even if the stream stalled early.
while len(levels) < bar_count:
    levels.append(0.0)

duration = round(samples / float(sample_rate), 2)
dbfs = round(20 * math.log10(peak / 32768.0), 1) if peak > 0 else -96.0

if peak > 800:
    verdict, label = "live", "LIVE"
elif peak > 150:
    verdict, label = "quiet", "QUIET"
else:
    verdict, label = "silent", "SILENT"

if mode == "json":
    print(json.dumps({
        "ok": True,
        "verdict": verdict,
        "label": label,
        "peak": peak,
        "peak_dbfs": dbfs,
        "duration": duration,
        "levels": levels,
    }))
else:
    print(f"samples={samples}  peak={peak}/32767  ({dbfs:.1f} dBFS)")
    if verdict == "live":
        print("VERDICT: LIVE - microphone is working")
    elif verdict == "quiet":
        print("VERDICT: QUIET - barely hearing you; move closer / raise headset mic volume")
    else:
        print("VERDICT: SILENT - run 'xm reset' then 'xm test' again")
PY
}

# ------------------------------------------------------------------------------
# Reconnect / link recovery
# ------------------------------------------------------------------------------
# Connection controls do not reset a healthy link or change audio profiles.
set_connection() {
    require bluetoothctl
    local action="$1" mac conn wanted i
    mac=$(find_mac 1)
    if [ -z "$mac" ]; then
        echo "No known Bluetooth headset found. Pair your headset first." >&2
        return 1
    fi
    conn=$(timeout 2 bluetoothctl info "$mac" 2>/dev/null | awk '/Connected:/{print $2; exit}' || true)
    if [ "$action" = toggle ]; then
        case "$conn" in
            yes) action=disconnect ;;
            no)  action=connect ;;
            *) echo "Could not read the headset connection state." >&2; return 1 ;;
        esac
    fi
    if [ "$action" = connect ]; then wanted=yes; else wanted=no; fi
    if [ "$conn" = "$wanted" ]; then
        echo "Headset already ${action}ed."
        return 0
    fi
    if ! timeout 12 bluetoothctl "$action" "$mac"; then
        echo "Could not $action the headset. Check Bluetooth, headset power and range." >&2
        return 1
    fi
    for i in {1..10}; do
        conn=$(timeout 2 bluetoothctl info "$mac" 2>/dev/null | awk '/Connected:/{print $2; exit}' || true)
        if [ "$conn" = "$wanted" ]; then
            echo "Headset ${action}ed."
            return 0
        fi
        sleep 0.3
    done
    echo "Could not confirm the headset is ${action}ed." >&2
    return 1
}

reconnect() {
    require bluetoothctl pactl

    local mac
    mac=$(find_mac 1)
    if [ -z "$mac" ]; then
        echo "Could not determine headset MAC; skipping reconnect." >&2
        return 1
    fi

    local attempt conn
    for attempt in 1 2 3; do
        echo "Resetting Bluetooth link on $mac (attempt $attempt/3) ..."
        timeout 6  bluetoothctl disconnect "$mac" >/dev/null 2>&1 || true
        sleep 1
        timeout 12 bluetoothctl connect    "$mac" >/dev/null 2>&1 || true

        if wait_for_card; then
            conn=$(timeout 2 bluetoothctl info "$mac" 2>/dev/null \
                | awk '/Connected:/{print $2; exit}' || true)
            # The card only exists while the link is up. An empty bluetoothctl
            # answer is not a failure: trust the card rather than reconnect a
            # second and third time for a status string we could not read.
            if [ "$conn" != "no" ]; then
                echo "Reconnected."
                return 0
            fi
        fi
        sleep 2
    done

    echo "Could not reconnect the headset after 3 attempts." >&2
    echo "Check that it is powered on, in range, and not connected to another device." >&2
    return 1
}

profile_available() {
    local prof="$1" cards="${2:-}" card="${3:-}"
    [ -n "$card" ] || card=$(find_card 2>/dev/null) || return 1
    [ -n "$cards" ] || cards=$(cards_list)
    awk -v c="$card" -v p="$prof" '
        $0 ~ "Name: "c {f=1}
        f && /^[ \t]*Profiles:/ {inp=1; next}
        f && /Active Profile:/ {inp=0}
        f && inp && $0 ~ "^[ \t]*"p":" {
            if ($0 ~ /available: no/) exit 1
            found=1
        }
        END {exit !found}
    ' <<< "$cards"
}

# Resolve a logical profile to a codec-specific variant the card actually
# offers. This is what lets a headset with no mSBC (or no LDAC/AAC) still use
# the same Call/Music commands: CVSD and SBC are the mandatory fallbacks.
resolve_profile() {
    local wanted="$1" card="${2:-}" cards alt
    [ -n "$card" ] || card=$(find_card 2>/dev/null) || return 1
    cards=$(cards_list)
    profile_available "$wanted" "$cards" "$card" && { printf '%s\n' "$wanted"; return 0; }
    case "$wanted" in
        headset-head-unit)
            for alt in headset-head-unit-msbc headset-head-unit-cvsd; do
                profile_available "$alt" "$cards" "$card" && { printf '%s\n' "$alt"; return 0; }
            done
            ;;
        a2dp-sink)
            for alt in a2dp-sink-ldac a2dp-sink-aac a2dp-sink-aptx-hd \
                       a2dp-sink-aptx_hd a2dp-sink-aptx a2dp-sink-sbc_xq \
                       a2dp-sink-sbc-xq a2dp-sink-sbc; do
                profile_available "$alt" "$cards" "$card" && { printf '%s\n' "$alt"; return 0; }
            done
            ;;
    esac
    return 1
}

_XM_RESTORE_PAUSE_PLAYBACK=0
restore_pause_playback() {
    if [ "${_XM_RESTORE_PAUSE_PLAYBACK:-0}" = "1" ]; then
        _XM_RESTORE_PAUSE_PLAYBACK=0
        timeout 2 wpctl settings linking.pause-playback true >/dev/null 2>&1 || true
    fi
}

wait_for_sink() {
    local card="$1" tries="${2:-20}" delay="${3:-0.05}" i=0
    while [ "$i" -lt "$tries" ]; do
        if [ -n "$(headset_node sink "$card")" ]; then
            return 0
        fi
        sleep "$delay"
        i=$((i+1))
    done
    return 1
}

set_profile() {
    local wanted="$1" card prof
    card=$(find_card) || return 1

    # Right after a reconnect the card can appear before all its profiles do.
    # Wait briefly for a usable variant (preferred or mandatory fallback)
    # instead of failing the first switch after a Fix.
    local i=0
    while [ "$i" -lt 16 ]; do
        prof=$(resolve_profile "$wanted" "$card" 2>/dev/null) || prof=""
        [ -n "$prof" ] && break
        sleep 0.5
        i=$((i+1))
    done
    if [ -z "$prof" ]; then
        echo "Profile '$wanted' is not offered by this Bluetooth card." >&2
        echo "Available profiles on this card:" >&2
        list_card_profiles >&2
        return 1
    fi

    # Switching A2DP <-> HFP replaces the headset's output sink node. When
    # WirePlumber's linking.pause-playback is true, removing the old sink
    # pauses playing media. Disable it only across the switch so real
    # disconnects still pause playback.
    local had_sink="" pause_was=""
    if have wpctl; then
        pause_was=$(timeout 2 wpctl settings linking.pause-playback 2>/dev/null \
            | awk '/^Value:/{print $2; exit}' || true)
        if [ "$pause_was" = "true" ]; then
            had_sink=$(headset_node sink "$card")
            if timeout 2 wpctl settings linking.pause-playback false >/dev/null 2>&1; then
                _XM_RESTORE_PAUSE_PLAYBACK=1
                trap restore_pause_playback EXIT
            fi
        fi
    fi

    echo "Switching '$card' -> $prof ..."
    timeout 5 pactl set-card-profile "$card" "$prof" || {
        restore_pause_playback
        echo "Failed to set profile '$prof'." >&2
        echo "Available profiles on this card:" >&2
        list_card_profiles >&2
        return 1
    }

    # pactl normally applies the profile synchronously, but give WirePlumber a
    # short bounded window instead of sleeping for a full second. Polling also
    # covers systems where the active profile appears a little later.
    local active="" i=0
    while [ "$i" -lt 20 ]; do
        active=$(current_profile 2>/dev/null) || active=""
        [ "$active" = "$prof" ] && break
        sleep 0.05
        i=$((i+1))
    done
    if [ "$active" != "$prof" ]; then
        active=$(current_profile 2>/dev/null) || active=""
    fi

    # HFP also needs its SCO source. Wait only when it is not already there;
    # on a healthy link this returns immediately.
    case "$prof" in
        headset-head-unit*) wait_for_mic_source 20 0.05 || true ;;
    esac

    if [ "$_XM_RESTORE_PAUSE_PLAYBACK" = "1" ]; then
        [ -n "$had_sink" ] && wait_for_sink "$card" 20 0.05 || true
        restore_pause_playback
    fi

    echo "Active profile now: ${active:-unknown}"
}

# ------------------------------------------------------------------------------
# Doctor - one screen that answers "why is my mic not working?"
# ------------------------------------------------------------------------------
run_doctor() {
    local fails=0 warns=0
    pass() { printf '  OK    %s\n' "$*"; }
    warn() { printf '  WARN  %s\n' "$*"; warns=$((warns+1)); }
    fail() { printf '  FAIL  %s\n' "$*"; fails=$((fails+1)); }

    echo "xm doctor - Bluetooth headset audio check"
    echo

    echo "Stack"
    for c in pactl bluetoothctl parec python3; do
        if have "$c"; then
            pass "$c found"
        else
            fail "$c missing"
        fi
    done
    if pactl info >/dev/null 2>&1; then
        pass "PulseAudio/PipeWire server reachable"
        if pulseaudio_conflict; then
            fail "standalone PulseAudio is running. $PULSE_HINT"
        fi
    else
        fail "cannot reach the PipeWire/PulseAudio server"
    fi
    if systemctl --user is-active --quiet wireplumber 2>/dev/null; then
        pass "WirePlumber service is running"
    elif pgrep -x wireplumber >/dev/null 2>&1; then
        pass "WirePlumber process is running"
    else
        warn "WirePlumber does not look active"
    fi
    if systemctl is-active --quiet bluetooth 2>/dev/null; then
        pass "Bluetooth service is running"
    else
        warn "Bluetooth service does not look active (could not check)"
    fi

    echo
    echo "Headset"
    local mac name card prof codec src conn
    mac=$(find_mac 1 2>/dev/null) || mac=""
    name=$(device_name)
    card=$(find_card 2>/dev/null) || card=""
    prof=$(current_profile 2>/dev/null) || prof=""
    codec=$(active_codec)
    src=$(mic_source)
    conn=$(device_connected)

    if [ -n "$name" ]; then
        pass "headset: $name${mac:+ ($mac)}"
    else
        fail "no Bluetooth headset detected"
    fi
    if [ "$conn" = "yes" ]; then
        pass "Bluetooth link connected"
    elif [ -n "$mac" ]; then
        warn "headset is paired but not connected"
    fi
    if [ -n "$card" ]; then
        pass "audio card present: $card"
    else
        fail "no bluez audio card in PipeWire"
    fi
    if [ -n "$prof" ]; then
        pass "active profile: $prof${codec:+ (codec $codec)}"
        case "$prof" in
            headset-head-unit*) pass "mic-capable profile is active" ;;
            a2dp-sink*)         warn "music profile active - no microphone (run: $APP_NAME call)" ;;
            bap-*)              warn "LE Audio/LC3 profile active - xm Call/Music targets Classic A2DP/HFP; use Classic Audio mode" ;;
            *)                  warn "profile '$prof' is not a known call/music profile" ;;
        esac
    fi
    if [ -n "$src" ]; then
        pass "headset microphone source: $src"
    else
        warn "no headset microphone source (normal in A2DP / between calls)"
    fi

    echo
    echo "xm configuration"
    if [ -f "$WP_CONF" ]; then
        pass "WirePlumber drop-in installed"
    else
        warn "WirePlumber drop-in missing - automatic profile switching is on"
    fi
    if [ -n "$prof" ] && [ -n "$card" ]; then
        pass "profiles offered by the card:"
        timeout 2 pactl list cards 2>/dev/null | awk -v c="$card" '
            $0 ~ "Name: "c {f=1}
            f && /^[ \t]+[a-z0-9-]+: / && !/Active Profile/ {sub(/^[ \t]+/,""); sub(/:.*/,""); print "          " $0}
        ' | head -8
    fi

    echo
    if [ "$fails" -gt 0 ]; then
        echo "Result: $fails problem(s), $warns warning(s)."
        return 1
    elif [ "$warns" -gt 0 ]; then
        echo "Result: no hard failures, $warns warning(s)."
        return 0
    fi
    echo "Result: everything looks healthy."
    return 0
}

# ------------------------------------------------------------------------------
# Commands
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
$APP_NAME - Bluetooth headset meeting helper (Sony WH-1000XM2-XM6 / WF-1000XM3-XM6 and other A2DP + HFP headsets)

Usage: $APP_NAME <command> [--json]

  call      Switch to HFP/mSBC   -> microphone + speaker BOTH work (use before a meeting)
  music     Switch to A2DP/LDAC  -> best-quality output only, no mic (use after a meeting)
  status    Show the current Bluetooth audio profile
           (add --machine to print one bare token: a2dp | hfp | off | none | error,
            used by the KDE Plasma widget)
  info      Show device, codec, mic and config details (add --json for machines)
  test      Record 5s from the mic and report LIVE / QUIET / SILENT (talk during it)
           (add --json for the verdict and a 50-bar level waveform)
  connect   Connect the known headset without resetting its link
  disconnect Disconnect the headset (keep it paired)
  toggle    Toggle the headset Bluetooth connection
  volume [0-100|+N|-N|mute|unmute|toggle]
            Show or set the headset speaker volume (capped at 100%)
  mic-volume [0-100|+N|-N|mute|unmute|toggle]
            Show or set the headset mic volume (Call profile only)
  reset     Reconnect the headset to clear a dead/silent mic link
  reconnect Alias for reset
  fix       reconnect + switch to 'call' profile in one shot (pre-meeting one-liner)
  doctor    Diagnose PipeWire, WirePlumber, BlueZ, profile and mic state
  defaults-reset
            Remove the WirePlumber drop-in and restore automatic profile switching

Typical meeting workflow:
  1) $APP_NAME call            # BEFORE joining
  2) In Teams/Zoom set  Speaker = <your headset>  and  Microphone = <your headset>
  3) $APP_NAME music           # AFTER the meeting, back to hi-fi audio
EOF
}

cmd="${1:-}"

# --- Machine-readable status is handled BEFORE the dependency gate so it never
# --- exits non-zero on a machine that simply lacks the audio stack. It reports
# --- 'error' itself instead, and always prints exactly one token on stdout.
if [ "$cmd" = "status" ] && [ "${2:-}" = "--machine" ]; then
    machine_status
    exit 0
fi

case "$cmd" in
    connect|disconnect|toggle)
        set_connection "$cmd"
        ;;
    call)
        require pactl bluetoothctl
        set_profile headset-head-unit
        echo "In Teams/Zoom set Speaker = your headset and Microphone = your headset."
        ;;
    music)
        require pactl bluetoothctl
        set_profile a2dp-sink
        ;;
    volume|mic-volume)
        require pactl
        [ "$#" -le 2 ] || { echo "Usage: $APP_NAME $cmd [0-100|+N|-N|mute|unmute|toggle]" >&2; exit 2; }
        if [ "$cmd" = "volume" ]; then kind=sink; else kind=source; fi
        rc=0
        volume_command "$kind" "${2:-}" || rc=$?
        exit "$rc"
        ;;
    status)
        require pactl bluetoothctl
        card=$(find_card 2>/dev/null) || card=""
        if [ -z "$card" ]; then
            echo "State:   none - no headset connected"
            name=$(device_name)
            [ -n "$name" ] && echo "Device:  $name (paired, not connected)"
            exit 0
        fi
        echo "Profile: $(current_profile)"
        echo "Device:  $(device_name)"
        codec=$(active_codec)
        [ -n "$codec" ] && echo "Codec:   $codec"
        ;;

    info)
        if [ "${2:-}" = "--json" ]; then
            print_info_json
        else
            print_info_human
        fi
        ;;
    test)
        # Internal options for the applet: --live-file PATH receives one real
        # 100 ms level per line while the recording is still in progress.
        test_mode="human"
        test_live_file=""
        shift
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --json) test_mode="json" ;;
                --live-file=*) test_live_file="${1#*=}" ;;
                --live-file)
                    shift
                    [ "$#" -gt 0 ] || {
                        echo "--live-file needs a path" >&2
                        exit 2
                    }
                    test_live_file="$1"
                    ;;
                *)
                    echo "Unknown option for '$APP_NAME test': $1" >&2
                    exit 2
                    ;;
            esac
            shift
        done
        run_mic_test "$test_mode" "$test_live_file"
        ;;
    reset|reconnect)
        reconnect
        echo "Profile now: $(current_profile)"
        ;;
    fix)
        reconnect
        set_profile headset-head-unit
        # Give PipeWire a moment to publish the SCO source after the switch.
        if wait_for_mic_source; then
            echo "Ready for meeting (microphone + speaker on the headset)."
        else
            echo "Switched to Call, but the mic source is not visible yet." >&2
            echo "If people cannot hear you, run '$APP_NAME doctor'." >&2
        fi
        ;;
    doctor)
        run_doctor
        ;;
    defaults-reset)
        if [ -f "$WP_CONF" ]; then
            rm -f "$WP_CONF"
            echo "Removed ${WP_CONF}"
        else
            echo "The xm WirePlumber drop-in was not installed."
        fi
        echo "Restarting WirePlumber (auto-switching back on)..."
        if systemctl --user restart wireplumber 2>/dev/null; then
            echo "WirePlumber restarted: automatic A2DP/HFP switching is on again."
        else
            echo "Could not restart WirePlumber automatically; run:" >&2
            echo "  systemctl --user restart wireplumber" >&2
        fi
        ;;
    -h|--help|help)
        usage
        exit 0
        ;;
    "")
        usage
        exit 1
        ;;
    *)
        echo "Unknown command: $cmd" >&2
        echo
        usage
        exit 1
        ;;
esac
