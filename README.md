# CephFS → Windows (SMB) gateway with Active Directory logins

For **Ceph 18.x (Reef)**. One Linux VM or server runs Samba, mounts CephFS and joins your AD domain.
Windows users open `\\gateway.corp.example.com\sales` with their normal domain login: no second password,
and each AD group or user sees only its own space.

```
 Windows PC (CORP\alice) ──SMB3 + Kerberos──▶  Samba gateway (AD member)  ──CephFS kernel client──▶  Ceph cluster
                                               smbd + winbind                                      /dept/sales, /dept/hr, /home/alice …
                                                   │
                                                   └── asks the domain controller: who is alice, which groups?
```

> Ceph's built-in `mgr/smb` module (managed Samba containers) needs Squid 19.x or later. On Reef, use this manual
> gateway. After upgrading to Squid you can keep it or move to `ceph smb`.

## Files

| File | Run where | What it does |
|---|---|---|
| `ceph-auth.sh` | Ceph admin node | Creates the cephx user `client.smb` and exports `ceph.conf` and the keyring |
| `gateway-setup.sh` | Gateway (root) | Installs packages, mounts CephFS, configures Kerberos, Samba and winbind, joins AD, opens the firewall |
| `spaces.conf.example` | – | Table of spaces: `share | AD group | quota` |
| `apply-spaces.sh` | Gateway (root) | Creates the folders, quotas and shares from `spaces.conf`, plus each user's `[home]` share. Re-runnable |
| `mkhome.sh` | (Samba calls it) | Creates a user's private home folder on first connect |
| `smb.conf.example`, `fstab.example` | – | Commented reference copies |

## Before you start

