# OTA update hook for the X5H board

This document is the contract between an update agent and the hook `/usr/sbin/x5h-ota`. The update agent is the program that gets an update from a server and puts it on the board. The agent needs only this document. It does not need the hook source.

The hook runs as root. It updates seven things on the board in the demo role:

- The VisionPilot container image `localhost/x5h-visionpilot:latest`.
- The S-CORE files in the directory `/usr/local/score`. They are the launch manager, the datarouter and the files that they read.
- The dashboard container image `localhost/x5h-dashboard:latest`. It serves the ADAS dashboard page on port 8070 of the board.
- The clip player container image `localhost/x5h-clips:latest`. It plays the Act 3 clips on port 8071 of the board. The unit is idle while the demo source is `carla`.
- The camera container image `localhost/x5h-image-republish:latest`. The launch manager starts it.
- The demo bridge image `localhost/x5h-demo-bridge:latest`. It runs the units `x5h-demo-bridge.service`, `x5h-demo-restamp.service` and `x5h-demo-hb.service`.
- The CR52 realtime firmware, which is the payload in the CR52 boot slot and the ELF file `/lib/firmware/actuation_x5h.elf`.

The hook does not update the kernel, the root file system, the device tree or U-Boot. For those, the hook has no command.

## Profile

The profile tells the hook which components exist on the host and how to handle each one. The profile is a directory. The default directory is `/etc/x5h-ota/profile`. The environment variable `X5H_OTA_PROFILE` sets a different directory. The rootfs image installs the demo profile from `config/ota-profile/demo` to the default directory. The rest of this document describes the demo profile.

The directory holds the file `host.conf` and one file `<component>.conf` for each component. Each file has `KEY=value` lines. The hook reads them with `sed` and never sources them.

`host.conf` has these keys:

| Key | Meaning |
|---|---|
| `COMPONENTS` | The components of the host, separated by spaces, in the order of `status`. The demo profile has `cr52 visionpilot camera score bridge dashboard clips` |
| `LM_UNIT` | The launch manager unit, `score-lm.service` in the demo profile |
| `LM_AT_BOOT` | `yes` or `no`. An empty value means `yes`. With `no`, a reboot does not start `LM_UNIT`. Then `verify` restarts the launch manager and judges in any boot, and the hook never takes the reboot path for the group `lm`. Any other value makes the hook fail with `no_profile` |
| `SI_LINK_UNIT` | The unit that gets the `USR2` signal at a restart of the launch manager, `x5h-si-link.service` in the demo profile. Its journal also holds the CR52 heartbeat. An empty value means that the host has no Safety Island link. Then the restart sends no signal |

Each component file has these keys:

| Key | Meaning |
|---|---|
| `KIND` | `image`, `files` or `slot`. An `image` is a container image. A `files` component is a directory tree on the host (see The files kind below). A `slot` is the CR52 boot slot and its ELF file. A profile has one `slot` component at most |
| `REPO` | The registry repository that a digest reference must name |
| `IMAGE` | For `image`: the local name. The hook owns its tags `latest`, `previous` and `staged` |
| `DIR` | For `files`: the directory on the host. The hook also owns `<DIR>.staged` and `<DIR>.previous` |
| `ELF_FILES` | For `files`: paths in the tree, separated by spaces. Each one must be an ELF file for `ARCH` |
| `REQUIRED_FILES` | For `files`: paths in the tree, separated by spaces. Each one must be a regular file |
| `ARCH` | `arm64` or `amd64`. The image architecture must be this value |
| `GROUP` | `reboot`, `lm` or `units`. This key tells the hook how to start the component (see Start groups below) |
| `UNITS` | Units, separated by spaces. The hook restarts them for the group `units`. The check needs each of them active |
| `PRE_UNITS` | Units, separated by spaces. The hook restarts them before the action of the group |
| `CONTAINERS` | Containers, separated by spaces. The check needs each of them to run the installed image |
| `HEALTH` | `1` means that the check needs the podman health state `healthy` for each container of `CONTAINERS` |
| `READY_TAG`, `READY_LINE` | A journal tag and a text. The check needs the text in a journal line with this tag after the start |
| `STABLE` | The number of passing looks in sequence that the check needs. The default is 1 |

