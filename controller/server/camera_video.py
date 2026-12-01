"""Bounded single-track H.264 fragmented-MP4 reader; no I/O or decoding.

Supported producer contract: avc1, empty_moov, default_base_moof, no edit list,
one contiguous trun/mdat per fragment. See FFmpeg movenc.c mov_write_tfhd_tag,
mov_write_tfdt_tag and mov_write_trun_tag. DTS/PTS/durations come from those
boxes, never a guessed frame rate or receipt time. This is not a general MP4
reader. Unsupported/encrypted/multitrack streams fail closed.

The provider owns source/session identity, received-time freshness, and the
bounded GOP retention policy. On parser error or codec change it must retire the
media epoch; a new parser requires a new init and IDR. No bytes are persisted.
"""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
import struct


class VideoError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


@dataclass(frozen=True)
class VideoLimits:
    chunk_bytes: int = 256 * 1024
    init_bytes: int = 256 * 1024
    moof_bytes: int = 256 * 1024
    fragment_bytes: int = 4 * 1024 * 1024
    sample_bytes: int = 1024 * 1024
    parameter_set_bytes: int = 4096
    samples: int = 240
    nal_units: int = 256
    fragment_seconds: int = 4
    width: int = 1920
    height: int = 1080

    def __post_init__(self):
        maxima = (256 * 1024, 256 * 1024, 256 * 1024, 4 * 1024 * 1024,
                  1024 * 1024, 4096, 240, 256, 4, 1920, 1080)
        if any(type(v) is not int or not 0 < v <= maximum for v, maximum in zip(self.__dict__.values(), maxima)):
            raise ValueError("bounded_video_limits_required")


@dataclass(frozen=True)
class AVCConfiguration:
    track_id: int
    timescale: int
    width: int
    height: int
    nal_length_size: int
    sps: tuple[bytes, ...]
    pps: tuple[bytes, ...]
    configuration_id: str
    # PPS IDs are retained to reject slices referencing an unconfigured set.
    pps_ids: frozenset[int]


@dataclass(frozen=True)
class VideoSample:
    sequence: int
    dts: int
    pts: int
    duration: int
    keyframe: bool
    avcc: bytes


@dataclass(frozen=True)
class VideoFragment:
    sequence: int  # Actual mfhd sequence number.
    configuration: AVCConfiguration
    samples: tuple[VideoSample, ...]

    @property
    def end_dts(self):
        return self.samples[-1].dts + self.samples[-1].duration


@dataclass(frozen=True)
class VideoBatch:
    configuration: AVCConfiguration
    first_fragment: int
    last_fragment: int
    samples: tuple[VideoSample, ...]

    @classmethod
    def from_fragments(cls, fragments, *, limits=VideoLimits()):
        """Combine contiguous parsed fragments without dropping dependencies.

        A continuation batch need not begin with an IDR. A newly joined or
        resynchronizing decoder MUST start at an IDR supplied by its provider.
        """
        if type(fragments) is not tuple or not 1 <= len(fragments) <= limits.samples:
            raise VideoError("camera_video_batch_invalid")
        config, samples, previous = fragments[0].configuration, [], None
        total = 0
        for fragment in fragments:
            if (type(fragment) is not VideoFragment or fragment.configuration != config or not fragment.samples or
                    (previous is not None and (fragment.sequence != previous.sequence + 1 or
                     fragment.samples[0].dts != previous.end_dts or fragment.samples[0].sequence != previous.samples[-1].sequence + 1))):
                raise VideoError("camera_video_batch_gap")
            total += sum(len(s.avcc) for s in fragment.samples)
            samples.extend(fragment.samples)
            if total > limits.fragment_bytes or len(samples) > limits.samples:
                raise VideoError("camera_video_limit")
            previous = fragment
        if previous.end_dts - samples[0].dts > config.timescale * limits.fragment_seconds:
            raise VideoError("camera_video_limit")
        return cls(config, fragments[0].sequence, fragments[-1].sequence, tuple(samples))


def _fail(code="camera_video_invalid"):
    raise VideoError(code)


def _u(data, offset, count=4, signed=False):
    if offset < 0 or offset + count > len(data):
        _fail()
    return int.from_bytes(data[offset:offset + count], "big", signed=signed)


