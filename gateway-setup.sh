#!/usr/bin/env bash
# Samba gateway for CephFS (Ceph 18.x Reef), joined to Active Directory.
# Run as root on the gateway node (Ubuntu 22.04+/Debian 12, or RHEL/Rocky/Alma 9).
#
# Usage:
#   ./gateway-setup.sh               # join with a password prompt (net ads join -U JOIN_USER)
#   ./gateway-setup.sh --kerberos    # kinit JOIN_USER first, then join with the ticket
#   ./gateway-setup.sh --no-join     # everything except the domain join
#
# SECURITY: this script never stores or accepts the AD password. It is typed only
# at the interactive prompt of 'net ads join' / 'kinit'.
# After the join, only the gateway's own machine secret is kept, in
# /var/lib/samba/private/secrets.tdb (root-only, rotated automatically by winbind).
set -euo pipefail

# ======================= EDIT THESE =======================
REALM="CORP.EXAMPLE.COM"          # AD DNS domain, upper case
WORKGROUP="CORP"                  # NetBIOS domain name
DC_IP="10.0.0.5"                  # a domain controller (also DNS server for the gateway)
JOIN_USER="Administrator"         # does NOT need Domain Admin: a delegated join account works (see README)
SHARE_ADMIN_GROUP="${WORKGROUP}\\Domain Admins"  # AD group allowed to edit share permissions from Windows
COMPUTER_OU="Servers/Linux"       # OU for the computer object; "" = default Computers container
FS_NAME="cephfs"                  # ceph fs ls
CEPH_CLIENT="smb"                 # from ceph-auth.sh
MOUNTPOINT="/mnt/cephfs"
# Monitors, only needed for kernels < 5.17 (old mount syntax). ceph mon dump
MON_ADDRS="10.0.0.11:6789,10.0.0.12:6789,10.0.0.13:6789"
IDMAP_RANGE="10000-999999"        # UID/GID range for AD users (rid backend)
# ==========================================================

MODE="password"
for a in "$@"; do
  case "$a" in
    --kerberos) MODE="kerberos" ;;
    --no-join)  MODE="none" ;;
    -h|--help)  sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "Unknown option: $a" >&2; exit 2 ;;
  esac
done

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
backup() { [ -f "$1" ] && [ ! -f "$1.orig" ] && cp -a "$1" "$1.orig"; return 0; }

[ "$(id -u)" -eq 0 ] || die "run as root"
realm_lc="$(echo "$REALM" | tr '[:upper:]' '[:lower:]')"

# ---------- 1. packages ----------
log "Installing packages"
if command -v apt-get >/dev/null; then
  PKG=apt; SMB_SVC=smbd
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  # krb5-user asks questions on install; we write krb5.conf ourselves afterwards
  apt-get install -y ceph-common samba samba-vfs-modules winbind libnss-winbind \
    libpam-winbind krb5-user chrony attr acl dnsutils
elif command -v dnf >/dev/null; then
  PKG=dnf; SMB_SVC=smb
  dnf install -y ceph-common samba samba-winbind samba-winbind-clients \
    krb5-workstation chrony attr acl bind-utils
else
  die "unsupported distro (need apt or dnf)"
fi

# ---------- 2. CephFS mount ----------
log "Mounting CephFS ($FS_NAME) at $MOUNTPOINT"
[ -f /etc/ceph/ceph.conf ] || die "/etc/ceph/ceph.conf missing (copy it from ceph-auth.sh output)"
[ -f "/etc/ceph/ceph.client.${CEPH_CLIENT}.keyring" ] || die "/etc/ceph/ceph.client.${CEPH_CLIENT}.keyring missing"
chmod 600 "/etc/ceph/ceph.client.${CEPH_CLIENT}.keyring"
mkdir -p "$MOUNTPOINT"

kver="$(uname -r | cut -d- -f1)"
if [ "$(printf '%s\n5.17\n' "$kver" | sort -V | head -1)" = "5.17" ]; then
  FSTAB_LINE="${CEPH_CLIENT}@.${FS_NAME}=/  ${MOUNTPOINT}  ceph  noatime,acl,_netdev  0 0"
