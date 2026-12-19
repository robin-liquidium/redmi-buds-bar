# Third-party notices

## FreeBuds Kontrol

`Sources/BudsCore/HuaweiProtocol.swift` adapts the packet codec and feature command table from [FreeBuds Kontrol](https://github.com/hikmetozcann/freebuds-kontrol), revision `816d759d3f814426bd2b02f7762e978e8f93d3b4`, `Sources/Protocol.swift`.

Copyright (c) 2026 hikmetozcann and contributors. Licensed under GNU GPL version 3 only (`GPL-3.0-only`), included in [LICENSE](LICENSE). Modifications on 19 October 2026 include reusable public types, stricter response matching, wind reduction, complete EQ queries and integration with the existing app. No upstream artwork or app binaries are bundled.

Huawei packet facts and commands were also studied in [OpenFreebuds](https://github.com/melianmiko/OpenFreebuds) and [HuaweiPods](https://github.com/Nshpiter/HuaweiPods). Their applications are not bundled or executed. See [HUAWEI_PROTOCOL.md](HUAWEI_PROTOCOL.md) for exact references and independently verified observations.

## Other components

The bundled MediaRemote Adapter retains its [BSD license](Vendor/MediaRemoteAdapter/LICENSE). Sparkle retains the license and notices in its framework. Xiaomi's iPhone authentication attribution remains in [iOS/Shared/ThirdPartyNotices.txt](iOS/Shared/ThirdPartyNotices.txt).

HUAWEI, FreeBuds, REDMI and Xiaomi identify supported products; this independent app is not affiliated with their manufacturers.
