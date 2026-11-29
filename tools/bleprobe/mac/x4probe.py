#!/usr/bin/env python3
"""x4probe: the Mac side of the BLE Probe InkApp test on the X4 Pro.

  x4probe.py client   The recommended design. The X4 advertises (BLE Probe opens in this mode), and
                      the Mac connects like the phone will. It sends 50 KB to the X4 three ways
                      (writes with response, and writes without response at two paces), then asks
                      the X4 to send 10 KB back, and prints the timings.
  x4probe.py server   The other direction. The Mac advertises as "X4Probe", and the X4 connects
                      (tap "Client test" on the X4). It echoes the X4's writes, sends a packet-size
                      ladder, then 50 KB of notifications three ways.

Setup (once):
  python3 -m venv ~/x4probe-venv
  ~/x4probe-venv/bin/pip install bleak bless
Run (keep the X4 within a few feet):
  ~/x4probe-venv/bin/python x4probe.py client
macOS asks once to allow Bluetooth for Terminal: allow it, then run again. Stop with Ctrl-C.
Everything printed also goes to x4probe-log.txt next to this script.
"""

import asyncio
import math
import os
import sys
import time

LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "x4probe-log.txt")
TOTAL = 50 * 1024


def log(msg):
    line = time.strftime("%H:%M:%S ") + msg
    print(line, flush=True)
    with open(LOG, "a") as f:
        f.write(line + "\n")


# ----------------------------------------------------------------- client: the Mac plays the phone

S_SVC = "5c3a0001-7f1e-4b6a-9d2e-1b2c3d4e5f60"
S_RX = "5c3a0002-7f1e-4b6a-9d2e-1b2c3d4e5f60"   # we write here
S_TX = "5c3a0003-7f1e-4b6a-9d2e-1b2c3d4e5f60"   # the X4 notifies here


async def run_client():
    try:
        from bleak import BleakClient, BleakScanner
    except ImportError:
        sys.exit("bleak is not installed: run  ~/x4probe-venv/bin/pip install bleak")

    log("looking for X4Probe-X4 (open BLE Probe on the X4; it starts advertising) ...")

    def match(d, ad):
        name = (ad.local_name or d.name or "")
        return name.startswith("X4Probe-X4") or S_SVC in [u.lower() for u in (ad.service_uuids or [])]

    dev = await BleakScanner.find_device_by_filter(match, timeout=60)
    if not dev:
        log("not found in 60 s. Is BLE Probe open on the X4 and showing 'Advertising'?")
        return
    log(f"found {dev.name} {dev.address}; connecting")

    inbox: asyncio.Queue = asyncio.Queue()
    up = {"n": 0, "bytes": 0, "t0": None, "t1": None}

    def on_note(_char, data: bytearray):
        b = bytes(data)
        if b[:1] == b"D":
            if up["t0"] is None:
                up["t0"] = time.monotonic()
            up["n"] += 1
            up["bytes"] += len(b)
            up["t1"] = time.monotonic()
        else:
            inbox.put_nowait(b.decode("utf-8", "replace"))

    async def expect(prefix, timeout=20):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            try:
                msg = await asyncio.wait_for(inbox.get(), timeout=max(0.1, end - time.monotonic()))
            except asyncio.TimeoutError:
                break
            if msg.startswith(prefix):
                return msg
            log(f"X4 says: {msg}")
        return None

    async with BleakClient(dev, timeout=20) as client:
        mtu = getattr(client, "mtu_size", 23) or 23
        log(f"connected; MTU {mtu}")
        await client.start_notify(S_TX, on_note)
        await client.write_gatt_char(S_RX, b"HELLO", response=True)
        log("X4: " + str(await expect("HI", 10)))
        chunk = max(20, min(244, mtu - 3))

        runs = [(1, True, 0, "with response"), (2, False, 10, "no response, 10 ms apart"),
                (3, False, 3, "no response, 3 ms apart")]
        for n, resp, pace, label in runs:
            count = math.ceil(TOTAL / chunk)
            await client.write_gatt_char(S_RX, f"B {n} {count} {label}".encode(), response=True)
            t0 = time.monotonic()
            for seq in range(count):
                head = f"D{seq % 10000:04d}".encode()
                await client.write_gatt_char(S_RX, head + b"." * (chunk - len(head)), response=resp)
                if pace:
                    await asyncio.sleep(pace / 1000)
            sent_s = time.monotonic() - t0
            await client.write_gatt_char(S_RX, f"E {n}".encode(), response=True)
            r = await expect(f"R {n}", 20)
            if r:
                _, _, got, nbytes, ms, gaps = r.split()
                log(f"run {n} ({label}): sent {count}x{chunk} B in {sent_s:.2f} s; X4 got {got}/{count} "
                    f"packets, {nbytes} bytes in {ms} ms, {gaps} gaps")
            else:
                log(f"run {n} ({label}): sent in {sent_s:.2f} s; no report from the X4")
            await asyncio.sleep(1.5)

        await client.write_gatt_char(S_RX, b"U 1 10240", response=True)
        r = await expect("UE", 30)
        await asyncio.sleep(0.5)
        if up["t0"]:
            dt = (up["t1"] - up["t0"]) or 1e-6
            log(f"uplink (X4 -> Mac): {up['n']} packets, {up['bytes']} bytes in {dt:.2f} s "
                f"({up['bytes'] / 1024 / dt:.1f} KB/s); X4 report: {r}")
        else:
            log(f"uplink: nothing arrived; X4 report: {r}")
        await client.write_gatt_char(S_RX, b"Z", response=True)
        await asyncio.sleep(1)
    log("done. The X4 shows its side of the results.")


