# botfile.pl — setup on this PC with NAS mounts

`botfile.pl` runs **on this Fedora PC** and files videos from `input_dir`
into your Synology Plex libraries, which are **mounted locally**. All paths
live in `botfile.conf` (next to the script), so nothing in the script needs
editing between machines.

## 1. Mount the two Synology shares

Pick **SMB** or **NFS**. Replace `NAS_IP`, share names, and credentials.
Mount points here match `botfile.conf` (`/mnt/nas/Movies`, `/mnt/nas/TV Shows`).

```bash
sudo mkdir -p "/mnt/nas/Movies" "/mnt/nas/TV Shows"
```

### Option A — SMB/CIFS (easiest with DSM defaults)

Store credentials so they aren't world-readable:

```bash
sudo tee /etc/cifs-nas.cred >/dev/null <<'EOF'
username=YOUR_DSM_USER
password=YOUR_DSM_PASSWORD
EOF
sudo chmod 600 /etc/cifs-nas.cred
```

Add to `/etc/fstab` (one line per share; `nofail` so a boot without the NAS
still works, `x-systemd.automount` mounts on first access):

```
//NAS_IP/Movies      /mnt/nas/Movies    cifs  credentials=/etc/cifs-nas.cred,uid=1000,gid=1000,iocharset=utf8,vers=3.0,nofail,x-systemd.automount  0 0
//NAS_IP/TV\040Shows /mnt/nas/TV\040Shows cifs credentials=/etc/cifs-nas.cred,uid=1000,gid=1000,iocharset=utf8,vers=3.0,nofail,x-systemd.automount  0 0
```

(`\040` is the escaped space in a share name. `uid=1000` = your user; check
with `id -u`.) Install the helper once: `sudo dnf install cifs-utils`.

### Option B — NFS (enable NFS + permissions in DSM first)

```
NAS_IP:/volume1/Movies      /mnt/nas/Movies     nfs  rw,soft,nofail,x-systemd.automount  0 0
NAS_IP:/volume1/TV\040Shows /mnt/nas/TV\040Shows nfs  rw,soft,nofail,x-systemd.automount  0 0
```

Then apply and verify:

```bash
sudo systemctl daemon-reload
sudo mount -a
mountpoint "/mnt/nas/Movies"      # one path at a time; says "is a mountpoint"
mountpoint "/mnt/nas/TV Shows"
findmnt /mnt/nas/Movies           # or this, to see the source + options
```

## 2. Point botfile.conf at your paths

Edit `botfile.conf` if your mount points or incoming folder differ:

```
input_dir     = /home/timmccarthey/Downloads
output_dir    = /Volumes/docker/filebot/Movies
tv_output_dir = /Volumes/docker/filebot/TV Shows
require_nas_mount = 1
```

(These are the live values — the Synology NFS share
`192.168.1.99:/volume1/docker` is already mounted at `/Volumes/docker`, so the
fstab steps above are only needed if you ever recreate the mount.)

`require_nas_mount = 1` makes the script **refuse to run if a share isn't
mounted**, so it can never dump movies onto your local disk.

## 3. Run-on-click launcher

`botfile.desktop` opens a terminal, runs the importer, and shows the log.

```bash
# make it usable from the app menu:
cp /home/timmccarthey/Public/botfile.desktop ~/.local/share/applications/
update-desktop-database ~/.local/share/applications 2>/dev/null

# optional: put an icon on the GNOME desktop:
cp /home/timmccarthey/Public/botfile.desktop ~/Desktop/
chmod +x ~/Desktop/botfile.desktop
gio set ~/Desktop/botfile.desktop metadata::trusted true
```

Then double-click **"Plex Botfile Importer"** (right-click → *Allow Launching*
the first time on the desktop). GNOME desktop icons need the *Desktop Icons NG*
extension; if you don't use it, launch it from the Activities/app grid instead.

## Exclusions & copy history (`.excludes`)

`excludes_file = /Volumes/docker/filebot/.excludes` — the **same file FileBot
uses**. On each run botfile:

- **loads** every entry and skips any incoming file/dir that matches, and
- **appends** the source path of each file it copies, so re-runs never re-copy
  the same release ("historic copies").

Matching rules per line in `.excludes`:

| Line looks like | Matches |
|---|---|
| `/volume1/Torrent/foo.mkv` (full path) | that path **and any file whose basename is `foo.mkv`** |
| `Sample` or `extras` (bare name) | any file or directory with that name (dir is not descended into) |
| `*.sample.mkv` (glob, `*`/`?`) | matching basenames or paths |
| `#` at start | comment |

Basename matching is what lets FileBot's NAS-side paths
(`/volume1/Torrent/...`) skip the same release seen locally
(`~/Downloads/...`). Note the flip side: a genuinely different file that reuses
an already-recorded release name will also be skipped.

## Run from a terminal (optional)

```bash
~/Public/botfile.pl
# or override a path once, without editing the config:
BOTFILE_INPUT_DIR=/some/other/folder ~/Public/botfile.pl
```