The check of an `image` component needs its `latest` tag to hold the installed image. The check of a `files` component needs `files=match` (see Status states below). The other keys of the check are `UNITS`, `CONTAINERS`, `HEALTH` and `READY_LINE`. Each key that the file sets adds its condition, in any group. A component with no `READY_LINE` has no ready-line condition. A `slot` component has its own check (see The pending check below).

### The files kind

The artifact is an image that holds the tree as the directory `/<component>`. `install` copies this directory to `<DIR>.staged`. It records the version and a hash of the tree in the staged state. The tree hash is the SHA-256 of the sorted `sha256sum` list of all files.

`activate` removes an old `<DIR>.previous`. Then it renames `<DIR>` to `<DIR>.previous`, and `<DIR>.staged` to `<DIR>`. Each rename is atomic, because the three directories are on one file system. `<DIR>` must exist before the first `activate`. The first `activate` records the tree in `<DIR>` as version `none`.

A restore renames `<DIR>` to `<DIR>.staged` and then `<DIR>.previous` to `<DIR>`. A power cut between the two renames of `activate` leaves no `<DIR>`. The check at the next boot then fails, and the restore does only the second rename. If the tree hash of `<DIR>` already equals the recorded previous tree, the restore renames nothing. This is the state after a power cut before the renames of `activate`, or after the renames of a restore. If `<DIR>.previous` does not exist, the restore fails, and the result is `rollback_failed`.

### Start groups

The hook starts the pending components on one of two paths. It takes the reboot path in two cases:

- A component of the group `reboot` is pending.
- A component of the group `lm` is pending, `LM_UNIT` is not active, and `LM_AT_BOOT` is not `no`.

In all other cases, the hook takes the restart path. It does these steps in this order:

1. It restarts the `PRE_UNITS` of all pending components.
2. If a component of the group `lm` is pending, it restarts the launch manager once (see Activate with a restart below).
3. It restarts the `UNITS` of all pending components of the group `units` in one `systemctl restart`.

Then it judges the start in the same call.

A component that is not in `COMPONENTS` does not exist on the host. `install` refuses it with `bad_component`, and `status` prints no line for it.

Every command fails with `reason=no_profile` in these cases. The hook then changes nothing.

- `host.conf` is missing, or `COMPONENTS` is empty.
- A component of `COMPONENTS` has no file.
- `KIND`, `GROUP` or `ARCH` has a value that is not in the table above.
- `DIR` of a `files` component is not an absolute path, or it ends with `/`.
- The profile has more than one `slot` component.

## Commands

| Command | Who calls it | What it does |
|---|---|---|
| `x5h-ota install <component> <source>` | update agent | Gets one artifact, checks it, and stages it. It changes nothing that runs |
| `x5h-ota activate` | update agent | Applies every staged component |
| `x5h-ota status` | update agent, operator | Prints one line per component |
| `x5h-ota rollback` | update agent | Discards staged components. If none are staged, it restores the previous version of the components that the last `activate` applied |
| `x5h-ota verify` | `x5h-ota-verify.service` | Judges the start after an update, at the next boot. The agent never calls it |
| `x5h-ota init <payload-file>` | administrator, once per board | Records the CR52 payload that is in the slot now as version `baseline` |

`<component>` is a component of the profile (see Profile above). In the demo profile, it is `cr52`, `visionpilot`, `camera`, `score`, `bridge`, `dashboard` or `clips`. A command with the wrong number of arguments fails with `reason=usage`. A command name that the hook does not know fails with `X5H_OTA_FAIL usage reason=usage`.

### Sources

`<source>` is one of these:

- A digest reference: `<repository>@sha256:<64 lowercase hex digits>`. The repository is the `REPO` key of the component. The hook refuses a tag reference, another repository, and the repository of another component. The reason is `bad_source`.
- An absolute path of an OCI archive file. The path must name a regular file, and it must not contain a `:`. Any other value, such as a relative path, is `bad_source`.

The demo profile has these repositories:

| Component | `REPO` |
|---|---|
| `cr52` | `ghcr.io/youtalk/x5h-cr52-si` |
| `visionpilot` | `ghcr.io/youtalk/x5h-visionpilot` |
| `camera` | `ghcr.io/youtalk/x5h-camera` |
| `score` | `ghcr.io/youtalk/x5h-score` |
| `bridge` | `ghcr.io/youtalk/x5h-demo-bridge` |
| `dashboard` | `ghcr.io/youtalk/x5h-dashboard` |
| `clips` | `ghcr.io/youtalk/x5h-clips` |

