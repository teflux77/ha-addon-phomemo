#!/usr/bin/env python3
"""IPP metrics collector (pappl) -> Home Assistant entities.

Polls the local pappl server over IPP (Get-Printer-Attributes and
Get-Jobs), keeps persistent counters in /data/stats.json (pappl job
history is lost when the container restarts, so each session's delta is
accumulated) and publishes them through the Supervisor API:

  sensor.phomemo_m08f_jobs_total         successfully completed jobs
  sensor.phomemo_m08f_pages_total        printed pages
  sensor.phomemo_m08f_queue_pending      pending / active jobs
  sensor.phomemo_m08f_watchdog_restarts  internal watchdog kills

Standard library only, no external dependency. Never touches the BLE
stack (ble-monitor.sh owns it).
"""
import json
import os
import struct
import sys
import time
import socket
import urllib.request  # used only to push HA entities

PAPPL_HOST = "127.0.0.1"
PAPPL_PORT = 8000
PRINTER_NAME = sys.argv[1] if len(sys.argv) > 1 else "Phomemo M08F"
# pappl builds the IPP path from the sanitized printer name: rp=ipp/print/<Name>
# (confirmed by the "rp=ipp/print/Phomemo_M08F" TXT record announced on the LAN).
CANDIDATE_PATHS = [
    "ipp/print/" + PRINTER_NAME.replace(" ", "_"),
    "ipp/print",
    "ipp",
    "",
]
HA_BASE = "http://172.30.32.2"
STATS_FILE = "/data/stats.json"
WATCHDOG_FILE = "/data/stats/watchdog_restarts"
POLL_SECONDS = 30

# IPP tags (RFC 8010). TAG_OP_GROUP opens the operation-attributes group,
# TAG_END closes the message; the VT_* constants are attribute value-tags.
TAG_END = 0x03       # delimiter: end of message
TAG_OP_GROUP = 0x01  # delimiter: operation-attributes group
VT_INTEGER = 0x21
VT_ENUM = 0x23
VT_KEYWORD = 0x44
VT_URI = 0x45
VT_CHARSET = 0x47
VT_NATLANG = 0x48

JOB_STATE_NAMES = {
    3: "pending",
    4: "pending_held",
    5: "processing",
    6: "processing_stopped",
    7: "canceled",
    8: "aborted",
    9: "completed",
}
PRINTER_STATE_NAMES = {3: "idle", 4: "processing", 5: "stopped"}


def log(msg):
    print("[phomemo-m08f] %s" % msg, flush=True)


def _attr(tag, name, value):
    """Encode a single IPP attribute (RFC 8010 par. 3.1.5).

    Layout: value-tag (1 byte) + name-length (2 bytes) + name +
    value-length (2 bytes) + value.

    NOTE: the value length is 2 bytes, not 4. Encoding it on 4 bytes was
    the bug fixed in 0.2.47: libcups/pappl then read an empty value
    followed by a NUL byte interpreted as a group tag -> "IPP read error
    (Invalid group tag.)" -> HTTP 400 on every request.
    """
    if isinstance(value, str):
        value = value.encode("utf-8")
    name = name.encode("utf-8")
    return (
        struct.pack(">B", tag)           # value-tag
        + struct.pack(">H", len(name))    # name-length (2 bytes)
        + name
        + struct.pack(">H", len(value))   # value-length (2 bytes, RFC 8010)
        + value
    )


def _int_attr(name, value):
    """Integer attribute: raw big-endian 4-byte value (length encoded by
    _attr)."""
    return _attr(VT_INTEGER, name, struct.pack(">i", value))


def _attr_list(name, values):
    """Multi-valued attribute, RFC 8010 3.1.9 additional-value syntax.

    The first value carries the attribute name; the following ones repeat
    it with an EMPTY name (name-length 0), which libcups merges into the
    current attribute. Sending one NAMED attribute per value instead keeps
    them as separate attributes on the wire, and pappl/libcups then only
    honours the FIRST one in ippCreateRequestedArray(): Get-Jobs answered
    with job-id but no job-state / job-impressions-completed, so every
    counter stayed at 0 (bug fixed in 0.2.49).
    """
    out = b""
    for i, value in enumerate(values):
        out += _attr(VT_KEYWORD, name if i == 0 else "", value)
    return out


# IPP encoding variants to try, in order. The official pappl client
# (libcups) sends IPP 1.1 + requesting-user-name (NAME tag 0x42): we
# reproduce that first, then 2.0, then 2.0 without the user name.
# (IPP version, requesting-user-name, Connection header). None means no
# Connection header, like curl and pappl's own libcups client. The last
# variant reproduces the old urllib behaviour ("Connection: close").
IPP_VARIANTS = [
    ((1, 1), True, None),
    ((2, 0), True, None),
    ((2, 0), False, None),
    ((2, 0), False, "keep-alive"),
    ((2, 0), False, "close"),
]


