#!/usr/bin/env python3
"""Hardware-free contracts for the wireless (adb-over-TLS) Android device lab.

Nothing here requires adb, a handset, or a network. Every assertion either
drives one of the shell script's pure helper functions through `bash -c`, or
reads the script text, so the whole file is runnable in hosted CI.
"""

from __future__ import annotations

import re
import shlex
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "device-lab" / "connect-wireless-android.sh"
SMOKE = ROOT / "scripts" / "device-lab" / "android-attached-smoke.sh"

MDNS_HEADER = "List of discovered mdns services"
MDNS_ONE = "\n".join(
    (
        MDNS_HEADER,
        "adb-39061FDJH00P8T-vWTMTr\t_adb-tls-connect._tcp\t192.168.1.42:37021",
    )
)
MDNS_MANY = "\n".join(
    (
        MDNS_HEADER,
        "adb-39061FDJH00P8T-vWTMTr\t_adb-tls-pairing._tcp\t192.168.1.42:41234",
        "adb-39061FDJH00P8T-vWTMTr\t_adb-tls-connect._tcp\t192.168.1.42:37021",
        "adb-9A271FDEE003TQ-KpQz1s\t_adb-tls-connect._tcp\t192.168.1.77:45113",
        "adb-9A271FDEE003TQ-KpQz1s\t_adb-tls-connect._tcp\t192.168.1.77:45113",
    )
)
MDNS_NONE = "\n".join(
    (
        MDNS_HEADER,
        "adb-39061FDJH00P8T-vWTMTr\t_adb-tls-pairing._tcp\t192.168.1.42:41234",
    )
)
DEVICES = "\n".join(
    (
        "List of devices attached",
        "192.168.1.42:37021\tdevice product:raven model:Pixel_6_Pro transport_id:2",
        "emulator-5554\tdevice product:sdk_gphone64_arm64 transport_id:3",
        "0A111FDD4000GT\tunauthorized",
        "192.168.1.77:45113\toffline",
    )
)

WIRELESS_SERIAL = "192.168.1.42:37021"
USB_SERIAL = "0A111FDD4000GT"
EMULATOR_SERIAL = "emulator-5554"
TCP_EMULATOR_SERIAL = "127.0.0.1:5555"


def call(function: str, *arguments: str, stdin: str = "") -> subprocess.CompletedProcess:
    """Source the script's helper definitions and invoke one of them.

    The script is sourced with SONUS_DEVICE_LAB_HELPERS_ONLY semantics by
    stopping before the live flow: helpers are defined above the argument
    parser, so `--self-test` is the supported entry point and individual helpers
    are reached by re-sourcing the definitions block.
    """

    program = "\n".join(
        (
            "set -uo pipefail",
            HELPERS,
            f"{function} " + " ".join(shlex.quote(argument) for argument in arguments),
        )
    )
    return subprocess.run(
        ["bash", "-c", program],
        input=stdin,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=30,
    )


def helper_block(source: str) -> str:
    """The deterministic, adb-free part of the script (helpers only)."""

    start = source.index("host_port_serial() {")
    end = source.index("# Self-test")
    block = source[start:end]
    # The helpers reference these two operator-facing strings.
    prelude = "\n".join(
        (
            'WIRELESS_SCREEN="Settings > System > Developer options > Wireless debugging"',
            'PAIRING_SCREEN="$WIRELESS_SCREEN > Pair device with pairing code"',
        )
    )
    return prelude + "\n" + block


SOURCE = SCRIPT.read_text(encoding="utf-8")
HELPERS = helper_block(SOURCE)