An archive must not carry the name of a hook tag. The hook tags are `<IMAGE>:latest`, `<IMAGE>:previous` and `<IMAGE>:staged` for the `IMAGE` of each `image` component, for example `localhost/x5h-visionpilot:latest`. In the demo profile, the `IMAGE` values are `localhost/x5h-visionpilot`, `localhost/x5h-image-republish`, `localhost/x5h-demo-bridge`, `localhost/x5h-dashboard` and `localhost/x5h-clips`. If an archive carries such a name, the hook puts its own tags back, drops the image, and fails with `reason=bad_source`.

### Credentials

Only podman reads the registry credentials. The agent sets `REGISTRY_AUTH_FILE` in the environment of the hook. The hook never reads that file and never stores a credential. If the pull fails because of a wrong credential or no network, the reason is `pull_failed`.

### What every install checks

The hook trusts nothing in the source. A digest proves that the bytes are the published ones. It does not prove that they suit the board. So the hook checks these on every `install`:

- The label `x5h.ota.component` equals the component. If not, `bad_label`.
- The label `org.opencontainers.image.version` is 1 to 64 characters from `A-Za-z0-9._-`. If not, `bad_version`.
- The image architecture equals the `ARCH` key of the component, `arm64` in the demo profile. If not, `bad_arch`.
- For `cr52`, the files `/cr52/slot.bin` and `/cr52/actuation_x5h.elf` exist as regular files, and their SHA-256 values equal the labels `x5h.ota.sha256` and `x5h.ota.elf_sha256`. If not, `bad_hash`.
- For `cr52`, the payload fits in the slot extent. If not, `too_large`.
- For `cr52`, the first 32 bytes of the payload are a Cortex-R52 vector table. If not, `no_vector_table`.
- For `cr52`, the ELF starts with the ELF magic bytes. If not, `no_elf_magic`.
- For a `files` component, `/<component>` is a directory. It holds only regular files and directories. No name has a space, a tab, a new line, a quote or a backslash. If not, `bad_tree`.
- For a `files` component, the tree is at most `X5H_OTA_FILES_MAX` bytes. The default is 268435456 (256 MiB). If not, `too_large`.
- For a `files` component, each file of `ELF_FILES` starts with the ELF magic bytes and has the machine of `ARCH`. Each file of `REQUIRED_FILES` exists. If not, `bad_tree`.

If the `install` of a `files` component fails after the pull, no `<DIR>.staged` and no staged state stay.

A new `install` of a component replaces the staged update of that component.

## Output

The hook prints markers on stdout, one per line. The agent reads only the lines that start with `X5H_OTA_`.

```
X5H_OTA_PASS <command>
X5H_OTA_FAIL <command> reason=<slug>
X5H_OTA_REBOOT_REQUIRED
X5H_OTA_STATUS component=<component> version=<version> state=<state> [slot=match|mismatch] [files=match|mismatch]
```

A pass exits with 0. A failure exits with 1. If the hook needs a reboot, it prints `X5H_OTA_REBOOT_REQUIRED` before the final `PASS` or `FAIL` line. The hook never reboots the board itself, with one exception: `verify` can reboot after a failed check (see the flow below).

Every command takes a lock, and it waits up to 600 s for it. If it cannot get the lock, the reason is `lock`. This includes `status`. So `status` waits while a `verify` or a restart of the launch manager runs.

### Reasons

| Command | Reasons |
|---|---|
| any command | `usage`, `no_profile`, `lock`, `state_write` |
| `install`, `init`, `activate`, `rollback` | `verify_pending`: a check is still pending (see below) |
| `install` | `bad_component`, `bad_source`, `pull_failed`, `bad_label`, `bad_version`, `bad_arch` |
| `install cr52` | also `no_conf`, `mount_failed`, `bad_hash`, `too_large`, `no_vector_table`, `no_elf_magic` |
| `install` of a `files` component | also `mount_failed`, `bad_tree`, `too_large` |
| `init` | `bad_component` (the profile has no `slot` component), `no_conf`, `no_firmware`, `slot_not_found`, `slot_ambiguous` |
| `activate` | `nothing_staged`, `lm_down` (`LM_AT_BOOT` is `no`, a component of the group `lm` is staged, and `LM_UNIT` is not active), `no_conf`, `no_firmware`, `too_large` (the staged payload no longer fits the extent), `slot_not_found`, `slot_ambiguous`, `write_mismatch`, `firmware_write` |
| `activate` of a `files` component | also `files_write`: a rename failed |
| `activate`, `verify` | `verify_failed`, `rollback_failed` |
| `verify` | `reboot_required`: `verify` ran in the same boot as the change. It changed nothing. Not on a host with `LM_AT_BOOT=no` (see the key table) |
| `rollback` | `rollback_failed`, `nothing_to_roll_back` |

