# Third-Party Notices (ParaAir for Windows)

ParaAir is licensed under the Apache License, Version 2.0 (see `LICENSE`).

## WinFsp (Windows File System Proxy)

ParaAir for Windows links against the WinFsp user-mode library (`winfsp-x64.dll` / `winfsp-a64.dll`) and may redistribute the unmodified WinFsp installer under the terms of the WinFsp Free/Libre and Open Source Software (FLOSS) Exception.

- Copyright (C) Bill Zissimopoulos
- Repository and source code: https://github.com/winfsp/winfsp
- Licence: GPLv3 with FLOSS Exception (https://github.com/winfsp/winfsp/blob/master/License.txt)

ParaAir for Windows ships no proprietary (non-FLOSS) components linked with WinFsp.

## SQLite

ParaAir embeds SQLite for its local metadata cache and durable write journal. SQLite is in the public domain (https://www.sqlite.org/copyright.html).

## swift-crypto

On Windows and Linux, ParaAir uses `swift-crypto` (Apache License 2.0, https://github.com/apple/swift-crypto) for SHA-256 and HMAC-SHA256 primitives.
