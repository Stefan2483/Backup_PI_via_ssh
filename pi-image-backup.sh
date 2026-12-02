#!/usr/bin/env bash
# Compact, live Raspberry Pi OS backup (Buster/Bullseye/Bookworm).
# Revision 0.1.1: use unpadded util-linux output for device detection.
# Only image-file loop devices are formatted, checked or resized.
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
MIB=1048576
say(){ printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die(){ say "ERROR: $*"; exit 1; }
usage(){ cat <<'EOF'
Usage: sudo bash pi-image-backup.sh [--install-deps] [--check] [OUTPUT_DIRECTORY]
Default output: /var/backups/pi-images (dedicated to backups; excluded from image).
An explicitly supplied output directory must already exist (and should be dedicated).
--check          Inspect layout and space only; no image is created.
--install-deps   Install missing Debian packages without prompts, if necessary.
The script does not stop applications, modify source filesystems or reboot.
A live backup is not an application-consistent snapshot.
EOF
}
check=0; install=0; out_arg=; explicit=0
while (($#)); do
  case "$1" in
    --check) check=1;;
    --install-deps) install=1;;
    -h|--help) usage; exit 0;;
    --*) die "Unknown option: $1";;
    *) ((explicit == 0)) || die 'Only one output directory is allowed'; out_arg=$1; explicit=1;;
  esac
  shift