The reason `state_write` means that the hook could not write its state, for example because the disk is full.

### Status states

`status` prints one line for each component, in the order of `COMPONENTS`. In the demo profile, it prints `cr52`, `visionpilot`, `camera`, `score`, `bridge`, `dashboard` and `clips`, in this order. It prints seven lines. A component with no installed version shows `version=none state=ok`. The state is one of these:

| State | Meaning |
|---|---|
| `ok` | The installed version passed its check, or no update ever ran |
| `staged` | An update is installed but not activated |
| `verifying` | An update is applied and its check is not finished |
| `rolling_back` | A rollback is applied and its check is not finished |
| `rolled_back` | The previous version is back and passed its check |
| `rollback_failed` | The rollback failed. A person must take over (see the last section) |

A state other than `verifying` or `rolling_back` is final. The first rule that applies decides the state:

1. If `pending` names the component, the state is `verifying` (an update) or `rolling_back` (a rollback).
2. If the last rollback failed, the state is `rollback_failed`. This wins over `staged`.
3. If an update is staged, the state is `staged`.
4. Otherwise, the state is the one that the installed version recorded: `ok` or `rolled_back`.

The `slot=` field appears only on the `cr52` line, and only if a CR52 version is installed. The value `match` means that the slot bytes and the ELF on Linux equal the recorded version. The value `mismatch` means that they differ, or that the hook cannot check them.

The `files=` field appears only on the line of a `files` component with a recorded version. The first `activate` records one, also `none`. The value `match` means that the tree hash of `<DIR>` equals the recorded hash. Otherwise, the value is `mismatch`.

## The pending check

When `activate` or `rollback` applies a change, the hook writes a file named `pending` first. The file stays until a check gives a final result. While `pending` exists, only `status` and `verify` run. The other commands fail with `reason=verify_pending`.

For each component that `pending` names, the check needs these conditions:

- `cr52`: the journal of `x5h-si-link.service` in this boot shows two `hb seq=` lines with a rising number, and `slot=match` holds. The hook does not read `fault=`.
- `visionpilot`: the journal of this boot shows the backend ready line `[MergedBackend] Ready` after the start, and `localhost/x5h-visionpilot:latest` is the installed image.
- `dashboard`: `x5h-dashboard.service` is active, and the container `x5h-dashboard` runs `localhost/x5h-dashboard:latest` with the health state `healthy`. The hook restarts only this unit. The launch manager keeps running, and the vehicle does not stop.
- `clips`: `x5h-clips.service` is active, and the container `x5h-clips` runs `localhost/x5h-clips:latest` with the health state `healthy`. The hook restarts only this unit. The launch manager keeps running. With the source `clips`, the restart of the player stops the frames for some seconds. The Safety Island then stops the clip, and the clip plays again by itself. With the source `carla`, the player is idle, and nothing stops. The update changes the player only. It does not change the clip videos in `/var/lib/containers/act3/clips` or the saved playlist in `/var/lib/containers/act3/pl`, because the entry script keeps an existing playlist.
- `camera`: `localhost/x5h-image-republish:latest` is the installed image, and the container `x5h-image-republish` runs it. The launch manager starts the container, so the hook restarts the launch manager (see Start groups above).
- `score`: `files=match` holds, and `score-lm.service` and `score-datarouter.service` are active. The journal of this boot shows the ready line `[MergedBackend] Ready` after the start. On the restart path, the hook restarts `score-datarouter.service` first and then the launch manager.
- `bridge`: the three units are active. The containers `x5h-demo-bridge`, `x5h-demo-restamp` and `x5h-demo-hb` run `localhost/x5h-demo-bridge:latest` in 5 looks in sequence. The hook restarts the three units with one command. The launch manager keeps running.
- Any other `image` component: the conditions of its check keys (see Profile above).
- A `files` component: `files=match`, and the conditions of its check keys.

