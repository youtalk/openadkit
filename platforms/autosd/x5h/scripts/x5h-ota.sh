#!/bin/sh
# x5h-ota: OTA hook for the X5H board. An update agent calls it to stage,
# apply and judge the components that the profile lists.
#   x5h-ota init <payload-file>
#   x5h-ota install <component> <source>
#   x5h-ota activate | status | rollback | verify
# State, conf and profile files are read with sed, never sourced: a version
# string comes from an artifact.
set -u

S=${X5H_OTA_STATE:-/var/lib/x5h-ota}
CONF=${X5H_OTA_CONF:-/etc/x5h-ota/cr52-slot.conf}
FW=${X5H_OTA_FIRMWARE:-/lib/firmware/actuation_x5h.elf}
LOCK=${X5H_OTA_LOCK:-/run/x5h-ota.lock}
DIRECT=${X5H_OTA_DIRECT-iflag=direct}
TIMEOUT=${X5H_OTA_TIMEOUT:-120}
BOOTID=${X5H_OTA_BOOT_ID:-/proc/sys/kernel/random/boot_id}
PROFILE=${X5H_OTA_PROFILE:-/etc/x5h-ota/profile}
FMAX=${X5H_OTA_FILES_MAX:-268435456}
# 1 once an update failed its check in this call: the final marker is then FAIL.
failed=0

die() { printf 'X5H_OTA_FAIL %s reason=%s\n' "$1" "$2"; exit 1; }

env_get() { sed -n "/^$2=/{s///p;q;}" "$1" 2>/dev/null; }
hget() { env_get "$PROFILE/host.conf" "$1"; }
pget() { env_get "$PROFILE/$1.conf" "$2"; }

# profile_load: set COMPONENTS and SL (the slot component, if any), or
# return 1.
profile_load() {
    COMPONENTS=$(hget COMPONENTS) SL=
    [ -n "$COMPONENTS" ] || return 1
    case $(hget LM_AT_BOOT) in '' | yes | no) ;; *) return 1 ;; esac
    for c in $COMPONENTS; do
        [ -f "$PROFILE/$c.conf" ] || return 1
        case $(pget "$c" KIND) in
        image) ;;
        # The hook removes <DIR>.staged and <DIR>.previous: DIR must be absolute,
        # with no trailing / (that puts <DIR>.staged inside the tree).
        files) case $(pget "$c" DIR) in */) return 1 ;; /?*) ;; *) return 1 ;; esac ;;
        slot) [ -z "$SL" ] || return 1; SL=$c ;;
        *) return 1 ;;
        esac
        case $(pget "$c" GROUP) in reboot | lm | units) ;; *) return 1 ;; esac
        case $(pget "$c" ARCH) in arm64 | amd64) ;; *) return 1 ;; esac
    done
}

# env_put <file> <key=value>...: replace the whole file through a temp file.
env_put() {
    f=$1; shift
    mkdir -p "$(dirname "$f")" && printf '%s\n' "$@" > "$f.tmp" && mv "$f.tmp" "$f"
}