# ----------------------------------------------------------------- server: the Mac advertises

C_SVC = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
C_RX = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"   # the X4 writes here
C_TX = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"   # we notify here
LADDER = [20, 50, 100, 150, 180, 200, 244, 300, 400, 512]
RUNS = [(1, 244, 15), (2, 244, 5), (3, 100, 5)]   # (run, chunk bytes, pace ms)


def delegate_class(max_len):
    """bless 0.3 leaves write requests unanswered; this delegate answers them and records the
    central's largest notification size."""
    try:
        import objc
        from bless.backends.corebluetooth.peripheral_manager_delegate import PeripheralManagerDelegate
    except Exception as e:
        log(f"(using the stock bless delegate: {e})")
        return None

    class X4ProbeDelegate(PeripheralManagerDelegate):
        def peripheralManager_central_didSubscribeToCharacteristic_(self, pm, central, characteristic):
            try:
                max_len["value"] = int(central.maximumUpdateValueLength())
            except Exception:
                pass
            objc.super(X4ProbeDelegate, self).peripheralManager_central_didSubscribeToCharacteristic_(
                pm, central, characteristic)

        def peripheralManager_didReceiveWriteRequests_(self, pm, requests):
            for request in requests:
                try:
                    self.write_request_func(request.characteristic().UUID().UUIDString(), request.value())
                except Exception as e:
                    log(f"write handler error: {e}")
            if requests:
                try:
                    pm.respondToRequest_withResult_(requests[0], 0)
                except Exception:
                    pass

    return X4ProbeDelegate


async def run_server():
    try:
        from bless import BlessServer, GATTAttributePermissions, GATTCharacteristicProperties
    except ImportError:
        sys.exit("bless is not installed: run  ~/x4probe-venv/bin/pip install bless")

    loop = asyncio.get_running_loop()
    echo_q: asyncio.Queue = asyncio.Queue()
    max_len = {"value": None}
    server = BlessServer(name="X4Probe", loop=loop)

    cls = delegate_class(max_len)
    if cls is not None and hasattr(server, "peripheral_manager_delegate"):
        d = cls.alloc().init()
        d.read_request_func = server.read_request
        d.write_request_func = server.write_request
        server.peripheral_manager_delegate = d

    def on_read(characteristic, **kwargs):
        log("X4 read the notify characteristic")
        return bytearray(b"READ-OK from X4Probe")

    def on_write(characteristic, value, **kwargs):
        text = bytes(value).decode("utf-8", "replace")
        log(f"RECEIVED FROM X4 ({len(value)} bytes): {text[:60]!r}")
        loop.call_soon_threadsafe(echo_q.put_nowait, ("ECHO:" + text[:120]).encode())

    server.read_request_func = on_read
    server.write_request_func = on_write
    await server.add_new_service(C_SVC)
    await server.add_new_characteristic(
        C_SVC, C_TX, GATTCharacteristicProperties.notify | GATTCharacteristicProperties.read,
        None, GATTAttributePermissions.readable)
    await server.add_new_characteristic(
        C_SVC, C_RX, GATTCharacteristicProperties.write | GATTCharacteristicProperties.write_without_response,
        None, GATTAttributePermissions.writeable)
    await server.start()
    log("advertising as X4Probe. On the X4, tap Client test.")

    async def notify(data: bytes):
        ch = server.get_characteristic(C_TX)
        ch.value = bytearray(data)
        for _ in range(400):
            ok = server.update_value(C_SVC, C_TX)
            if ok is None or ok:
                return True
            await asyncio.sleep(0.005)
        log("a notification could not be queued (gave up)")
        return False

    async def echo_pump():
        while True:
            await notify(await echo_q.get())

    asyncio.create_task(echo_pump())

    while True:
        while not await server.is_connected():
            await asyncio.sleep(0.5)
        cap = max_len["value"] or 244
        log(f"X4 subscribed; largest notification per macOS: {max_len['value']} bytes. Waiting 6 s for its writes.")
        await asyncio.sleep(6)
        for n in LADDER:
            body = f"L{n:03d}:".encode()
            await notify((body + b"x" * max(0, n - len(body)))[:cap])
            await asyncio.sleep(0.15)
        await notify(b"M")
        await asyncio.sleep(2)
        for run, chunk, pace in RUNS:
            chunk = min(chunk, cap)
            count = math.ceil(TOTAL / chunk)
            log(f"run {run}: {count} notifications of {chunk} bytes, {pace} ms apart")
            await notify(f"B {run} {count} {chunk}B every {pace}ms".encode())
            await asyncio.sleep(0.3)
            t0 = time.monotonic()
            for seq in range(count):
                head = f"D{seq % 10000:04d}".encode()
                await notify(head + b"." * (chunk - len(head)))
                await asyncio.sleep(pace / 1000)
            await notify(f"E {run}".encode())
            log(f"run {run} sent in {time.monotonic() - t0:.2f} s")
            await asyncio.sleep(3)
        await notify(b"Z")
        log("all sent; the X4 shows what arrived.")
        while await server.is_connected():
            await asyncio.sleep(0.5)
        log("X4 disconnected; waiting for it again.")


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "client"
    try:
        asyncio.run(run_client() if mode == "client" else run_server())
    except KeyboardInterrupt:
        print("\nstopped")