The hook looks up to 61 times, 2 s apart, which is about 120 s. It counts looks, not clock time. The board has no RTC, and chrony can step its clock. In each look, the hook checks every pending component. A component passes after `STABLE` passing looks in sequence. A failed look sets its count back to 0. All pending components must pass in the same look.

The checks need no camera frames. So they also pass with the simulator off.

`verify` judges a change only at a boot after the boot that applied it. In that first boot, the old versions still meet every condition: the old CR52 firmware still sends heartbeats, and the old ready line is already in the journal. So in the same boot, `verify` prints `X5H_OTA_REBOOT_REQUIRED` and `X5H_OTA_FAIL verify reason=reboot_required`, and it changes nothing. The exception is a host with `LM_AT_BOOT=no` (see the key table): there, `verify` judges in any boot. The agent never runs `verify` itself.

## The agent flow

1. For each component of the campaign, run `install`. If it fails, nothing that runs has changed. The agent can fix the cause and try again, or stop. To cancel a campaign, run `rollback`. It discards what is staged, and the board needs no reboot.
2. Run `activate`. It applies every staged component in one call. Use one `activate` per campaign (see Rollback below). Read the result as described below.
3. If the output has `X5H_OTA_REBOOT_REQUIRED`, reboot the board with a full `systemctl reboot`. The hook does not reboot it. Do not use a soft reboot or kexec. A soft reboot keeps the boot ID, so `verify` refuses to judge (`reboot_required`). A kexec does not restart the CR52, so the check then sees the old firmware.
4. After the boot, wait for the final result. Order the agent unit `After=x5h-ota-verify.service` only. Never put `Wants=` or `Requires=` on that unit, because the agent never starts the check. As an alternative, poll `x5h-ota status` until no line shows `verifying` or `rolling_back`.
5. Read the states. `ok` is a success. `rolled_back` means that the check of the update failed and the board runs the previous version again. `rollback_failed` needs a person.

Give `activate` a timeout of at least 900 s. The worst case is the 600 s lock wait plus the restart path: two checks of about 120 s each and two stops of the launch manager. Each look also takes some time, so 1000 s leaves a margin. A killed `activate` can leave `pending`. Then every command except `status` and `verify` fails with `verify_pending`, until the next demo boot judges the change.

### Activate with a reboot

In the two cases of the reboot path (see Start groups above), `activate` prints `X5H_OTA_REBOOT_REQUIRED` and then `X5H_OTA_PASS activate`. In the demo profile, these are a staged `cr52`, or a staged `visionpilot`, `camera` or `score` with `score-lm.service` not active. The update is applied but not judged. The agent reboots the board.

`x5h-ota-verify.service` runs at the next boot and judges the update. The unit runs only if `pending` exists and the kernel command line has `x5h.role=demo`. In another role, `pending` stays until the next demo boot, and all commands except `status` and `verify` fail with `verify_pending`.

The unit also needs UFS0, the disk that holds the CR52 slot. On some boots, Linux fails to start the UFS0 link, and the kernel log shows `c0a80000.ufs: link startup failed`. The CR52 still runs the firmware in the slot, but Linux cannot see the slot. Then the unit does not run, the hook judges and restores nothing, and `status` keeps `verifying`. If `status` still shows `verifying` 5 minutes after the boot, reboot the board again. The next boot judges the update. In such a boot, an `activate` with `cr52` fails with `slot_not_found` and changes nothing. Reboot and try again.

If the check fails, the hook restores the previous version of every pending component. Then the next step depends on the pending components:

- In the two cases of the reboot path, the hook prints `X5H_OTA_FAIL verify reason=verify_failed` and runs `systemctl reboot`. **The board reboots once more by itself.** The agent must expect this second reboot. Until the next boot judges the rollback, `status` shows `rolling_back`. After that boot, the state is `rolled_back` (the previous version passed) or `rollback_failed` (it failed too).
- In all other cases, `verify` takes the restart path (see Start groups above) and judges the rollback itself, with no reboot. After that check, it prints `X5H_OTA_FAIL verify reason=verify_failed` for an old image that passed (`rolled_back`). For an old image that failed too, it prints `X5H_OTA_FAIL verify reason=rollback_failed` (`rollback_failed`).

The agent reads the final state from `status`. After `rollback_failed`, the hook does not reboot or restart again.

If the board does not come back in 90 s after a reboot, a person presses SW7. The check then runs as usual.

### Activate with a restart