valid_version() {
    case $1 in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac
    [ ${#1} -le 64 ]
}

tagid() { podman image inspect -f '{{.Id}}' "$1" 2>/dev/null; }

# retag <name:tag> <id>: point the tag at <id>, or remove the tag for an
# empty id. Returns 0 only if the tag then holds <id>.
retag() {
    if [ -n "$2" ]; then podman tag "$2" "$1"; else podman rmi "$1"; fi > /dev/null 2>&1
    [ "$(tagid "$1")" = "$2" ]
}

# drop_image <id>: remove an image that holds no name. Never fails.
drop_image() {
    if [ "$(podman image inspect -f '{{len .RepoTags}}' "$1" 2>/dev/null)" = 0 ]; then
        podman rmi "$1" > /dev/null 2>&1
    fi
    return 0
}

# fetch <component> <source>: print the full image ID.
# Returns 2 for bad_source and 3 for pull_failed.
fetch() {
    case $2 in
    /*)
        case $2 in *:*) return 2 ;; esac
        [ -f "$2" ] || return 2
        ref=oci-archive:$2 ;;
    *)
        repo=$(pget "$1" REPO)
        case $2 in "$repo"@sha256:*) h=${2#"$repo"@sha256:} ;; *) return 2 ;; esac
        [ ${#h} -eq 64 ] || return 2
        case $h in *[!0-9a-f]*) return 2 ;; esac
        ref=$2 ;;
    esac
    # A pulled archive applies the name stored in it. Put the hook's tags back
    # if the pull moved any of them (podman 4.x moves :latest).
    old=
    for c in $COMPONENTS; do
        [ "$(pget "$c" KIND)" = image ] || continue
        i=$(pget "$c" IMAGE)
        for t in latest previous staged; do old="$old $i:$t=$(tagid "$i:$t")"; done
    done
    id=$(podman pull -q "$ref" 2>/dev/null) || return 3
    id=$(podman image inspect -f '{{.Id}}' "$id" 2>/dev/null) || return 3
    moved=0
    for t in $old; do
        [ "$(tagid "${t%%=*}")" = "${t#*=}" ] && continue
        moved=1; retag "${t%%=*}" "${t#*=}"
    done
    if [ $moved = 1 ]; then drop_image "$id"; return 2; fi
    printf '%s\n' "$id"
}

# conf_load: set SLOT_SKIP and SLOT_SECTORS, or return 1.
conf_load() {
    SLOT_SKIP=$(env_get "$CONF" SLOT_SKIP); SLOT_SECTORS=$(env_get "$CONF" SLOT_SECTORS)
    for v in "$SLOT_SKIP" "$SLOT_SECTORS"; do
        case $v in '' | *[!0-9]*) return 1 ;; esac
    done
}

label() { podman image inspect -f "{{index .Labels \"$2\"}}" "$1" 2>/dev/null; }
sum() { sha256sum "$1" | { read -r h _; echo "$h"; }; }
# tree_hash <dir>: the SHA-256 of the sorted sha256sum list of the files.
tree_hash() { (cd "$1" && find . -type f | LC_ALL=C sort | xargs sha256sum) 2>/dev/null | sum -; }

# stage <component> <image id>: check the image and write the staged state.
# On failure it sets $reason and returns 1.
stage() {
    ver=$(label "$2" org.opencontainers.image.version)
    [ "$(label "$2" x5h.ota.component)" = "$1" ] || { reason=bad_label; return 1; }
    valid_version "$ver" || { reason=bad_version; return 1; }
    [ "$(podman image inspect -f '{{.Architecture}}' "$2" 2>/dev/null)" = "$(pget "$1" ARCH)" ] ||
        { reason=bad_arch; return 1; }
    case $(pget "$1" KIND) in
    image)
        podman tag "$2" "$(pget "$1" IMAGE):staged" || { reason=pull_failed; return 1; }
        env_put "$S/$1/staged.env" "version=$ver" "image=$2" || { reason=state_write; return 1; } ;;
    files) stage_files "$1" "$2" ;;
    slot) stage_slot "$1" "$2" ;;
    esac
}

# stage_files <component> <image id>: copy the tree /<component> of the image
# to <DIR>.staged and check the copy. cmd_install removes it after a failure.
stage_files() {
    d=$(pget "$1" DIR)
    mkdir -p "$S/$1" && rm -f "$S/$1/staged.env" && rm -rf "$d.staged" || { reason=state_write; return 1; }
    mnt=$(podman image mount "$2" 2>/dev/null) || { reason=mount_failed; return 1; }
    # The source is not trusted: only regular files and directories, and no
    # blank, quote or backslash in a name (xargs of tree_hash splits on blanks
    # and stops early at a quote or a backslash).
    [ -d "$mnt/$1" ] && [ -z "$(find "$mnt/$1" ! -type f ! -type d -o -name '*[[:space:]]*' \
        -o -name "*['\"]*" -o -name '*\\*' 2>/dev/null | head -n 1)" ] || { reason=bad_tree; return 1; }
    [ "$(du -sb "$mnt/$1" 2>/dev/null | { read -r n _; echo "$n"; })" -le "$FMAX" ] 2>/dev/null ||
        { reason=too_large; return 1; }
    cp -R "$mnt/$1" "$d.staged" || { reason=state_write; return 1; }
    case $(pget "$1" ARCH) in arm64) m=b700 ;; amd64) m=3e00 ;; esac
    # 20 bytes: the ELF magic first, the machine in bytes 18 and 19.
    for f in $(pget "$1" ELF_FILES); do
        h=$(od -A n -t x1 -N 20 "$d.staged/$f" 2>/dev/null | tr -d ' \n')
        case $h in 7f454c46*"$m") [ ${#h} -eq 40 ] ;; *) false ;; esac || { reason=bad_tree; return 1; }
    done
    for f in $(pget "$1" REQUIRED_FILES); do
        [ -f "$d.staged/$f" ] || { reason=bad_tree; return 1; }
    done
    env_put "$S/$1/staged.env" "version=$ver" "tree=$(tree_hash "$d.staged")" || { reason=state_write; return 1; }
}

# stage_slot <component> <image id>: copy and check the payload and the ELF.
stage_slot() {
    # set -- below replaces $1, so keep the state directory in sd.
    sd=$S/$1 w=$S/$1/work
    mkdir -p "$sd" || { reason=state_write; return 1; }
    mnt=$(podman image mount "$2" 2>/dev/null) || { reason=mount_failed; return 1; }
    # The source is not trusted: no symlinks, and the payload copy has a cap.
    [ -d "$mnt/$1" ] && [ ! -h "$mnt/$1" ] || { reason=bad_hash; return 1; }
    for f in slot.bin actuation_x5h.elf; do
        [ -f "$mnt/$1/$f" ] && [ ! -h "$mnt/$1/$f" ] || { reason=bad_hash; return 1; }
    done
    max=$((SLOT_SECTORS * 4096))
    head -c $((max + 1)) "$mnt/$1/slot.bin" > "$w.bin" && cp "$mnt/$1/actuation_x5h.elf" "$w.elf" ||
        { reason=state_write; return 1; }
    bytes=$(($(wc -c < "$w.bin")))
    [ "$bytes" -le "$max" ] || { reason=too_large; return 1; }
    h1=$(sum "$w.bin"); h2=$(sum "$w.elf")
    [ "$h1" = "$(label "$2" x5h.ota.sha256)" ] && [ "$h2" = "$(label "$2" x5h.ota.elf_sha256)" ] ||
        { reason=bad_hash; return 1; }
    # Eight words, each an "ldr pc, [pc, #imm]" (little-endian e59ff...).
    set -- $(od -v -A n -t x4 -N 32 "$w.bin")
    [ $# -eq 8 ] || { reason=no_vector_table; return 1; }
    for x; do
        case $x in e59ff[0-9a-f][0-9a-f][0-9a-f]) ;; *) reason=no_vector_table; return 1 ;; esac
    done
    [ "$(head -c 4 "$w.elf" | od -A n -t x1 | tr -d ' \n')" = 7f454c46 ] ||
        { reason=no_elf_magic; return 1; }
    mv "$w.bin" "$sd/staged.bin" && mv "$w.elf" "$sd/staged.elf" &&
        env_put "$sd/staged.env" "version=$ver" "sha256=$h1" "elf_sha256=$h2" "bytes=$bytes" ||
        { reason=state_write; return 1; }
}

cmd_install() {
    if [ "$1" = "$SL" ] && ! conf_load; then die install no_conf; fi
    id=$(fetch "$1" "$2"); r=$?
    case $r in 0) ;; 2) die install bad_source ;; *) die install pull_failed ;; esac
    stage "$1" "$id"; r=$?
    # Cleanup never fails the command.
    case $(pget "$1" KIND) in
    image) [ "$r" = 0 ] || drop_image "$id" ;;
    files)
        podman image unmount "$id" > /dev/null 2>&1
        [ "$r" = 0 ] || { rm -f "$S/$1/staged.env"; rm -rf "$(pget "$1" DIR).staged"; }
        drop_image "$id" ;;
    slot)
        podman image unmount "$id" > /dev/null 2>&1
        rm -f "$S/$1/work.bin" "$S/$1/work.elf"
        drop_image "$id" ;;
    esac
    [ "$r" = 0 ] || die install "$reason"
    echo 'X5H_OTA_PASS install'
}

# discard_staged <component>: drop a staged update that was never applied.
discard_staged() {
    [ -f "$S/$1/staged.env" ] || return 1
    rm -f "$S/$1/staged.env"
    case $(pget "$1" KIND) in
    image) podman rmi "$(pget "$1" IMAGE):staged" > /dev/null 2>&1 ;;
    files) rm -rf "$(pget "$1" DIR).staged" ;;
    slot) rm -f "$S/$1/staged.bin" "$S/$1/staged.elf" ;;
    esac
    return 0
}

# files_back <dir>: put <dir>.previous back as <dir>. A <dir> that is there
# moves to <dir>.staged first. With no <dir>.previous it changes nothing and
# fails. Call it in the main shell (the power-cut test kills the parent of mv).
files_back() {
    [ -d "$1.previous" ] || return 1
    if [ -d "$1" ]; then rm -rf "$1.staged" && mv "$1" "$1.staged" || return 1; fi
    mv "$1.previous" "$1"
}

# files_check <component>: match|mismatch of the tree in DIR and the
# installed tree hash.
files_check() {
    if [ "$(tree_hash "$(pget "$1" DIR)")" = "$(env_get "$S/$1/installed.env" tree)" ]; then
        echo match
    else
        echo mismatch
    fi
}

# rollback: discard staged components. With none staged, restore the
# components of the last activate. Every rollback removes last, so a retried
# rollback never restores the version before a good one.
cmd_rollback() {
    n=0
    for c in $COMPONENTS; do discard_staged "$c" && n=1; done
    if [ "$n" = 1 ]; then rm -f "$S/last"; echo 'X5H_OTA_PASS rollback'; exit 0; fi
    [ -s "$S/last" ] || die rollback nothing_to_roll_back
    roll rollback $(cat "$S/last")
}

# devices: each whole UFS device once. Two names of one device are one device.
devices() {
    seen=
    for d in ${X5H_OTA_DEVICES:-/dev/disk/by-path/platform-*ufs*}; do
        case ${d##*/} in *-part*) continue ;; esac
        d=$(readlink -f "$d") && [ -e "$d" ] || continue
        case " $seen " in *" $d "*) continue ;; esac
        seen="$seen $d"; printf '%s\n' "$d"
    done
}

