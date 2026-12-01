#!/usr/bin/env bash
# Called by Samba as root before a user connects to [home]:
#   root preexec = /usr/local/sbin/mkhome.sh "%U" "%D"
# Creates <HOME_BASE>/<user> (mode 0700, owned by the AD user) on first use,
# with an optional CephFS quota. Installed by apply-spaces.sh.
set -euo pipefail
HOME_BASE="/mnt/cephfs/home"
HOME_QUOTA_BYTES=0
# shellcheck disable=SC1091
[ -f /etc/samba/mkhome.env ] && . /etc/samba/mkhome.env

user="${1:-}"; domain="${2:-}"
# strict validation: these values come from the SMB client
[[ "$user"   =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || { logger -t mkhome "rejected user '$user'"; exit 1; }
[[ "$domain" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || { logger -t mkhome "rejected domain '$domain'"; exit 1; }

# canonical folder is lower case; Windows may send "Alice" or "alice", so other
# spellings get a symlink to the same folder (CephFS is case-sensitive)
user_lc="${user,,}"
dir="${HOME_BASE}/${user_lc}"
link_case() {
  if [ "$user" != "$user_lc" ] && [ ! -e "${HOME_BASE}/${user}" ]; then
    ln -s "$user_lc" "${HOME_BASE}/${user}"
  fi
}
if [ -d "$dir" ]; then link_case; exit 0; fi

uid="$(getent passwd "${domain}\\${user}" | cut -d: -f3)" || true
gid="$(getent passwd "${domain}\\${user}" | cut -d: -f4)" || true
if [ -z "$uid" ] || [ -z "$gid" ]; then logger -t mkhome "unknown user ${domain}\\${user}"; exit 1; fi

mkdir -m 0700 "$dir"
chown "$uid:$gid" "$dir"
if [ "${HOME_QUOTA_BYTES:-0}" -gt 0 ]; then
  setfattr -n ceph.quota.max_bytes -v "$HOME_QUOTA_BYTES" "$dir" || logger -t mkhome "quota failed on $dir"
fi
link_case
logger -t mkhome "created $dir for ${domain}\\${user}"
