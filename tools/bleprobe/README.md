# BLE Probe 0.2

A one-time speed test of the Bluetooth link for the phone companion. Not a product, and it doesn't touch Divine Office.

The Xteink spec (section 31) already settles three questions: the X4 can send, packets carry up to 244 bytes, and there's no Bluetooth on the lock screen. This probe measures the one thing the spec can't tell us, which is real speed and packet loss through the Lua app. The Mac plays the phone.

## 1. Set up the Mac (once, about 5 minutes)

Copy this `bleprobe` folder to your Desktop. Then, in Terminal:

    python3 -m venv ~/x4probe-venv
    ~/x4probe-venv/bin/pip install bleak bless

## 2. Install the app on the X4

Same as the Divine Office app. In InkApp AI Studio, make a new app and paste `app/bleprobe/index.lua`. Set the manifest to match `app/bleprobe/manifest.json` (permission `ble`, api 2.21), then choose Install on device. Don't submit it to the store.

## 3. Main test: the X4 as server, the Mac as the phone (about 1 minute)

1. Open BLE Probe on the X4. It shows "Advertising".
2. On the Mac:

        cd ~/Desktop/bleprobe/mac
        ~/x4probe-venv/bin/python x4probe.py client

   If macOS asks to allow Bluetooth for Terminal, allow it and run the command again.
3. The Mac sends 50 KB three ways, then asks the X4 for 10 KB back. Both screens show the results.

## 4. Second test: the X4 as client (optional, about 1 minute)

1. On the Mac: `~/x4probe-venv/bin/python x4probe.py server`
2. On the X4: tap **Client test**.

## 5. Send the results

Send `mac/x4probe-log.txt`, plus a photo of the X4 screen or the file `XTApps/bleprobe/files/report.txt` from its SD card.
