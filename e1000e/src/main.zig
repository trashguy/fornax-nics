// Intel e1000e NIC driver for Fornax OS
// Serves /dev/etherN via IPC — raw Ethernet frame TX/RX
//
// Reference: Intel 82574 GbE Controller Family Datasheet
// Linux: drivers/net/ethernet/intel/e1000e/

const fx = @import("fornax");

pub fn main() void {
    // TODO: PCI device discovery, BAR mapping, DMA ring setup, IPC server loop
    _ = fx;
}
