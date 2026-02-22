// Intel igc NIC driver for Fornax OS (I225/I226 2.5GbE)
// Serves /dev/etherN via IPC — raw Ethernet frame TX/RX
//
// Reference: Intel I225/I226 Ethernet Controller Datasheet
// Linux: drivers/net/ethernet/intel/igc/

const fx = @import("fornax");

pub fn main() void {
    // TODO: PCI device discovery, BAR mapping, DMA ring setup, IPC server loop
    _ = fx;
}
