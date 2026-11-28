# ScanToMac

Menu bar app that replaces Brother iPrint&Scan for "Scan to PC" on a Brother
MFC-L2710DW (and likely other Brother models from the same family). You start the
scan at the printer; the PDF lands in a folder on this Mac.

## How it works

1. **Registration (SNMP).** Every 4 minutes the app writes
   `TYPE=BR;BUTTON=SCAN;USER="<name>";FUNC=FILE;HOST=<mac-ip>:54925;APPNUM=5;DURATION=360;CC=1;`
   to OID `1.3.6.1.4.1.2435.2.3.9.2.11.1.1.0` (community `internal`), once per
   function (FILE, OCR, IMAGE, EMAIL). The printer then lists `<name>` under
   Scan → to PC. `<mac-ip>` is the address the route to the printer uses, refreshed
   on every network change (a stale address is what breaks iPrint&Scan).
2. **Button press (UDP 54925).** The printer sends
   `02 len16 30 TYPE=BR;BUTTON=SCAN;USER=…;FUNC=…;REGID=…;SEQ=…;`. The app echoes
   the packet unchanged as the ACK, or the printer resends and reports
   "PC-Anschluss prüfen" / "check PC connection".
3. **Scan (TCP 54921, Brother protocol).** Greeting `+OK 200`; `ESC K` (push) or
   `ESC S AUTO|ADF` (started on the Mac); `ESC I` (info); `ESC X` (scan). Pages come
   back as JPEG records (`0x64`), `0x82` ends a page, `0x80` the job. During a push
   session the printer holds eSCL jobs, so this protocol is required there.
   The app always scans in color (`M=CGRAY`). For grayscale targets it converts on the
   Mac, because the printer's `GRAY64` mode squeezes the tones into 128–255.
4. **Feeder auto-scan (optional).** Polls eSCL `ScannerStatus` every 2 s; when
   `AdfState` changes from empty to `ScannerAdfLoaded` it waits a few seconds, then
   scans the stack. A button press during the wait wins.

5. **After scanning (optional).** A shell command runs in a login shell 2 minutes after
   the last saved scan (debounced, at most every 10 minutes); output goes to the log.
   Example: run a Claude Code prompt headless that files new scans or turns them into
   tasks, e.g. `cd ~/Scans && claude -p --permission-mode auto "File the new scans …"`.
   Use the normal `claude auth login` for this; a `claude setup-token` token only grants
   model access, without your claude.ai skills and connectors.

Output: PDF (optionally searchable via Vision OCR) or JPEG, named
`Scan yyyy-MM-dd HH.mm.ss`. Activity log: `~/Library/Logs/ScanToMac.log`.

## Build and install

```bash
scripts/install.sh      # builds, signs (Developer ID if present), copies to /Applications, starts it
swift test              # protocol unit tests (captured packets)
SCANTOMAC_PRINTER=192.168.3.12 SCANTOMAC_OUT=/tmp/out swift test --filter BrotherScanIntegration
```

On first launch macOS asks for local network access; allow it. The app adds itself
to the login items once (toggle in Settings).

To keep Brother's own helper from competing for UDP 54925, disable it for your user:
`launchctl disable gui/$(id -u)/com.brother.LOGINserver` (undo with `enable`).
A printer with a USB cable to a computer sends "Scan to PC" over USB instead of the
network, so unplug USB for network push scans.
