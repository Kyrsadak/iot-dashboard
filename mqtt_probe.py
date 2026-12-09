"""Task 1: investigate the MQTT messages published by the Arduino.

Usage:
    python mqtt_probe.py                 # listen 60 s on the five topics
    python mqtt_probe.py --seconds 120   # listen longer
    python mqtt_probe.py --all           # also show other topics (arduino/#)

Prints every message and writes a summary to docs/mqtt_payloads.md.
That file is indexed by agent.py, so the coding model knows the real
payload format.
"""

import argparse
import json
import sys
import time
from collections import defaultdict
from pathlib import Path

import paho.mqtt.client as mqtt

from config import MQTT_HOST, MQTT_PORT, TOPICS
from sensors import InvalidMessage, UNITS, parse_payload

REPORT = Path(__file__).resolve().parent / "docs" / "mqtt_payloads.md"


def type_name(value):
    if isinstance(value, bool):
        return "bool"
    if isinstance(value, int):
        return "int"
    if isinstance(value, float):
        return "float"
    return "str"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default=MQTT_HOST)
    parser.add_argument("--port", type=int, default=MQTT_PORT)
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--all", action="store_true",
                        help="subscribe to arduino/# instead of the 5 topics")
    args = parser.parse_args()

    samples = defaultdict(list)
    fields = defaultdict(lambda: defaultdict(set))
    ranges = defaultdict(dict)
    errors = defaultdict(int)

    def on_connect(client, userdata, flags, reason_code, properties=None):
        print("Connected:", reason_code)
        if args.all:
            client.subscribe("arduino/#")
        else:
            client.subscribe([(topic, 0) for topic in TOPICS])

    def on_message(client, userdata, message):
        raw = message.payload.decode("utf-8", errors="replace")
        print(time.strftime("%H:%M:%S"), message.topic, "->", raw)
        if len(samples[message.topic]) < 5:
            samples[message.topic].append(raw)
        try:
            values = parse_payload(message.payload)
        except InvalidMessage as error:
            errors[message.topic] += 1
            print("   malformed:", error)
            return
        for key, value in values.items():
            fields[message.topic][key].add(type_name(value))
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                low, high = ranges[message.topic].get(key, (value, value))
                ranges[message.topic][key] = (min(low, value), max(high, value))

    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
    client.on_connect = on_connect
    client.on_message = on_message

    print("Connecting to {}:{} ...".format(args.host, args.port))
    try:
        client.connect(args.host, args.port, 30)
    except OSError as error:
        print("Cannot connect to the broker:", error)
        sys.exit(1)

    client.loop_start()
    time.sleep(args.seconds)
    client.loop_stop()
    client.disconnect()

    write_report(args, samples, fields, ranges, errors)


def write_report(args, samples, fields, ranges, errors):
    topics = sorted(set(TOPICS) | set(samples))
    lines = [
        "# MQTT payloads published by the Arduino UNO R4 WiFi",
        "",
        "Broker: {}:{} (TCP). Observed for {} s on {}.".format(
            args.host, args.port, args.seconds, time.strftime("%Y-%m-%d %H:%M")),
        "",
        "Units are guessed from field names - verify them against the "
        "Arduino sketch and correct this file if needed.",
        "",
    ]
    for topic in topics:
        lines.append("## " + topic)
        lines.append("")
        if not samples[topic]:
            lines.append("No messages received.")
            lines.append("")
            continue
        lines.append("Example payloads:")
        lines.append("")
        lines.extend("    " + sample for sample in samples[topic])
        lines.append("")
        lines.append("| Field | Type | Unit | Observed range |")
        lines.append("|---|---|---|---|")
        for key, types in fields[topic].items():
            low_high = ranges[topic].get(key)
            observed = "{} .. {}".format(*low_high) if low_high else "-"
            lines.append("| {} | {} | {} | {} |".format(
                key, "/".join(sorted(types)),
                UNITS.get(key.lower(), "?"), observed))
        if errors[topic]:
            lines.append("")
            lines.append("Malformed messages: {}".format(errors[topic]))
        lines.append("")

    REPORT.parent.mkdir(exist_ok=True)
    REPORT.write_text("\n".join(lines), encoding="utf-8")
    print("\nSummary written to", REPORT)
    print(json.dumps({t: dict((k, sorted(v)) for k, v in f.items())
                      for t, f in fields.items()}, indent=2))


if __name__ == "__main__":
    main()
