# Huawei FreeBuds SE 4 ANC

Verified on the connected pair on 19 October 2026: model `BTFT0026`, hardware `Cyw8c`, firmware `1.9.0.199`. macOS Classic RFCOMM works without a Huawei account or phone bridge. This document does not establish an iOS transport.

## Transport and framing

- Resolve the Serial Port service `00001101-0000-1000-8000-00805F9B34FB` with SDP. This pair advertises RFCOMM channel 1; do not hard-code the channel.
- Frames: `5A lengthBE16 00 commandBE16 (fieldID length8 value...)* crcBE16`. Length is the command/TLV body size plus one. CRC is CRC16-XMODEM, initial zero, polynomial `1021`, over all bytes before the checksum.
- Reject bad checksums, invalid lengths, incomplete/duplicate TLVs and incorrect command-specific response shapes. Callbacks may split or concatenate frames.
- Huawei has no request sequence here: serialize reads. Write ACKs are not state confirmation; issue a separate state query and compare the result. Never retry a write automatically.
- Before any setting write, read information command `0107` and require field 15 to equal `BTFT0026`. Xiaomi settings and all Xiaomi firmware entry points reject Huawei devices.
- Battery/noise polling runs every 30 seconds, Bluetooth presence every 2 seconds. Huawei keeps its control channel open for notifications; Xiaomi retains its existing idle release and pending-open recovery. Physical disconnect and manual reconnect clear Huawei state and verification.

## Commands and captures

All IDs and byte examples are hex unless stated otherwise.

| Feature | Read | Write | Fields and verified meaning |
|---|---|---|---|
| Identity | `0107` | — | 15: `BTFT0026`; 7: firmware UTF-8 |
| Battery | `0108`, notification `0127` | — | 2: left/right/case percentages; 3: separate charging flags. Values above 100, including FF, are unavailable |
| Noise | `2B2A` | `2B04` | Read field 1 is `[level, mode]`; write field 1 is `[mode, level]` |
| Double tap | `0120` | `011F` | 1 left, 2 right, 3 supported actions; 4 call controls |
| Triple tap | `0126` | `0125` | 1 left, 2 right, 3 supported actions |
| Hold | `2B17` | `2B16` | 1 left, 2 right, 3 supported actions |
| Shared noise cycle | `2B19` | `2B18` | **Write field 1 only**, verify both fields 1 and 2 |
| Equalizer | `2B4A` | `2B49` | Selected ID in read field 2; built-in IDs in 3; custom support in 4, records in 8 |
| Low latency | `2B6C`, field 2 empty | `2B6C`, field 1 boolean | Read state in field 2. A field-1 ACK cannot confirm it |
| Wind reduction | `2BB4`, fields 1=`1D`, 2 empty | `2BB4`, fields 1=`1D`, 2 boolean | Read field 2 boolean, require feature selector 1D |

Captured ANC query/reply, level Ultra and ANC enabled:

```text
TX 5A 00 07 00 2B 2A 01 00 02 00 1D 33
RX 5A 00 07 00 2B 2A 01 02 02 01 63 72
```

Noise modes: 0 off, 1 ANC, 2 transparency. ANC levels: 0 Balanced, 1 Comfort, 2 Ultra, 3 Dynamic. When switching modes, FF preserves the remembered level; switching off uses 00. All three modes and all four ANC levels accepted writes and independent readback on this pair. ANC effectiveness and dynamic adaptation were not measured.

Media actions: 0 assistant, 1 play/pause, 2 next, 7 previous, FF none. Hold actions additionally use 10 decimal for cycle noise modes, 18 volume up, 19 volume down. Filter choices using each feature's reported capability list. This pair's double-tap list excludes None; triple-tap includes None. Do not import Xiaomi action values.

Double-tap field 4: 00 enables call controls, FF disables them. Field 5 mirrors this shared setting; verify both while preserving media fields 1/2. Both writes/readbacks passed; actual answering/hanging up and physical gestures remain user tests. Other call-related fields are not assigned undocumented meanings.

Noise cycle values: 1 off/ANC, 2 all three, 3 ANC/transparency, 4 off/transparency. The capability array contains more values without established meanings; only these four are offered. **A field-1 write changes both reported sides. A field-2 write was ignored, without an ACK.** The app therefore exposes one shared control, rather than two misleading per-side controls.

EQ built-ins: 1 Default, 2 Bass, 3 Treble, 9 Voices. Custom IDs are 100–102 decimal. Custom writes use fields 1 ID, 2 band count 10, 3 ten signed two's-complement gains, 4 UTF-8 name, 5 operation 1 save / 2 delete. Gains use tenths of a decibel, −60…60. Names are limited to 24 UTF-8 bytes, matching the device's readback record. Custom read records are 36 bytes: ID, count, ten gains, 24-byte zero-padded name. The editor uses band numbers in device order because exact center frequencies were not independently established. Existing presets and untouched gesture fields are preserved and verified.

## Verification scope

`budsctl gestures` performs reads only. `budsctl huawei-smoke` explicitly changes/restores settings: three noise modes, four ANC levels when starting in ANC, separate left/right double/triple/hold assignments, the shared cycle, call double taps, EQ preset, low latency and wind reduction. `budsctl huawei-eq-smoke` creates a temporary preset in an unused slot, edits/reselects it, deletes it and restores the original EQ snapshot. Both diagnostics passed; final snapshots matched the initial settings and the Bluetooth audio connection remained connected. Test settings were restored, including after the initially rejected right-cycle experiment.

Automated tests cover captured packets at every fragment split, coalescing, checksum/TLV failures, ACK rejection, capability filtering, signed EQ gains, shared-cycle semantics, model verification before writes, prevention of Huawei entering Xiaomi firmware operations, and independent readback with the other earbud preserved. The existing Redmi/firmware/media suites also pass.

No UI automation was performed, as requested. Audible results, actual touch gestures and calls, physical case/reconnect, prolonged sleep/wake and cross-device handoff remain user/hardware checks. No Huawei firmware flashing, reset, find sound, fit test, in-ear detection, single-tap, swipe or dual-device implementation is claimed. Huawei iOS support is deferred.

Local raw captures and build/test logs are retained under ignored `work/huawei-research/`; raw identity packets include device identifiers and are not committed.

## Sources

- [FreeBuds Kontrol](https://github.com/hikmetozcann/freebuds-kontrol/tree/816d759d3f814426bd2b02f7762e978e8f93d3b4): exact-model Mac implementation and hardware validation; framing adapted under GPL-3.0-only with attribution in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- [OpenFreebuds SE 4 driver](https://github.com/melianmiko/OpenFreebuds/blob/59b77e334f438fb670ba8873e6e721bfabdb7238/openfreebuds/driver/huawei/driver/per_model/buds_se_4.py): model-specific handlers and command meanings.
- [HuaweiPods equalizer codec](https://github.com/Nshpiter/HuaweiPods/blob/1f013d204c590fd3b3d5eaa687e08d9342e6fa59/app/src/main/java/moe/chenxy/huaweipods/pods/HuaweiEqualizerCodec.kt) and [wind controller](https://github.com/Nshpiter/HuaweiPods/blob/1f013d204c590fd3b3d5eaa687e08d9342e6fa59/app/src/main/java/moe/chenxy/huaweipods/pods/HuaweiWindNoiseReductionController.kt): protocol facts compared against this physical pair.
- [Huawei product page](https://consumer.huawei.com/en/headphones/freebuds-se-4-anc/): official product and app functionality.