In all cases that are not on the reboot path, there is no reboot. The hook does the steps of the restart path (see Start groups above). To restart the launch manager, the hook stops it, sends `USR2` to `x5h-si-link.service`, and starts it. This is the booth reset sequence. Then the hook judges the start, and only journal lines of this boot after the restart count. Only lines after the second in which the old launch manager stopped count, because the old process flushes its last output when it exits.

If only components of the group `units` are pending, the hook does not restart the launch manager. Then the hook takes the restart path, also with the launch manager not active.

**While the launch manager restarts, the vehicle stops.** VisionPilot sends no heartbeat, so the safety island stops the vehicle. When the new VisionPilot is ready, the vehicle drives again with no operator action.

On the restart path, `activate` returns only with a final result. It can take two checks of about 120 s each, plus the restarts. The agent must wait for it, with the timeout of the agent flow above. The possible results are:

| Output | State |
|---|---|
| `X5H_OTA_PASS activate` | `ok` |
| `X5H_OTA_FAIL activate reason=verify_failed` | `rolled_back`. The check failed, the hook restored the previous image, restarted again, and the old image passed |
| `X5H_OTA_FAIL activate reason=rollback_failed` | `rollback_failed`. The old image failed too. There is no third restart |
| `X5H_OTA_REBOOT_REQUIRED`, then `X5H_OTA_FAIL activate reason=verify_failed` | `rolling_back` |

The last row happens if the launch manager is not active after the first failed check. Then the rollback takes the reboot path. The agent reboots the board, and `verify` judges the rollback at that boot.

### A failed activate

If `activate` fails before or during the change, with any reason of the table above except `verify_failed` and `rollback_failed`, the hook puts back everything it changed. It prints no `X5H_OTA_REBOOT_REQUIRED`. The staged components stay staged, and `status` shows `staged`. The agent can run `activate` again, or `rollback` to discard the stage.

If the put-back itself fails, the reason is `rollback_failed`, and the component shows `rollback_failed`.

A campaign is atomic. If the check of one component fails, the hook rolls back every component of the campaign. So a failed check of `dashboard` also rolls back the other components. If the campaign has a component of the group `lm`, the launch manager then restarts once more, and the vehicle stops again. For this reason, give `dashboard` a campaign of its own. Give `clips` a campaign of its own for the same reason, because its restart can stop the clip.

The first install of a component that has no image on the board yet has no previous version. If its check fails, the rollback has no image to put back. The result is then `rollback_failed` for every component of the campaign. For this reason, the first campaign of such a component holds only that component. Install `dashboard` for the first time before any other new component.

### Rollback

`rollback` has three cases:

- Components are staged. The hook discards them and prints `X5H_OTA_PASS rollback`. The versions that run do not change, and no reboot is needed. The hook also forgets the last `activate`. So a second `rollback` fails with `nothing_to_roll_back`.
- Nothing is staged, and the last `activate` applied components. Those components get their previous versions, once. In the two cases of the reboot path (see Start groups above), the hook prints `X5H_OTA_REBOOT_REQUIRED` and `X5H_OTA_PASS rollback`. The state is then `rolling_back`, and the agent reboots. In all other cases, the hook restarts and judges as described above. The result is `X5H_OTA_PASS rollback` with `rolled_back`, or `X5H_OTA_FAIL rollback reason=rollback_failed`.
- Anything else, including a second `rollback` after a finished one, fails with `nothing_to_roll_back`. Nothing changes.

A `rollback` never goes back more than one version, and never flips to the version it replaced. It undoes only the last `activate`, because each `activate` forgets the one before it. Use one `activate` per campaign.

## Administrator setup

### Board setup

1. Write `/etc/x5h-ota/cr52-slot.conf` with these two keys, as `KEY=value` lines with decimal values:

   ```
   SLOT_SKIP=<offset of the slot in 4 KiB units>
   SLOT_SECTORS=<size of the slot extent in 4 KiB units>
   ```

   The values come from the vendor SDK. They are never in this repository. A reflash removes the file, so write it again after each reflash.

2. Run `x5h-ota init <payload-file>` once, where the file holds the payload that is in the slot now. The hook finds the UFS device whose slot holds exactly these bytes. If no device or more than one device matches, the reason is `slot_not_found` or `slot_ambiguous`. The hook also records the hash of `/lib/firmware/actuation_x5h.elf`. See [cr52-slot-update.md](cr52-slot-update.md) for how the slot is located.