- A gateway machine running Ubuntu 22.04/24.04, Debian 12 or RHEL/Rocky/Alma 9, with network access to the Ceph public network and to the DCs.
- A **static IP** and a short hostname (15 characters or fewer), for example `cephsmb01`.
- A **DNS A record** `cephsmb01.corp.example.com` pointing to that IP (the join usually creates it).
- The gateway's DNS resolver must be the AD DNS (the DC).
- An AD account allowed to join computers. It does **not** need to be a Domain Admin; see [Which AD account do I need for the join?](#which-ad-account-do-i-need-for-the-join).
- AD groups for the spaces, for example `Sales`, `HR`, `Finance`.

## Step by step

### 1. Ceph key (on the Ceph admin node)
```bash
FS_NAME=cephfs ./ceph-auth.sh
scp gateway-etc-ceph/ceph.conf gateway-etc-ceph/ceph.client.smb.keyring root@cephsmb01:/etc/ceph/
```
The key gets `rwp` on the filesystem. The `p` lets the gateway set CephFS quotas.

### 2. Gateway setup (on the gateway)
Edit the variables at the top of `gateway-setup.sh` (`REALM`, `WORKGROUP`, `DC_IP`, `JOIN_USER`, `COMPUTER_OU`, `FS_NAME`, …), then run:
```bash
sudo ./gateway-setup.sh              # asks for the AD password once, during the join
# or: sudo ./gateway-setup.sh --kerberos   (kinit first, then join with the ticket)
```
What the script does, in order:
1. Installs the packages (`ceph-common samba winbind krb5 chrony attr acl …`).
2. Adds the CephFS line to `/etc/fstab` (new or old syntax, picked from the kernel version; see `fstab.example`), mounts it and checks that xattrs work.
3. Checks the hostname length and DNS SRV records, and syncs time with the DC (Kerberos fails if clocks differ by more than 5 minutes).
4. Writes `/etc/krb5.conf`, `/etc/samba/smb.conf` and the winbind entries in `/etc/nsswitch.conf`. Originals are saved as `*.orig`.
5. Joins the domain, starts `winbind` and `smbd`, runs the `wbinfo` checks, and grants `SHARE_ADMIN_GROUP` (default Domain Admins) the right to edit share permissions. This grant is local on the gateway and needs no AD password.
6. Opens TCP 445 in firewalld/ufw, and on RHEL sets the SELinux boolean `samba_export_all_rw`.

### 3. Spaces per group or user
```bash
cp spaces.conf.example spaces.conf
vi spaces.conf                       # sales | CORP\Sales | 500G  ...
./apply-spaces.sh --dry-run spaces.conf   # preview the shares
sudo ./apply-spaces.sh spaces.conf
```
Each row creates:
- the folder `/mnt/cephfs/dept/<share>`, owned by the AD group, mode `2770`, with Domain Admins added through an ACL
- a CephFS quota (Windows shows it as the drive size)
- a share `\\gateway\<share>` that **only that group** (plus Domain Admins) can open, and that no one else can even see

It also creates `\\gateway\home` for every domain user. On first use it makes a private `/mnt/cephfs/home/<user>`
(mode 0700, default quota `HOME_QUOTA=20G`, set at the top of `apply-spaces.sh`).

To add or change a space, edit `spaces.conf` and run the script again. Changes go live without restarting Samba.
For finer control inside a space (for example a read-only subfolder), a Domain Admin opens the share in Explorer,
goes to **Properties → Security**, and sets permissions as on any Windows file server.

### 4. Windows clients
- Domain-joined PC, logged in as `CORP\alice`: open `\\cephsmb01.corp.example.com\sales`. No password prompt.
- Map a drive: `net use S: \\cephsmb01.corp.example.com\sales /persistent:yes`, or push drive maps to everyone with Group Policy (User Configuration → Preferences → Drive Maps).
- PC not in the domain: Windows asks for credentials. Enter `CORP\alice` and the AD password.
- **Use the DNS name, not the IP.** With an IP address Windows can't use Kerberos and falls back to NTLM.

## Common questions

**Why does the gateway have to join AD?**
Windows doesn't send the user's password to the file server. It sends a Kerberos ticket encrypted for that server's
computer account, and only a joined machine has the key to read it. NTLM logins also need the joined machine's secure
channel to the DC. Joining also lets winbind turn AD users and groups (SIDs) into the Linux UID/GID numbers that
CephFS stores. Joining creates one computer object in AD and changes nothing else on the DC.

**Which AD account do I need for the join?**

The join account does **not** need to be a Domain Admin or any other privileged account. It only has to be allowed to
create one computer object. It is used once, during the join. After that the gateway runs with its own machine
account, and normal users need no special rights. Pick one of these:

1. **Delegated join account (recommended).** Create a normal user, e.g. `svc-join`, and give it rights on one OU only.
   Run this once on a DC or admin PC, in PowerShell as a Domain Admin:
   ```powershell
   $ou = "OU=Linux,OU=Servers,DC=corp,DC=example,DC=com"
   # create / delete computer objects in this OU
   dsacls $ou /I:T /G "CORP\svc-join:CCDC;computer"
   # on computer objects in this OU: reset password, write host name, SPN, account restrictions
   dsacls $ou /I:S /G "CORP\svc-join:CA;Reset Password;computer"
   dsacls $ou /I:S /G "CORP\svc-join:WS;Validated write to DNS host name;computer"
   dsacls $ou /I:S /G "CORP\svc-join:WS;Validated write to service principal name;computer"
   dsacls $ou /I:S /G "CORP\svc-join:WP;Account Restrictions;computer"
   ```
   Then in `gateway-setup.sh` set `JOIN_USER="svc-join"` and `COMPUTER_OU="Servers/Linux"`.
2. **Pre-created computer object.** An admin creates the computer `CEPHSMB01` in Active Directory Users and Computers,
   and under *"The following user or group can join this computer to a domain"* picks the user who will run the
   setup. That user needs no other rights.
3. **Any domain user (default quota).** By default every authenticated user may join up to 10 computers
   (`ms-DS-MachineAccountQuota`), but only into the default `Computers` container. Set `COMPUTER_OU=""` for this.
   Many companies set the quota to 0, and then this option fails.

The one thing that used to need a Domain Admin, granting the right to edit share permissions from Windows
(SeDiskOperatorPrivilege), is now done locally by root with `net sam rights grant`, with no AD login.
Set `SHARE_ADMIN_GROUP` to a non-admin group such as `CORP\File Admins` if file-share admins should not be Domain Admins.
Set `ADMIN_GROUP` in `apply-spaces.sh` to the same group.

**Is the AD admin password stored anywhere?**
No. It is typed only at the interactive `net ads join` / `kinit` prompt and is never written to a file, argument,
environment variable or log. After the join, the gateway keeps only its own machine-account secret in
`/var/lib/samba/private/secrets.tdb` (root-only, rotated automatically). You can also use a delegated account that
can only join computers to one OU (`JOIN_USER`, `COMPUTER_OU`).

**Can I run two gateways for redundancy?**
Yes. Run the same scripts on a second host with a different hostname. The `rid` ID mapping gives identical UIDs/GIDs
on both, so file ownership on CephFS matches. Point users at either one, or use a DNS round-robin name (which then
needs an SPN/alias: `net ads setspn add cifs/files.corp.example.com`). Real transparent failover needs CTDB, which is
out of scope here.

## Checks
```bash
findmnt /mnt/cephfs                     # CephFS mounted
net ads testjoin                        # "Join is OK"
wbinfo -t                               # trust secret OK
wbinfo -g | head                        # AD groups visible
id 'CORP\alice'                         # uid in 10000+ range, groups listed
getfattr -n ceph.quota.max_bytes /mnt/cephfs/dept/sales
kinit alice@CORP.EXAMPLE.COM && smbclient //cephsmb01.corp.example.com/sales --use-kerberos=required -c 'ls'
```
Expected: a Sales member can open `sales` but gets "Access denied" on `hr`. A file created from Windows shows the
user's UID in `ls -ln /mnt/cephfs/dept/sales`.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `net ads join` fails with *Insufficient access rights*, *Access denied* or *Failed to join domain: failed to precreate account* | The join account lacks rights on `COMPUTER_OU`, or the machine quota is 0. Delegate the OU or pre-create the computer (see "Which AD account do I need for the join?"). A Domain Admin is not required |
| `net ads join` fails with *KDC not found* or *Cannot contact any KDC* | The gateway's DNS isn't the AD DNS. Check `host -t SRV _ldap._tcp.corp.example.com` |
| *Clock skew too great* | Time is off. Check `chronyc tracking` and `chronyc sources` (the DC should be a source) |
| `wbinfo -u` / `-g` empty or error | `systemctl status winbind`, `net ads testjoin`, `/var/log/samba/log.winbindd` |
| `id 'CORP\alice'` returns "no such user" | `/etc/nsswitch.conf` lacks `winbind` on the `passwd:` / `group:` lines, or the idmap range is too small for your RIDs |
| Windows: *Access is denied* | User not in the share's AD group (`valid users`). Group changes need the user to log off and on. Check with `id 'CORP\alice'` |
| Windows asks for a password on a domain PC | Opened by IP or a name without an SPN, so NTLM was used. Use the FQDN. Check `klist` on the PC for a `cifs/cephsmb01…` ticket |
| Error 0x80070035 *network path not found* | TCP 445 blocked (firewall), wrong name, or `smbd` not running (`ss -ltnp | grep 445`) |
| Can't change permissions in Explorer | You must be in `SHARE_ADMIN_GROUP`. Check with `net sam rights list SeDiskOperatorPrivilege` on the gateway; the setup script grants it with `net sam rights grant`. The share must also use `vfs objects = acl_xattr` |
| *Disk full* although Ceph has space | The CephFS quota was reached. Raise it in `spaces.conf` and re-run `apply-spaces.sh` |
| Quota not set: *Permission denied* on `setfattr ceph.quota…` | The cephx key lacks `p`. See the `ceph auth caps` hint printed by `ceph-auth.sh` |
| Slow listing of huge folders | Normal for SMB over a network FS. Keep folders under about 50k entries and consider `case sensitive = yes` on big shares |

Logs: `/var/log/samba/log.smbd`, `/var/log/samba/log.winbindd`, `journalctl -t mkhome`.
More detail: `smbcontrol smbd debug 3`, and back with `smbcontrol smbd debug 1`.
