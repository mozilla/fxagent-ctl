#!/usr/bin/env bash
# Offline check for vm_clone: zones in order, a stockout moves on, then the fallback machine type.
#   bash lib/vm-gce-clone.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
# config.sh fixes LOG_DIR (readonly), so the functions come out of vm-gce.sh on their own.
LOG_DIR="$tmp/logs" FXA_GCE_ZONES="z-a z-b z-c" FXA_GCE_SSH_KEY="$tmp/key" FXA_GCE_MACHINE_TYPE=c4a-standard-4 FXA_GCE_MAX_RUN_SECONDS=5400
FXA_GCE_READY="" FXA_GCE_IMAGE_ANDROID=fxa-dev-android FXA_GCE_MACHINE_TYPE_ANDROID=n2-standard-8 FXA_GCE_DISK_GB_ANDROID=150
FXA_GCE_NETWORK=n FXA_GCE_IMAGE=fxa-dev-base _GCE_SSH_HOSTS="$tmp"; mkdir -p "$LOG_DIR"; echo k > "$tmp/key.pub"
# The pattern goes through a variable: bash 3.2 brace-expands it inside "$(...)".
for f in vm_clone _gce_vm_create _gce_vm_created _gce_ready_list _gce_ready_clone gce_ready_fill _gce_capacity_error _gce_zone_order; do pat="/^${f}() {/,/^}/p"; eval "$(sed -n "$pat" "$here/vm-gce.sh")"; done
eval "$(grep '^_gce_disk_type()' "$here/vm-gce.sh")"
vm_exists() { return 1; }; vm_name() { echo "agent-$1"; }; _gce_ssh_host_entry() { :; }
calls="$tmp/calls"
# OUT: "<machine-type>@<zone>=<result>" lines; result ok, out (stockout) or none (not offered there).
_gce() {
  case "$2 $3" in "instances describe") return 1 ;; esac
  local mt="" zone="" disk="" a prev=""; for a in "$@"; do case "$prev" in --machine-type) mt="$a" ;; --zone) zone="$a" ;; --boot-disk-type) disk="$a" ;; esac; prev="$a"; done
  echo "$mt $zone $disk" >> "$calls"; echo "$*" >> "$tmp/args"
  case "$(grep "^${mt}@${zone}=" "$tmp/out" | cut -d= -f2)" in
    ok) return 0 ;;
    out) echo "ZONE_RESOURCE_POOL_EXHAUSTED"; return 1 ;;
    none) echo "Invalid value for field 'resource.machineType': 'zones/${zone}/machineTypes/${mt}'"; return 1 ;;
  esac
}
errors_record() { echo "$2" >> "$tmp/errors"; }

printf '%s\n' c4a-standard-4@z-a=out c4a-standard-4@z-b=ok > "$tmp/out"; : > "$calls"
vm_clone r1 >/dev/null 2>&1
check "a stockout moves to the next zone" "c4a-standard-4 z-a hyperdisk-balanced|c4a-standard-4 z-b hyperdisk-balanced" "$(paste -sd'|' "$calls")"

printf '%s\n' c4a-standard-4@z-a=out c4a-standard-4@z-b=out c4a-standard-4@z-c=out t2a-standard-4@z-a=out t2a-standard-4@z-b=none t2a-standard-4@z-c=ok > "$tmp/out"; : > "$calls"; : > "$tmp/errors"
rm -f "$LOG_DIR/last-good-zone"; out="$(vm_clone r2 2>&1)"; rc=$?
check "every zone out: the fallback type, on a balanced PD" "0|t2a-standard-4 z-c pd-balanced" "$rc|$(tail -1 "$calls")"
check "the fallback says so" "1" "$(grep -c 'Created as t2a-standard-4' <<< "$out")"
check "the zone it landed in is kept" "z-c" "$(cat "$LOG_DIR/r2.zone")"
check "stockouts on the way to a runner are not errors" "" "$(paste -sd, "$tmp/errors")"

printf '%s\n' c4a-standard-4@z-a=out c4a-standard-4@z-b=out c4a-standard-4@z-c=out > "$tmp/out"; : > "$calls"; : > "$tmp/errors"
out="$(FXA_GCE_MACHINE_FALLBACK= vm_clone r3 2>&1)"; rc=$?
check "no fallback: fails after the zones, and says which types" "1|3|1" "$rc|$(wc -l < "$calls" | tr -d ' ')|$(grep -c 'stocked out for c4a-standard-4\.' <<< "$out")"
check "no runner at all: one capacity error" "all_zones_out" "$(paste -sd, "$tmp/errors")"
# --android: an x86 type with nested virtualization, its own image and disk, and no Arm fallback.
android() { FXA_GCE_NESTED=1 FXA_GCE_MACHINE_TYPE=n2-standard-8 FXA_GCE_MACHINE_FALLBACK= FXA_GCE_IMAGE=fxa-dev-android FXA_GCE_DISK_GB=150 vm_clone "$@"; }
printf '%s\n' n2-standard-8@z-a=ok > "$tmp/out"; : > "$calls"; : > "$tmp/args"; rm -f "$LOG_DIR/last-good-zone"
android r4 >/dev/null 2>&1
a="$(cat "$tmp/args")"
check "a runner gets the fxa-runner tag, so the firewall rules for ssh and the desktop reach it" "1" "$(grep -c -- '--tags fxa-runner' <<< "$a")"
printf '%s\n' c4a-standard-4@z-a=ok > "$tmp/out"; : > "$tmp/args"; rm -f "$LOG_DIR/last-good-zone"; FXA_DEVBOX=1 vm_clone r8 >/dev/null 2>&1
check "only a developer sandbox takes ssh from the gateway" "1|0" "$(grep -c -- '--tags fxa-runner,fxa-dev ' "$tmp/args")|$(grep -c 'fxa-dev ' <<< "$(sed 's/fxa-dev-[a-z]*//g' <<< "$a")")"
check "android: nested virtualization, the android image, a 150 GB disk" "1|1|1" \
  "$(grep -c -- '--enable-nested-virtualization' <<< "$a")|$(grep -c -- '--image-family fxa-dev-android' <<< "$a")|$(grep -c -- '--boot-disk-size 150GB' <<< "$a")"