# slot_find <sha256> <bytes>: print the one device whose first <bytes> at
# SLOT_SKIP have that hash. Returns 2 for none and 3 for more than one.
slot_find() {
    case $2 in '' | *[!0-9]*) return 2 ;; esac
    n=0
    for d in $(devices); do
        got=$(dd if="$d" bs=4096 skip="$SLOT_SKIP" count=$((($2 + 4095) / 4096)) 2>/dev/null |
            head -c "$2" | sha256sum)
        [ "${got%% *}" = "$1" ] || continue
        n=$((n + 1)); found=$d
    done
    [ "$n" -gt 0 ] || return 2
    [ "$n" -eq 1 ] || return 3
    printf '%s\n' "$found"
}

# slot_write <dev> <extent-file>: write, flush, and compare a direct read-back.
# Call it in the main shell, never in $(...) or a pipeline: the power-cut
# test kills the parent of blockdev.
slot_write() {
    dd if="$2" of="$1" bs=4096 seek="$SLOT_SKIP" conv=notrunc,fsync 2>/dev/null &&
        blockdev --flushbufs "$1" &&
        dd if="$1" bs=4096 skip="$SLOT_SKIP" count="$SLOT_SECTORS" $DIRECT 2>/dev/null | cmp -s - "$2"
}

