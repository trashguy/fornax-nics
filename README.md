# fornax-nics

Wired Ethernet NIC drivers for [Fornax OS](https://github.com/trashguy/Fornax). Each driver runs as a userspace file server, serving raw Ethernet frames via `/dev/etherN`.

## Architecture

Fornax NIC drivers are userspace programs that open a PCI device, map MMIO BARs, and serve the `/dev/etherN` raw frame interface. The kernel's `netd` server reads/writes frames through this interface — NIC drivers are hot-swappable without touching the network stack.

```
netd (TCP/IP stack)
  ↓ read/write /dev/etherN
NIC driver (this repo)
  ↓ MMIO + DMA
Hardware
```

## Drivers

| Driver | Hardware | PCI IDs | Status |
|--------|----------|---------|--------|
| e1000e | Intel I219-V/LM, I218, I217 | 8086:15B8, ... | Planned |
| igc | Intel I225-V/LM, I226-V (2.5GbE) | 8086:15F2, ... | Planned |
| r8169 | Realtek RTL8111/8168/8125 | 10EC:8168, ... | Planned |

## Structure

```
fornax-nics/
├── e1000e/
│   ├── src/main.zig
│   ├── DEVICE_IDS
│   └── build.zig
├── igc/
│   ├── src/main.zig
│   ├── DEVICE_IDS
│   └── build.zig
├── r8169/
│   ├── src/main.zig
│   ├── DEVICE_IDS
│   └── build.zig
├── lib/
│   └── nic.zig          # shared helpers (PCI BAR setup, DMA ring, frame TX/RX)
├── fay.toml
└── build.zig            # workspace build (all drivers)
```

## Installation

```
fay install e1000e
fay install igc
fay install r8169
```

## Building

Requires [Zig 0.15.x](https://ziglang.org/download/) and the Fornax source tree.

```sh
zig build                  # build all drivers
zig build e1000e           # build single driver
```

## How NIC drivers work

Each driver:
1. Opens `/dev/pci` and finds its device by vendor:device ID
2. Maps MMIO BARs via device-backed mmap
3. Sets up DMA rings (TX/RX descriptor rings backed by physical pages)
4. Registers as `/dev/etherN` via IPC mount
5. Loops: receives frames from hardware into RX ring, delivers to readers; accepts TX frames from writers, submits to hardware

The shared `lib/nic.zig` provides common patterns for PCI BAR mapping, DMA ring allocation, and interrupt handling that are reused across drivers.

## Dependencies

Requires Fornax kernel phases 2000a-2000e (PCI enhancement, IOAPIC/MSI-X, device mmap, shared memory, IRQ forwarding).

## Adding a new driver

1. Create a directory under the appropriate name (e.g. `ixgbe/`)
2. Add `src/main.zig` implementing the driver as a Fornax userspace server
3. Add `DEVICE_IDS` listing supported PCI vendor:device pairs
4. Add `build.zig` for standalone builds
5. Register in the workspace `build.zig`

## License

[MIT](LICENSE)