else
  warn "kernel $kver < 5.17, using the old mount syntax"
  secret="/etc/ceph/${CEPH_CLIENT}.secret"
  awk '/key = /{print $3}' "/etc/ceph/ceph.client.${CEPH_CLIENT}.keyring" > "$secret"
  chmod 600 "$secret"
  FSTAB_LINE="${MON_ADDRS}:/  ${MOUNTPOINT}  ceph  name=${CEPH_CLIENT},secretfile=${secret},fs=${FS_NAME},noatime,acl,_netdev  0 0"
fi
backup /etc/fstab
if grep -qE "[[:space:]]${MOUNTPOINT}[[:space:]]" /etc/fstab; then
  warn "/etc/fstab already has an entry for $MOUNTPOINT, leaving it unchanged"
else
  echo "$FSTAB_LINE" >> /etc/fstab
fi
systemctl daemon-reload
findmnt "$MOUNTPOINT" >/dev/null || mount "$MOUNTPOINT"
findmnt "$MOUNTPOINT"

t="$MOUNTPOINT/.smb-xattr-test.$$"
if ! { touch "$t" && setfattr -n user.test -v 1 "$t" && getfattr -n user.test "$t" >/dev/null; }; then
  die "xattrs do not work on $MOUNTPOINT (Samba needs them for Windows ACLs)"
fi
rm -f "$t"
mkdir -p "$MOUNTPOINT/dept" "$MOUNTPOINT/home"

# ---------- 3. AD prerequisites ----------
log "Checking AD prerequisites (hostname, DNS, time)"
short="$(hostname -s)"
[ "${#short}" -le 15 ] || die "hostname '$short' is longer than 15 characters (NetBIOS limit)"
fqdn="${short}.${realm_lc}"
grep -qw "$fqdn" /etc/hosts || warn "add '<gateway-ip> $fqdn $short' to /etc/hosts (not 127.0.1.1)"

if ! host -t SRV "_ldap._tcp.${realm_lc}" >/dev/null 2>&1; then
  warn "DNS cannot find _ldap._tcp.${realm_lc}. Point the gateway's DNS to the DC ($DC_IP),"
  warn "e.g. netplan/NetworkManager 'nameservers: [$DC_IP]' and search domain '$realm_lc'."
  [ "$MODE" = "none" ] || die "fix DNS first, then re-run"
fi

backup /etc/chrony.conf; backup /etc/chrony/chrony.conf
chrony_conf=/etc/chrony/chrony.conf; [ -f "$chrony_conf" ] || chrony_conf=/etc/chrony.conf
grep -q "^server ${DC_IP} " "$chrony_conf" || echo "server ${DC_IP} iburst prefer" >> "$chrony_conf"
systemctl enable --now chronyd 2>/dev/null || systemctl enable --now chrony
systemctl restart chronyd 2>/dev/null || systemctl restart chrony
chronyc -a makestep >/dev/null || true

# ---------- 4. krb5.conf ----------
log "Writing /etc/krb5.conf"
backup /etc/krb5.conf
cat > /etc/krb5.conf <<KRB
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_kdc = true
    dns_lookup_realm = false
    rdns = false
KRB

# ---------- 5. smb.conf ----------
log "Writing /etc/samba/smb.conf"
backup /etc/samba/smb.conf
touch /etc/samba/shares.conf        # share sections, managed by apply-spaces.sh
cat > /etc/samba/smb.conf <<SMB
# Generated by gateway-setup.sh. Shares live in /etc/samba/shares.conf (apply-spaces.sh)
[global]
    workgroup = ${WORKGROUP}
    realm = ${REALM}
    security = ads
    kerberos method = secrets and keytab
    server min protocol = SMB2_10

    # ID mapping. rid = deterministic UID/GID from the AD RID, identical on every
    # gateway, so files on shared CephFS keep the same owners.
    idmap config * : backend = tdb
    idmap config * : range = 3000-7999
    idmap config ${WORKGROUP} : backend = rid
    idmap config ${WORKGROUP} : range = ${IDMAP_RANGE}
    winbind refresh tickets = yes
    winbind use default domain = no
    template shell = /bin/false
    template homedir = ${MOUNTPOINT}/home/%U

    # Windows ACLs stored as xattrs on CephFS
    vfs objects = acl_xattr
    map acl inherit = yes
    store dos attributes = yes
    inherit acls = yes

    # only list shares the user can open
    access based share enum = yes

    # CephFS: no kernel oplocks/leases or POSIX byte-range lock mapping
    kernel share modes = no
    kernel oplocks = no
    posix locking = no

    load printers = no
    printing = bsd
    printcap name = /dev/null
    disable spoolss = yes
    log file = /var/log/samba/log.%m
    max log size = 10000

    include = /etc/samba/shares.conf
