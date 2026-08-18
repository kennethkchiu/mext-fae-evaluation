#!/usr/bin/env python3
"""Minimal OTLP/gRPC metrics sink for MEXT RAM View (mextviewd).

WHY THIS EXISTS
  MEXT View Monitor is not a local UI — it is an OpenTelemetry exporter. It
  pushes metrics over gRPC to `otel_collector_host:4317` and does nothing at
  all if no collector is listening. The lab box has no collector, no docker,
  no pip and no python3-venv, and installing any of those on a customer-facing
  FAE box to read a metric is the wrong trade.

  So this is a dependency-free receiver. It speaks just enough HTTP/2 to accept
  a gRPC unary call, and decodes just enough protobuf to pull metric names,
  attributes and values out of an OTLP ExportMetricsServiceRequest. Everything
  it does not understand is skipped rather than guessed at.

  Output is one JSON object per scrape to a .jsonl file, so a run can be
  correlated against a workload afterwards.

WHAT IT DELIBERATELY DOES NOT DO
  No TLS, no auth, no flow-control beyond the initial window, no streaming RPCs.
  It binds to 127.0.0.1 by default. It is a lab instrument, not a service.

Usage:
    python3 otel_sink.py [--port 4317] [--out /tmp/ramview.jsonl] [--quiet]
"""
import argparse
import json
import socket
import struct
import sys
import threading
import time

# ---------------------------------------------------------------- protobuf
# OTLP metrics are nested protobuf. We do not have the generated stubs, so we
# walk the wire format directly. Field numbers come from
# opentelemetry/proto/metrics/v1/metrics.proto and common/v1/common.proto.

WIRE_VARINT, WIRE_64, WIRE_LEN, WIRE_32 = 0, 1, 2, 5


def _varint(buf, i):
    """Decode a base-128 varint at buf[i]. Returns (value, next_index)."""
    val = 0
    shift = 0
    while i < len(buf):
        b = buf[i]
        i += 1
        val |= (b & 0x7F) << shift
        if not b & 0x80:
            return val, i
        shift += 7
        if shift > 63:                      # malformed; refuse to spin
            raise ValueError("varint too long")
    raise ValueError("truncated varint")


def _fields(buf):
    """Yield (field_number, wire_type, payload) for one protobuf message."""
    i = 0
    n = len(buf)
    while i < n:
        try:
            key, i = _varint(buf, i)
        except ValueError:
            return
        fnum, wt = key >> 3, key & 7
        if wt == WIRE_VARINT:
            try:
                v, i = _varint(buf, i)
            except ValueError:
                return
            yield fnum, wt, v
        elif wt == WIRE_64:
            if i + 8 > n:
                return
            yield fnum, wt, buf[i:i + 8]
            i += 8
        elif wt == WIRE_LEN:
            try:
                ln, i = _varint(buf, i)
            except ValueError:
                return
            if i + ln > n:
                return
            yield fnum, wt, buf[i:i + ln]
            i += ln
        elif wt == WIRE_32:
            if i + 4 > n:
                return
            yield fnum, wt, buf[i:i + 4]
            i += 4
        else:                               # groups: obsolete, not emitted
            return


def _anyvalue(buf):
    """common.v1.AnyValue -> python scalar."""
    for f, wt, v in _fields(buf):
        if f == 1 and wt == WIRE_LEN:
            return v.decode("utf-8", "replace")      # string_value
        if f == 2:
            return bool(v)                            # bool_value
        if f == 3:
            # int_value is a signed varint on the wire
            return v - (1 << 64) if v >= (1 << 63) else v
        if f == 4 and wt == WIRE_64:
            return struct.unpack("<d", v)[0]          # double_value
    return None


def _kv(buf):
    """common.v1.KeyValue -> (key, value)."""
    k, val = None, None
    for f, wt, v in _fields(buf):
        if f == 1 and wt == WIRE_LEN:
            k = v.decode("utf-8", "replace")
        elif f == 2 and wt == WIRE_LEN:
            val = _anyvalue(v)
    return k, val


def _datapoint(buf):
    """NumberDataPoint / a Gauge or Sum point -> {attrs, value, time}."""
    attrs, value, tstamp = {}, None, None
    for f, wt, v in _fields(buf):
        if f == 7 and wt == WIRE_LEN:                 # attributes
            k, val = _kv(v)
            if k is not None:
                attrs[k] = val
        elif f == 3 and wt == WIRE_64:                # time_unix_nano (fixed64)
            tstamp = struct.unpack("<Q", v)[0]
        elif f == 4 and wt == WIRE_64:                # as_double
            value = struct.unpack("<d", v)[0]
        elif f == 6 and wt == WIRE_64:                # as_int (sfixed64)
            value = struct.unpack("<q", v)[0]
        elif f == 6 and wt == WIRE_VARINT:            # as_int (varint form)
            value = v - (1 << 64) if v >= (1 << 63) else v
    return {"attrs": attrs, "value": value, "ts": tstamp}


def _metric(buf):
    """metrics.v1.Metric -> {name, unit, points[]}."""
    name, unit, points = None, None, []
    for f, wt, v in _fields(buf):
        if f == 1 and wt == WIRE_LEN:
            name = v.decode("utf-8", "replace")
        elif f == 3 and wt == WIRE_LEN:
            unit = v.decode("utf-8", "replace")
        elif f in (5, 7) and wt == WIRE_LEN:          # gauge=5, sum=7
            for gf, gwt, gv in _fields(v):
                if gf == 1 and gwt == WIRE_LEN:       # data_points
                    points.append(_datapoint(gv))
    return {"name": name, "unit": unit, "points": points}