# slot_check: slot=match|mismatch for the installed slot component.
slot_check() {
    e=$S/$SL/installed.env
    if conf_load && [ -f "$FW" ] && [ "$(sum "$FW")" = "$(env_get "$e" elf_sha256)" ] &&
        slot_find "$(env_get "$e" sha256)" "$(env_get "$e" bytes)" > /dev/null; then
        echo match
    else
        echo mismatch
    fi
}

cmd_init() {
    [ -n "$SL" ] || die init bad_component
    conf_load || die init no_conf
    [ -f "$FW" ] || die init no_firmware
    [ -f "$1" ] && bytes=$(($(wc -c < "$1"))) &&
        [ "$bytes" -gt 0 ] && [ "$bytes" -le $((SLOT_SECTORS * 4096)) ] || die init slot_not_found
    h=$(sum "$1")
    slot_find "$h" "$bytes" > /dev/null; r=$?
    case $r in 0) ;; 3) die init slot_ambiguous ;; *) die init slot_not_found ;; esac
    env_put "$S/$SL/installed.env" version=baseline state=ok "sha256=$h" \
        "elf_sha256=$(sum "$FW")" "bytes=$bytes" || die init state_write
    echo 'X5H_OTA_PASS init'
}

# start_kind <components>: reboot with a component of the group reboot in
# the list, or with one of the group lm and the launch manager not active
# (unless LM_AT_BOOT=no: a reboot does not start it then). Otherwise restart.
start_kind() {
    for k; do
        case $(pget "$k" GROUP) in
        reboot) echo reboot; return ;;
        lm) [ "$(hget LM_AT_BOOT)" = no ] || [ "$(systemctl is-active "$(hget LM_UNIT)" 2>/dev/null)" = active ] || { echo reboot; return; } ;;
        esac
    done
    echo restart
}

