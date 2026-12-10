#!/usr/bin/env bash
# mount-doctor.sh — find WebDAV mounts whose origin stopped listening, and
# optionally detach them.
#
# Why this exists: a WebDAV mount whose listener is gone wedges every
# getattrlist(2) on the mount point inside the kernel. Anything that stats the
# mount (Finder, `ls -l`, another app's volume enumeration) blocks in
# uninterruptible sleep and never returns. `umount -f` blocks too — the way out
# is killing the mount's `webdavfs_agent`, which detaches the mount.
#
# Report only by default. Exit 0 = clean, 1 = dead mount found.
#   scripts/mount-doctor.sh          report
#   scripts/mount-doctor.sh --fix    kill the stale helper + retry a force unmount

set -u

fix=0
[[ "${1:-}" == "--fix" ]] && fix=1

dead=0

# `mount` reads the kernel table and never blocks. Do not replace this with a
# directory listing of /Volumes: that is exactly the syscall that hangs.
while IFS=$'\t' read -r src mnt; do
    hostport=${src#*://}
    hostport=${hostport%%/*}
    host=${hostport%%:*}
    port=${hostport##*:}
    [[ "$hostport" == "$host" ]] && port=80

    alive=0
    for _ in 1 2; do
        if nc -z -G 1 -w 1 "$host" "$port" >/dev/null 2>&1; then
            alive=1
            break
        fi
        sleep 1
    done

    if (( alive )); then
        printf '%s\n' "ok    $mnt  ($src)"
        continue
    fi

    dead=1
    printf '%s\n' "DEAD  $mnt  ($src)"
    (( fix )) || continue

    # Literal match on the origin URL: never pattern-match into an unrelated
    # helper that happens to share a prefix.
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        kill -9 "$pid" 2>/dev/null && printf '%s\n' "      killed webdavfs_agent $pid"
    done < <(ps -axo pid=,command= | grep -F -- "$src" | grep -F 'webdavfs_agent' | awk '{print $1}')

    # Killing the helper usually detaches the mount on its own. If the kernel
    # still lists it, try one force unmount without letting it block us.
    if mount | grep -qF " on $mnt (webdav"; then
        (
            /sbin/umount -f "$mnt" >/dev/null 2>&1 &
            p=$!
            sleep 5
            kill -9 "$p" 2>/dev/null
        ) >/dev/null 2>&1
    fi

    # The kernel can keep the entry in the cached mount table for ~10s after
    # the helper dies. The path answers EIO in that window, so poll instead of
    # reporting STUCK on the first look.
    cleared=0
    for _ in {1..100}; do
        if ! mount | grep -qF " on $mnt (webdav"; then
            cleared=1
            break
        fi
        sleep 0.2
    done

    if (( cleared )); then
        printf '%s\n' "      cleared"
    else
        printf '%s\n' "      STUCK — still mounted, reboot clears it"
    fi
done < <(mount | sed -n 's|^\(http[^ ]*\) on \(.*\) (webdav.*$|\1\t\2|p')

if (( dead )); then
    exit 1
fi
printf '%s\n' "clean — no dead WebDAV mounts"
exit 0
