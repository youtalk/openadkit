#!/usr/bin/env bash
# The exec scripts the S-CORE launch manager starts: each one removes the
# stale ready file BEFORE podman starts, exec's (so the PID the launch manager
# watches is podman's), and carries the container boundary. The board script
# and the SIL script must carry the same boundary, or the SIL proves a
# boundary the board does not have.
set -u
name=test-x5h-score-exec
here=$(cd "$(dirname "$0")" && pwd)
board="$here/../scripts/x5h-score-vp.sh"; sil="$here/../score/sil/sil-vp.sh"
fail() { echo "TEST_FAIL $name reason=$1"; exit 1; }
for s in "$board" "$sil" "$here/../scripts/x5h-score-camera.sh" "$here/../score/sil/sil-camera.sh"; do
    [ -f "$s" ] || fail "missing_$(basename "$s")"
done
boundary='--rm --replace --network=host --cgroups=split --log-driver=passthrough --pull=never'
vp_boundary="$boundary --ipc=host --pid=host --privileged -v /tmp:/tmp"
# Each forwarded variable is checked as "-e NAME" on a code line: the bare
# name also appears in the script's own rm -f line.
vp_env='IDENTIFIER LCM_ALIVE_INTERFACE_PATH SCORE_VP_FRAME_MAX_MS SCORE_VP_READY_FILE'
code() { grep -v '^[[:space:]]*#' "$1"; }
for s in "$board" "$sil"; do
    body=$(code "$s")
    for tok in $vp_boundary; do
        grep -q -- "$tok" <<<"$body" || fail "$(basename "$s")_missing_$tok"
    done
    for v in $vp_env; do
        grep -qE -- "-e $v( |\\\\|\$)" <<<"$body" || fail "$(basename "$s")_missing_-e_$v"
    done
done
for s in "$here/../scripts/x5h-score-camera.sh" "$here/../score/sil/sil-camera.sh"; do
    body=$(code "$s")
    for tok in $boundary; do
        grep -q -- "$tok" <<<"$body" || fail "$(basename "$s")_missing_$tok"
    done
done
# EP v2.0.1 and the cacr map. The ARC set must come from the same release as
# the EP library, so the board script mounts no ARC set of its own and both
# configs point the EP at the set shipped with it. The EP appends
# /arc_prog_npus itself, so the path is its parent. The artifact set is the
# one compiled with EP v2.0.1: EP v1.1.0 sets do not run on it.
grep -q 'arc_prog_npus\|ort-rootfs' <<<"$(code "$board")" && fail board_overrides_arc_set
for c in vision_pilot.conf vision_pilot.capture.conf vision_pilot.clips.conf; do
    conf="$here/../components/demo/$c"
    grep -qx 'engine.arc_prog_path *= /npu/ort-2.0.1/binary' "$conf" || fail "arc_prog_path_$c"
    grep -qx 'engine.artifacts_dir *= /npu/perf/merged/v7c64carla_frozen_s3cal_v201_artifacts' "$conf" || fail "artifacts_dir_$c"
    grep -qx 'model.merged_path *= /npu/perf/merged/v7c64carla_frozen_s3cal_v201_artifacts/v7c64carla_frozen.onnx' "$conf" || fail "merged_path_$c"
done
# The DisplayPort backup: the KMS sink alone turns the HUD on, and only while
# a monitor shows it. visualization_on composes the HUD on every frame, so it
# stays off in the demo configuration.
demo_conf="$here/../components/demo/vision_pilot.conf"
grep -qx 'kms_display *= rcar-vcon' "$demo_conf" || fail demo_conf_kms_display
grep -qx 'visualization_on *= false' "$demo_conf" || fail demo_conf_visualization_on
# The clip source: the speed limit of the clips, the HUD and the port of the
# WebRTC view, and the port of the dashboard feed.
clips_conf="$here/../components/demo/vision_pilot.clips.conf"
for line in 'speed_limit              = 33.3' 'visualization_on         = true' \
            'webrtc_port              = 8081' 'dashboard_port           = 8090'; do
    grep -qxF -- "$line" "$clips_conf" || fail "clips_conf_${line%% *}"
done
# Run the board VisionPilot script with fake systemd-cat and podman.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/run"
printf '#!/bin/sh\nshift 2\nexec "$@"\n' > "$tmp/bin/systemd-cat"
cat > "$tmp/bin/podman" <<'EOT'
#!/bin/sh
echo $$ > "$PIDFILE"
[ -e "$SCORE_VP_READY_FILE" ] && echo stale > "$STALEFILE"
printf '%s\n' "$@" > "${ARGSFILE:-/dev/null}"
exit 0
EOT
chmod +x "$tmp/bin/systemd-cat" "$tmp/bin/podman"
touch "$tmp/run/vp.ready"
sed -e "s#/usr/bin/systemd-cat#$tmp/bin/systemd-cat#; s#/usr/bin/podman#$tmp/bin/podman#; s#mkdir -p /run/score#mkdir -p $tmp/run#" \
    -e "s#/etc/containers/systemd/x5h-source.env#$tmp/x5h-source.env#" \
    "$board" > "$tmp/vp.sh"
PIDFILE="$tmp/pid" STALEFILE="$tmp/stale" SCORE_VP_READY_FILE="$tmp/run/vp.ready" sh "$tmp/vp.sh" &
spid=$!
wait "$spid" || fail script_failed
[ -e "$tmp/stale" ] && fail ready_file_not_removed_before_podman
[ "$(cat "$tmp/pid")" = "$spid" ] || fail podman_not_execd
# The source file selects the VisionPilot configuration. Only the exact word
# "clips" selects the clip source. Another word, or no file, must give the
# podman arguments of the CARLA source.
run_src() {  # $1 = the case, $2 = the line of the source file (empty = no file)
    rm -f "$tmp/x5h-source.env"
    [ -z "$2" ] || echo "$2" > "$tmp/x5h-source.env"
    PIDFILE="$tmp/pid" STALEFILE="$tmp/stale" ARGSFILE="$tmp/args.$1" SCORE_VP_READY_FILE="$tmp/run/vp.ready" \
        sh "$tmp/vp.sh" || fail "$1_script_failed"
}
run_src src_clips X5H_SOURCE=clips
run_src src_carla X5H_SOURCE=carla
run_src src_missing ''
run_src src_unknown X5H_SOURCE=video
etc=/etc/containers/systemd; cfg=/usr/share/visionpilot/config
grep -qxF "$etc/vision_pilot.clips.conf:$cfg/vision_pilot.conf:ro,z" "$tmp/args.src_clips" || fail src_clips_conf
grep -qxF "$etc/H_openlane.yaml:$cfg/H.yaml:ro,z" "$tmp/args.src_clips" || fail src_clips_homography
# podman refuses two mounts on one path.
grep -qxF "$etc/vision_pilot.conf:$cfg/vision_pilot.conf:ro,z" "$tmp/args.src_clips" && fail src_clips_two_confs
grep -qxF "$etc/vision_pilot.conf:$cfg/vision_pilot.conf:ro,z" "$tmp/args.src_carla" || fail src_carla_conf
grep -q 'H\.yaml\|clips\.conf' "$tmp/args.src_carla" && fail src_carla_clip_mounts
cmp -s "$tmp/args.src_carla" "$tmp/args.src_missing" || fail src_missing_differs
cmp -s "$tmp/args.src_carla" "$tmp/args.src_unknown" || fail src_unknown_differs
echo "TEST_PASS $name"
