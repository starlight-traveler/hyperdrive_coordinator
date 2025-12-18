# Hyperdrive WebSocket Bridge (native)

This directory contains a lightweight C++17 UDP relay that lets a Hyperdrive
iOS client stream binary telemetry frames to the cloud while receiving command
frames back from a remote operator. It is intentionally minimal so it can run on
any POSIX host (Linux/macOS) without extra dependencies.

## Features

- Single binary (`hyperdrive_ws_bridge`) built with CMake.
- Accepts UDP datagrams on a configurable host/port.
- The datagram header identifies room and role.
  - `device` packets (from the phone) fan out telemetry to every `operator` in
    the same room.
  - `operator` packets (from remote controllers) are forwarded to the room's
    `device`.
- No TLS or HTTP layer; it is raw UDP for simplicity/reliability on mobile.

## Building

```sh
cd server
cmake -S . -B build
cmake --build build
```

The resulting binary lives at `server/build/hyperdrive_ws_bridge`.

## Running

```sh
./build/hyperdrive_ws_bridge --host 0.0.0.0 --port 9531
```

Arguments are optional (`0.0.0.0:8080` is the default). The terminal will log
connections and room membership changes.

### Datagram format

Each outbound packet MUST prepend a small header:

```
[1 byte room length][1 byte role (0=device,1=operator)][room bytes][payload...]
```

`payload` is the raw telemetry/command frame. The server strips the header
before forwarding, so receivers see only the original payload.

The iOS app now uses UDP by default and wraps frames automatically; operator
clients must do the same to register their room/role.

## Next steps

- Add authentication/authorization if this will be exposed outside a trusted LAN.
- Persist per-room statistics (latency, throughput) for debugging.
- Consider translating to other transports (e.g., UDP) for wider compatibility.