The registry credentials belong to the update agent (see Credentials above).

The hook keeps two versions of each component on the disk. A CR52 payload is about 10 MiB, and its ELF is about 40 MiB. The state is in `/var/lib/x5h-ota/`. The hook reads its `.env` files with `sed` and never sources them.

### Publish an update

On the desktop, run one of these:

```
scripts/x5h-ota-publish.sh <visionpilot|camera|bridge|dashboard|clips> <version> <base-image-ref>
scripts/x5h-ota-publish.sh cr52 <version> <actuation_x5h.elf>
scripts/x5h-ota-publish.sh score <version> <score-x5h-aarch64.tar>
```

The packages are `x5h-visionpilot`, `x5h-camera`, `x5h-demo-bridge`, `x5h-dashboard`, `x5h-clips`, `x5h-score` and `x5h-cr52-si`. The script pushes the artifact with the labels above, using the desktop's `podman login` store. It prints one line:

```
X5H_OTA_PUBLISHED component=<component> version=<version> ref=ghcr.io/youtalk/<package>@sha256:<digest>
```

For `score`, the script checks the tar on the desktop. Each member must lie under `score/`. A member must be a regular file or a directory. No name has `..`, a blank, a quote or a backslash. The tar must not hold a member `score` that is a file. If not, the script prints `X5H_OTA_PUBLISH_FAIL reason=bad_tar`. The image holds the tree as `/score`.

To publish the package of a profile, set `X5H_OTA_PROFILE` to a profile directory. The script then reads `KIND`, `REPO` and `ARCH` from `<component>.conf` in that directory. The component name must match `[a-z0-9-]+`. If the file is missing, or a key is empty or unknown, the script prints `X5H_OTA_PUBLISH_FAIL reason=no_profile`. `KIND` is `image` (base image), `files` (tar) or `slot` (ELF). The registry and the package come from `REPO`, and `X5H_OTA_REGISTRY` has no effect. The base image must have the architecture `ARCH`. Run one of these:

```
X5H_OTA_PROFILE=config/ota-profile/twin-app X5H_OTA_ARCHIVE=<file> scripts/x5h-ota-publish.sh visionpilot <version> <base-image-ref>
X5H_OTA_PROFILE=config/ota-profile/twin-bridge X5H_OTA_ARCHIVE=<file> scripts/x5h-ota-publish.sh bridge <version> <base-image-ref>
```

A twin artifact is an archive. Always set `X5H_OTA_ARCHIVE` for it.

Give the `ref` value to the update agent as the `<source>`. If the environment variable `X5H_OTA_ARCHIVE` names a file, the script writes an OCI archive there and pushes nothing. After the first push of each package, make sure in the GitHub package settings that the package is private. Grant the agent's GitHub user read access only.

## At `rollback_failed`

A person takes over. The hook has removed `pending`, so the next boot runs no check. It has also forgotten the last `activate`, so `rollback` fails with `nothing_to_roll_back`. The agent must stop and report. It must not run `activate` again.

- For `cr52`, write the slot with the vendor flash tool or with [cr52-slot-update.md](cr52-slot-update.md). Then run `x5h-ota init <payload-file>` again with the payload that is in the slot.
- For a `files` component, rename the tree that works to `<DIR>`. The tree that works is usually `<DIR>.previous`. After a restore, the tree that the restore replaced is in `<DIR>.staged`. To check a tree, compute its tree hash with `(cd <tree> && find . -type f | LC_ALL=C sort | xargs sha256sum) | sha256sum`. Compare it with the `tree=` key in `/var/lib/x5h-ota/<component>/previous.env` (the previous tree) and in `installed.env` (the tree that the hook recorded as installed).
- For `score`, `<DIR>` is `/usr/local/score`. After the rename, restart `score-datarouter.service`, and then restart the launch manager with the booth reset sequence (see Activate with a restart above).
- For `visionpilot`, run `podman tag <image-id> localhost/x5h-visionpilot:latest` with the image that works.
- For `camera`, run `podman tag <image-id> localhost/x5h-image-republish:latest` with the image that works. Then restart the launch manager with the booth reset sequence.
- For `bridge`, run `podman tag <image-id> localhost/x5h-demo-bridge:latest` with the image that works. Then run `systemctl restart x5h-demo-bridge.service x5h-demo-restamp.service x5h-demo-hb.service`.
- For `dashboard`, run `podman tag <image-id> localhost/x5h-dashboard:latest` with the image that works. Then run `systemctl restart x5h-dashboard.service`.
- For `clips`, run `podman tag <image-id> localhost/x5h-clips:latest` with the image that works. Then run `systemctl restart x5h-clips.service`.
- On the twin VM, for `bridge`, run `podman tag <image-id> localhost/x5h-demo-bridge:latest` with the image that works. Then run `systemctl restart twin-demo-bridge.service twin-demo-restamp.service twin-demo-hb.service`.
- On twin EC2, for `visionpilot`, run `podman tag <image-id> localhost/x5h-visionpilot:latest`. For `camera`, run `podman tag <image-id> localhost/x5h-image-republish:latest`. Use the image that works. For `score`, rename the tree that works to `/usr/local/score`. Then run `systemctl stop score-lm.service` and `systemctl start score-lm.service`. Send no `USR2`, because the twin has no Safety Island link.
- If `x5h-clips.service` does not start, look at `/etc/containers/systemd/x5h-source.env`. The unit `x5h-clips.container` reads it as its environment file, and it does not start without it. `x5h-score-vp` still starts VisionPilot with the CARLA configuration. Put back the one line `X5H_SOURCE=carla`.

