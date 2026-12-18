#!/usr/bin/env python3
"""Bidirectional BlueZ <-> x86Sim BLE bridge for BLE Attendance.

Bridges two directions simultaneously on Linux:
  1. Simulated iOS app -> Real BLE (BlueZ GATT server + dual LE advertisements):
     Spawns sim_ble_reader.sim inside the running x86Sim iOS simulator, reads the
     app's CoreBluetooth CBPeripheralManager characteristic (Student 1f1c03a9...
     or Teacher a76b0031...), serves it via BlueZ GattManager1, and advertises
     both the iOS GATT UUID (adv_gatt) and, when <= 20 bytes, the legacy
     ServiceUUID + ManufacturerData 0x004C packet (adv_legacy).
  2. Real BLE (Android/iOS) -> Simulated iOS app (x86sim-bluetooth peripherals):
     Runs BlueZ LE discovery (DuplicateData=True), reassembles Teacher 3| chunks
     into one stable single-chunk GATT peripheral per active teacher session, and
     writes/refreshes virtual GATT peripheral JSONs in x86sim-bluetooth/peripherals/.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import threading
import time
import uuid
from typing import Any, Dict, List, Optional, Tuple

try:
    import dbus
    import dbus.exceptions
    import dbus.mainloop.glib
    import dbus.service
    from gi.repository import GLib

    HAS_DBUS = True
except ImportError:  # pragma: no cover - verified on host runtime, stubbed in CI unit tests
    HAS_DBUS = False

    class _FallbackDBusException(Exception):
        pass

    class _FallbackDBusService:
        class Object:
            def __init__(self, *args: Any, **kwargs: Any) -> None:
                pass

            def remove_from_connection(self) -> None:
                pass

        @staticmethod
        def method(*args: Any, **kwargs: Any):
            def decorator(fn):
                return fn

            return decorator

    class _FallbackArray(list):
        def __init__(self, iterable=(), signature: Optional[str] = None) -> None:
            super().__init__(iterable)
            self.signature = signature

    class _FallbackDictionary(dict):
        def __init__(self, mapping=(), signature: Optional[str] = None) -> None:
            super().__init__(mapping)
            self.signature = signature

    class _FallbackDbusModule:
        SystemBus = Any
        String = str
        Boolean = bool
        Byte = int
        UInt16 = int
        Array = _FallbackArray
        Dictionary = _FallbackDictionary
        ObjectPath = str
        service = _FallbackDBusService

        class exceptions:
            DBusException = _FallbackDBusException

    dbus = _FallbackDbusModule()  # type: ignore[assignment]
    GLib = None  # type: ignore[assignment]

# Attendance BLE constants (keep synchronized with attendance_ble_transport.dart / main.dart)
TEACHER_LEGACY_UUID = "0000180d-0000-1000-8000-00805f9b34fb"
STUDENT_LEGACY_UUID = "0000181c-0000-1000-8000-00805f9b34fb"
TEACHER_GATT_UUID = "a76b0031-bcc3-4b0c-8a75-475cf5cd874e"
STUDENT_GATT_UUID = "1f1c03a9-03df-4899-bee8-b5b18f75916f"
PAYLOAD_CHAR_UUID = "1ecb90aa-5db8-45e8-b5fe-45e7819cdc42"
MANUFACTURER_ID = 0x004C

LEGACY_TO_GATT = {
    TEACHER_LEGACY_UUID: TEACHER_GATT_UUID,
    STUDENT_LEGACY_UUID: STUDENT_GATT_UUID,
}
GATT_TO_LEGACY = {v: k for k, v in LEGACY_TO_GATT.items()}
LEGACY_UUIDS = set(LEGACY_TO_GATT.keys())
GATT_UUIDS = set(LEGACY_TO_GATT.values())

DBUS_OM_IFACE = "org.freedesktop.DBus.ObjectManager"
DBUS_PROP_IFACE = "org.freedesktop.DBus.Properties"
BLUEZ_SERVICE = "org.bluez"
ADAPTER_IFACE = "org.bluez.Adapter1"
DEVICE_IFACE = "org.bluez.Device1"
GATT_MANAGER_IFACE = "org.bluez.GattManager1"
LE_ADV_MANAGER_IFACE = "org.bluez.LEAdvertisingManager1"
GATT_SERVICE_IFACE = "org.bluez.GattService1"
GATT_CHRC_IFACE = "org.bluez.GattCharacteristic1"
LE_ADV_IFACE = "org.bluez.LEAdvertisement1"

APP_PATH = "/org/bleattendance/app"
ADV_GATT_PATH = "/org/bleattendance/adv_gatt"
ADV_LEGACY_PATH = "/org/bleattendance/adv_legacy"

BRIDGE_DIR = pathlib.Path(__file__).resolve().parent


def default_x86sim_bin() -> str:
    env_val = os.environ.get("X86SIM_BIN")
    if env_val:
        return env_val
    cache_bin = pathlib.Path.home() / ".cache" / "ble-attendance-ios" / "bin" / "x86sim"
    if cache_bin.is_file():
        return str(cache_bin)
    return shutil.which("x86sim") or str(cache_bin)


def log(msg: str) -> None:
    ts = time.strftime("%H:%M:%S")
    print(f"[{ts}] {msg}", flush=True)


def normalize_uuid(u: str) -> str:
    s = u.strip().lower()
    if len(s) == 4:
        return f"0000{s}-0000-1000-8000-00805f9b34fb"
    if len(s) == 8:
        return f"{s}-0000-1000-8000-00805f9b34fb"
    return s


def resolve_device_dir(x86sim_bin: str, phone: str) -> pathlib.Path:
    out = subprocess.check_output(
        [x86sim_bin, "device", "path", phone],
        text=True,
        stderr=subprocess.STDOUT,
    ).strip()
    path = pathlib.Path(out)
    if not path.is_dir():
        raise RuntimeError(f"Simulator device directory not found: {path}")
    return path


def find_adapter_path(bus: Any, adapter_name: Optional[str]) -> str:
    om = dbus.Interface(bus.get_object(BLUEZ_SERVICE, "/"), DBUS_OM_IFACE)
    objects = om.GetManagedObjects()
    candidates = []
    for path, ifaces in objects.items():
        if ADAPTER_IFACE in ifaces:
            if adapter_name is None or path.endswith("/" + adapter_name):
                candidates.append((path, ifaces[ADAPTER_IFACE]))
    if not candidates:
        raise RuntimeError(
            f"No BlueZ adapter found matching {adapter_name or 'any'}"
        )
    path, props = candidates[0]
    if not bool(props.get("Powered", False)):
        prop_iface = dbus.Interface(bus.get_object(BLUEZ_SERVICE, path), DBUS_PROP_IFACE)
        prop_iface.Set(ADAPTER_IFACE, "Powered", dbus.Boolean(True))
    return str(path)


@dataclasses.dataclass
class TeacherSessionChunks:
    scope: str
    tag: str
    seq_token: str
    flag: str
    total_chunks: int
    chunks: Dict[int, str]

    def build_payload(self, fallback: bytes) -> bytes:
        if (
            self.flag == "E"
            or (
                self.total_chunks > 0
                and len(self.chunks) == self.total_chunks
                and all(i in self.chunks for i in range(self.total_chunks))
            )
        ):
            subject = "".join(self.chunks.get(i, "") for i in range(self.total_chunks))
            if self.flag == "E":
                body = f"3|{self.scope}|{self.tag}{self.seq_token}E|01"
                return body.encode("utf-8")
            if subject:
                body = f"3|{self.scope}|{self.tag}{self.seq_token}{self.flag}|01{subject}"
                return body.encode("utf-8")
        return fallback


def parse_teacher_v3(payload: bytes) -> Optional[Tuple[str, str, str, str, int, int, str]]:
    try:
        text = payload.decode("utf-8")
    except UnicodeDecodeError:
        return None
    parts = text.split("|")
    if len(parts) < 4 or parts[0] != "3":
        return None
    scope = parts[1]
    meta = parts[2]
    body = "|".join(parts[3:])
    if ":" not in scope or len(meta) < 4 or len(body) < 2:
        return None
    tag = meta[:2]
    flag = meta[-1]
    seq_token = meta[2:-1]
    if flag not in ("A", "F", "E"):
        return None
    try:
        idx = int(body[0], 36)
        total = int(body[1], 36)
    except ValueError:
        return None
    if total <= 0 or idx < 0 or idx >= total:
        return None
    return scope, tag, seq_token, flag, idx, total, body[2:]


def build_virtual_peripheral_doc(
    slot: str,
    gatt_service_uuid: str,
    payload_hex: str,
    rssi: int,
) -> dict:
    ident = str(uuid.uuid5(uuid.NAMESPACE_DNS, f"ble-attendance-bluez:{slot}")).upper()
    return {
        "name": f"bluez-bridge-peer-{slot}",
        "identifier": ident,
        "rssi": rssi,
        "connectable": True,
        "advertisement": {
            "serviceUUIDs": [gatt_service_uuid],
        },
        "services": [
            {
                "uuid": gatt_service_uuid,
                "primary": True,
                "characteristics": [
                    {
                        "uuid": PAYLOAD_CHAR_UUID,
                        "properties": ["read"],
                        "value": payload_hex,
                    }
                ],
            }
        ],
    }


@dataclasses.dataclass
class SimAdvertisedState:
    service_uuid: Optional[str] = None
    payload: bytes = b""
    updated_at: float = 0.0


class SharedBridgeState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.sim = SimAdvertisedState()

    def set_sim(self, service_uuid: Optional[str], payload: bytes) -> bool:
        with self.lock:
            changed = (
                self.sim.service_uuid != service_uuid
                or self.sim.payload != payload
            )
            self.sim.service_uuid = service_uuid
            self.sim.payload = payload
            self.sim.updated_at = time.monotonic()
            return changed

    def get_sim(self) -> Tuple[Optional[str], bytes]:
        with self.lock:
            return self.sim.service_uuid, self.sim.payload


class InvalidArgsException(dbus.exceptions.DBusException):
    _dbus_error_name = "org.freedesktop.DBus.Error.InvalidArgs"


class NotPermittedException(dbus.exceptions.DBusException):
    _dbus_error_name = "org.bluez.Error.NotPermitted"


def build_advertisement_properties(
    adv_type: str,
    service_uuid: str,
    manufacturer_payload: Optional[bytes] = None,
) -> dict:
    props: Dict[str, Any] = {
        "Type": dbus.String(adv_type),
        "ServiceUUIDs": dbus.Array([dbus.String(service_uuid)], signature="s"),
    }
    if manufacturer_payload is not None:
        props["ManufacturerData"] = dbus.Dictionary(
            {
                dbus.UInt16(MANUFACTURER_ID): dbus.Array(
                    [dbus.Byte(b) for b in manufacturer_payload],
                    signature="y",
                )
            },
            signature="qv",
        )
    return {LE_ADV_IFACE: props}


class Advertisement(dbus.service.Object):
    def __init__(
        self,
        bus: Any,
        path: str,
        adv_type: str,
        service_uuid: str,
        manufacturer_payload: Optional[bytes] = None,
    ) -> None:
        self.path = path
        self.adv_type = adv_type
        self.service_uuid = service_uuid
        self.manufacturer_payload = manufacturer_payload
        super().__init__(bus, path)

    def get_properties(self) -> dict:
        return build_advertisement_properties(
            self.adv_type,
            self.service_uuid,
            self.manufacturer_payload,
        )

    @dbus.service.method(DBUS_PROP_IFACE, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface: str) -> dict:
        if interface != LE_ADV_IFACE:
            raise InvalidArgsException()
        return self.get_properties()[LE_ADV_IFACE]

    @dbus.service.method(LE_ADV_IFACE, in_signature="", out_signature="")
    def Release(self) -> None:
        pass


class GattService(dbus.service.Object):
    def __init__(self, bus: Any, path: str, uuid_str: str, primary: bool = True) -> None:
        self.path = path
        self.uuid = uuid_str
        self.primary = primary
        super().__init__(bus, path)

    def get_properties(self) -> dict:
        return {
            GATT_SERVICE_IFACE: {
                "UUID": dbus.String(self.uuid),
                "Primary": dbus.Boolean(self.primary),
            }
        }

    @dbus.service.method(DBUS_PROP_IFACE, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface: str) -> dict:
        if interface != GATT_SERVICE_IFACE:
            raise InvalidArgsException()
        return self.get_properties()[GATT_SERVICE_IFACE]


class PayloadCharacteristic(dbus.service.Object):
    def __init__(
        self,
        bus: Any,
        path: str,
        service_path: str,
        service_uuid: str,
        shared: SharedBridgeState,
    ) -> None:
        self.path = path
        self.service_path = service_path
        self.service_uuid = service_uuid
        self.shared = shared
        super().__init__(bus, path)

    def get_properties(self) -> dict:
        return {
            GATT_CHRC_IFACE: {
                "Service": dbus.ObjectPath(self.service_path),
                "UUID": dbus.String(PAYLOAD_CHAR_UUID),
                "Flags": dbus.Array([dbus.String("read")], signature="s"),
            }
        }

    @dbus.service.method(DBUS_PROP_IFACE, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface: str) -> dict:
        if interface != GATT_CHRC_IFACE:
            raise InvalidArgsException()
        return self.get_properties()[GATT_CHRC_IFACE]

    @dbus.service.method(GATT_CHRC_IFACE, in_signature="a{sv}", out_signature="ay")
    def ReadValue(self, options: dict) -> Any:
        active_uuid, payload = self.shared.get_sim()
        if active_uuid != self.service_uuid or not payload:
            raise NotPermittedException("Service payload is not active on simulator")
        offset = int(options.get("offset", 0))
        chunk = payload[offset:]
        preview = chunk.decode("utf-8", errors="replace")
        log(f"GATT ReadValue({self.service_uuid[:8]}...) offset={offset} -> {len(chunk)}B ({preview!r})")
        return dbus.Array([dbus.Byte(b) for b in chunk], signature="y")


class GattApplication(dbus.service.Object):
    def __init__(self, bus: Any, path: str, shared: SharedBridgeState) -> None:
        super().__init__(bus, path)
        self.objects: List[dbus.service.Object] = []
        for idx, svc_uuid in enumerate([STUDENT_GATT_UUID, TEACHER_GATT_UUID]):
            svc_path = f"{path}/service{idx}"
            chr_path = f"{svc_path}/char0"
            svc = GattService(bus, svc_path, svc_uuid, primary=True)
            chrc = PayloadCharacteristic(bus, chr_path, svc_path, svc_uuid, shared)
            self.objects.extend([svc, chrc])

    @dbus.service.method(DBUS_OM_IFACE, out_signature="a{oa{sa{sv}}}")
    def GetManagedObjects(self) -> dict:
        response = {}
        for obj in self.objects:
            response[dbus.ObjectPath(obj.path)] = obj.get_properties()
        return response


@dataclasses.dataclass
class PeerBeacon:
    slot: str
    mac: str
    rssi: int
    gatt_service_uuid: str
    payload_hex: Optional[str]
    last_seen: float
    last_written: float = 0.0
    last_written_hex: Optional[str] = None
    reading_gatt: bool = False
    teacher_chunks: Optional[TeacherSessionChunks] = None


class BleBridge:
    def __init__(
        self,
        bus: Any,
        adapter_path: str,
        x86sim_bin: str,
        device_dir: pathlib.Path,
        phone: str,
    ) -> None:
        self.bus = bus
        self.adapter_path = adapter_path
        self.x86sim_bin = x86sim_bin
        self.device_dir = device_dir
        self.phone = phone
        self.bt_dir = device_dir / "data" / "x86sim-bluetooth"
        self.peripherals_dir = self.bt_dir / "peripherals"
        self.peripherals_dir.mkdir(parents=True, exist_ok=True)
        self.status_file = self.bt_dir / "status.json"
        self.heartbeat_file = BRIDGE_DIR / f".sim_hb_{re.sub(r'[^A-Za-z0-9_-]', '_', phone)}.txt"
        self.heartbeat_seq = 0

        self.shared = SharedBridgeState()
        self.stop_event = threading.Event()
        self.loop = GLib.MainLoop()

        self.adapter_obj = bus.get_object(BLUEZ_SERVICE, adapter_path)
        self.adapter = dbus.Interface(self.adapter_obj, ADAPTER_IFACE)
        self.gatt_mgr = dbus.Interface(self.adapter_obj, GATT_MANAGER_IFACE)
        self.adv_mgr = dbus.Interface(self.adapter_obj, LE_ADV_MANAGER_IFACE)
        self.adapter_props = dbus.Interface(self.adapter_obj, DBUS_PROP_IFACE)
        self.host_mac = str(self.adapter_props.Get(ADAPTER_IFACE, "Address")).upper()

        self.gatt_app: Optional[GattApplication] = None
        self.gatt_adv: Optional[Advertisement] = None
        self.gatt_adv_uuid: Optional[str] = None
        self.legacy_adv: Optional[Advertisement] = None
        self.legacy_adv_state: Optional[Tuple[str, bytes]] = None
        self.gatt_registered = False
        self.discovering = False

        self.reader_proc: Optional[subprocess.Popen] = None
        self.reader_thread: Optional[threading.Thread] = None

        self.peers_lock = threading.Lock()
        self.peers: Dict[str, PeerBeacon] = {}
        self.dev_cache: Dict[str, dict] = {}

    def run(self) -> None:
        self.cleanup_stale_files()
        self.register_gatt()
        self.start_discovery()
        self.start_sim_reader()

        self.bus.add_signal_receiver(
            self.on_interfaces_added,
            dbus_interface=DBUS_OM_IFACE,
            signal_name="InterfacesAdded",
            bus_name=BLUEZ_SERVICE,
        )
        self.bus.add_signal_receiver(
            self.on_properties_changed,
            dbus_interface=DBUS_PROP_IFACE,
            signal_name="PropertiesChanged",
            bus_name=BLUEZ_SERVICE,
            arg0=DEVICE_IFACE,
            path_keyword="path",
        )

        GLib.timeout_add(500, self._periodic_tick)
        log(f"BLE bridge active on {self.adapter_path} ({self.host_mac}) <-> {self.phone}")
        try:
            self.loop.run()
        finally:
            self.shutdown()

    def register_gatt(self) -> None:
        self.gatt_app = GattApplication(self.bus, APP_PATH, self.shared)
        done = threading.Event()
        err_holder: List[Exception] = []

        def ok_cb() -> None:
            self.gatt_registered = True
            log("BlueZ GattApplication1 registered (Student + Teacher GATT services)")
            done.set()

        def err_cb(e: Exception) -> None:
            err_holder.append(e)
            done.set()

        self.gatt_mgr.RegisterApplication(
            dbus.ObjectPath(APP_PATH),
            {},
            reply_handler=ok_cb,
            error_handler=err_cb,
        )
        while not done.is_set():
            GLib.MainContext.default().iteration(True)
        if err_holder:
            raise RuntimeError(f"RegisterApplication failed: {err_holder[0]}")

    def _unregister_adv(self, adv: Optional[Advertisement]) -> None:
        if adv is None:
            return
        try:
            self.adv_mgr.UnregisterAdvertisement(dbus.ObjectPath(adv.path))
        except Exception:
            pass
        try:
            adv.remove_from_connection()
        except Exception:
            pass

    def _sync_advertising(self, svc_uuid: Optional[str], payload: bytes) -> None:
        if svc_uuid != self.gatt_adv_uuid:
            self._unregister_adv(self.gatt_adv)
            self.gatt_adv = None
            self.gatt_adv_uuid = None
            if svc_uuid is None:
                log("Stopped BlueZ LE advertising (simulator peripheral inactive)")
            else:
                adv = Advertisement(self.bus, ADV_GATT_PATH, "peripheral", svc_uuid)
                self.gatt_adv = adv
                self.gatt_adv_uuid = svc_uuid

                def ok_gatt() -> None:
                    role = "Student" if svc_uuid == STUDENT_GATT_UUID else "Teacher"
                    log(f"Advertising over real BLE GATT as {role} ({svc_uuid})")

                def err_gatt(e: Exception) -> None:
                    log(f"ERROR RegisterAdvertisement(GATT) failed: {e}")

                self.adv_mgr.RegisterAdvertisement(
                    dbus.ObjectPath(ADV_GATT_PATH),
                    {},
                    reply_handler=ok_gatt,
                    error_handler=err_gatt,
                )

        legacy_uuid = GATT_TO_LEGACY.get(svc_uuid) if svc_uuid else None
        desired_legacy: Optional[Tuple[str, bytes]] = (
            (legacy_uuid, payload)
            if (legacy_uuid is not None and 0 < len(payload) <= 20)
            else None
        )
        if desired_legacy != self.legacy_adv_state:
            self._unregister_adv(self.legacy_adv)
            self.legacy_adv = None
            self.legacy_adv_state = None
            if desired_legacy is not None:
                l_uuid, l_payload = desired_legacy
                adv2 = Advertisement(self.bus, ADV_LEGACY_PATH, "peripheral", l_uuid, l_payload)
                self.legacy_adv = adv2
                self.legacy_adv_state = desired_legacy

                def ok_leg() -> None:
                    log(f"Advertising legacy mirror ({l_uuid[:8]}... {len(l_payload)}B)")

                def err_leg(e: Exception) -> None:
                    log(f"Warn RegisterAdvertisement(legacy) failed: {e}")

                self.adv_mgr.RegisterAdvertisement(
                    dbus.ObjectPath(ADV_LEGACY_PATH),
                    {},
                    reply_handler=ok_leg,
                    error_handler=err_leg,
                )

    def start_discovery(self) -> None:
        try:
            self.adapter.SetDiscoveryFilter(
                {
                    "Transport": dbus.String("le"),
                    "DuplicateData": dbus.Boolean(True),
                }
            )
        except Exception as e:
            log(f"Warn SetDiscoveryFilter: {e}")
        try:
            self.adapter.StartDiscovery()
            self.discovering = True
            log("Started BlueZ LE discovery (DuplicateData=True)")
        except dbus.exceptions.DBusException as e:
            if "InProgress" in str(e):
                self.discovering = True
                log("BlueZ LE discovery already in progress; attached")
            else:
                raise

    def _write_heartbeat(self) -> None:
        self.heartbeat_seq += 1
        tmp = self.heartbeat_file.with_suffix(".txt.tmp")
        tmp.write_text(f"{self.heartbeat_seq}\n")
        os.replace(tmp, self.heartbeat_file)

    def start_sim_reader(self) -> None:
        sim_bin = BRIDGE_DIR / "sim_ble_reader.sim"
        if not sim_bin.is_file():
            raise RuntimeError(f"Missing compiled simulator helper: {sim_bin}")
        self._write_heartbeat()

        def worker() -> None:
            while not self.stop_event.is_set():
                env = os.environ.copy()
                env["X86SIM_DEVICE"] = str(self.device_dir)
                cmd = [
                    self.x86sim_bin,
                    "ctl",
                    "simctl",
                    "spawn",
                    "--timeout",
                    "86400",
                    str(sim_bin),
                    f"/Volumes/SystemRoot{self.heartbeat_file}",
                ]
                try:
                    proc = subprocess.Popen(
                        cmd,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        text=True,
                        env=env,
                        bufsize=1,
                    )
                    self.reader_proc = proc
                    assert proc.stdout is not None
                    for line in proc.stdout:
                        if self.stop_event.is_set():
                            break
                        self._handle_reader_line(line.strip())
                    proc.wait()
                except Exception as e:
                    log(f"sim_ble_reader error: {e}")
                finally:
                    self.reader_proc = None
                    self._handle_reader_line("DOWN")
                if not self.stop_event.is_set():
                    time.sleep(1.5)

        self.reader_thread = threading.Thread(target=worker, daemon=True)
        self.reader_thread.start()

    def _handle_reader_line(self, line: str) -> None:
        if not line:
            return
        if line == "DOWN":
            if self.shared.set_sim(None, b""):
                GLib.idle_add(self._sync_advertising_on_main)
            return
        if line.startswith("VALUE "):
            parts = line.split(" ", 2)
            if len(parts) == 3:
                svc_uuid = normalize_uuid(parts[1])
                try:
                    payload = bytes.fromhex(parts[2].strip())
                except ValueError:
                    return
                if self.shared.set_sim(svc_uuid, payload):
                    preview = payload.decode("utf-8", errors="replace")
                    log(f"Simulator payload updated ({svc_uuid[:8]}...): {len(payload)}B {preview!r}")
                    GLib.idle_add(self._sync_advertising_on_main)

    def _sync_advertising_on_main(self) -> bool:
        svc_uuid, payload = self.shared.get_sim()
        self._sync_advertising(svc_uuid if payload else None, payload)
        return False

    def on_interfaces_added(self, path: str, interfaces: dict) -> None:
        if DEVICE_IFACE not in interfaces:
            return
        path_str = str(path)
        if not path_str.startswith(self.adapter_path + "/dev_"):
            return
        self.dev_cache[path_str] = dict(interfaces[DEVICE_IFACE])
        self._process_device_event(path_str, self.dev_cache[path_str], is_adv_event=True)

    def on_properties_changed(self, interface: str, changed: dict, invalidated: list, path: str = "") -> None:
        if interface != DEVICE_IFACE or not path.startswith(self.adapter_path + "/dev_"):
            return
        merged = self.dev_cache.get(path)
        if merged is None:
            try:
                props_iface = dbus.Interface(self.bus.get_object(BLUEZ_SERVICE, path), DBUS_PROP_IFACE)
                merged = dict(props_iface.GetAll(DEVICE_IFACE))
            except Exception:
                merged = {}
            self.dev_cache[path] = merged
        else:
            merged.update(changed)

        is_adv_event = any(k in changed for k in ("RSSI", "ManufacturerData", "ServiceData", "UUIDs"))
        self._process_device_event(path, merged, is_adv_event=is_adv_event)

    def _is_peer_connected_in_sim(self, peer_name: str) -> bool:
        try:
            data = json.loads(self.status_file.read_text())
        except Exception:
            return False
        for c in data.get("clients", []):
            if peer_name in c.get("connected", []):
                return True
        return False

    def _process_device_event(self, path: str, props: dict, is_adv_event: bool) -> None:
        if not is_adv_event:
            return
        mac = str(props.get("Address", "")).upper()
        if not mac or mac == self.host_mac:
            return

        uuids = [normalize_uuid(str(u)) for u in props.get("UUIDs", [])]
        matched_legacy = [u for u in uuids if u in LEGACY_UUIDS]
        matched_gatt = [u for u in uuids if u in GATT_UUIDS]
        if not matched_legacy and not matched_gatt:
            return

        rssi = int(props.get("RSSI", -60))
        payload_bytes: Optional[bytes] = None
        mfg_map = props.get("ManufacturerData", {})
        if isinstance(mfg_map, dict):
            for cid, data in mfg_map.items():
                if int(cid) == MANUFACTURER_ID:
                    payload_bytes = bytes(int(b) for b in data)
                    break

        target_gatt_uuid: Optional[str] = None
        if matched_legacy and payload_bytes:
            target_gatt_uuid = LEGACY_TO_GATT[matched_legacy[0]]
        elif matched_gatt:
            target_gatt_uuid = matched_gatt[0]
        else:
            return

        teacher_v3 = parse_teacher_v3(payload_bytes) if (payload_bytes and target_gatt_uuid == TEACHER_GATT_UUID) else None
        if teacher_v3 is not None:
            scope, tag, seq_tok, flag, idx, total, chunk = teacher_v3
            slot = f"tch_{scope.replace(':', '_')}_{tag}"
        elif payload_bytes and target_gatt_uuid == STUDENT_GATT_UUID:
            try:
                stu_id = payload_bytes.decode("utf-8").split("|")[0]
                slot = f"stu_{stu_id}"
            except Exception:
                slot = f"mac_{mac.replace(':', '')}"
        else:
            slot = f"mac_{mac.replace(':', '')}"

        now = time.monotonic()
        with self.peers_lock:
            peer = self.peers.get(slot)
            need_gatt_read = False
            if peer is None:
                tc = None
                effective_payload = payload_bytes
                if teacher_v3 is not None:
                    scope, tag, seq_tok, flag, idx, total, chunk = teacher_v3
                    tc = TeacherSessionChunks(
                        scope=scope,
                        tag=tag,
                        seq_token=seq_tok,
                        flag=flag,
                        total_chunks=total,
                        chunks={idx: chunk},
                    )
                    effective_payload = tc.build_payload(payload_bytes or b"")
                peer = PeerBeacon(
                    slot=slot,
                    mac=mac,
                    rssi=rssi,
                    gatt_service_uuid=target_gatt_uuid,
                    payload_hex=effective_payload.hex() if effective_payload else None,
                    last_seen=now,
                    teacher_chunks=tc,
                )
                self.peers[slot] = peer
                need_gatt_read = effective_payload is None
            else:
                peer.mac = mac
                peer.rssi = rssi
                peer.gatt_service_uuid = target_gatt_uuid
                peer.last_seen = now
                if teacher_v3 is not None:
                    scope, tag, seq_tok, flag, idx, total, chunk = teacher_v3
                    tc = peer.teacher_chunks
                    if tc is None or tc.total_chunks != total or tc.tag != tag:
                        tc = TeacherSessionChunks(
                            scope=scope,
                            tag=tag,
                            seq_token=seq_tok,
                            flag=flag,
                            total_chunks=total,
                            chunks={},
                        )
                        peer.teacher_chunks = tc
                    tc.seq_token = seq_tok
                    tc.flag = flag
                    tc.chunks[idx] = chunk
                    peer.payload_hex = tc.build_payload(payload_bytes or b"").hex()
                elif payload_bytes:
                    peer.payload_hex = payload_bytes.hex()
                elif not peer.reading_gatt and (now - peer.last_written > 2.0):
                    need_gatt_read = True

        if peer.payload_hex:
            self._write_peer_json(peer)
        elif need_gatt_read:
            self._spawn_gatt_read(path, slot, mac)

    def _spawn_gatt_read(self, dev_path: str, slot: str, mac: str) -> None:
        with self.peers_lock:
            peer = self.peers.get(slot)
            if peer is None or peer.reading_gatt:
                return
            peer.reading_gatt = True

        def worker() -> None:
            bus = dbus.SystemBus(private=True)
            dev_obj = bus.get_object(BLUEZ_SERVICE, dev_path)
            dev = dbus.Interface(dev_obj, DEVICE_IFACE)
            try:
                dev.Connect(timeout=4)
                for _ in range(30):
                    dev_props = dbus.Interface(dev_obj, DBUS_PROP_IFACE)
                    if bool(dev_props.Get(DEVICE_IFACE, "ServicesResolved")):
                        break
                    time.sleep(0.1)
                om = dbus.Interface(bus.get_object(BLUEZ_SERVICE, "/"), DBUS_OM_IFACE)
                objs = om.GetManagedObjects()
                for opath, ifaces in objs.items():
                    if not str(opath).startswith(dev_path + "/"):
                        continue
                    ch = ifaces.get(GATT_CHRC_IFACE)
                    if ch and normalize_uuid(str(ch.get("UUID", ""))) == PAYLOAD_CHAR_UUID:
                        ch_iface = dbus.Interface(bus.get_object(BLUEZ_SERVICE, opath), GATT_CHRC_IFACE)
                        raw = bytes(int(b) for b in ch_iface.ReadValue({}, timeout=3))
                        if raw:
                            with self.peers_lock:
                                p = self.peers.get(slot)
                                if p is not None:
                                    p.payload_hex = raw.hex()
                                    p.last_seen = time.monotonic()
                            self._write_peer_json(p)
                        break
            except Exception as e:
                log(f"GATT peer read failed for {mac}: {e}")
            finally:
                try:
                    dev.Disconnect(timeout=2)
                except Exception:
                    pass
                try:
                    bus.close()
                except Exception:
                    pass
                with self.peers_lock:
                    p = self.peers.get(slot)
                    if p is not None:
                        p.reading_gatt = False

        threading.Thread(target=worker, daemon=True).start()

    def _peer_json_path(self, slot: str) -> pathlib.Path:
        safe = re.sub(r"[^A-Za-z0-9_-]", "_", slot)
        return self.peripherals_dir / f"bluez_{safe}.json"

    def _write_peer_json(self, peer: Optional[PeerBeacon]) -> None:
        if peer is None or not peer.payload_hex:
            return
        name = f"bluez-bridge-peer-{peer.slot}"
        # Never replace peripheral handles while simulator central is mid-connect/discover.
        if self._is_peer_connected_in_sim(name):
            return

        now = time.monotonic()
        with self.peers_lock:
            changed = peer.payload_hex != peer.last_written_hex
            min_gap = 0.8 if changed else 2.0
            if now - peer.last_written < min_gap:
                return
            peer.last_written = now
            peer.last_written_hex = peer.payload_hex

        doc = build_virtual_peripheral_doc(
            slot=peer.slot,
            gatt_service_uuid=peer.gatt_service_uuid,
            payload_hex=peer.payload_hex,
            rssi=peer.rssi,
        )

        target = self._peer_json_path(peer.slot)
        tmp = target.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(doc))
        os.replace(tmp, target)
        if changed:
            preview = bytes.fromhex(peer.payload_hex).decode("utf-8", errors="replace")
            log(f"Forwarded BLE -> sim GATT [{peer.slot}] ({peer.gatt_service_uuid[:8]}) rssi={peer.rssi} data={preview!r}")

    def _periodic_tick(self) -> bool:
        self._write_heartbeat()
        now = time.monotonic()
        expired: List[str] = []
        to_refresh: List[PeerBeacon] = []
        with self.peers_lock:
            for slot, peer in self.peers.items():
                if now - peer.last_seen > 10.0:
                    expired.append(slot)
                elif now - peer.last_written >= 2.0 and peer.payload_hex:
                    to_refresh.append(peer)
            for slot in expired:
                self.peers.pop(slot, None)

        for peer in to_refresh:
            self._write_peer_json(peer)

        for slot in expired:
            p = self._peer_json_path(slot)
            if p.exists():
                p.unlink()
                log(f"Expired BLE beacon [{slot}]")
        return True

    def cleanup_stale_files(self) -> None:
        for f in self.peripherals_dir.glob("bluez_*.json*"):
            try:
                f.unlink()
            except OSError:
                pass

    def shutdown(self) -> None:
        if self.stop_event.is_set():
            return
        self.stop_event.set()
        for f in (self.heartbeat_file, self.heartbeat_file.with_suffix(".txt.tmp")):
            if f.exists():
                try:
                    f.unlink()
                except OSError:
                    pass
        if self.reader_proc is not None:
            try:
                self.reader_proc.wait(timeout=1.2)
            except Exception:
                try:
                    self.reader_proc.terminate()
                    self.reader_proc.wait(timeout=1.5)
                except Exception:
                    try:
                        self.reader_proc.kill()
                    except Exception:
                        pass
        self._unregister_adv(self.gatt_adv)
        self._unregister_adv(self.legacy_adv)
        try:
            if self.gatt_registered:
                self.gatt_mgr.UnregisterApplication(dbus.ObjectPath(APP_PATH))
        except Exception:
            pass
        try:
            if self.discovering:
                self.adapter.StopDiscovery()
        except Exception:
            pass
        self.cleanup_stale_files()


def main() -> int:
    parser = argparse.ArgumentParser(description="Bridge real BlueZ BLE <-> x86Sim bluetoothsim")
    parser.add_argument("--phone", default="attendance-iphone", help="x86Sim phone name (default: attendance-iphone)")
    parser.add_argument("--adapter", default=None, help="BlueZ adapter name, e.g. hci0")
    parser.add_argument("--x86sim", default=default_x86sim_bin(), help="Path to x86sim wrapper/binary")
    args = parser.parse_args()

    if not HAS_DBUS or GLib is None:
        raise RuntimeError(
            "python3-dbus and PyGObject (gi.repository.GLib) are required to run ble_bridge.py"
        )

    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    device_dir = resolve_device_dir(args.x86sim, args.phone)
    adapter_path = find_adapter_path(bus, args.adapter)
    bridge = BleBridge(bus, adapter_path, args.x86sim, device_dir, args.phone)

    def handle_sig(signum, frame) -> None:
        log(f"Received signal {signum}; shutting down...")
        bridge.shutdown()
        if bridge.loop.is_running():
            bridge.loop.quit()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    bridge.run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
