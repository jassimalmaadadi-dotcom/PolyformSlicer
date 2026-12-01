# Backend test fixtures

The two chamber-light JSON files are the original Swift-encoded synthetic
inspection and uncertain-mutation envelopes generated for the October 14,
2026 chamber-light integration. They identify a synthetic printer and contain
neither printer credentials nor live observations.

`camera-frame.jpg` is a 128 × 96 synthetic RGB grid. Pixel channels use
`(x * 37 + y * 61 + (x XOR (y * 3)) * channel) modulo 256`, with channel
multipliers 1, 5 and 9. macOS ImageIO encoded the generated grid as JPEG at
quality 88. The image contains no account, camera or vendor material.
The fixture retains its original JPEG scan and omits APP and COM segments.
Its SHA-256 is `1a58ff834390ac2efe4f76bf71705f7b6751a08eca0fde9d34ffa27ab38a24ad`.