# lm_restart: the booth reset sequence (spec section 10). A host with no
# Safety Island link sends no signal.
lm_restart() {
    lm=$(hget LM_UNIT); si=$(hget SI_LINK_UNIT)
    systemctl stop "$lm"
    # The old process has exited and flushed its buffered output when stop
    # returns. Only lines after this second count (begin passes since on).
    since=$(($(date +%s) + 1))
    [ -z "$si" ] || systemctl kill -s USR2 "$si"
    systemctl start "$lm"
}

# start_groups <components>: the restart path. Restart the PRE_UNITS of all
# components, then the launch manager once if the group lm is in the list,
# then the UNITS of the group units in one call.
start_groups() {
    pre= lmc= un=
    for k; do
        sv=$(pget "$k" PRE_UNITS); [ -z "$sv" ] || pre="$pre $sv"
        case $(pget "$k" GROUP) in
        lm) lmc=1 ;;
        units) sv=$(pget "$k" UNITS); [ -z "$sv" ] || un="$un $sv" ;;
        esac
    done
    [ -z "$pre" ] || systemctl restart $pre
    [ -z "$lmc" ] || lm_restart
    [ -z "$un" ] || systemctl restart $un
}

# comps: the components that pending names.
comps() { sed -n 's/ .*//p' "$S/pending" 2>/dev/null; }

# set_state <component> <state>: replace the state key of installed.env.
set_state() {
    se=$S/$1/installed.env
    { sed '/^state=/d' "$se" 2>/dev/null; echo "state=$2"; } > "$se.tmp" && mv "$se.tmp" "$se"
}

# hb_rising: the last two hb seq numbers of this boot rise. It never reads
# fault=: with no camera, fault=1 is normal.
hb_rising() {
    set -- $(journalctl -b -u "$(hget SI_LINK_UNIT)" -o cat 2>/dev/null |
        sed -n 's/.*hb seq=\([0-9][0-9]*\).*/\1/p' | tail -n 2)
    [ $# -eq 2 ] && [ "$2" -gt "$1" ]
}

# check <since> <component>: one look at the pass conditions of one component
# (spec section 10). An empty <since> means this boot. A key that the profile
# does not set adds no condition.
check() {
    case $(pget "$2" KIND) in
    slot) hb_rising && [ "$(slot_check)" = match ]; return ;;
    image | files) ;;
    *) return 1 ;;
    esac
    ci=$(env_get "$S/$2/installed.env" image) cr=$(pget "$2" READY_LINE) hl=$(pget "$2" HEALTH)
    if [ -n "$cr" ]; then
        # grep -F finds the ready line anywhere in a journal line.
        if [ -n "$1" ]; then cw="-b --since @$1"; else cw=-b; fi
        journalctl $cw -t "$(pget "$2" READY_TAG)" -o cat 2>/dev/null | grep -qF "$cr" || return 1
    fi
    case $(pget "$2" KIND) in
    image) [ "$(tagid "$(pget "$2" IMAGE):latest")" = "$ci" ] || return 1 ;;
    files) [ "$(files_check "$2")" = match ] || return 1 ;;
    esac
    for cu in $(pget "$2" UNITS); do
        [ "$(systemctl is-active "$cu" 2>/dev/null)" = active ] || return 1
    done
    # A container with no health state prints an empty third field. The if
    # guards podman 5, where State.Health is nil and the plain field fails.
    for ct in $(pget "$2" CONTAINERS); do
        podman container inspect -f '{{.State.Running}} {{.Image}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$ct" 2>/dev/null |
            { read -r cn cm ch; [ "$cn $cm" = "true $ci" ] && { [ "$hl" != 1 ] || [ "$ch" = healthy ]; }; } ||
            return 1
    done
}