SMB
testparm -s /etc/samba/smb.conf >/dev/null || die "testparm reported errors"

# ---------- 6. nsswitch ----------
log "Enabling winbind in /etc/nsswitch.conf"
backup /etc/nsswitch.conf
for db in passwd group; do
  if ! grep -qE "^${db}:.*winbind" /etc/nsswitch.conf; then
    sed -i -E "s/^(${db}:.*)$/\1 winbind/" /etc/nsswitch.conf
  fi
done
grep -E '^(passwd|group):' /etc/nsswitch.conf

# ---------- 7. join ----------
join_flags=()
[ -n "$COMPUTER_OU" ] && join_flags+=("createcomputer=${COMPUTER_OU}")

if [ "$MODE" = "none" ]; then
  warn "--no-join: skipping the domain join"
elif net ads testjoin >/dev/null 2>&1; then
  log "Already joined to ${REALM}"
else
  log "Joining ${REALM} as ${JOIN_USER} (you will be asked for the password; it is not stored)"
  if [ "$MODE" = "kerberos" ]; then
    kinit "${JOIN_USER}@${REALM}"
    net ads join -k "${join_flags[@]}"
    kdestroy
  else
    net ads join -U "${JOIN_USER}" "${join_flags[@]}"
  fi
  net ads testjoin
fi

# ---------- 8. services ----------
log "Starting winbind and Samba"
systemctl enable winbind "$SMB_SVC"
systemctl restart winbind "$SMB_SVC"
systemctl disable --now nmbd 2>/dev/null || true   # NetBIOS not needed with DNS

if [ "$MODE" != "none" ]; then
  sleep 2
  wbinfo -t || warn "wbinfo -t failed (trust secret)"
  echo "Sample domain groups:"; wbinfo -g | head -5 || warn "wbinfo -g failed"

  # Local grant as root: no AD account or password needed (the join account
  # does not have to be a Domain Admin).
  log "Granting SeDiskOperatorPrivilege to '${SHARE_ADMIN_GROUP}' (lets it edit share ACLs from Windows)"
  if ! net sam rights grant "${SHARE_ADMIN_GROUP}" SeDiskOperatorPrivilege; then
    warn "local grant failed. Run this later as a member of Domain Admins:"
    warn "  net rpc rights grant '${SHARE_ADMIN_GROUP}' SeDiskOperatorPrivilege -U '${WORKGROUP}\\<admin>'"
  fi
fi

# ---------- 9. firewall ----------
log "Opening TCP 445"
if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-service=samba && firewall-cmd --reload
elif command -v ufw >/dev/null && ufw status | grep -q active; then
  ufw allow 445/tcp
else
  echo "No active firewalld/ufw found; make sure TCP 445 is reachable from clients."
fi
if [ "$PKG" = dnf ] && command -v getenforce >/dev/null && [ "$(getenforce)" = Enforcing ]; then
  log "SELinux: allowing Samba to export CephFS"
  setsebool -P samba_export_all_rw on || warn "setsebool failed"
fi

log "Done."
cat <<NEXT
Next steps:
  1. Edit spaces.conf, then run: ./apply-spaces.sh spaces.conf
  2. Test from Linux:  kinit alice@${REALM} && smbclient //${fqdn}/<share> --use-kerberos=required -c ls
  3. Test from Windows (domain user): \\\\${fqdn}\\<share>
NEXT
