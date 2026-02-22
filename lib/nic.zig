// Shared NIC driver helpers for Fornax OS
//
// Common patterns reused across wired Ethernet drivers:
// - PCI BAR mapping
// - DMA descriptor ring allocation
// - Frame TX/RX queue management
// - Interrupt handling
// - /dev/etherN IPC server scaffolding