# judge <since> <components>: one look, then up to X5H_OTA_TIMEOUT/2 more
# looks 2 s apart, until all pass (0) or none is left (1). A component passes
# after STABLE passing looks in sequence (default 1), and all must pass in the
# same look. It counts looks, not clock time: the board has no RTC, and chrony
# steps the clock.
judge() {
    js=$1; shift; jn=$((TIMEOUT / 2)) jok=
    while :; do
        jall=1 jnew=
        for jc; do
            jk=0
            for o in $jok; do [ "${o%%=*}" != "$jc" ] || jk=${o#*=}; done
            if check "$js" "$jc"; then jk=$((jk + 1)); else jk=0; fi
            jst=$(pget "$jc" STABLE)
            [ "$jk" -ge "${jst:-1}" ] || jall=0
            jnew="$jnew $jc=$jk"
        done
        jok=$jnew
        [ "$jall" = 0 ] || return 0
        [ "$jn" -gt 0 ] || return 1
        jn=$((jn - 1)); sleep 2
    done
}

# give_up <cmd> <components>: a rollback failed. Stop, a person takes over.
give_up() {
    gcmd=$1; shift
    for gc; do set_state "$gc" rollback_failed; done
    rm -f "$S/pending" "$S/pending.boot"; sync
    die "$gcmd" rollback_failed
}

# restore <component>: put the previous version back and make previous.env
# the installed one. Call it in the main shell (slot_write, files_back).
# ponytail: the replaced image stays untagged on the disk; its
# container still runs here, so an rmi would fail. Prune it by hand if needed.
restore() {
    rp=$S/$1/previous.env
    [ -f "$rp" ] || return 1
    case $(pget "$1" KIND) in
    slot)
        conf_load || return 1
        # A cut inside activate leaves the staged payload in the slot, and a cut
        # after a restore write the previous one (writing it again is harmless).
        for rf in installed staged previous; do
            rd=$(slot_find "$(env_get "$S/$1/$rf.env" sha256)" "$(env_get "$S/$1/$rf.env" bytes)") && break
        done || return 1
        slot_write "$rd" "$S/$1/previous.bin" || return 1
        cmp -s "$S/$1/previous.elf" "$FW" || cp "$S/$1/previous.elf" "$FW" || return 1 ;;
    image) retag "$(pget "$1" IMAGE):latest" "$(env_get "$rp" image)" || return 1 ;;
    files)
        # A cut before the renames of activate, or after those of a restore,
        # leaves the previous tree in DIR. Then there is nothing to move.
        rd=$(pget "$1" DIR)
        [ "$(tree_hash "$rd")" = "$(env_get "$rp" tree)" ] || files_back "$rd" || return 1 ;;
    *) return 1 ;;
    esac
    cp "$rp" "$S/$1/installed.env.tmp" && mv "$S/$1/installed.env.tmp" "$S/$1/installed.env" && sync ||
        return 1
    discard_staged "$1"
    return 0
}

# roll <cmd> <components>: restore each component, mark pending as a
# rollback, and start the old versions. Every rollback removes last.
roll() {
    rcmd=$1; shift
    rm -f "$S/last"
    for rc_ in "$@"; do restore "$rc_" || give_up "$rcmd" "$@"; done
    cat "$BOOTID" > "$S/pending.boot" &&
        printf '%s rollback\n' "$@" > "$S/pending.tmp" && mv "$S/pending.tmp" "$S/pending" && sync ||
        die "$rcmd" state_write
    begin "$rcmd"
}

# begin <cmd>: start what pending names. A restart judges it now. A reboot
# leaves the check to verify at the next boot.
begin() {
    if [ "$(start_kind $(comps))" = restart ]; then
        # journalctl --since takes whole seconds. A line that the old process
        # logged in this second must not count. A new process logs its ready
        # line seconds after the start.
        since=$(($(date +%s) + 1)); start_groups $(comps); settle "$1" "$since" # settle never returns
    fi
    if [ "$failed" = 1 ]; then m="X5H_OTA_FAIL $1 reason=verify_failed"; else m="X5H_OTA_PASS $1"; fi
    if [ "$1" = verify ]; then echo "$m"; systemctl reboot; exit 1; fi
    echo X5H_OTA_REBOOT_REQUIRED; echo "$m"
    exit "$failed"
}

# settle <cmd> <since>: judge pending, then record the result, roll back once
# after a failed update, or stop after a failed rollback (spec section 10).
settle() {
    sc=$(comps)
    case $(sed -n 1p "$S/pending") in *' rollback') sk=rollback ;; *) sk=update ;; esac
    if judge "$2" $sc; then
        if [ "$sk" = update ]; then st=ok; else st=rolled_back; fi
        for c in $sc; do set_state "$c" "$st" || die "$1" state_write; done
        rm -f "$S/pending" "$S/pending.boot"; sync
        [ "$failed" = 0 ] || die "$1" verify_failed
        echo "X5H_OTA_PASS $1"; exit 0
    fi
    [ "$sk" = update ] || give_up "$1" $sc
    failed=1
    roll "$1" $sc
}

