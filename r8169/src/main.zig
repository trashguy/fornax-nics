// Realtek r8169 NIC driver for Fornax OS (RTL8111/8168/8125)
// Serves /dev/etherN via IPC — raw Ethernet frame TX/RX
//
// Reference: Realtek RTL8111H Datasheet
// Linux: drivers/net/ethernet/realtek/r8169_main.c

const fx = @import("fornax");

pub fn main() void {
    // TODO: PCI device discovery, BAR mapping, DMA ring setup, IPC server loop
    _ = fx;
}
