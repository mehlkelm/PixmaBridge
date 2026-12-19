# PixmaBridge

Keeps a Canon PIXMA MX880 printing and scanning on current macOS, without Canon's driver.

Canon's last driver for the MX880 dates from 2016: it is Intel-only and built on driver
mechanisms macOS has deprecated. PixmaBridge is a small menu bar app that makes the device look
like a driverless printer and scanner: it announces an AirPrint printer and an AirScan scanner
on your Mac and translates both to the protocol the MX880 speaks. macOS then prints and scans
with its own built-in support.

## Status

Built for and tested with one device, a networked **Canon PIXMA MX880 series**. Other models are
not supported as is; the print driver and the scan geometry are fixed to the MX880.

| | |
|---|---|
| Printing on plain paper, A4, normal quality | works |
| Flatbed scanning in colour to JPEG, 75 to 2400 dpi | works |
| Ink levels | works |
| Greyscale scans, scans to PDF | written, untested |
| Photo papers, other paper sizes, other qualities, rear tray | checked in dry runs only, not printed |
| Two-sided printing | checked in dry runs only; back sides may come out upside down |
| Document feeder scanning, one- and two-sided | written, untested |
| Borderless printing | not offered |

## Requirements

- macOS 27.3 or later on Apple silicon
- The MX880 on the same network as the Mac (Wi-Fi or Ethernet, not USB)

## Install

1. Download `PixmaBridge-1.0.zip` from [Releases](../../releases), unzip it and move
   `PixmaBridge.app` to Applications.
2. Open it. The build is not notarized, so macOS refuses the first time: go to
   System Settings > Privacy & Security and choose Open Anyway. Allow access to the local network
   when asked.
3. A printer icon appears in the menu bar and the app finds the MX880 by itself. Turn on
   **Open at Login** in its menu.
4. Add the printer once. macOS's printer discovery skips printers offered by the Mac itself, so
   use Terminal:

   ```sh
   lpadmin -p Canon_MX880 -D "Canon MX880 series" \
     -v "dnssd://Canon%20MX880%20series._ipp._tcp.local./" -m everywhere -E
   ```

The scanner needs no setup. It shows up in Image Capture and in Preview under
File > Import from Scanner.

Printing and scanning work while PixmaBridge is running. **Share on Network** in its menu offers
the printer and scanner to other devices on your network as well; by default only the Mac
running PixmaBridge sees them.

## How it works

```
macOS printing  --IPP, Apple Raster-->  PixmaBridge  --Gutenprint, BJNP-->  MX880
macOS scanning  <--eSCL, JPEG or PDF--  PixmaBridge  <--BJNP, raw rows----  MX880
```

- **Printing.** An IPP server accepts Apple Raster and PWG Raster pages. The Canon driver of
  [Gutenprint](https://gimp-print.sourceforge.io) turns them into the printer's command stream,
  which goes to the device over Canon's BJNP network protocol.
- **Scanning.** An eSCL server takes scan requests, drives the scanner over BJNP, and streams
  each page back as JPEG or PDF while the scan head is still moving.

## Things to know

- A full A4 colour scan at 600 dpi takes about four minutes. 150 or 300 dpi is much faster.
- A sleeping printer can take a while to accept a job; PixmaBridge waits up to four minutes.
- Gutenprint marks its MX880 support as experimental.

## Building

Open `PixmaBridge.xcodeproj` in Xcode 27 and build the PixmaBridge scheme, or:

```sh
xcodebuild -project PixmaBridge.xcodeproj -scheme PixmaBridge -configuration Release build
```

Set your own development team in the target's signing settings. The unit tests are in
`PixmaBridgeTests`.

The app binary doubles as a command line tool for checks, for example:

```sh
PixmaBridge.app/Contents/MacOS/PixmaBridge --host <printer>.local --identify
PixmaBridge.app/Contents/MacOS/PixmaBridge --host <printer>.local --serve --dry-run
```

`--dry-run` serves the printer without sending anything to the device.

## Credits and license

PixmaBridge is licensed under the GNU General Public License, version 2 or later; see `LICENSE`.

- The print engine is the Canon driver of Gutenprint (GPL-2.0-or-later), vendored in
  `Gutenprint/`; see `Gutenprint/README.md` for what was taken and changed.
- The scanner and network protocol code was written with the
  [SANE](http://www.sane-project.org) pixma backend and
  [cups-bjnp](https://sourceforge.net/projects/cups-bjnp/) as references.

Not affiliated with or endorsed by Canon. Canon and PIXMA are trademarks of Canon Inc.