printf '%s\n' n2-standard-8@z-a=out n2-standard-8@z-b=out n2-standard-8@z-c=out t2a-standard-4@z-a=ok > "$tmp/out"; : > "$calls"
android r5 >/dev/null 2>&1; rc=$?
check "android: every zone out fails, and never tries the Arm type" "1|0" "$rc|$(grep -c t2a "$calls")"
printf '%s\n' n2-standard-8@z-a=out n2-standard-8@z-b=out n2-standard-8@z-c=out c3-standard-8@z-a=ok > "$tmp/out"; : > "$tmp/args"; rm -f "$LOG_DIR/last-good-zone"
FXA_GCE_MACHINE_FALLBACK=c3-standard-8 FXA_GCE_NESTED=1 FXA_GCE_MACHINE_TYPE=n2-standard-8 FXA_GCE_IMAGE=fxa-dev-android FXA_GCE_DISK_GB=150 vm_clone r7 >/dev/null 2>&1; rc=$?
check "android: the c3 fallback, nested, on hyperdisk" "0|1" \
  "$rc|$(grep -c -- 'c3-standard-8 .*--boot-disk-type hyperdisk-balanced.*--enable-nested-virtualization' "$tmp/args")"
# The image build: the main type in every zone, then the Arm fallback with the disk type it takes.
( pat='/^vm_image_build() {/,/^}/p'; eval "$(sed -n "$pat" "$here/vm-gce.sh")"
  set -o pipefail; rm -f "$LOG_DIR/last-good-zone"  # as the controller runs it, and no zone first
  SANDBOX_ROOT="$tmp/root" FXA_GCE_PROJECT=p; mkdir -p "$SANDBOX_ROOT/packer"; vm_guide_build() { :; }; : > "$calls"
  packer() { case "$1" in init) return 0 ;; esac
    local a mt="" zone="" disk=""; for a in "$@"; do case "$a" in machine_type=*) mt="${a#*=}" ;; zone=*) zone="${a#*=}" ;; disk_type=*) disk="${a#*=}" ;; esac; done
    echo "$mt $zone $disk" >> "$calls"
    case "$mt" in c4a-*) echo "does not have enough resources available"; return 1 ;; *) return 0 ;; esac; }
  vm_image_build >/dev/null 2>&1; rc=$?
  check "image build: every zone on c4a, then t2a on pd-balanced" "0|c4a-highcpu-4 z-a hyperdisk-balanced,c4a-highcpu-4 z-b hyperdisk-balanced,c4a-highcpu-4 z-c hyperdisk-balanced,t2a-standard-4 z-a pd-balanced" \
    "$rc|$(paste -sd, "$calls")"
  # The android image: only the x86 type, amd64 Ubuntu, the android provisioner, the bigger disk.
  packer() { case "$1" in init) return 0 ;; esac; echo "$*" >> "$tmp/pk"; return 0; }; : > "$tmp/pk"
  FXA_GCE_IMAGE_ANDROID=fxa-dev-android FXA_GCE_MACHINE_TYPE_ANDROID=n2-standard-8 FXA_GCE_MACHINE_FALLBACK_ANDROID= FXA_GCE_DISK_GB_ANDROID=150 vm_image_build --android >/dev/null 2>&1
  a="$(cat "$tmp/pk")"
  check "android image: n2 on pd-balanced, amd64, android=true, its own family and disk" "1|1|1|1|1|1" \
    "$(wc -l < "$tmp/pk" | tr -d ' ')|$(grep -c 'machine_type=n2-standard-8 -var disk_type=pd-balanced' <<< "$a")|$(grep -c 'source_image_family=ubuntu-2404-lts-amd64' <<< "$a")|$(grep -c 'android=true' <<< "$a")|$(grep -c 'vm_name=fxa-dev-android' <<< "$a")|$(grep -c 'disk_size_gb=150' <<< "$a")"
  exit "$fail" ) || fail=1
