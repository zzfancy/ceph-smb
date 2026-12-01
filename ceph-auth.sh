#!/usr/bin/env bash
# Run on a Ceph admin node (Ceph 18.x Reef).
# Creates the CephFS client "client.smb" used by the Samba gateway and
# writes the files you must copy to the gateway's /etc/ceph/.
set -euo pipefail

FS_NAME="${FS_NAME:-cephfs}"     # check with: ceph fs ls
CLIENT="${CLIENT:-smb}"
OUT_DIR="${OUT_DIR:-./gateway-etc-ceph}"

command -v ceph >/dev/null || { echo "ERROR: 'ceph' CLI not found. Run this on a Ceph admin node." >&2; exit 1; }
ceph fs ls | grep -q "name: ${FS_NAME}," || { echo "ERROR: CephFS '${FS_NAME}' not found (see 'ceph fs ls')." >&2; exit 1; }

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"

if ceph auth get "client.${CLIENT}" >/dev/null 2>&1; then
  echo "client.${CLIENT} already exists, exporting it."
  ceph auth get "client.${CLIENT}" > "${OUT_DIR}/ceph.client.${CLIENT}.keyring"
else
  # rw on the whole filesystem; 'p' lets the gateway set CephFS quotas (ceph.quota.* xattrs)
  ceph fs authorize "$FS_NAME" "client.${CLIENT}" / rwp > "${OUT_DIR}/ceph.client.${CLIENT}.keyring"
fi
chmod 600 "${OUT_DIR}/ceph.client.${CLIENT}.keyring"

# Minimal ceph.conf: fsid + monitor addresses only
ceph config generate-minimal-conf > "${OUT_DIR}/ceph.conf"

echo
echo "Done. Copy these to the gateway:"
echo "  scp ${OUT_DIR}/ceph.conf ${OUT_DIR}/ceph.client.${CLIENT}.keyring root@<gateway>:/etc/ceph/"
echo
echo "Caps of client.${CLIENT}:"
ceph auth get "client.${CLIENT}" 2>/dev/null | grep -E '^\s*caps' || true
echo
echo "If client.${CLIENT} existed before without the 'p' flag, quotas cannot be set from the gateway."
echo "Fix with: ceph auth caps client.${CLIENT} mon 'allow r fsname=${FS_NAME}' mds 'allow rwp fsname=${FS_NAME}' osd 'allow rw tag cephfs data=${FS_NAME}'"
