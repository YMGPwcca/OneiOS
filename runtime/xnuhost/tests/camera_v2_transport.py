#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Offline Linux camera transport wire model and microbenchmark.

Usage:
  python3 runtime/xnuhost/tests/camera_v2_transport.py
  python3 runtime/xnuhost/tests/camera_v2_transport.py --bench --frames 80

Independent synthetic peers exercise the V2 wire contract using real AF_UNIX,
SCM_RIGHTS, a sealed read-only memfd mapping and fragmented/cumulative control
messages. Production Rust and guest tests must separately exercise their actual
implementations; this model does not instantiate HAL, Fig, vImage or MediaCodec.
The benchmark compares ring->private-staging->socket->guest staging (legacy)
with ring->shared-slot->descriptor+release (V2), not camera or encoded-video FPS.
No ADB, device, media, or nonstandard Python dependency is required.
"""

import argparse
import array
import contextlib
import fcntl
import mmap
import os
import queue
import select
import socket
import statistics
import struct
import threading
import time
import unittest

WIDTH, HEIGHT = 3840, 2160
FRAME_BYTES = WIDTH * HEIGHT * 3 // 2
SLOTS = 4
ORIGIN_NS = 1_000_000_000
OFFER, SHARED_FRAME = 4, 5
READY, RELEASE = 0x26, 0x27
OFFER_BODY = struct.Struct("<QII")
FRAME_BODY = struct.Struct("<QQIQ")
RELEASE_BODY = struct.Struct("<QQI")
# Linux UAPI values; Python builds can omit these fcntl exports.
F_ADD_SEALS = getattr(fcntl, "F_ADD_SEALS", 1033)
F_GET_SEALS = getattr(fcntl, "F_GET_SEALS", 1034)
SEALS = (
    getattr(fcntl, "F_SEAL_SHRINK", 0x02)
    | getattr(fcntl, "F_SEAL_GROW", 0x04)
    | getattr(fcntl, "F_SEAL_FUTURE_WRITE", 0x10)
    | getattr(fcntl, "F_SEAL_SEAL", 0x01)
)
TIMEOUT = 8.0


def slot_bytes(width, height):
    # The V2 offer carries byte size, not dimensions; derive the expected
    # size independently from the existing per-connection preview header.
    short, long = sorted((width, height))
    if short < 2 or short > 3072 or long > 4096 or (width | height) & 1:
        raise WireError("outside bounded packed-NV12 geometry")
    return width * height * 3 // 2


def pts(sequence, fps=60):
    return ORIGIN_NS + sequence * 1_000_000_000 // fps


def receive_into(sock, dest):
    with memoryview(dest) as view:
        offset = 0
        while offset < len(view):
            count = sock.recv_into(view[offset:])
            if not count:
                raise EOFError("partial frame")
            offset += count


def receive(sock, size):
    data = bytearray(size)
    receive_into(sock, data)
    return data


def ready(epoch):
    return struct.pack("<BBQ", READY, 8, epoch)


def release(epoch, seq, slot):
    return bytes((RELEASE, RELEASE_BODY.size)) + RELEASE_BODY.pack(epoch, seq, slot)


def make_source(frame_bytes=FRAME_BYTES):
    pattern = bytes(range(256))
    return bytearray((pattern * ((frame_bytes + len(pattern) - 1) // len(pattern)))[:frame_bytes])


def markers(size):
    y_bytes = size * 2 // 3
    return (0, y_bytes // 2, y_bytes - 8, y_bytes, size - 8)


def mark(source, seq):
    for offset in markers(len(source)):
        struct.pack_into("<Q", source, offset, seq)


def check_mark(view, seq):
    for offset in markers(len(view)):
        if struct.unpack_from("<Q", view, offset)[0] != seq:
            raise AssertionError(f"corrupt or overwritten frame {seq} at {offset}")


@contextlib.contextmanager
def pair(send_buffer=128 * 1024):
    host, client = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    with host, client:
        host.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, send_buffer)
        host.settimeout(TIMEOUT)
        client.settimeout(TIMEOUT)
        yield host, client


class WireError(ValueError):
    """Invalid control/descriptor; the peer must retire the connection."""


class ControlParser:
    """Reference parser for the READY/RELEASE subset of the V2 command stream."""
    def __init__(self):
        self.pending = bytearray()

    def feed(self, chunk):
        self.pending.extend(chunk)
        out = []
        while len(self.pending) >= 2:
            command, size = self.pending[:2]
            if {READY: 8, RELEASE: RELEASE_BODY.size}.get(command) != size:
                raise WireError("unknown command or invalid length")
            if len(self.pending) < 2 + size:
                break
            body = self.pending[2:2 + size]
            del self.pending[:2 + size]
            if command == READY:
                out.append((command, struct.unpack("<Q", body)))
            else:
                out.append((command, RELEASE_BODY.unpack(body)))
        return out


class Sender:
    """Reference slot owner. All writes and control handling are single-threaded."""
    def __init__(self, peer, epoch, width=WIDTH, height=HEIGHT, fps=60):
        self.peer, self.epoch, self.fps = peer, epoch, fps
        self.width, self.height = width, height
        self.slot_bytes = slot_bytes(width, height)
        self.parser = ControlParser()
        self.owned = {}
        self.is_ready = False
        self.declined = False
        self.retired = False
        self.max_owned = 0
        self.last_sequence = 0
        with contextlib.ExitStack() as resources:
            fd = os.memfd_create("camera-v2-test", os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
            resources.callback(os.close, fd)
            os.ftruncate(fd, SLOTS * self.slot_bytes)
            self.mapping = mmap.mmap(fd, SLOTS * self.slot_bytes, prot=mmap.PROT_READ | mmap.PROT_WRITE)
            resources.callback(self.mapping.close)
            fcntl.fcntl(fd, F_ADD_SEALS, SEALS)
            self.ro = os.open(f"/proc/self/fd/{fd}", os.O_RDONLY | os.O_CLOEXEC)
            resources.callback(os.close, self.ro)
            self.resources = resources.pop_all()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.resources.close()

    def offer(self):
        self.peer.sendall(struct.pack("<4I", self.width, self.height, self.width, self.height))
        rights = array.array("i", [self.ro])
        if self.peer.sendmsg([bytes((OFFER,))], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, rights)]) != 1:
            raise WireError("offer tag not transmitted atomically")
        self.peer.sendall(OFFER_BODY.pack(self.epoch, self.slot_bytes, SLOTS))
        self.control()
        if not self.is_ready and not self.declined:
            raise WireError("expected READY")
        return self.is_ready

    def control(self):
        while True:
            chunk = self.peer.recv(4096)
            if not chunk:
                raise EOFError("connection ended with outstanding leases")
            messages = self.parser.feed(chunk)
            if messages:
                break
        for command, body in messages:
            if command == READY and body == (0,) and not self.is_ready and not self.declined:
                self.declined = True
                self.retired = True
                continue
            if body[0] != self.epoch:
                raise WireError("stale arena epoch")
            if command == READY:
                if self.is_ready or self.owned or self.retired:
                    raise WireError("repeated READY")
                self.is_ready = True
            else:
                _, seq, slot = body
                if self.owned.get(slot) != seq:
                    raise WireError("unknown/stale/duplicate RELEASE")
                del self.owned[slot]

    def publish(self, payload, seq, timings=None):
        if not self.is_ready or self.retired or seq <= self.last_sequence:
            raise WireError("invalid frame after retirement or sequence regression")
        if len(payload) != self.slot_bytes:
            raise WireError("not an exact NV12 frame")
        start = time.perf_counter_ns()
        while len(self.owned) == SLOTS:
            self.control()
        slot = next(slot for slot in range(SLOTS) if slot not in self.owned)
        self.owned[slot] = self.last_sequence = seq
        self.max_owned = max(self.max_owned, len(self.owned))
        before = time.perf_counter_ns()
        offset = slot * self.slot_bytes
        self.mapping[offset:offset + self.slot_bytes] = payload
        filled = time.perf_counter_ns()
        self.peer.sendall(bytes((SHARED_FRAME,)) + FRAME_BODY.pack(self.epoch, seq, slot, pts(seq, self.fps)))
        sent = time.perf_counter_ns()
        if timings is not None:
            timings.append((before - start, filled - before, sent - filled))
        return slot

    def drain(self):
        while self.owned:
            self.control()


class Receiver:
    """Independent read-only arena mapping, validating dimensions and descriptors."""
    def __init__(self, peer, fps=60):
        self.peer, self.fps = peer, fps
        self.last_sequence = 0
        self.held = {}
        self.width, self.height, _, _ = struct.unpack("<4I", receive(peer, 16))
        self.slot_bytes = slot_bytes(self.width, self.height)
        itemsize = array.array("i").itemsize
        fds = array.array("i")
        msg, ancillary, flags, _ = peer.recvmsg(1, socket.CMSG_SPACE(itemsize))
        for level, kind, data in ancillary:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                fds.frombytes(data[:len(data) // itemsize * itemsize])
        try:
            if flags & (socket.MSG_CTRUNC | socket.MSG_TRUNC) or msg != bytes((OFFER,)) or len(fds) != 1:
                raise WireError("bad ancillary offer")
            self.epoch, frame_bytes, slots = OFFER_BODY.unpack(receive(peer, OFFER_BODY.size))
            if not self.epoch or (frame_bytes, slots) != (self.slot_bytes, SLOTS):
                raise WireError("invalid arena contract")
            fd = fds[0]
            if fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE != os.O_RDONLY:
                raise WireError("descriptor is not read-only")
            if os.fstat(fd).st_size != self.slot_bytes * SLOTS or fcntl.fcntl(fd, F_GET_SEALS) & SEALS != SEALS:
                raise WireError("arena is mutable-sized or unsealed")
            # The guest must not be able to write into the host's slot.
            try:
                with mmap.mmap(fd, self.slot_bytes * SLOTS, prot=mmap.PROT_WRITE):
                    pass
            except PermissionError:
                pass
            else:
                raise WireError("arena permits guest write mapping")
            self.mapping = mmap.mmap(fd, self.slot_bytes * SLOTS, prot=mmap.PROT_READ)
        finally:
            for fd in fds:
                os.close(fd)
        # Deliberately fragment READY.
        ack = ready(self.epoch)
        peer.sendall(ack[:1])
        peer.sendall(ack[1:4])
        peer.sendall(ack[4:])

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.mapping.close()

    def frame(self):
        if receive(self.peer, 1) != bytes((SHARED_FRAME,)):
            raise WireError("bad frame tag")
        epoch, seq, slot, timestamp = FRAME_BODY.unpack(receive(self.peer, FRAME_BODY.size))
        if epoch != self.epoch or not 0 <= slot < SLOTS or slot in self.held or seq <= self.last_sequence:
            raise WireError("stale, duplicate, or out-of-range frame descriptor")
        if timestamp != pts(seq, self.fps):
            raise WireError("sensor PTS not preserved")
        self.last_sequence = seq
        self.held[slot] = seq
        return seq, slot

    def view(self, slot):
        if slot not in self.held:
            raise WireError("reading an unowned slot")
        return memoryview(self.mapping)[slot * self.slot_bytes:(slot + 1) * self.slot_bytes]

    def release_bytes(self, slot):
        # Consumer acknowledges only after its last access, and may not read
        # again. The host has sole responsibility for future slot reuse.
        return release(self.epoch, self.held.pop(slot), slot)

    def ack(self, slot):
        self.peer.sendall(self.release_bytes(slot))


@contextlib.contextmanager
def worker(peer, action):
    """Make exceptions from the producer observable, and wake both peers on error."""
    errors = queue.Queue()

    def target():
        try:
            action()
        except BaseException as exc:
            errors.put(exc)
        finally:
            with contextlib.suppress(OSError):
                peer.shutdown(socket.SHUT_RDWR)

    thread = threading.Thread(target=target, daemon=True)
    thread.start()
    try:
        yield errors
    finally:
        thread.join(TIMEOUT)
        if thread.is_alive():
            with contextlib.suppress(OSError):
                peer.shutdown(socket.SHUT_RDWR)
            thread.join(2)
            if thread.is_alive():
                raise AssertionError("transport did not terminate after EOF")


def exact(view, seq):
    expected = make_source(len(view))
    mark(expected, seq)
    # Use bytes equality for full-frame validation, including both planes.
    if bytes(view) != expected:
        raise AssertionError(f"full-frame mismatch: {seq}")


class WireTests(unittest.TestCase):
    def test_control_parser_every_split_and_invalid_length(self):
        frames = ready(21) + release(21, 3, 0) + release(21, 4, 1)
        expected = [(READY, (21,)), (RELEASE, (21, 3, 0)), (RELEASE, (21, 4, 1))]
        for split in range(len(frames) + 1):
            parser = ControlParser()
            self.assertEqual(parser.feed(frames[:split]) + parser.feed(frames[split:]), expected)
            self.assertFalse(parser.pending)
        for invalid in (bytes((READY, 7)), bytes((RELEASE, 19)), bytes((0x28, 1))):
            with self.assertRaises(WireError):
                ControlParser().feed(invalid)

    def test_full_frame_partial_and_coalesced_ack_bounded_reuse(self):
        with pair() as (host, client):
            owned = []
            source = make_source()

            def produce():
                with Sender(host, 31) as sender:
                    sender.offer()
                    for seq in range(1, 8):
                        mark(source, seq)
                        sender.publish(source, seq)
                    sender.drain()
                    owned.append(sender.max_owned)

            with worker(host, produce) as errors, Receiver(client) as consumer:
                # Exhaust the entire arena and retain both planes of all slots.
                slots = [consumer.frame()[1] for _ in range(SLOTS)]
                self.assertEqual(len(set(slots)), SLOTS)
                for seq, slot in enumerate(slots, 1):
                    with consumer.view(slot) as view:
                        exact(view, seq)
                self.assertFalse(select.select([client], [], [], 0.05)[0])
                # An incomplete release is NOT permission to overwrite a slot.
                ack = consumer.release_bytes(slots[0])
                client.sendall(ack[:11])
                self.assertFalse(select.select([client], [], [], 0.05)[0])
                # Test-side inspection of the backing mapping: even the locally
                # released slot is still immutable until the complete ACK reaches host.
                offset = slots[0] * FRAME_BYTES
                exact(consumer.mapping[offset:offset + FRAME_BYTES], 1)
                for seq, slot in enumerate(slots[1:], 2):
                    with consumer.view(slot) as view:
                        exact(view, seq)
                client.sendall(ack[11:])
                seq, slot = consumer.frame()
                self.assertEqual((seq, slot), (5, slots[0]))
                with consumer.view(slot) as view:
                    exact(view, 5)
                # Two cumulative release messages in one AF_UNIX write.
                client.sendall(consumer.release_bytes(slots[1]) + consumer.release_bytes(slots[2]))
                recalled = set()
                for seq_expect in (6, 7):
                    seq, slot = consumer.frame()
                    self.assertEqual(seq, seq_expect)
                    recalled.add(slot)
                    with consumer.view(slot) as view:
                        exact(view, seq)
                self.assertEqual(recalled, set(slots[1:3]))
                with consumer.view(slots[3]) as view:
                    exact(view, 4)
                for slot in list(consumer.held):
                    consumer.ack(slot)
            self.assertTrue(errors.empty(), f"producer failed: {list(errors.queue)}")
            self.assertEqual(owned, [SLOTS])

    def test_retire_legacy_arena_and_drain_old_lease(self):
        """After retiring shared delivery, no old slot gets reused; raw
        frames can resume at the unchanged dimensions on the same connection."""
        with pair() as (host, client):
            source = make_source()

            def produce():
                with Sender(host, 32) as sender:
                    sender.offer()
                    mark(source, 1)
                    sender.publish(source, 1)
                    sender.retired = True
                    mark(source, 2)
                    host.sendall(bytes((0,)) + struct.pack("<Q", pts(2)))
                    host.sendall(source)
                    sender.drain()
                    self.assertEqual(sender.last_sequence, 1)

            with worker(host, produce) as errors, Receiver(client) as consumer:
                first, slot = consumer.frame()
                self.assertEqual(first, 1)
                self.assertEqual(receive(client, 1), b"\0")
                self.assertEqual(struct.unpack("<Q", receive(client, 8))[0], pts(2))
                exact(receive(client, FRAME_BYTES), 2)
                with consumer.view(slot) as view:
                    exact(view, 1)
                consumer.ack(slot)
            self.assertTrue(errors.empty(), f"producer failed: {list(errors.queue)}")

    def test_dynamic_offer_uses_negotiated_frame_and_keeps_sensor_timing(self):
        # Roles select a camera on the host; roles do NOT appear in the V2
        # frame descriptor. Test the observable contract, not fake HAL roles.
        # Includes front/portrait-oriented and 4:3 Photo-preview geometries.
        modes = ((640, 480, 30), (1280, 720, 120), (1920, 1080, 24),
                 (1920, 1080, 25), (1920, 1080, 60), (1080, 1920, 30),
                 (3840, 2160, 24), (3840, 2160, 30), (3840, 2160, 60),
                 (4000, 3000, 30), (3072, 4096, 30))
        for epoch, (w, h, fps) in enumerate(modes, 1000):
            with self.subTest(width=w, height=h, fps=fps), pair() as (host, client):
                def produce():
                    source = make_source(slot_bytes(w, h))
                    with Sender(host, epoch, w, h, fps) as sender:
                        self.assertTrue(sender.offer())
                        for seq in (1, 2):
                            mark(source, seq)
                            sender.publish(source, seq)
                        sender.drain()

                with worker(host, produce) as errors, Receiver(client, fps) as consumer:
                    self.assertEqual((consumer.width, consumer.height), (w, h))
                    self.assertEqual(len(consumer.mapping), 4 * (w * h * 3 // 2))
                    held = [consumer.frame() for _ in range(2)]
                    for seq, slot in reversed(held):
                        with consumer.view(slot) as view:
                            self.assertEqual(len(view), w * h * 3 // 2)
                            exact(view, seq)
                        consumer.ack(slot)
                if not errors.empty():
                    raise errors.get_nowait()

    def test_header_rejects_unaligned_or_excessive_geometry(self):
        for width, height in ((0, 1080), (1920, 0), (1279, 720), (1280, 719),
                              (4098, 2), (3200, 3200), (2**32 - 2, 2**32 - 2)):
            with self.subTest(width=width, height=height), pair() as (host, client):
                host.sendall(struct.pack("<4I", width, height, 1920, 1080))
                with self.assertRaisesRegex(WireError, "bounded packed-NV12"):
                    Receiver(client)

    def test_offer_size_must_match_negotiated_preview_not_still(self):
        with pair() as (host, client), Sender(host, 920, 1920, 1080) as sender:
            # The FD and its size are valid for 1080p, but only the still
            # channel is 1080p. The realtime stream header says 720p.
            host.sendall(struct.pack("<4I", 1280, 720, 1920, 1080))
            host.sendmsg([bytes((OFFER,))], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [sender.ro]))])
            host.sendall(OFFER_BODY.pack(sender.epoch, sender.slot_bytes, SLOTS))
            with self.assertRaisesRegex(WireError, "invalid arena contract"):
                Receiver(client)

    def test_valid_offer_decline_keeps_raw_frame_boundaries(self):
        with pair() as (host, client):
            w, h = 640, 480
            source = make_source(slot_bytes(w, h))
            mark(source, 1)

            def produce():
                with Sender(host, 921, w, h) as sender:
                    self.assertFalse(sender.offer())
                    with self.assertRaises(WireError):
                        sender.publish(source, 1)
                    host.sendall(bytes((0,)) + struct.pack("<Q", pts(1)) + source)

            with worker(host, produce) as errors:
                self.assertEqual(receive(client, 16), struct.pack("<4I", w, h, w, h))
                msg, metadata, flags, _ = client.recvmsg(1, socket.CMSG_SPACE(array.array("i").itemsize))
                self.assertFalse(flags & (socket.MSG_CTRUNC | socket.MSG_TRUNC))
                self.assertEqual(msg, bytes((OFFER,)))
                [(level, kind, payload)] = metadata
                self.assertEqual((level, kind), (socket.SOL_SOCKET, socket.SCM_RIGHTS))
                fds = array.array("i", payload)
                try:
                    self.assertEqual(len(fds), 1)
                    self.assertEqual(os.fstat(fds[0]).st_size, SLOTS * len(source))
                    self.assertEqual(OFFER_BODY.unpack(receive(client, OFFER_BODY.size)), (921, len(source), SLOTS))
                finally:
                    for fd in fds:
                        os.close(fd)
                client.sendall(ready(0))
                self.assertEqual(receive(client, 9), bytes((0,)) + struct.pack("<Q", pts(1)))
                self.assertEqual(receive(client, len(source)), source)
            if not errors.empty():
                raise errors.get_nowait()

    def test_eof_retires_arena_even_with_held_slots(self):
        with pair() as (host, client):
            source = make_source()

            def produce():
                with Sender(host, 33) as sender:
                    sender.offer()
                    for seq in range(1, SLOTS + 2):
                        mark(source, seq)
                        sender.publish(source, seq)

            with worker(host, produce) as errors, Receiver(client) as consumer:
                for _ in range(SLOTS):
                    consumer.frame()
                client.shutdown(socket.SHUT_RDWR)
            self.assertFalse(errors.empty())
            self.assertIsInstance(errors.get_nowait(), EOFError)

    def test_reject_old_epoch_and_duplicate_sequence_after_restart(self):
        for bad_epoch, bad_seq in ((33, 1), (34, 0), (34, 99)):
            with self.subTest(epoch=bad_epoch, sequence=bad_seq), pair() as (host, client):
                source = make_source()

                def produce():
                    with Sender(host, 34) as sender:
                        sender.offer()
                        mark(source, 1)
                        sender.publish(source, 1)
                        sender.drain()

                with worker(host, produce) as errors, Receiver(client) as consumer:
                    _, slot = consumer.frame()
                    client.sendall(release(bad_epoch, bad_seq, slot))
                self.assertFalse(errors.empty())
                self.assertIsInstance(errors.get_nowait(), WireError)

    def test_released_slot_new_seq_not_freed_by_stale_duplicate(self):
        with pair() as (host, client):
            source = make_source()

            def produce():
                with Sender(host, 35) as sender:
                    sender.offer()
                    for seq in range(1, SLOTS + 2):
                        mark(source, seq)
                        sender.publish(source, seq)
                    sender.drain()

            with worker(host, produce) as errors, Receiver(client) as consumer:
                first, oldest = consumer.frame()
                for _ in range(SLOTS - 1):
                    consumer.frame()
                client.sendall(consumer.release_bytes(oldest))
                seq, slot = consumer.frame()
                self.assertEqual((seq, slot), (SLOTS + 1, oldest))
                client.sendall(release(consumer.epoch, first, oldest))
            self.assertFalse(errors.empty())
            self.assertIsInstance(errors.get_nowait(), WireError)


def time_stat(values):
    # milliseconds, nearest-rank p95
    ordered = sorted(v / 1e6 for v in values)
    return round(statistics.median(ordered), 3), round(ordered[(len(ordered) * 95 + 99) // 100 - 1], 3)


def benchmark(mode, frames, socket_bytes):
    warm = 8
    timings = []
    consume_times = []
    source = make_source()
    with pair(socket_bytes) as (host, client):
        end = []

        def produce():
            if mode == "shared":
                with Sender(host, 100) as sender:
                    sender.offer()
                    for seq in range(1, frames + warm + 1):
                        mark(source, seq)
                        sender.publish(source, seq, timings)
                    sender.drain()
            else:
                # Equivalent ring->staging copy (no transform), then legacy
                # tag/PTS/NV12 bytes. Guest receives into its existing staging.
                staging = bytearray(FRAME_BYTES)
                host.sendall(struct.pack("<4I", WIDTH, HEIGHT, WIDTH, HEIGHT))
                for seq in range(1, frames + warm + 1):
                    mark(source, seq)
                    start = time.perf_counter_ns()
                    staging[:] = source
                    filled = time.perf_counter_ns()
                    host.sendall(bytes((0,)) + struct.pack("<Q", pts(seq)))
                    host.sendall(staging)
                    timings.append((0, filled - start, time.perf_counter_ns() - filled))
            end.append(time.perf_counter())

        with worker(host, produce) as errors:
            with contextlib.ExitStack() as resources:
                if mode == "shared":
                    receiver = resources.enter_context(Receiver(client))
                else:
                    if struct.unpack("<4I", receive(client, 16)) != (WIDTH, HEIGHT, WIDTH, HEIGHT):
                        raise WireError("legacy dimensions")
                    guest = bytearray(FRAME_BYTES)
                for seq in range(1, frames + warm + 1):
                    if seq == warm + 1:
                        start = time.perf_counter()
                    read_start = time.perf_counter_ns()
                    if mode == "shared":
                        observed, slot = receiver.frame()
                        if observed != seq:
                            raise WireError("missing or reordered frame")
                        with receiver.view(slot) as view:
                            check_mark(view, seq)
                        receiver.ack(slot)
                    else:
                        if receive(client, 1) != b"\0" or struct.unpack("<Q", receive(client, 8))[0] != pts(seq):
                            raise WireError("bad legacy frame header")
                        receive_into(client, guest)
                        check_mark(guest, seq)
                    consume_times.append(time.perf_counter_ns() - read_start)
                guest_end = time.perf_counter()
        if not errors.empty():
            raise errors.get_nowait()
    wall = max(end[0], guest_end) - start  # drain every final outstanding lease
    selected = timings[warm:]
    print(
        f"{mode:6} synthetic={frames / wall:7.1f} frames/s "
        f"ring-copy p50/p95={time_stat([t[1] for t in selected])}ms "
        f"write p50/p95={time_stat([t[2] for t in selected])}ms "
        f"ack wait p50/p95={time_stat([t[0] for t in selected])}ms "
        f"receive+consume p50/p95={time_stat(consume_times[warm:])}ms "
        f"pixel bytes on wire={frames * FRAME_BYTES if mode == 'legacy' else 0}",
        flush=True,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bench", action="store_true", help="also run ABBA synthetic transfer benchmark")
    parser.add_argument("--frames", type=int, default=80)
    parser.add_argument("--socket-bytes", type=int, default=128 * 1024)
    args = parser.parse_args()
    if args.frames <= 0 or args.socket_bytes <= 0:
        parser.error("positive frames and socket-bytes required")
    if not all(hasattr(os, name) for name in ("memfd_create", "MFD_ALLOW_SEALING")):
        parser.error("Linux memfd and FUTURE_WRITE seals required")
    result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(WireTests))
    if not result.wasSuccessful():
        return 1
    if args.bench:
        print("ABBA transport microbenchmark, no HAL/Fig/encoder; do not interpret as device FPS.", flush=True)
        for mode in ("legacy", "shared", "shared", "legacy"):
            benchmark(mode, args.frames, args.socket_bytes)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