def build_request(op, op_attrs, version=(2, 0)):
    """Assemble an IPP message: 8-byte header (version 2 + operation 2 +
    request-id 4), operation-attributes group, attributes, TAG_END."""
    out = bytes([version[0], version[1]]) + struct.pack(">H", op) + struct.pack(">I", 1)
    out += bytes([TAG_OP_GROUP])
    out += b"".join(op_attrs)
    out += bytes([TAG_END])
    return out


def parse_attrs(data):
    """Flatten an IPP message body into a list of (name, value) pairs
    across all groups."""
    res = []
    if len(data) < 8:
        return res
    i = 8
    last_name = ""
    while i < len(data):
        tag = data[i]
        i += 1
        if tag == TAG_END:
            break
        if tag <= 0x0F:
            continue
        if i + 2 > len(data):
            break
        nlen = struct.unpack(">H", data[i : i + 2])[0]
        i += 2
        name = data[i : i + nlen].decode("utf-8", "replace")
        i += nlen
        if i + 2 > len(data):
            break
        # value-length: 2 bytes (RFC 8010), same as when encoding.
        vlen = struct.unpack(">H", data[i : i + 2])[0]
        i += 2
        raw = data[i : i + vlen]
        i += vlen
        if tag in (VT_INTEGER, VT_ENUM):
            val = struct.unpack(">i", raw)[0] if len(raw) == 4 else None
        else:
            val = raw.decode("utf-8", "replace")
        if name:
            last_name = name
        res.append((last_name, val))
    return res


def _read_chunked(sock, pre):
    """Read an HTTP body sent with Transfer-Encoding: chunked (best
    effort)."""
    body = b""
    buf = pre
    try:
        while True:
            while b"\r\n" not in buf:
                chunk = sock.recv(65536)
                if not chunk:
                    return body + buf
                buf += chunk
            line, buf = buf.split(b"\r\n", 1)
            size = int(line.strip().split(b";")[0] or b"0", 16)
            if size == 0:
                return body
            while len(buf) < size + 2:
                chunk = sock.recv(65536)
                if not chunk:
                    return body + buf
                buf += chunk
            body += buf[:size]
            buf = buf[size + 2:]
    except Exception:
        return body


def ipp_post(path, body, connection=None):
    """POST an IPP message on a raw socket, minimal HTTP headers (like
    curl/libcups).

    Returns (data, http_code, ipp_status, status_message). Never raises
    a network error: errors are described in the return value so the
    probe can log them as-is.
    """
    hdr = "POST /%s HTTP/1.1\r\nHost: %s:%d\r\nContent-Type: application/ipp\r\nContent-Length: %d\r\n" % (
        path, PAPPL_HOST, PAPPL_PORT, len(body))
    if connection:
        hdr += "Connection: %s\r\n" % connection
    hdr += "\r\n"
    try:
        sock = socket.create_connection((PAPPL_HOST, PAPPL_PORT), timeout=10)
    except Exception as e:
        return (b"", 0, 0, "%s" % e)
    try:
        sock.sendall(hdr.encode("ascii") + body)
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = sock.recv(65536)
            if not chunk:
                return (b"", 0, 0, "empty response")
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        lines = head.split(b"\r\n")
        parts = lines[0].decode("latin-1", "replace").split(" ", 2)
        try:
            http_code = int(parts[1])
        except (ValueError, IndexError):
            return (b"", 0, 0, "unexpected status line: %r" % lines[0])
        headers = {}
        for l in lines[1:]:
            k, _, v = l.partition(b":")
            headers[k.strip().lower()] = v.strip()
        if headers.get(b"transfer-encoding", b"").lower() == b"chunked":
            data = _read_chunked(sock, rest)
        else:
            clen = int(headers.get(b"content-length", b"0") or b"0")
            data = rest
            while len(data) < clen:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
            data = data[:clen] if clen else data
    except Exception as e:
        return (b"", 0, 0, "%s" % e)
    finally:
        try:
            sock.close()
        except Exception:
            pass
    ipp_status = struct.unpack(">H", data[2:4])[0] if len(data) >= 4 else 0xFFFF
    msg = ""
    for name, val in parse_attrs(data):
        if name == "status-message":
            msg = val
            break
    return (data, http_code, ipp_status, msg)