# verify: judge pending at a boot after the one that wrote it. In that same
# boot the old versions still pass every condition, so it changes nothing.
# With LM_AT_BOOT=no, verify restarts and judges in any boot.
cmd_verify() {
    if [ ! -e "$S/pending" ]; then echo 'X5H_OTA_PASS verify'; exit 0; fi
    # LM_AT_BOOT=no: a reboot never starts the launch manager, so restart and judge in any boot.
    if [ "$(hget LM_AT_BOOT)" = no ]; then begin verify; fi
    if [ -s "$S/pending.boot" ] && [ "$(cat "$S/pending.boot")" = "$(cat "$BOOTID" 2>/dev/null)" ]; then
        echo X5H_OTA_REBOOT_REQUIRED; die verify reboot_required
    fi
    settle verify ''
}

# undo <reason>: put back what activate changed, keep the staged state, fail.
# A failed put-back marks that component rollback_failed. Called in the main
# shell, so slot_write keeps its parent.
undo() {
    r=$1 bad=
    rm -f "$S/$SL/full.bin" "$S/last.tmp"
    for c in $list; do rm -f "$S/$c/installed.env.tmp"; done
    if [ "$wrote" = 1 ]; then slot_write "$dev" "$S/$SL/previous.bin" || bad=$SL; fi
    if [ "$fwc" = 1 ]; then
        cmp -s "$S/$SL/previous.elf" "$FW" || cp "$S/$SL/previous.elf" "$FW" || bad=$SL
    fi
    if [ "$tb" = 1 ]; then
        for o in $olds; do
            c=${o%%=*}; o=${o#*=}; i=$(pget "$c" IMAGE)
            retag "$i:latest" "${o%=*}" || bad="$bad $c"
            retag "$i:previous" "${o#*=}" || bad="$bad $c"
        done
    fi
    for c in $fmv; do files_back "$(pget "$c" DIR)" || bad="$bad $c"; done
    for c in $bad; do set_state "$c" rollback_failed; r=rollback_failed; done
    rm -f "$S/pending" "$S/pending.boot"; sync
    die activate "$r"
}

# oldof <component>: "<latest id>=<previous id>" of an image before activate.
oldof() { for o in $olds; do [ "${o%%=*}" != "$1" ] || echo "${o#*=}"; done; }

# activate: apply every staged component, by kind (image, files, slot) and
# inside a kind in the order of COMPONENTS, in each phase.
# A: save the previous version and add the pending line. B: apply. C: record.
# A failure in A, B or the records of C runs undo. pending did not exist before
# (verify_pending), so every pending line is ours.
cmd_activate() {
    list=
    for k in image files slot; do
        for c in $COMPONENTS; do
            [ "$(pget "$c" KIND)" != "$k" ] || [ ! -f "$S/$c/staged.env" ] || list="$list $c"
        done
    done
    [ -n "$list" ] || die activate nothing_staged
    if [ "$(hget LM_AT_BOOT)" = no ]; then
        for c in $list; do
            [ "$(pget "$c" GROUP)" != lm ] || [ "$(systemctl is-active "$(hget LM_UNIT)" 2>/dev/null)" = active ] || die activate lm_down
        done
    fi
    e=$S/$SL/installed.env
    if [ -n "$SL" ] && [ -f "$S/$SL/staged.env" ]; then
        conf_load || die activate no_conf
        [ -f "$FW" ] || die activate no_firmware
        # Never write past the extent, even if the conf changed after the install.
        [ "$(($(wc -c < "$S/$SL/staged.bin")))" -le $((SLOT_SECTORS * 4096)) ] || die activate too_large
        dev=$(slot_find "$(env_get "$e" sha256)" "$(env_get "$e" bytes)"); r=$?
        case $r in 0) ;; 3) die activate slot_ambiguous ;; *) die activate slot_not_found ;; esac
    fi
    olds=
    for c in $list; do
        [ "$(pget "$c" KIND)" = image ] || continue
        i=$(pget "$c" IMAGE); olds="$olds $c=$(tagid "$i:latest")=$(tagid "$i:previous")"
    done
    tb=0 wrote=0 fwc=0 fmv=
    rm -f "$S/last"
    cat "$BOOTID" > "$S/pending.boot" || undo state_write
    for c in $list; do
        v=$(env_get "$S/$c/installed.env" version)
        case $(pget "$c" KIND) in
        image)
            o=$(oldof "$c")
            env_put "$S/$c/previous.env" "version=${v:-none}" state=ok "image=${o%=*}" ;;
        files)
            env_put "$S/$c/previous.env" "version=${v:-none}" state=ok "tree=$(tree_hash "$(pget "$c" DIR)")" ;;
        slot)
            p=$S/$c/previous
            dd if="$dev" of="$p.bin" bs=4096 skip="$SLOT_SKIP" count="$SLOT_SECTORS" $DIRECT 2>/dev/null &&
                [ "$(($(wc -c < "$p.bin")))" -eq $((SLOT_SECTORS * 4096)) ] &&
                cp "$FW" "$p.elf" &&
                env_put "$p.env" "version=$(env_get "$e" version)" state=ok "sha256=$(env_get "$e" sha256)" \
                    "elf_sha256=$(sum "$p.elf")" "bytes=$(env_get "$e" bytes)" ;;
        esac && echo "$c update" >> "$S/pending" || undo state_write
    done
    sync
    for c in $list; do
        case $(pget "$c" KIND) in
        image)
            tb=1; o=$(oldof "$c"); i=$(pget "$c" IMAGE)
            { [ -z "${o%=*}" ] || podman tag "${o%=*}" "$i:previous"; } &&
                podman tag "$(env_get "$S/$c/staged.env" image)" "$i:latest" || undo state_write ;;
        files)
            # Two atomic renames on one file system. undo, or restore after a
            # power cut between them, puts <DIR>.previous back.
            d=$(pget "$c" DIR)
            rm -rf "$d.previous" && mv "$d" "$d.previous" || undo files_write
            fmv="$fmv $c"
            mv "$d.staged" "$d" && sync || undo files_write ;;
        slot)
            full=$S/$c/full.bin
            { dd if=/dev/zero bs=4096 count="$SLOT_SECTORS" 2>/dev/null | tr '\000' '\377' > "$full" &&
                dd if="$S/$c/staged.bin" of="$full" conv=notrunc 2>/dev/null; } || undo state_write
            wrote=1
            slot_write "$dev" "$full" || undo write_mismatch
            fwc=1
            cp "$S/$c/staged.elf" "$FW" && sync || undo firmware_write ;;
        esac
    done
    # Write every record first, then move them in: a full disk fails before any move.
    # ponytail: a failed rename after an earlier one leaves that installed.env new.
    for c in $list; do
        { cat "$S/$c/staged.env" && echo state=ok; } > "$S/$c/installed.env.tmp" || undo state_write
    done
    printf '%s\n' $list > "$S/last.tmp" || undo state_write
    for c in $list; do mv "$S/$c/installed.env.tmp" "$S/$c/installed.env" || undo state_write; done
    mv "$S/last.tmp" "$S/last" || undo state_write
    sync
    # Cleanup never fails the command.
    rm -f "$S/$SL/full.bin"
    for c in $list; do discard_staged "$c"; done
    for o in $olds; do [ -z "${o##*=}" ] || drop_image "${o##*=}"; done
    begin activate
}