# A created runner sets its tokens' deadline from the run limit; the answer runner (no limit) sets none.
run_tokens_deadline() { echo "$1 $2" > "$tmp/deadline"; }
printf '%s\n' c4a-standard-4@z-a=ok > "$tmp/out"; rm -f "$tmp/deadline"; now="$(date +%s)"
vm_clone dl1 >/dev/null 2>&1
check "a created runner sets the deadline of its tokens" "dl1 yes" "$(read -r n e < "$tmp/deadline"; echo "$n $([ "$e" -ge $(( now + 6000 )) ] && [ "$e" -le $(( now + 6010 )) ] && echo yes)")"
rm -f "$tmp/deadline"; FXA_GCE_MAX_RUN_SECONDS=0 vm_clone dl2 >/dev/null 2>&1
check "no run limit: no deadline" "no" "$([ -e "$tmp/deadline" ] && echo yes || echo no)"
unset -f run_tokens_deadline
# Prepared disks (FXA_GCE_READY). DISKS: "<disk> <zone> <family> <image>" of the free ones.
_gce() {
  echo "$*" >> "$tmp/args"
  case "$2 $3" in
    "disks list") [ -z "${LIST_FAIL:-}" ] && cat "$tmp/disks" ;;
    "images describe-from-family") [ -z "${IMG_FAIL:-}" ] && echo "$4-new" ;;
    "instances create") case "$*" in *"--disk name="*) [ -z "${DISK_FAIL:-}" ] ;; esac ;;
  esac
}
ready() { : > "$tmp/args"; rm -f "$LOG_DIR/last-good-zone"; vm_clone "$1" >/dev/null 2>&1; rc=$?; sleep 0.3; }
echo "d1 z-b fxa-dev-base fxa-dev-base-new" > "$tmp/disks"
ready r20; check "with no family listed, a launch never asks for a prepared disk" "0|0" "$rc|$(grep -c 'compute disks' "$tmp/args")"
FXA_GCE_READY="fxa-dev-android fxa-dev-base"
ready r21; check "a launch takes the prepared disk, in the disk's zone, and the disk goes with the runner" "0|1|z-b|1" \
  "$rc|$(grep -c 'instances create agent-r21 --zone z-b .*--disk name=d1,boot=yes,auto-delete=yes' "$tmp/args")|$(cat "$LOG_DIR/r21.zone")|$(grep -c 'instances create' "$tmp/args")"
check "it keeps the run limit, the tag and no service account" "1" "$(grep 'instances create' "$tmp/args" | grep -- '--max-run-duration 5400s' | grep -- '--tags fxa-runner ' | grep -c -- '--no-service-account')"
export DISK_FAIL=1; ready r22; unset DISK_FAIL
check "a prepared disk that does not start: a normal create follows" "0|1|1" "$rc|$(grep -c -- '--disk name=d1' "$tmp/args")|$(grep -c -- '--image-family fxa-dev-base' "$tmp/args")"
echo "d2 z-b fxa-dev-android fxa-dev-android-new" > "$tmp/disks"
ready r23; check "a disk of another image is not used" "0|0" "$rc|$(grep -c -- '--disk name=' "$tmp/args")"
fill() { : > "$tmp/args"; gce_ready_fill "$@" >/dev/null 2>&1; grep -E 'disks (create|delete)' "$tmp/args" | sed -E 's/^compute disks //;s/-[0-9]+ --zone/ --zone/' | paste -sd'|' -; }
: > "$tmp/disks"
check "a fill makes one disk for each family, with its type and size" \
  "create fxa-ready-fxa-dev-android --zone z-a --image fxa-dev-android-new --type pd-balanced --size 150GB --labels fxa-ready=fxa-dev-android|create fxa-ready-fxa-dev-base --zone z-a --image fxa-dev-base-new --type hyperdisk-balanced --size 50GB --labels fxa-ready=fxa-dev-base" "$(rm -f "$LOG_DIR/last-good-zone"; fill)"
printf '%s\n' "d1 z-b fxa-dev-base fxa-dev-base-new" "d2 z-b fxa-dev-android fxa-dev-android-new" > "$tmp/disks"
check "with a free disk of each, a fill does nothing" "" "$(fill)"
printf '%s\n' "d1 z-b fxa-dev-base fxa-dev-base-old" "d2 z-b fxa-dev-android fxa-dev-android-new" "d3 z-c gone gone-1" > "$tmp/disks"
check "a disk of an old image or of a family off the list goes" "1|delete d1 --zone z-b|delete d3 --zone z-c" "$(fill | tr '|' '\n' | grep -c '^create fxa-ready-fxa-dev-base ')|$(fill | tr '|' '\n' | grep delete | paste -sd'|' -)"
check "no answer about the image or the list deletes and makes nothing for it" "delete d3 --zone z-c|" "$(IMG_FAIL=1 fill)|$(LIST_FAIL=1 fill)"
check "a controller with no setting makes and deletes nothing; none deletes the free disks" "|3" "$(FXA_GCE_READY="" fill)|$(IMG_FAIL=1 FXA_GCE_READY=none fill | tr '|' '\n' | grep -c delete)"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