def printer_uri(path):
    return "ipp://%s:%d/%s" % (PAPPL_HOST, PAPPL_PORT, path)


VT_NAME = 0x42


def _base_attrs(path, variant):
    """Standard operation attributes (charset, language, uri [+ user])."""
    version, with_user = variant[0], variant[1]
    attrs = [
        _attr(VT_CHARSET, "attributes-charset", "utf-8"),
        _attr(VT_NATLANG, "attributes-natural-language", "en"),
        _attr(VT_URI, "printer-uri", printer_uri(path)),
    ]
    if with_user:
        attrs.append(_attr(VT_NAME, "requesting-user-name", "phomemo-stats"))
    return attrs


def _check(data, http_code, ipp_status, msg):
    if http_code != 200:
        raise IOError("HTTP %d %s" % (http_code, msg))
    if ipp_status != 0:
        raise IOError("IPP 0x%04x %s" % (ipp_status, msg))
    return data


def get_printer_attributes(path, variant):
    version = variant[0]
    attrs = _base_attrs(path, variant)
    # One multi-valued attribute (RFC 8010): first value named, the
    # others with an empty name, otherwise pappl only honours the first.
    attrs.append(_attr_list("requested-attributes",
                            ("printer-state", "queued-job-count", "printer-up-time")))
    data, http_code, ipp_status, msg = ipp_post(
        path, build_request(0x000B, attrs, version), variant[2]
    )
    d = {}
    for name, val in parse_attrs(_check(data, http_code, ipp_status, msg)):
        d.setdefault(name, val)
    return d


def get_jobs(path, which, variant):
    """Get-Jobs. pappl only supports which-jobs = "not-completed",
    "completed" or "all" (anything else is rejected with IPP 0x040b)."""
    version = variant[0]
    attrs = _base_attrs(path, variant)
    attrs.append(_attr(VT_KEYWORD, "which-jobs", which))
    attrs.append(_int_attr("limit", 1000))
    # One multi-valued attribute (RFC 8010): without this pappl answers
    # Get-Jobs with job-id only (no job-state, no job-impressions-completed).
    attrs.append(_attr_list("requested-attributes",
                            ("job-id", "job-state", "job-impressions-completed")))
    data, http_code, ipp_status, msg = ipp_post(
        path, build_request(0x000A, attrs, version), variant[2]
    )
    data = _check(data, http_code, ipp_status, msg)
    jobs = {}
    cur = {}
    for name, val in parse_attrs(data):
        if name == "job-id":
            if cur.get("job-id") is not None:
                jobs[cur["job-id"]] = cur
            cur = {}
        cur[name] = val
    if cur.get("job-id") is not None:
        jobs[cur["job-id"]] = cur
    return jobs


def discover_endpoint():
    """Try variants x paths, returns (path, variant) or (None, None)."""
    for p in CANDIDATE_PATHS:
        for variant in IPP_VARIANTS:
            version, with_user, connection = variant
            try:
                get_printer_attributes(p, variant)
                return (p, variant)
            except Exception as e:
                log(
                    "IPP probe /%s v%d.%d%s %s : %s"
                    % (
                        p or "(root)",
                        version[0],
                        version[1],
                        "+user" if with_user else "",
                        connection or "no-connection",
                        e,
                    )
                )
                continue
    return (None, None)


def load_stats():
    try:
        with open(STATS_FILE) as f:
            return json.load(f)
    except Exception:
        return {"jobs_completed": 0, "jobs_canceled": 0, "jobs_aborted": 0, "pages": 0}


def save_stats(stats):
    try:
        os.makedirs(os.path.dirname(STATS_FILE), exist_ok=True)
        with open(STATS_FILE, "w") as f:
            json.dump(stats, f)
    except Exception as e:
        log("ERROR writing %s : %s" % (STATS_FILE, e))


def read_watchdog_restarts():
    try:
        with open(WATCHDOG_FILE) as f:
            return int(f.read().strip() or 0)
    except Exception:
        return 0