def _full(data, versions=(0,), flags=0):
    if len(data) < 4 or data[0] not in versions or _u(data, 1, 3) & ~flags:
        _fail("camera_video_unsupported")
    return data[0], _u(data, 1, 3)


def _boxes(data, allowed):
    result, offset = {}, 0
    while offset < len(data):
        if len(result) >= 32 or offset + 8 > len(data):
            _fail()
        size, name = _u(data, offset), bytes(data[offset + 4:offset + 8])
        header = 8
        if size == 1:
            size, header = _u(data, offset + 8, 8), 16
        if size < header or offset + size > len(data) or name not in allowed or name in result:
            _fail("camera_video_unsupported" if name not in allowed else "camera_video_invalid")
        result[name] = bytes(data[offset + header:offset + size])
        offset += size
    return result


def _need(boxes, name):
    if name not in boxes:
        _fail()
    return boxes[name]


class _Bits:
    def __init__(self, nal, expected_type):
        if len(nal) < 2 or nal[0] & 0x80 or nal[0] & 31 != expected_type:
            _fail("camera_video_parameter_set_invalid")
        self.data = bytearray()
        zeros, index = 0, 1
        while index < len(nal):
            value = nal[index]
            if zeros >= 2 and value == 3:
                if index + 1 >= len(nal) or nal[index + 1] > 3:
                    _fail("camera_video_parameter_set_invalid")
                zeros = 0
                index += 1
                continue
            if zeros >= 2 and value < 3:
                _fail("camera_video_parameter_set_invalid")
            self.data.append(value)
            zeros = zeros + 1 if value == 0 else 0
            index += 1
        self.position = 0

    def read(self, count=1):
        if count < 0 or self.position + count > len(self.data) * 8:
            _fail("camera_video_parameter_set_invalid")
        value = 0
        for _ in range(count):
            value = (value << 1) | ((self.data[self.position // 8] >> (7 - self.position % 8)) & 1)
            self.position += 1
        return value

    def ue(self, maximum=2**31 - 1):
        zeros = 0
        while self.read() == 0:
            zeros += 1
            if zeros > 31:
                _fail("camera_video_parameter_set_invalid")
        value = (1 << zeros) - 1 + self.read(zeros)
        if value > maximum:
            _fail("camera_video_parameter_set_invalid")
        return value

    def se(self, minimum=-2**30, maximum=2**30):
        raw = self.ue()
        value = (raw + 1) // 2 if raw & 1 else -(raw // 2)
        if not minimum <= value <= maximum:
            _fail("camera_video_parameter_set_invalid")
        return value

    def trailing(self):
        position = self.position
        try:
            if not self.read():
                return False
            return all(self.read() == 0 for _ in range(len(self.data) * 8 - self.position))
        finally:
            self.position = position

    def finish(self):
        if not self.trailing():
            _fail("camera_video_parameter_set_invalid")


def _scaling(bits, count):
    last = next_value = 8
    for _ in range(count):
        if next_value:
            next_value = (last + bits.se(-128, 127) + 256) % 256
        last = next_value or last


def _hrd(bits):
    count = bits.ue(31) + 1
    bits.read(8)
    for _ in range(count):
        bits.ue(); bits.ue(); bits.read()
    bits.read(20)


def _vui(bits):
    if bits.read():
        aspect = bits.read(8)
        if aspect == 255 and (bits.read(16) == 0 or bits.read(16) == 0):
            _fail("camera_video_parameter_set_invalid")
    if bits.read(): bits.read()
    if bits.read():
        bits.read(4)
        if bits.read(): bits.read(24)
    if bits.read(): bits.ue(5); bits.ue(5)
    if bits.read():
        if bits.read(32) == 0 or bits.read(32) == 0:
            _fail("camera_video_parameter_set_invalid")
        bits.read()
    nal_hrd = bits.read()
    if nal_hrd: _hrd(bits)
    vcl_hrd = bits.read()
    if vcl_hrd: _hrd(bits)
    if nal_hrd or vcl_hrd: bits.read()
    bits.read()
    if bits.read():
        bits.read()
        for _ in range(6): bits.ue(16)


def _sps(nal, limits):
    bits = _Bits(nal, 7)
    profile, constraints, level = bits.read(8), bits.read(8), bits.read(8)
    if not nal[0] & 0x60 or profile not in (66, 77, 100) or constraints & 3 or not 10 <= level <= 52:
        _fail("camera_video_codec_unsupported")
    identity = bits.ue(31)
    if profile == 100:
        if bits.ue(3) != 1 or bits.ue(6) != 0 or bits.ue(6) != 0 or bits.read():
            _fail("camera_video_codec_unsupported")
        if bits.read():
            for index in range(8):
                if bits.read(): _scaling(bits, 16 if index < 6 else 64)
    bits.ue(12)
    order = bits.ue(2)
    if order == 0: bits.ue(12)
    elif order == 1:
        bits.read(); bits.se(); bits.se()
        for _ in range(bits.ue(255)): bits.se()
    bits.ue(16); bits.read()
    width, height = (bits.ue((limits.width + 15) // 16 - 1) + 1) * 16, (bits.ue((limits.height + 15) // 16 - 1) + 1) * 16
    if bits.read() != 1:
        _fail("camera_video_codec_unsupported")  # Progressive frames only.
    bits.read()
    if bits.read():
        left, right, top, bottom = (bits.ue(8191) for _ in range(4))
        width -= 2 * (left + right); height -= 2 * (top + bottom)
    if not 0 < width <= limits.width or not 0 < height <= limits.height:
        _fail("camera_video_dimensions")
    if bits.read(): _vui(bits)
    bits.finish()
    return identity, width, height, profile, constraints, level


def _pps(nal, sps):
    bits = _Bits(nal, 8)
    if not nal[0] & 0x60:
        _fail("camera_video_parameter_set_invalid")
    identity, parent = bits.ue(255), bits.ue(31)
    if parent not in sps:
        _fail("camera_video_parameter_set_invalid")
    entropy = bits.read(); bits.read()
    if bits.ue(7) != 0 or (sps[parent][3] == 66 and entropy):
        _fail("camera_video_codec_unsupported")
    bits.ue(31); bits.ue(31); bits.read()
    if bits.read(2) == 3: _fail("camera_video_parameter_set_invalid")
    bits.se(-26, 25); bits.se(-26, 25); bits.se(-12, 12)
    bits.read(3)
    if not bits.trailing():
        transform = bits.read()
        if transform and sps[parent][3] != 100:
            _fail("camera_video_codec_unsupported")
        if bits.read():
            for index in range(6 + 2 * transform):
                if bits.read(): _scaling(bits, 16 if index < 6 else 64)
        bits.se(-12, 12)
    bits.finish()
    return identity


def _avcc(data, track, scale, width, height, limits):
    if len(data) < 7 or data[0] != 1 or data[4] & 0xfc != 0xfc or data[5] & 0xe0 != 0xe0:
        _fail("camera_video_parameter_set_invalid")
    length = (data[4] & 3) + 1
    if length not in (1, 2, 4): _fail("camera_video_codec_unsupported")
    offset, sets = 6, []
    for count in (data[5] & 31, None):
        if count is None:
            count = _u(data, offset, 1); offset += 1
        if not 1 <= count <= 8: _fail("camera_video_limit")
        group = []
        for _ in range(count):
            size = _u(data, offset, 2); offset += 2
            if not 1 <= size <= limits.parameter_set_bytes or offset + size > len(data):
                _fail("camera_video_parameter_set_invalid")
            group.append(data[offset:offset + size]); offset += size
        sets.append(tuple(group))
    sps, pps = sets
    parsed = [_sps(nal, limits) for nal in sps]
    by_id = {value[0]: value for value in parsed}
    if len(by_id) != len(sps) or any(value[1:] != (width, height, data[1], data[2], data[3]) for value in parsed):
        _fail("camera_video_parameter_set_invalid")
    pps_ids = frozenset(_pps(nal, by_id) for nal in pps)
    if len(pps_ids) != len(pps): _fail("camera_video_parameter_set_invalid")
    if offset != len(data):
        # High-profile avcC extension; 8-bit 4:2:0, no SPS extension sets.
        if data[1] != 100 or data[offset:] != b"\xfd\xf8\xf8\x00":
            _fail("camera_video_codec_unsupported")
    digest = hashlib.sha256(struct.pack(">IIHH", track, scale, width, height) + data).hexdigest()
    return AVCConfiguration(track, scale, width, height, length, sps, pps, digest, pps_ids)


def _initialization(data, limits):
    moov = _boxes(data, {b"mvhd", b"trak", b"mvex", b"udta"})
    _full(_need(moov, b"mvhd"), (0, 1))
    trak = _boxes(_need(moov, b"trak"), {b"tkhd", b"mdia"})
    tkhd = _need(trak, b"tkhd")
    version, _ = _full(tkhd, (0, 1), flags=7)
    if len(tkhd) != (84 if version == 0 else 96): _fail()
    track = _u(tkhd, 12 if version == 0 else 20)
    if not track: _fail()
    mdia = _boxes(_need(trak, b"mdia"), {b"mdhd", b"hdlr", b"minf"})
    mdhd = _need(mdia, b"mdhd")
    version, _ = _full(mdhd, (0, 1))
    if len(mdhd) != (24 if version == 0 else 36): _fail()
    scale = _u(mdhd, 12 if version == 0 else 20)
    if not 1 <= scale <= 1_000_000: _fail("camera_video_timescale_invalid")
    hdlr = _need(mdia, b"hdlr"); _full(hdlr)
    if len(hdlr) < 24 or hdlr[8:12] != b"vide": _fail("camera_video_codec_unsupported")
    minf = _boxes(_need(mdia, b"minf"), {b"vmhd", b"dinf", b"stbl"})
    vmhd = _need(minf, b"vmhd"); _full(vmhd, flags=1)
    if len(vmhd) != 12: _fail()
    dinf = _boxes(_need(minf, b"dinf"), {b"dref"})
    dref = _need(dinf, b"dref"); _full(dref)
    if _u(dref, 4) != 1: _fail("camera_video_unsupported")
    url = _need(_boxes(dref[8:], {b"url "}), b"url ")
    if url != b"\x00\x00\x00\x01": _fail("camera_video_external_reference")
    stbl = _boxes(_need(minf, b"stbl"), {b"stsd", b"stts", b"stsc", b"stsz", b"stco", b"co64", b"stss"})
    for name, payload in stbl.items():
        if name == b"stsd": continue
        _full(payload)
        if payload != (b"\0" * (12 if name == b"stsz" else 8)):
            _fail("camera_video_nonempty_initialization")
    stsd = _need(stbl, b"stsd"); _full(stsd)
    if _u(stsd, 4) != 1: _fail("camera_video_multitrack")
    avc1 = _need(_boxes(stsd[8:], {b"avc1"}), b"avc1")
    if len(avc1) < 78 or avc1[:6] != bytes(6) or _u(avc1, 6, 2) != 1:
        _fail()
    width, height = _u(avc1, 24, 2), _u(avc1, 26, 2)
    if not 1 <= width <= limits.width or not 1 <= height <= limits.height:
        _fail("camera_video_dimensions")
    children = _boxes(avc1[78:], {b"avcC", b"pasp", b"btrt", b"colr"})
    config = _avcc(_need(children, b"avcC"), track, scale, width, height, limits)
    trex = _need(_boxes(_need(moov, b"mvex"), {b"trex"}), b"trex"); _full(trex)
    if len(trex) != 24 or _u(trex, 4) != track or _u(trex, 8) != 1:
        _fail("camera_video_multitrack")
    return config, (_u(trex, 12), _u(trex, 16), _u(trex, 20))


def _sample_flags(value):
    if value & 0xf0000000 or any((value >> shift) & 3 == 3 for shift in (26, 24, 22, 20)):
        _fail("camera_video_sample_flags_invalid")
    return value


def _fragment(data, size, config, defaults, limits):
    moof = _boxes(data, {b"mfhd", b"traf"})
    mfhd = _need(moof, b"mfhd"); _full(mfhd)
    if len(mfhd) != 8 or not _u(mfhd, 4): _fail()
    sequence = _u(mfhd, 4)
    traf = _boxes(_need(moof, b"traf"), {b"tfhd", b"tfdt", b"trun"})
    tfhd = _need(traf, b"tfhd")
    _, flags = _full(tfhd, flags=0x02003a)
    if not flags & 0x020000 or _u(tfhd, 4) != config.track_id:
        _fail("camera_video_fragment_target_invalid")
    offset, values = 8, list(defaults)
    if flags & 2:
        if _u(tfhd, offset) != 1: _fail("camera_video_codec_changed")
        offset += 4
    for index, flag in enumerate((8, 16, 32)):
        if flags & flag: values[index] = _u(tfhd, offset); offset += 4
    if offset != len(tfhd): _fail()
    tfdt = _need(traf, b"tfdt")
    version, _ = _full(tfdt, (0, 1))
    if len(tfdt) != (8 if version == 0 else 12): _fail()
    dts = _u(tfdt, 4, 4 if version == 0 else 8)
    if dts >= 2**63: _fail("camera_video_timing_invalid")
    trun = _need(traf, b"trun")
    version, flags = _full(trun, (0, 1), flags=0xf05)
    count = _u(trun, 4)
    if not 1 <= count <= limits.samples: _fail("camera_video_limit")
    if not flags & 1 or (flags & 4 and flags & 0x400): _fail("camera_video_unsupported")
    data_offset = _u(trun, 8, signed=True)
    if data_offset < size + 8: _fail("camera_video_data_offset_invalid")
    offset, first_flags = 12, None
    if flags & 4: first_flags = _u(trun, offset); offset += 4
    samples, total, first_dts = [], 0, dts
    for index in range(count):
        duration, sample_size, sample_flags = values
        parts = [duration, sample_size, first_flags if index == 0 and first_flags is not None else sample_flags, 0]
        for field, flag in enumerate((0x100, 0x200, 0x400, 0x800)):
            if flags & flag:
                parts[field] = _u(trun, offset, signed=(field == 3 and version == 1)); offset += 4
        duration, sample_size, sample_flags, composition = parts
        if not 1 <= duration <= config.timescale * limits.fragment_seconds or not 1 <= sample_size <= limits.sample_bytes:
            _fail("camera_video_limit")
        if abs(composition) > config.timescale * limits.fragment_seconds or not 0 <= dts + composition < 2**63 or dts + duration >= 2**63:
            _fail("camera_video_timing_invalid")
        samples.append((dts, dts + composition, duration, _sample_flags(sample_flags), sample_size))
        dts += duration; total += sample_size
        if total > limits.fragment_bytes or dts - first_dts > config.timescale * limits.fragment_seconds:
            _fail("camera_video_limit")
    if offset != len(trun): _fail()
    return sequence, data_offset, samples, total, size


def _access_unit(data, config, limits):
    offset, count, slice_type, first_macroblock = 0, 0, None, -1
    while offset < len(data):
        count += 1
        if count > limits.nal_units: _fail("camera_video_limit")
        size = _u(data, offset, config.nal_length_size); offset += config.nal_length_size
        if not size or offset + size > len(data): _fail("camera_video_sample_invalid")
        nal = data[offset:offset + size]; offset += size
        kind = nal[0] & 31
        if nal[0] & 0x80 or kind not in (1, 5, 6, 7, 8, 9, 12):
            _fail("camera_video_sample_invalid")
        if kind in (7, 8) and nal not in (config.sps if kind == 7 else config.pps):
            _fail("camera_video_codec_changed")
        if kind in (1, 5):
            bits = _Bits(nal, kind)
            macroblock = bits.ue(((limits.width + 15) // 16) * ((limits.height + 15) // 16) - 1); bits.ue(9); pps_id = bits.ue(255)
            if (pps_id not in config.pps_ids or (slice_type is None and macroblock != 0) or
                    (slice_type is not None and (kind != slice_type or macroblock <= first_macroblock)) or
                    (kind == 5 and not nal[0] & 0x60)):
                _fail("camera_video_sample_invalid")
            slice_type, first_macroblock = kind, macroblock
    if slice_type is None: _fail("camera_video_sample_invalid")
    return slice_type == 5


class FragmentedMP4Parser:
    """Incremental fail-closed parser. feed returns complete validated fragments.

    One parser equals one media epoch. Construct a new instance after any error,
    gap, or configuration change; it will require an init followed by an IDR.
    Structurally valid slices still require the native decoder's validation.
    """
    def __init__(self, *, limits=VideoLimits()):
        if type(limits) is not VideoLimits: raise ValueError("bounded_video_limits_required")
        self.limits = limits
        self.configuration = None
        self._buffer = bytearray()
        self._defaults = None
        self._pending = None
        self._fragment_sequence = None
        self._end_dts = None
        self._sample_sequence = 0
        self._ftyp = False
        self._failed = False

    def feed(self, chunk):
        if self._failed: _fail("camera_video_parser_retired")
        try:
            if type(chunk) is not bytes or len(chunk) > self.limits.chunk_bytes:
                _fail("camera_video_limit")
            self._buffer.extend(chunk)
            if len(self._buffer) > self.limits.fragment_bytes + self.limits.chunk_bytes + 16:
                _fail("camera_video_limit")
            output, count = [], 0
            while len(self._buffer) >= 8:
                count += 1
                if count > 256: _fail("camera_video_limit")
                size, name = _u(self._buffer, 0), bytes(self._buffer[4:8])
                header = 8
                if size == 1:
                    if len(self._buffer) < 16: break
                    size, header = _u(self._buffer, 8, 8), 16
                maximum = self.limits.fragment_bytes if name == b"mdat" else self.limits.moof_bytes if name == b"moof" else self.limits.init_bytes
                if size < header or size - header > maximum:
                    _fail("camera_video_limit")
                if name not in (b"ftyp", b"moov", b"moof", b"mdat", b"free"):
                    _fail("camera_video_unsupported")
                if self._pending is not None and name != b"mdat": _fail("camera_video_fragment_incomplete")
                if len(self._buffer) < size: break
                payload = bytes(self._buffer[header:size]); del self._buffer[:size]
                fragment = self._box(name, payload, size, header)
                if fragment is not None: output.append(fragment)
            return tuple(output)
        except VideoError:
            self._failed = True; self._buffer.clear(); self._pending = None
            raise

    def _box(self, name, data, size, header):
        if name == b"free":
            return None
        if name == b"ftyp":
            if self._ftyp or self.configuration is not None or len(data) < 8 or len(data) % 4:
                _fail()
            brands = (data[:4],) + tuple(data[i:i + 4] for i in range(8, len(data), 4))
            if not set(brands) & {b"isom", b"iso5", b"iso6", b"mp41", b"mp42", b"avc1"}:
                _fail("camera_video_unsupported")
            self._ftyp = True
        elif name == b"moov":
            if self.configuration is not None: _fail("camera_video_codec_changed")
            if not self._ftyp: _fail()
            self.configuration, self._defaults = _initialization(data, self.limits)
        elif name == b"moof":
            if self.configuration is None: _fail("camera_video_initialization_required")
            pending = _fragment(data, size, self.configuration, self._defaults, self.limits)
            if self._fragment_sequence is not None and pending[0] != self._fragment_sequence + 1:
                _fail("camera_video_sequence_gap")
            if self._end_dts is not None and pending[2][0][0] != self._end_dts:
                _fail("camera_video_timing_gap")
            self._pending = pending
        elif name == b"mdat":
            if self._pending is None: _fail("camera_video_fragment_required")
            sequence, data_offset, descriptions, total, moof_size = self._pending
            if data_offset != moof_size + header or len(data) != total:
                _fail("camera_video_data_offset_invalid")
            offset, samples = 0, []
            for dts, pts, duration, flags, length in descriptions:
                avcc = data[offset:offset + length]; offset += length
                idr = _access_unit(avcc, self.configuration, self.limits)
                if idr != (not bool(flags & 0x10000)):
                    _fail("camera_video_keyframe_mismatch")
                if self._sample_sequence == 0 and not samples and not idr:
                    _fail("camera_video_idr_required")
                samples.append(VideoSample(self._sample_sequence + len(samples) + 1, dts, pts, duration, idr, avcc))
            fragment = VideoFragment(sequence, self.configuration, tuple(samples))
            self._fragment_sequence, self._end_dts = sequence, fragment.end_dts
            self._sample_sequence += len(samples); self._pending = None
            return fragment
        return None

    def finish(self):
        if self._failed: _fail("camera_video_parser_retired")
        if self._buffer or self._pending is not None or self.configuration is None or self._sample_sequence == 0:
            self._failed = True; self._buffer.clear(); self._pending = None
            _fail("camera_video_truncated")