done
(( EUID == 0 )) || die 'Run with sudo or as root.'
# Install only if specifically authorized. Do not repair or change apt sources.
declare -A packages=( [rsync]=rsync [mkfs.vfat]=dosfstools [fsck.fat]=dosfstools [mkfs.ext4]=e2fsprogs [e2fsck]=e2fsprogs [resize2fs]=e2fsprogs [dumpe2fs]=e2fsprogs [sfdisk]=fdisk [losetup]=mount [findmnt]=util-linux [flock]=util-linux [unshare]=util-linux [python3]=python3 [blkid]=util-linux [mkswap]=util-linux [fallocate]=util-linux [lsblk]=util-linux [blockdev]=util-linux [mountpoint]=util-linux )
missing=(); for c in "${!packages[@]}"; do command -v "$c" >/dev/null || missing+=("${packages[$c]}"); done
if ((${#missing[@]})); then
  if ((install && !check)); then
    mapfile -t missing < <(printf '%s\n' "${missing[@]}" | sort -u)
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
  else
    die "Missing packages: ${missing[*]}. Install them or use --install-deps."
  fi
fi
for c in "${!packages[@]}"; do command -v "$c" >/dev/null || die "Missing command after dependency check: $c"; done
# Private mount namespace: image mounts do not propagate to the host.
# Use a fixed internal marker, but never trust it for device safety.
if [[ ${PI_IMAGE_PRIVATE_NS:-} != 1 && $check == 0 ]]; then
  args=(); ((explicit == 0)) || args+=("$out_arg")
  exec unshare --mount --propagation private env PI_IMAGE_PRIVATE_NS=1 bash "$(readlink -f "$0")" "${args[@]}"
fi
exec 9>/run/pi-image-backup.lock
flock -n 9 || die 'Another image backup is running.'

# Discover actual mounted block devices via kernel major:minor numbers.
mount_device(){
  local mm dev
  mm=$(findmnt -rn -o MAJ:MIN --target "$1") || return 1
  # Some older util-linux builds pad MAJ:MIN even for a single column.
  mm="${mm#"${mm%%[![:space:]]*}"}"
  mm="${mm%"${mm##*[![:space:]]}"}"
  [[ $mm =~ ^[0-9]+:[0-9]+$ ]] || return 1
  dev=$(sed -n 's/^DEVNAME=//p' "/sys/dev/block/$mm/uevent") || return 1
  [[ -n $dev && -b /dev/$dev ]] || return 1
  printf '/dev/%s\n' "$dev"
}
[[ $(findmnt -rn -o FSTYPE --target /) == ext4 ]] || die 'Root must be ext4 (not LVM, overlay, Btrfs, etc.).'
rootdev=$(mount_device /) || die 'Cannot identify root block device.'
[[ $(lsblk -dnr -o TYPE "$rootdev") == part ]] || die 'Root must be a normal disk partition.'
boot=
for p in /boot/firmware /boot; do
  if mountpoint -q "$p" && [[ $(findmnt -rn -o FSTYPE --target "$p") == vfat ]]; then boot=$p; break; fi
done
[[ -n $boot ]] || die 'No mounted FAT boot partition at /boot or /boot/firmware.'
bootdev=$(mount_device "$boot") || die 'Cannot identify boot block device.'
[[ $(lsblk -dnr -o TYPE "$bootdev") == part ]] || die 'Boot must be a normal disk partition.'
[[ -f $boot/config.txt && -f $boot/cmdline.txt ]] || die 'Standard Raspberry Pi config.txt/cmdline.txt not found.'
[[ -f /etc/fstab && ! -L /etc/fstab ]] || die 'Missing or symlinked /etc/fstab is not supported.'
if grep -Eq '^[[:space:]]*cmdline[[:space:]]*=[[:space:]]*[^#[:space:]]+' "$boot/config.txt"; then
  die 'Custom cmdline setting in config.txt; needs layout review.'
fi
[[ ! -L $boot/cmdline.txt ]] || die 'Symlinked cmdline.txt is not supported.'
# Output must be a dedicated directory. Never use a broad system directory.
if ((explicit)); then
  [[ -d $out_arg ]] || die 'Explicit output directory does not exist. Create/mount it first.'
  out=$(realpath -e -- "$out_arg")
else
  out=/var/backups/pi-images
  [[ ! -L $out ]] || die 'Default output path is a symlink; supply the real directory explicitly.'
  if (( ! check )); then mkdir -p -- "$out"; fi
  [[ $(realpath -m -- "$out") == "$out" ]] || die 'Default output parent is symlinked; specify a real directory.'
fi
[[ $out =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'Use an output path with no spaces or special characters.'
# Prevent accidental exclusion of whole system trees. Explicit output must be a subdirectory.
case "$out" in /|/bin|/boot|/boot/*|/dev|/dev/*|/etc|/etc/*|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/proc/*|/root|/run|/run/*|/sbin|/srv|/sys|/sys/*|/tmp|/usr|/usr/*|/var|/var/backups|/var/lib|/var/lib/*|/var/log|/var/log/*) die 'Choose a dedicated backup subdirectory, not a system directory.';; esac
# Do not exclude a directory containing ordinary user/system files by accident.
if [[ -d $out ]]; then
  while IFS= read -r -d '' item; do
    case "${item##*/}" in *.img|*.img.sha256|.*.partial) [[ -f $item && ! -L $item ]] || die "Unexpected output entry: $item";; *) die "Output directory is not dedicated to backups: $item";; esac
  done < <(find "$out" -mindepth 1 -maxdepth 1 -print0)
fi
probe=$out; while [[ ! -d $probe ]]; do probe=$(dirname -- "$probe"); done
outfs=$(findmnt -rn -o FSTYPE --target "$probe")
case "$outfs" in vfat|msdos|fat|fat32|tmpfs|ramfs) die "Unsuitable output filesystem: $outfs (large images or persistent space not supported).";; esac
# Reject additional real local filesystems and unexpected fstab entries.
# The explicit backup target may itself be an external mount.
python3 - "$boot" "$out" <<'PY'
import os,re,sys
boot,out=sys.argv[1:]
def dec(s): return re.sub(r'\\([0-7]{3})',lambda m:chr(int(m.group(1),8)),s)
def inside(p,q): return p==q or p.startswith(q.rstrip('/')+'/')
network={'nfs','nfs4','cifs','smb3','sshfs','fuse.sshfs','9p','ceph','glusterfs'}
virtual={'proc','sysfs','devtmpfs','devpts','tmpfs','ramfs','cgroup','cgroup2','securityfs','debugfs','tracefs','configfs','pstore','mqueue','hugetlbfs','fusectl','rpc_pipefs','autofs','binfmt_misc','bpf','nsfs','efivarfs','overlay','selinuxfs'}
errors=[]; root_count=boot_count=0
for line in open('/etc/fstab'):
    fields=line.split()
    if not fields or fields[0].startswith('#'): continue
    if len(fields)<4: errors.append('Malformed fstab line: '+line.strip()); continue
    src,target,fs,opts=fields[:4]; target=dec(target); src=dec(src)
    if target=='/': root_count+=1; continue
    if target==boot: boot_count+=1; continue
    if fs=='swap' and src.startswith('/') and not src.startswith('/dev/') and os.path.isfile(src): continue
    if fs in virtual or fs in network or '_netdev' in opts.split(',') or 'bind' in opts.split(',') or 'rbind' in opts.split(','): continue
    if inside(out,target) and target not in ('/','/home','/var','/usr','/opt','/srv','/root','/var/lib','/var/log'):
        # A mounted backup destination is permitted, not a configured-but-absent disk.
        if os.path.ismount(target) and ('nofail' in opts.split(',') or 'noauto' in opts.split(',')): continue
    errors.append('Additional fstab entry: '+line.strip())
if root_count!=1 or boot_count!=1: errors.append('Expected exactly one root and one boot fstab entry.')
root_mm=None; entries=[]
for line in open('/proc/self/mountinfo'):
    left,right=line.rstrip('\n').split(' - ',1); a=left.split(); b=right.split(); target=dec(a[4]); fs=b[0]; src=dec(b[1]); mm=a[2]
    if target=='/': root_mm=mm
    entries.append((target,fs,src,mm))
for target,fs,src,mm in entries:
    if target in ('/',boot) or mm==root_mm or fs in virtual or fs in network: continue
    if fs=='squashfs' and (inside(target,'/snap') or inside(target,'/var/lib/snapd/snap')): continue
    if inside(out,target) and target not in ('/home','/var','/usr','/opt','/srv','/root','/var/lib','/var/log'): continue
    # Runtime special mounts under /proc etc. are not system data.
    if any(inside(target,p) for p in ('/proc','/sys','/dev','/run')): continue
    errors.append('Additional mounted filesystem: %s (%s, %s)'%(target,src,fs))
if errors:
    sys.exit('Unsupported layout; no image created:\n  '+'\n  '.join(errors))
PY
# Confirm a normal cmdline. The copied fstab and cmdline will be adjusted to new PARTUUIDs.
python3 - "$boot/cmdline.txt" <<'PY'
import sys
s=open(sys.argv[1]).read().strip()
if '\n' in s or sum(x.startswith('root=') for x in s.split())!=1:
    sys.exit('Expected a standard one-line cmdline.txt with exactly one root= argument')
PY
# Other active swapfiles may contain live memory; reject rather than copy them.
while read -r sf st _; do
  [[ $sf == Filename ]] && continue
  if [[ $st == file && $sf != /var/swap ]]; then die "Nonstandard active swapfile $sf; needs custom handling."; fi
  if [[ $st == partition && $sf != /dev/zram* ]]; then die "External swap partition $sf; needs custom handling."; fi
done </proc/swaps
# df used includes metadata and usually overestimates the file data we copy.
used=$(df -B1 --output=used / | tail -1 | tr -d ' ')
out_mm=$(findmnt -rn -o MAJ:MIN --target "$probe")
root_mm=$(findmnt -rn -o MAJ:MIN --target /)
# Previous backups in the dedicated directory are intentionally not copied.
if [[ $out_mm == "$root_mm" && -d $out ]]; then
  previous=$(du -sx -B1 -- "$out" | cut -f1)
  if ((previous < used)); then used=$((used-previous)); fi
fi
bootbytes=$(blockdev --getsize64 "$bootdev")
boot_mib=$(( (bootbytes + MIB - 1) / MIB )); ((boot_mib >= 64)) || boot_mib=64
used_mib=$(( (used+MIB-1)/MIB ))
# Initial working size: used bytes + 15% + 1 GiB, then shrink offline.
root_mib=$(( used_mib + used_mib*15/100 + 1024 ))
root_start=$(( 1 + boot_mib ))
initial_mib=$((root_start + root_mib))
# MBR with 512-byte logical sectors: strictly below 2 TiB.
(( initial_mib < 2097152 )) || die 'Initial image would exceed the supported MBR size (<2 TiB).'
avail=$(df -B1 --output=avail "$probe" | tail -1 | tr -d ' ')
out_mm=$(findmnt -rn -o MAJ:MIN --target "$probe")
root_mm=$(findmnt -rn -o MAJ:MIN --target /)
reserve_mib=256
if [[ $out_mm == "$root_mm" ]]; then reserve_mib=2048; fi
need=$(( (initial_mib+reserve_mib)*MIB ))
say "Root: $rootdev (ext4); boot: $bootdev ($boot)"
say "Root used: ${used_mib} MiB; boot allocation: ${boot_mib} MiB"
say "Working image: ${initial_mib} MiB; required free incl. reserve: $((need/MIB)) MiB"
say "Output: $out ($outfs); available: $((avail/MIB)) MiB"
(( avail >= need )) || die 'Not enough free space. Use a larger dedicated external/network destination.'
if ((check)); then say 'Preflight passed. No image created.'; exit 0; fi

# Work under /run (normally tmpfs). An ordinary bind mount of / excludes nested mounts.
work=$(mktemp -d /run/pi-image-backup.XXXXXXXX)
mkdir "$work/src" "$work/root" "$work/boot"
rootloop=; bootloop=; partial=; sumtmp=; final=; success=0; published_sum=0
cleanup(){
  local rc=$? safe=1 p
  trap - EXIT INT TERM HUP
  set +e
  for p in "$work/boot" "$work/root" "$work/src"; do
    if mountpoint -q "$p"; then umount "$p" || safe=0; fi
  done
  if ((safe)); then
    [[ -z $rootloop ]] || losetup -d "$rootloop" || safe=0
    [[ -z $bootloop ]] || losetup -d "$bootloop" || safe=0
  fi
  if ((safe)); then
    rmdir "$work/src" "$work/root" "$work/boot" "$work" 2>/dev/null || :
    if (( ! success )); then
      [[ -z $partial ]] || rm -f -- "$partial"
      [[ -z $sumtmp ]] || rm -f -- "$sumtmp"
      if ((published_sum)) && [[ ! -e $final ]]; then rm -f -- "$final.sha256"; fi
    fi
  else
    say "Cleanup incomplete; inspect only this work directory and its loop devices: $work"
  fi
  if ((rc!=0)); then say 'Backup failed; do not use an incomplete image.'; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
host=$(hostname -s | tr -c 'A-Za-z0-9._-' '_' | sed 's/_$//')
final="$out/${host}-$(date +%Y%m%d-%H%M%S).img"
[[ ! -e $final && ! -e $final.sha256 ]] || die 'Output already exists.'
partial=$(mktemp -- "$out/.${host}-image.XXXXXXXX.partial")
chmod 600 "$partial"
# Reserve physical space so the image cannot fill the running root unexpectedly.
# fallocate may not work on some network filesystems. In that case explicitly write zeros.
if ! fallocate -l "$((initial_mib*MIB))" "$partial"; then
  say 'Preallocation not supported; allocating the working image with zeros.'
  dd if=/dev/zero of="$partial" bs=1M count="$initial_mib" conv=fsync status=progress
fi
# Direct offset loop devices are attached ONLY to the newly-created regular file.
bootloop=$(losetup --find --show --offset "$MIB" --sizelimit "$((boot_mib*MIB))" "$partial")
rootloop=$(losetup --find --show --offset "$((root_start*MIB))" --sizelimit "$((root_mib*MIB))" "$partial")
for l in "$bootloop" "$rootloop"; do
  [[ $l =~ ^/dev/loop[0-9]+$ && -b $l ]] || die "Unexpected loop device: $l"
  [[ $(losetup --list --raw --noheadings --output BACK-FILE "$l") == "$partial" ]] || die "Loop backing file mismatch: $l"
done
[[ $bootloop != "$rootloop" ]] || die 'Loop devices unexpectedly identical.'
# New disk identity avoids duplicate UUIDs on the running host.
sig=$(tr -d '-' </proc/sys/kernel/random/uuid | cut -c1-8)
mkfs.vfat -F 32 -n PIBOOT "$bootloop"
mkfs.ext4 -F -m 0 -L PIROOT "$rootloop"
mount "$rootloop" "$work/root"
mount "$bootloop" "$work/boot"
mount --bind / "$work/src"
# Avoid hidden data beneath runtime mountpoints and the dedicated backup directory.
# -x protects against traversing other filesystems; the nonrecursive bind also avoids same-device bind mounts.
filters=( '--exclude=/dev/*' '--exclude=/proc/*' '--exclude=/sys/*' '--exclude=/run/*' '--exclude=/tmp/*' '--exclude=/lost+found' "--exclude=$boot/*" "--exclude=$out/***" )
# Preserve swapfiles only as configuration; omit their runtime contents, recreate them in the image.
# The standard Raspberry Pi dphys-swapfile path is handled below.
if [[ -f /var/swap && ! -L /var/swap ]]; then filters+=( '--exclude=/var/swap' ); fi
# Exclude any additional mounts that were accepted as external/network data.
# Mount paths may contain rsync glob characters, so only standard paths are accepted here.
while IFS= read -r mp; do
  case "$mp" in /|"$boot"|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|/run|/run/*|/tmp|/tmp/*) continue;; esac
  if [[ $(findmnt -rn -o MAJ:MIN --target "$mp" 2>/dev/null || :) != "$root_mm" ]]; then
    # findmnt --raw escapes spaces; ignore exotic runtime paths, but reject ambiguous exclusions.
    if [[ $mp =~ ^/[A-Za-z0-9._/-]+$ ]]; then filters+=("--exclude=$mp/*"); fi
  fi
done < <(findmnt -rn -o TARGET)
copy_root(){
  local rc=0
  rsync -aHAXxS --numeric-ids --delete --info=stats1,progress2 "${filters[@]}" "$work/src/" "$work/root/" || rc=$?
  if ((rc==24)); then say 'WARNING: some live files vanished during rsync (normal for active systems).'; elif ((rc)); then die "Root rsync failed (exit $rc)."; fi
}
say 'Copying root filesystem (pass 1 of 2)...'; copy_root
say 'Synchronizing root changes (pass 2 of 2)...'; copy_root
say 'Copying boot partition...'
rsync -rt --modify-window=2 --delete --info=stats1 "$boot/" "$work/boot/"
[[ -f $work/boot/config.txt && -f $work/boot/cmdline.txt ]] || die 'Boot copy incomplete.'
mkdir -p "$work/root$boot" "$work/root/dev" "$work/root/proc" "$work/root/sys" "$work/root/run" "$work/root/tmp" "$work/root$out"
chmod 1777 "$work/root/tmp"
# Recreate a blank standard swapfile only if it is explicitly listed in fstab.
# dphys-swapfile otherwise recreates /var/swap itself at boot.
if awk '$1=="/var/swap" && $3=="swap"{found=1} END{exit !found}' /etc/fstab; then
  [[ -f /var/swap ]] || die 'fstab references a missing /var/swap.'
  swapbytes=$(stat -c %s /var/swap)
  dd if=/dev/zero of="$work/root/var/swap" bs=1M count="$(((swapbytes+MIB-1)/MIB))" status=none
  chmod 600 "$work/root/var/swap"; mkswap "$work/root/var/swap" >/dev/null
fi
# Fix only the copy, not the running Pi. Other configuration is retained.
python3 - "$work/root/etc/fstab" "$work/boot/cmdline.txt" "$boot" "$sig" <<'PY'
import re,sys
fstab,cmd,boot,sig=sys.argv[1:]
lines=[]; counts={'/':0,boot:0}
for line in open(fstab):
    f=line.split()
    if f and not f[0].startswith('#') and len(f)>1 and f[1] in counts:
        target=f[1]; counts[target]+=1
        ident=sig+('-02' if target=='/' else '-01')
        line=re.sub(r'^(\s*)\S+',lambda m:m.group(1)+'PARTUUID='+ident,line,count=1)
    lines.append(line)
if any(v!=1 for v in counts.values()): sys.exit('Copied fstab changed or is not standard')
with open(fstab,'w') as f: f.writelines(lines)
s=open(cmd).read().strip()
if '\n' in s: sys.exit('Copied cmdline.txt has multiple lines')
s,n=re.subn(r'(?<!\S)root=\S+', 'root=PARTUUID='+sig+'-02',s)
if n!=1: sys.exit('Copied cmdline.txt is not standard')
with open(cmd,'w') as f: f.write(s+'\n')
PY
sync
umount "$work/boot"; umount "$work/root"; umount "$work/src"
say 'Checking and shrinking the image filesystems...'
fsck.fat -n "$bootloop"
rc=0; e2fsck -pf "$rootloop" || rc=$?
((rc<=1)) || die "Image e2fsck failed (exit $rc)."
resize2fs -M "$rootloop"
header=$(dumpe2fs -h "$rootloop" 2>/dev/null)
blocks=$(awk '/^Block count:/{print $3}' <<<"$header")
bsize=$(awk '/^Block size:/{print $3}' <<<"$header")
[[ $blocks =~ ^[0-9]+$ && $bsize =~ ^[0-9]+$ ]] || die 'Cannot determine shrunk filesystem size.'
minimum_mib=$(( (blocks*bsize+MIB-1)/MIB ))
# Keep useful free space for first boot and logs, without copying empty SSD space.
headroom=$((minimum_mib/20)); ((headroom>=1024)) || headroom=1024; ((headroom<=4096)) || headroom=4096
final_root_mib=$((minimum_mib+headroom)); ((final_root_mib<=root_mib)) || final_root_mib=$root_mib
resize2fs "$rootloop" "$((final_root_mib*MIB/bsize))"
e2fsck -fn "$rootloop"
losetup -d "$rootloop"; rootloop=
losetup -d "$bootloop"; bootloop=
# Trim the regular file, then write a fresh standard two-partition MBR.
final_mib=$((root_start+final_root_mib))
truncate -s "$((final_mib*MIB))" "$partial"
sfdisk --no-reread --no-tell-kernel --wipe never --wipe-partitions never "$partial" <<EOF
label: dos
label-id: 0x$sig
unit: sectors

start=2048, size=$((boot_mib*2048)), type=c, bootable
start=$((root_start*2048)), size=$((final_root_mib*2048)), type=83
EOF
sfdisk --verify "$partial"
# Verify the actual MBR and file length independently before publishing.
python3 - "$partial" "$sig" "$boot_mib" "$root_start" "$final_root_mib" <<'PY'
import os,struct,sys
p,sig,b,r,n=sys.argv[1:]; b,r,n=map(int,(b,r,n))
with open(p,'rb') as f: h=f.read(512)
assert len(h)==512 and h[510:]==b'\x55\xaa', 'Missing MBR signature'
assert struct.unpack_from('<I',h,440)[0]==int(sig,16), 'Disk identifier mismatch'
for off,typ,start,size in [(446,12,2048,b*2048),(462,131,r*2048,n*2048)]:
    assert h[off+4]==typ and struct.unpack_from('<II',h,off+8)==(start,size), 'Partition geometry mismatch'
assert os.stat(p).st_size==(r+n)*1048576, 'Image size mismatch'
PY
sync
say 'Calculating SHA-256 checksum...'
sumtmp=$(mktemp -- "$out/.${host}-checksum.XXXXXXXX.partial")
hash=$(sha256sum "$partial"); hash=${hash%% *}
printf '%s  %s\n' "$hash" "$(basename -- "$final")" > "$sumtmp"
chmod 600 "$sumtmp"
# Publish only completed and checked images; never clobber an existing file.
[[ ! -e $final && ! -e $final.sha256 ]] || die 'Output filename collision.'
mv -n -- "$sumtmp" "$final.sha256"; [[ ! -e $sumtmp ]] || die 'Checksum filename collision.'; sumtmp=; published_sum=1
mv -n -- "$partial" "$final"; [[ ! -e $partial ]] || die 'Image filename collision.'; partial=
sync
success=1
say "SUCCESS: $final ($final_mib MiB)"
say "Checksum: $final.sha256"
say 'The image is a live file-level backup. Test restore before relying on it.'