cmd_status() {
    for c in $COMPONENTS; do
        e=$S/$c/installed.env
        v=$(env_get "$e" version); st=$(env_get "$e" state)
        p=$(sed -n "s/^$c //p" "$S/pending" 2>/dev/null | head -n 1)
        case $p in
        rollback) st=rolling_back ;;
        ?*) st=verifying ;;
        *) [ "$st" = rollback_failed ] || [ ! -f "$S/$c/staged.env" ] || st=staged ;;
        esac
        extra=
        if [ -f "$e" ]; then
            case $(pget "$c" KIND) in
            image) ;;
            files) extra=" files=$(files_check "$c")" ;;
            slot) extra=" slot=$(slot_check)" ;;
            esac
        fi
        echo "X5H_OTA_STATUS component=$c version=${v:-none} state=${st:-ok}$extra"
    done
}

cmd=${1:-}
case $cmd in
install) [ $# -eq 3 ] || die install usage ;;
init) [ $# -eq 2 ] || die init usage ;;
activate | status | rollback | verify) [ $# -eq 1 ] || die "$cmd" usage ;;
*) die usage usage ;;
esac
profile_load || die "$cmd" no_profile
if [ "$cmd" = install ]; then
    ok=
    for c in $COMPONENTS; do [ "$c" != "$2" ] || ok=1; done
    [ -n "$ok" ] || die install bad_component
fi
{ exec 9> "$LOCK" && flock -w 600 9; } || die "$cmd" lock
case $cmd in
status | verify) ;;
*) [ ! -e "$S/pending" ] || die "$cmd" verify_pending ;;
esac
case $cmd in
install) cmd_install "$2" "$3" ;;
init) cmd_init "$2" ;;
activate) cmd_activate ;;
rollback) cmd_rollback ;;
status) cmd_status ;;
verify) cmd_verify ;;
esac