The state stays `rollback_failed` until the next successful `activate`. After a failed campaign, the replaced image has no name. `podman image prune` removes it.

## The digital twin

One hook and one contract serve the board and the two hosts of the digital twin. Only the profile differs. Every statement above about the board stays true for the board.

| Host | Profile directory | Components | Architecture | Boot check unit |
|---|---|---|---|---|
| EC2 (the CARLA host) | `twin-app` | `visionpilot`, `camera`, `score` | amd64 (x86_64) | none |
| Corellium VM | `twin-bridge` | `bridge` | arm64 | `twin-ota-verify.service` |

On both hosts, the hook is `/usr/local/sbin/x5h-ota` and the profile is in `/etc/x5h-ota/profile`. The VM already has the boot check unit. Its unit file is part of the twin setup and is not in this repository. EC2 has none, because its launch manager does not start at boot.

The twin profiles differ from the demo profile in these points:

- `REPO` names the packages `x5h-twin-visionpilot`, `x5h-twin-camera`, `x5h-twin-score` and `x5h-twin-bridge`.
- `ARCH` is `amd64` on EC2 and `arm64` on the VM.
- The twin has no Safety Island signal, so `SI_LINK_UNIT` is empty.
- The units and containers have the names `twin-demo-bridge`, `twin-demo-restamp` and `twin-demo-hb` on the VM.
- `LM_AT_BOOT` is `no` on EC2.
- On EC2, the journal tag is `twin-vp`, the camera container is `twin-image-republish`, and `etc/twin/launch_manager_config.bin` is in `REQUIRED_FILES`.

`activate` and `rollback` never print `X5H_OTA_REBOOT_REQUIRED` on a twin host, and `verify` on EC2 never prints it. EC2 has no `reboot` component and `LM_AT_BOOT=no`. The VM has only the group `units`. On the VM, `verify` in the same boot as an interrupted `activate` prints it, as on the board. Then reboot the VM, and `twin-ota-verify.service` judges the update.

On EC2, `activate` of a staged component of the group `lm` fails with `X5H_OTA_FAIL activate reason=lm_down` while `score-lm.service` is not active. The hook changes nothing, and the staged state stays. Start the twin, and run `activate` again.

EC2 can stop. A dropped ssh session or a killed agent can also cut an `activate`. Then `status` shows `verifying` or `rolling_back`. Every command except `status` and `verify` then fails with `verify_pending`. Start the twin, and check that the VPN interface `tap0` is up. Run `twin-demo.sh reset`, and then run `x5h-ota verify`. It restarts the launch manager and judges the pending components in the same call, in any boot.

The twin artifacts are OCI archive files that the twin hosts make. No twin host has a registry credential, so the agent gives the hook a file as the `<source>`. The VM disk has 16 GB and cannot grow. After a passed install, remove the archive and run `podman rmi localhost/x5h-twin-<component>:<version>`. That removes only the name that the archive gave, because the hook tags hold the same image. Without it, the hook never removes an old version, because every artifact keeps that name.

The hook does not update the twin Safety Island, the twin exec scripts in `/usr/local/sbin` or the unit files.