def push_state(entity, state, attributes):
    """Push an entity state through the Supervisor HTTP API (same
    pattern as ble-monitor.sh)."""
    token = os.environ.get("SUPERVISOR_TOKEN", "")
    if not token:
        return False
    body = json.dumps({"state": state, "attributes": attributes}).encode("utf-8")
    url = "%s/core/api/states/%s" % (HA_BASE, entity)
    last = None
    for _ in range(3):
        req = urllib.request.Request(
            url,
            data=body,
            headers={
                "Authorization": "Bearer " + token,
                "Content-Type": "application/json",
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                if resp.status in (200, 201):
                    return True
        except Exception as e:
            last = e
        time.sleep(2)
    log("ERROR publishing %s : %s" % (entity, last))
    return False


def accumulate(stats, cur):
    """Add the current session's delta to the persistent counters."""
    if cur["completed"] < stats.get("session_completed", 0):
        # pappl was restarted within the container's lifetime: start over.
        stats["session_completed"] = 0
        stats["session_canceled"] = 0
        stats["session_aborted"] = 0
        stats["session_pages"] = 0
    for key, total_key in (
        ("completed", "jobs_completed"),
        ("canceled", "jobs_canceled"),
        ("aborted", "jobs_aborted"),
        ("pages", "pages"),
    ):
        prev = stats.get("session_" + key, 0)
        stats["session_" + key] = cur[key]
        stats[total_key] = stats.get(total_key, 0) + max(0, cur[key] - prev)


def main():
    log("IPP metrics collector started (local pappl probe on port %d, printer %s)" % (PAPPL_PORT, PRINTER_NAME))
    path = None
    variant = None
    stats = load_stats()
    first = True
    last_err = ""
    beats = 0
    while True:
        try:
            if path is None:
                path, variant = discover_endpoint()
                if path is None:
                    time.sleep(POLL_SECONDS)
                    continue
                log(
                    "pappl IPP endpoint: /%s (IPP %d.%d%s, connection %s)"
                    % (
                        path,
                        variant[0][0],
                        variant[0][1],
                        "+user" if variant[1] else "",
                        variant[2] or "none",
                    )
                )
            pr = get_printer_attributes(path, variant)
            # pappl only supports which-jobs "completed" and "not-completed".
            done = get_jobs(path, "completed", variant)
            pend = get_jobs(path, "not-completed", variant)

            cur = {
                "completed": 0,
                "canceled": 0,
                "aborted": 0,
                "pages": 0,
            }
            pending_now = 0
            for job in done.values():
                st = job.get("job-state")
                if st == 9:
                    cur["completed"] += 1
                    p = job.get("job-impressions-completed")
                    cur["pages"] += p if isinstance(p, int) else 0
                elif st == 7:
                    cur["canceled"] += 1
                elif st == 8:
                    cur["aborted"] += 1
            for job in pend.values():
                if job.get("job-state") in (3, 4, 5, 6):
                    pending_now += 1

            accumulate(stats, cur)
            save_stats(stats)

            wd = read_watchdog_restarts()
            pr_state = PRINTER_STATE_NAMES.get(pr.get("printer-state"), "unknown")

            push_state(
                "sensor.phomemo_m08f_jobs_total",
                str(stats["jobs_completed"]),
                {
                    "friendly_name": "Travaux imprimés (succès)",
                    "state_class": "total_increasing",
                    "unit_of_measurement": "jobs",
                    "icon": "mdi:file-check",
                    "annules": stats["jobs_canceled"],
                    "interrompus": stats["jobs_aborted"],
                    "source": "phomemo_m08f add-on",
                },
            )
            push_state(
                "sensor.phomemo_m08f_pages_total",
                str(stats["pages"]),
                {
                    "friendly_name": "Pages imprimées",
                    "state_class": "total_increasing",
                    "unit_of_measurement": "pages",
                    "icon": "mdi:file-table-box",
                    "source": "phomemo_m08f add-on",
                },
            )
            push_state(
                "sensor.phomemo_m08f_queue_pending",
                str(pending_now),
                {
                    "friendly_name": "File d'attente impression",
                    "icon": "mdi:playlist-play",
                    "etat_imprimante": pr_state,
                    "source": "phomemo_m08f add-on",
                },
            )
            push_state(
                "sensor.phomemo_m08f_watchdog_restarts",
                str(wd),
                {
                    "friendly_name": "Redémarrages watchdog pappl",
                    "state_class": "total_increasing",
                    "icon": "mdi:restart",
                    "source": "phomemo_m08f add-on",
                },
            )
            if first:
                log(
                    "Metrics: %d jobs ok / %d canceled / %d aborted, %d pages, %d queued (printer %s)"
                    % (
                        stats["jobs_completed"],
                        stats["jobs_canceled"],
                        stats["jobs_aborted"],
                        stats["pages"],
                        pending_now,
                        pr_state,
                    )
                )
                first = False
            last_err = ""
            beats += 1
            if beats % 20 == 0:
                log(
                    "Metrics (heartbeat): endpoint /%s, %d pages, %d jobs, %d queued"
                    % (path, stats["pages"], stats["jobs_completed"], pending_now)
                )
        except Exception as e:
            if str(e) != last_err:
                log("ERROR metrics collector: %s" % e)
                last_err = str(e)
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
