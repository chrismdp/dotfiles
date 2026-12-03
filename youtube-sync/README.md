# YouTube transcript sync (macOS)

Pulls the latest 50 YouTube history entries from each of Chrome's Personal
(`Profile 2`) and chrismdp (`Profile 5`) profiles. Saves English auto-caption
transcripts with source metadata and minute markers in
`~/vault/youtube-transcripts/`, then copies them over SSH to
`vps:~/vault/youtube-transcripts/`.

`vps` is an SSH alias in `~/.ssh/config`, which keeps the server's real
hostname out of this public repo. `vps.chrismdp.com` sits behind Cloudflare
and does not accept SSH, so the alias points at the provider hostname:

```
Host vps
  HostName <provider hostname>
  User cp
```

Music, videos under four minutes and obvious gameplay/playthrough titles are
skipped. Reviews and design discussions are retained. `SHORT_EXCEPTIONS` in
`sync.sh` includes the 82-second Claude Dashboards and Claude Motion announcement.
The gameplay filter uses titles, so ambiguous gameplay may remain.

## Install on this Mac

Requires Homebrew's `yt-dlp`, the signed-in Chrome profiles, macOS Ruby, and
passwordless SSH to the server. Browser cookies stay on the Mac. Approve any
Keychain request yourself; never put a password or exported cookies in this repo.

From this repository's root (`~/code/config_files` on this Mac):

```sh
brew install yt-dlp
mkdir -p ~/youtube-sync ~/vault/youtube-transcripts ~/Library/LaunchAgents
ln -sfn "$PWD/youtube-sync/sync.sh" ~/youtube-sync/sync.sh
ln -sfn "$PWD/youtube-sync/com.cp.youtube-sync.plist" ~/youtube-sync/com.cp.youtube-sync.plist
```

Build the launcher app. launchd runs it, and it runs `sync.sh` as its child,
so macOS treats every run as YouTubeSync.app's:

```sh
youtube-sync/build-app.sh
```

Chrome's profile folder needs Full Disk Access. Give it to this app only, not
to `/bin/bash`: System Settings → Privacy & Security → Full Disk Access → +,
press Cmd+Shift+G and choose `~/youtube-sync/YouTubeSync.app`. The app is signed
without a developer certificate, so a rebuild changes its signature: after each
rebuild, remove the app from that list and add it again. A macOS update can also
reset the grant. The symptom is "could not find chrome cookies database" in the
log, even though the profile exists.

The history comes from the YouTube account, so it includes videos watched on
the TV or phone. That needs a current YouTube login in each profile: if the log
says the cookies "are no longer valid", open YouTube in that Chrome profile.

Each new video also goes to See It Done as an item: the title, channel and link,
then the transcript, cut at 99,000 characters. The item id comes from the video
id, so a resend is answered `409 id_taken` and counts as delivered. A video that
fails to send stays unseen and is sent again next run. The script reads the See
It Done token from `~/youtube-sync/see-it-done-token`, readable only by you. It
is the server's capture token, copied once in your own terminal without showing it:

```sh
(umask 077; ssh vps 'source ~/.secret_env >/dev/null 2>&1; printf %s "$SEEITDONE_VPS_TOKEN"' > ~/youtube-sync/see-it-done-token)
```

For a fresh installation, create the output link:

```sh
ln -s ~/vault/youtube-transcripts ~/youtube-sync/out
```

If `out` already exists, retain it if it points to the vault; otherwise move its
files into the vault before replacing it with that symlink.

Test before loading the agent:

```sh
~/youtube-sync/sync.sh --self-test
ssh -o BatchMode=yes vps true
~/youtube-sync/sync.sh
ln -sfn "$PWD/youtube-sync/com.cp.youtube-sync.plist" ~/Library/LaunchAgents/com.cp.youtube-sync.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.cp.youtube-sync.plist
```

If the agent is already loaded, unload it with the command below before
bootstrapping it again. The plist uses `/Users/cp` paths; edit those and check
Chrome profile names before installing on another account or Mac.

## Run and inspect

```sh
launchctl kickstart gui/$(id -u)/com.cp.youtube-sync
launchctl print gui/$(id -u)/com.cp.youtube-sync
tail -50 ~/youtube-sync/sync.log
```

The agent runs every 3,600 seconds while awake and logged in; it does not wake the
Mac. Concurrent runs exit without doing work. New IDs are committed to
`~/youtube-sync/seen.txt` only after rsync succeeds. Download failures remain
unseen for retry. `watched_detected_at` records detection time, not the original
watch time. Videos with no English auto-captions get `transcript: none`.

Only the script and plist are configuration. Logs, seen IDs and transcripts stay
outside this repository. The transcript archive belongs to the vault.

## Turn off

```sh
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/com.cp.youtube-sync.plist
rm ~/Library/LaunchAgents/com.cp.youtube-sync.plist
```

This preserves the script, local state and transcript archive.