def decode_export_request(buf):
    """ExportMetricsServiceRequest -> flat list of metrics."""
    out = []
    for f, wt, v in _fields(buf):                     # resource_metrics
        if f != 1 or wt != WIRE_LEN:
            continue
        for rf, rwt, rv in _fields(v):                # scope_metrics
            if rf != 2 or rwt != WIRE_LEN:
                continue
            for sf, swt, sv in _fields(rv):           # metrics
                if sf == 2 and swt == WIRE_LEN:
                    m = _metric(sv)
                    if m["name"]:
                        out.append(m)
    return out


# ---------------------------------------------------------------- HTTP/2
# Just enough of RFC 7540 to accept one unary gRPC call per stream. We never
# initiate anything, so we only need to parse frames and reply.

PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
F_DATA, F_HEADERS, F_SETTINGS, F_PING, F_GOAWAY, F_WINDOW = 0, 1, 4, 6, 7, 8


def _frame(ftype, flags, sid, payload=b""):
    return struct.pack(">BHBBI", len(payload) >> 16, len(payload) & 0xFFFF,
                       ftype, flags, sid) + payload


# A pre-canned HPACK header block for the gRPC response. Building a real HPACK
# encoder is unnecessary: mextviewd only needs a valid 200 + grpc-status 0.
# Literal-without-indexing, new name, for each header.
def _lit(name, value):
    n, v = name.encode(), value.encode()
    return b"\x00" + bytes([len(n)]) + n + bytes([len(v)]) + v


RESP_HEADERS = (_lit(":status", "200")
                + _lit("content-type", "application/grpc"))
RESP_TRAILERS = _lit("grpc-status", "0")


class Sink(threading.Thread):
    def __init__(self, conn, on_metrics, quiet):
        super().__init__(daemon=True)
        self.conn = conn
        self.on_metrics = on_metrics
        self.quiet = quiet

    def run(self):
        c = self.conn
        try:
            buf = b""
            # client preface
            while len(buf) < len(PREFACE):
                d = c.recv(65536)
                if not d:
                    return
                buf += d
            if not buf.startswith(PREFACE):
                return
            buf = buf[len(PREFACE):]
            c.sendall(_frame(F_SETTINGS, 0, 0))            # our SETTINGS
            # generous connection window so we never have to manage flow control
            c.sendall(_frame(F_WINDOW, 0, 0, struct.pack(">I", 0x7FFF0000)))

            streams = {}
            while True:
                while len(buf) < 9:
                    d = c.recv(65536)
                    if not d:
                        return
                    buf += d
                hi, lo, ftype, flags, sid = struct.unpack(">BHBBI", buf[:9])
                ln = (hi << 16) | lo
                sid &= 0x7FFFFFFF
                while len(buf) < 9 + ln:
                    d = c.recv(65536)
                    if not d:
                        return
                    buf += d
                payload = buf[9:9 + ln]
                buf = buf[9 + ln:]

                if ftype == F_SETTINGS and not flags & 0x1:
                    c.sendall(_frame(F_SETTINGS, 0x1, 0))   # ACK
                elif ftype == F_PING and not flags & 0x1:
                    c.sendall(_frame(F_PING, 0x1, 0, payload))
                elif ftype == F_HEADERS:
                    streams.setdefault(sid, b"")
                elif ftype == F_DATA:
                    streams[sid] = streams.get(sid, b"") + payload
                    if flags & 0x1:                          # END_STREAM
                        body = streams.pop(sid, b"")
                        # gRPC length-prefixed message: 1 compressed flag + 4 len
                        if len(body) >= 5:
                            mlen = struct.unpack(">I", body[1:5])[0]
                            msg = body[5:5 + mlen]
                            try:
                                self.on_metrics(decode_export_request(msg))
                            except Exception as e:
                                if not self.quiet:
                                    print(f"decode error: {e}", file=sys.stderr)
                        c.sendall(_frame(F_HEADERS, 0x4, sid, RESP_HEADERS))
                        c.sendall(_frame(F_HEADERS, 0x5, sid, RESP_TRAILERS))
                elif ftype == F_GOAWAY:
                    return
        except (ConnectionResetError, BrokenPipeError, OSError):
            return
        finally:
            try:
                c.close()
            except OSError:
                pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=4317)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--out", default="/tmp/ramview.jsonl")
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()

    fh = open(a.out, "a", buffering=1)
    state = {"scrapes": 0, "metrics": 0}

    def on_metrics(metrics):
        state["scrapes"] += 1
        state["metrics"] += len(metrics)
        rec = {"t": time.time(), "metrics": metrics}
        fh.write(json.dumps(rec) + "\n")
        if not a.quiet and state["scrapes"] % 12 == 1:
            print(f"scrape {state['scrapes']}: {len(metrics)} metrics", flush=True)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((a.host, a.port))
    srv.listen(8)
    if not a.quiet:
        print(f"OTLP sink listening on {a.host}:{a.port} -> {a.out}", flush=True)
    try:
        while True:
            conn, _ = srv.accept()
            Sink(conn, on_metrics, a.quiet).start()
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()
        fh.close()


if __name__ == "__main__":
    main()
