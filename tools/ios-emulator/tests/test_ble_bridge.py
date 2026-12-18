"""Unit tests for the Linux BlueZ <-> x86Sim iOS emulator tooling."""

from __future__ import annotations

import importlib.util
import pathlib
import re
import sys
import unittest
import uuid


REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
EMU_DIR = REPO_ROOT / "tools" / "ios-emulator"
DART_BLE_PATH = REPO_ROOT / "mobile" / "ble_attendance_mobile" / "lib" / "attendance_ble_transport.dart"
DART_MAIN_PATH = REPO_ROOT / "mobile" / "ble_attendance_mobile" / "lib" / "main.dart"
IOS_RUNNER_DIR = REPO_ROOT / "mobile" / "ble_attendance_mobile" / "ios" / "Runner"
PBXPROJ_PATH = REPO_ROOT / "mobile" / "ble_attendance_mobile" / "ios" / "Runner.xcodeproj" / "project.pbxproj"

spec = importlib.util.spec_from_file_location("ble_bridge", EMU_DIR / "ble_bridge.py")
assert spec and spec.loader
ble_bridge = importlib.util.module_from_spec(spec)
sys.modules["ble_bridge"] = ble_bridge
spec.loader.exec_module(ble_bridge)


class BleBridgeUnitTests(unittest.TestCase):
    def test_uuid_constants_match_dart_sources(self) -> None:
        ble_dart = DART_BLE_PATH.read_text(encoding="utf-8")
        main_dart = DART_MAIN_PATH.read_text(encoding="utf-8")

        def extract_match(text: str, pattern: str, label: str) -> str:
            m = re.search(pattern, text)
            self.assertIsNotNone(m, f"Missing {label} in Dart sources")
            return m.group(1).lower()

        self.assertEqual(
            ble_bridge.TEACHER_LEGACY_UUID,
            extract_match(main_dart, r"kTeacherServiceUuid\s*=\s*'([0-9a-fA-F-]+)'", "kTeacherServiceUuid"),
        )
        self.assertEqual(
            ble_bridge.STUDENT_LEGACY_UUID,
            extract_match(main_dart, r"kStudentServiceUuid\s*=\s*'([0-9a-fA-F-]+)'", "kStudentServiceUuid"),
        )
        self.assertEqual(
            ble_bridge.TEACHER_GATT_UUID,
            extract_match(ble_dart, r"teacher\('([0-9a-fA-F-]+)'\)", "AttendanceBeaconRole.teacher"),
        )
        self.assertEqual(
            ble_bridge.STUDENT_GATT_UUID,
            extract_match(ble_dart, r"student\('([0-9a-fA-F-]+)'\)", "AttendanceBeaconRole.student"),
        )
        self.assertEqual(
            ble_bridge.PAYLOAD_CHAR_UUID,
            extract_match(ble_dart, r"_payloadCharacteristic\s*=\s*Uuid\.parse\(\s*'([0-9a-fA-F-]+)'", "_payloadCharacteristic"),
        )
        self.assertIn("0x004C", main_dart)

    def test_normalize_uuid_short_and_long(self) -> None:
        self.assertEqual(ble_bridge.normalize_uuid("180D"), ble_bridge.TEACHER_LEGACY_UUID)
        self.assertEqual(ble_bridge.normalize_uuid("0000181c"), ble_bridge.STUDENT_LEGACY_UUID)
        self.assertEqual(
            ble_bridge.normalize_uuid(" A76B0031-BCC3-4B0C-8A75-475CF5CD874E "),
            ble_bridge.TEACHER_GATT_UUID,
        )

    def test_parse_teacher_v3_and_coalesce_chunks(self) -> None:
        raw_chunks = [
            b"3|1:0|o58xA|03Test ",
            b"3|1:0|o58xA|13Subje",
            b"3|1:0|o58xA|23ct",
        ]
        session = None
        for idx_num, raw in enumerate(raw_chunks):
            parsed = ble_bridge.parse_teacher_v3(raw)
            self.assertIsNotNone(parsed)
            scope, tag, seq_tok, flag, idx, total, chunk = parsed
            self.assertEqual(scope, "1:0")
            self.assertEqual(tag, "o5")
            self.assertEqual(seq_tok, "8x")
            self.assertEqual(flag, "A")
            self.assertEqual(idx, idx_num)
            self.assertEqual(total, 3)
            if session is None:
                session = ble_bridge.TeacherSessionChunks(
                    scope=scope,
                    tag=tag,
                    seq_token=seq_tok,
                    flag=flag,
                    total_chunks=total,
                    chunks={},
                )
            session.seq_token = seq_tok
            session.flag = flag
            session.chunks[idx] = chunk

        assert session is not None
        coalesced = session.build_payload(raw_chunks[-1])
        self.assertEqual(coalesced, b"3|1:0|o58xA|01Test Subject")

        session.flag = "E"
        session.seq_token = "8z"
        self.assertEqual(session.build_payload(b""), b"3|1:0|o58zE|01")

    def test_parse_teacher_v3_rejects_malformed_packets(self) -> None:
        for bad in (
            b"",
            b"2|1:0|o58xA|01Hi",
            b"3|invalidscope|o58xA|01Hi",
            b"3|1:0|bad|01Hi",
            b"3|1:0|o58xZ|01Hi",
            b"3|1:0|o58xA|53OutOfRange",
            b"3|1:0|o58xA|00ZeroTotal",
            b"\xff\xfe",
        ):
            self.assertIsNone(ble_bridge.parse_teacher_v3(bad), f"Should reject {bad!r}")

    def test_shared_bridge_state_tracks_changes(self) -> None:
        state = ble_bridge.SharedBridgeState()
        self.assertEqual(state.get_sim(), (None, b""))

        self.assertTrue(state.set_sim(ble_bridge.STUDENT_GATT_UUID, b"25CE050|0|0"))
        self.assertFalse(state.set_sim(ble_bridge.STUDENT_GATT_UUID, b"25CE050|0|0"))
        self.assertEqual(state.get_sim(), (ble_bridge.STUDENT_GATT_UUID, b"25CE050|0|0"))

        self.assertTrue(state.set_sim(None, b""))
        self.assertFalse(state.set_sim(None, b""))

    def test_advertisement_properties_format(self) -> None:
        props = ble_bridge.build_advertisement_properties(
            "peripheral", ble_bridge.STUDENT_GATT_UUID
        )[ble_bridge.LE_ADV_IFACE]
        self.assertEqual(str(props["Type"]), "peripheral")
        self.assertEqual([str(u) for u in props["ServiceUUIDs"]], [ble_bridge.STUDENT_GATT_UUID])
        self.assertNotIn("ManufacturerData", props)

        lprops = ble_bridge.build_advertisement_properties(
            "peripheral",
            ble_bridge.STUDENT_LEGACY_UUID,
            b"25CE050|0|0",
        )[ble_bridge.LE_ADV_IFACE]
        self.assertEqual(str(lprops["Type"]), "peripheral")
        self.assertIn("ManufacturerData", lprops)
        mfg = {int(k): bytes(int(b) for b in v) for k, v in lprops["ManufacturerData"].items()}
        self.assertEqual(mfg, {0x004C: b"25CE050|0|0"})

    def test_build_virtual_peripheral_doc_schema(self) -> None:
        payload = b"3|1:0|o58xA|01Test Subject"
        doc = ble_bridge.build_virtual_peripheral_doc(
            slot="tch_1_0_o5",
            gatt_service_uuid=ble_bridge.TEACHER_GATT_UUID,
            payload_hex=payload.hex(),
            rssi=-58,
        )
        self.assertEqual(doc["name"], "bluez-bridge-peer-tch_1_0_o5")
        expected_id = str(uuid.uuid5(uuid.NAMESPACE_DNS, "ble-attendance-bluez:tch_1_0_o5")).upper()
        self.assertEqual(doc["identifier"], expected_id)
        self.assertEqual(doc["rssi"], -58)
        self.assertTrue(doc["connectable"])
        self.assertEqual(doc["advertisement"]["serviceUUIDs"], [ble_bridge.TEACHER_GATT_UUID])
        svc = doc["services"][0]
        self.assertEqual(svc["uuid"], ble_bridge.TEACHER_GATT_UUID)
        ch = svc["characteristics"][0]
        self.assertEqual(ch["uuid"], ble_bridge.PAYLOAD_CHAR_UUID)
        self.assertEqual(ch["properties"], ["read"])
        self.assertEqual(bytes.fromhex(ch["value"]), payload)

    def test_ios_emulator_binaries_and_camera_guard_wired(self) -> None:
        sim_bin = EMU_DIR / "sim_ble_reader.sim"
        self.assertTrue(sim_bin.is_file(), "sim_ble_reader.sim missing")
        magic = sim_bin.read_bytes()[:4]
        # 64-bit Mach-O little-endian MH_MAGIC_64 (0xFEEDFACF -> CF FA ED FE)
        self.assertEqual(magic, b"\xcf\xfa\xed\xfe")

        guard = IOS_RUNNER_DIR / "CameraSafetyGuard.m"
        self.assertTrue(guard.is_file())
        guard_src = guard.read_text(encoding="utf-8")
        self.assertIn("AVCaptureFigVideoDevice", guard_src)
        self.assertIn("isExposureModeSupported:", guard_src)
        self.assertIn("setExposureTargetBias:completionHandler:", guard_src)

        pbxproj = PBXPROJ_PATH.read_text(encoding="utf-8")
        self.assertIn("CameraSafetyGuard.m", pbxproj)
        self.assertIn("CameraSafetyGuard.m in Sources", pbxproj)


if __name__ == "__main__":
    unittest.main()