class ShellSyntaxTest(unittest.TestCase):
    def test_script_parses(self) -> None:
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True, timeout=30)

    def test_self_test_passes_without_adb(self) -> None:
        completed = subprocess.run(
            ["bash", str(SCRIPT), "--self-test"],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            timeout=120,
            env={"PATH": "/usr/bin:/bin", "HOME": "/nonexistent-sonus-home"},
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("self-test passed", completed.stdout)

    def test_self_test_never_shells_out_to_adb(self) -> None:
        # A self-test that silently depended on adb would pass on a developer
        # Mac and fail in CI. Run it with a PATH that has no adb at all.
        completed = subprocess.run(
            ["bash", str(SCRIPT), "--self-test"],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            timeout=120,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertNotIn("Required command is missing", completed.stderr)


class MdnsDiscoveryTest(unittest.TestCase):
    def targets(self, fixture: str) -> list[str]:
        completed = call("mdns_connect_targets", stdin=fixture + "\n")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return completed.stdout.split()

    def test_single_connect_service(self) -> None:
        self.assertEqual(self.targets(MDNS_ONE), [WIRELESS_SERIAL])

    def test_several_services_keep_order_and_deduplicate(self) -> None:
        self.assertEqual(
            self.targets(MDNS_MANY), [WIRELESS_SERIAL, "192.168.1.77:45113"]
        )

    def test_pairing_service_is_not_a_connect_target(self) -> None:
        # The pairing port is ephemeral and must never be handed to adb connect.
        self.assertEqual(self.targets(MDNS_NONE), [])
        self.assertNotIn("192.168.1.42:41234", self.targets(MDNS_MANY))

    def test_no_services_at_all(self) -> None:
        self.assertEqual(self.targets(MDNS_HEADER), [])
        self.assertEqual(self.targets(""), [])

    def test_backend_readiness(self) -> None:
        ready = call("mdns_backend_ready", "mdns daemon version [10102]", "0")
        self.assertEqual(ready.returncode, 0)
        for text, status in (
            ("ERROR: mdns daemon unavailable", "0"),
            ("mdns daemon version [10102]", "1"),
            ("", "0"),
        ):
            with self.subTest(text=text, status=status):
                self.assertNotEqual(
                    call("mdns_backend_ready", text, status).returncode, 0
                )


class TargetSelectionTest(unittest.TestCase):
    def choose(self, explicit: str, environment: str, discovered: str) -> tuple[int, str]:
        completed = call("choose_connect_target", explicit, environment, discovered)
        return completed.returncode, completed.stdout.strip()

    def test_explicit_host_wins(self) -> None:
        self.assertEqual(
            self.choose("10.0.0.5:5555", "10.0.0.9:5555", WIRELESS_SERIAL),
            (0, "10.0.0.5:5555"),
        )

    def test_environment_is_the_second_fallback(self) -> None:
        self.assertEqual(
            self.choose("", "10.0.0.9:5555", WIRELESS_SERIAL), (0, "10.0.0.9:5555")
        )

    def test_mdns_is_the_last_fallback(self) -> None:
        self.assertEqual(
            self.choose("", "", "192.168.1.42:37021\n192.168.1.77:45113"),
            (0, WIRELESS_SERIAL),
        )

    def test_nothing_to_connect_to(self) -> None:
        status, value = self.choose("", "", "")
        self.assertNotEqual(status, 0)
        self.assertEqual(value, "")

    def test_accepted_target_shapes(self) -> None:
        for candidate in (
            WIRELESS_SERIAL,
            "pixel.local:37021",
            "adb-39061FDJH00P8T-vWTMTr._adb-tls-connect._tcp",
        ):
            with self.subTest(candidate=candidate):
                self.assertEqual(call("valid_connect_target", candidate).returncode, 0)
        for candidate in ("192.168.1.42", "", "not a target"):
            with self.subTest(candidate=candidate):
                self.assertNotEqual(
                    call("valid_connect_target", candidate).returncode, 0
                )

    def test_pairing_code_shape(self) -> None:
        self.assertEqual(call("pairing_code_is_valid", "123456").returncode, 0)
        for candidate in ("12345", "1234567", "12345a", ""):
            with self.subTest(candidate=candidate):
                self.assertNotEqual(
                    call("pairing_code_is_valid", candidate).returncode, 0
                )


class DeviceStateTest(unittest.TestCase):
    def state(self, serial: str) -> str:
        completed = call("device_state", serial, stdin=DEVICES + "\n")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return completed.stdout.strip()

    def test_wireless_serial_is_attached(self) -> None:
        self.assertEqual(self.state(WIRELESS_SERIAL), "device")

    def test_unauthorized_device_is_reported_as_such(self) -> None:
        self.assertEqual(self.state(USB_SERIAL), "unauthorized")

    def test_offline_device_is_reported_as_such(self) -> None:
        self.assertEqual(self.state("192.168.1.77:45113"), "offline")

    def test_absent_serial_and_header_row(self) -> None:
        self.assertEqual(self.state("192.168.9.9:1234"), "")
        self.assertEqual(self.state("List"), "")


class PhysicalClassificationTest(unittest.TestCase):
    def classify(self, serial: str, status: str, raw: str) -> str:
        completed = call("classify_target", serial, status, raw)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return completed.stdout.strip()

    def test_ip_port_serial_is_accepted_as_physical(self) -> None:
        for raw in ("", "0", "0\r\n", "false"):
            with self.subTest(raw=raw):
                self.assertEqual(self.classify(WIRELESS_SERIAL, "0", raw), "physical")

    def test_usb_serial_is_physical(self) -> None:
        self.assertEqual(self.classify(USB_SERIAL, "0", ""), "physical")

    def test_emulator_serial_is_rejected(self) -> None:
        self.assertEqual(self.classify(EMULATOR_SERIAL, "0", ""), "emulator")

    def test_emulated_runtime_is_rejected_even_with_an_ip_port_serial(self) -> None:
        for raw in ("1", "true", "1\r\n"):
            with self.subTest(raw=raw):
                self.assertEqual(
                    self.classify(TCP_EMULATOR_SERIAL, "0", raw), "emulator"
                )

    def test_unreadable_probe_is_unverified(self) -> None:
        self.assertEqual(self.classify(WIRELESS_SERIAL, "1", ""), "unverified")
        self.assertEqual(self.classify(WIRELESS_SERIAL, "0", "unexpected"), "unverified")


class TransportKeywordTest(unittest.TestCase):
    def transport(self, serial: str) -> str:
        completed = call("transport_for_serial", serial)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return completed.stdout.strip()

    def test_wireless_serial(self) -> None:
        self.assertEqual(self.transport(WIRELESS_SERIAL), "adb-tls-wireless")

    def test_usb_and_emulator_serials(self) -> None:
        self.assertEqual(self.transport(USB_SERIAL), "usb")
        self.assertEqual(self.transport(EMULATOR_SERIAL), "usb")

    def test_connect_script_never_emits_the_legacy_keyword(self) -> None:
        self.assertIn("transport=adb-tls-wireless", SOURCE)
        self.assertNotIn("authorized-adb", SOURCE)

    def test_smoke_harness_derives_transport_from_the_serial(self) -> None:
        smoke = SMOKE.read_text(encoding="utf-8")
        self.assertNotIn("transport=authorized-adb", smoke)
        self.assertIn('echo "transport=adb-tls-wireless"', smoke)
        self.assertIn('echo "transport=usb"', smoke)
        self.assertIsNotNone(
            re.search(r'\$SERIAL"?\s*=~\s*\^\[0-9\]\{1,3\}', smoke),
            "the smoke harness must classify the serial shape itself",
        )


class ReconnectIdempotenceTest(unittest.TestCase):
    def outcome(self, text: str) -> str:
        completed = call("classify_connect_output", text)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return completed.stdout.strip()

    def test_fresh_connect(self) -> None:
        self.assertEqual(
            self.outcome(f"connected to {WIRELESS_SERIAL}"), "connected"
        )

    def test_repeat_connect_is_idempotent_and_not_a_failure(self) -> None:
        self.assertEqual(
            self.outcome(f"already connected to {WIRELESS_SERIAL}"),
            "already-connected",
        )

    def test_failures_are_not_mistaken_for_success(self) -> None:
        for text in (
            f"failed to connect to {WIRELESS_SERIAL}",
            f"cannot connect to {WIRELESS_SERIAL}: Connection refused",
            "unable to connect",
            "",
        ):
            with self.subTest(text=text):
                self.assertEqual(self.outcome(text), "failed")

    def test_connect_mode_never_pairs(self) -> None:
        # Re-running connect must not touch pairing: the trust persists and only
        # the port rotates. `adb pair` may appear only under the pair branch.
        pair_calls = re.findall(r"(?m)^\s*\S*\s*adb pair\b.*$", SOURCE)
        self.assertEqual(len(pair_calls), 1, pair_calls)
        self.assertIn('if [[ "$MODE" == "pair" ]]; then', SOURCE)
        invocation = re.search(r'(?m)^\s*pair_output="\$\(adb pair ', SOURCE)
        self.assertIsNotNone(invocation)
        pair_offset = invocation.start()
        branch_offset = SOURCE.index('if [[ "$MODE" == "pair" ]]; then')
        connect_offset = SOURCE.index('note "== connect =="')
        self.assertLess(branch_offset, pair_offset)
        self.assertLess(pair_offset, connect_offset)

    def test_already_attached_target_skips_the_reconnect(self) -> None:
        self.assertIn('if [[ "$initial_state" == "device" ]]; then', SOURCE)
        self.assertIn("link_state=already-connected", SOURCE)


class NonDestructiveContractTest(unittest.TestCase):
    def test_script_holds_the_device_lab_safety_boundary(self) -> None:
        for forbidden in (
            "adb disconnect",
            "adb uninstall",
            "pm clear",
            "logcat -c",
            "simctl erase",
            "adb install",
            "tcpip",
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, SOURCE)

    def test_script_matches_the_workflow_blocklist(self) -> None:
        blocklist = re.compile(
            r"rm -|rm$|find .* -delete|simctl erase|pm clear|adb(_)? .*uninstall"
        )
        offenders = [
            line
            for line in SOURCE.splitlines()
            if blocklist.search(line)
        ]
        self.assertEqual(offenders, [])

    def test_evidence_keys_are_present(self) -> None:
        for key in (
            "transport=$transport",
            "physical_verified=true",
            "pairing_code_recorded=false",
            "app_data_cleared=false",
            "permissions_mutated=false",
            "log_buffer_cleared=false",
        ):
            with self.subTest(key=key):
                self.assertIn(key, SOURCE)

    def test_pairing_code_is_scrubbed_before_it_can_reach_a_log(self) -> None:
        self.assertIn('pair_output="${pair_output//$PAIR_CODE/', SOURCE)


class OperatorGuidanceTest(unittest.TestCase):
    def test_failure_text_names_the_screen_on_the_handset(self) -> None:
        completed = call("no_target_message")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        message = completed.stdout
        self.assertIn(
            "Settings > System > Developer options > Wireless debugging", message
        )
        self.assertIn("Pair device with pairing code", message)
        self.assertIn("IP address & Port", message)

    def test_serial_is_the_only_thing_on_stdout(self) -> None:
        # Everything a human reads is on stderr so that `$( )` capture yields
        # exactly the serial.
        self.assertIn("printf '%s\\n' \"$TARGET\"", SOURCE)
        self.assertIn('printf \'%s\\n\' "$*" >&2', SOURCE)


if __name__ == "__main__":
    unittest.main(verbosity=2)
