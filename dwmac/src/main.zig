// DW-GMAC 5.20 NIC driver for Fornax OS (Milk-V Mars / JH7110)
//
// Userspace IPC server: receives T_READ/T_WRITE on fd 3, performs
// raw Ethernet frame TX/RX via DMA descriptor rings.
//
// Reference: Synopsys DWC Ethernet QoS Databook (GMAC4/5 register layout)
// SoC: StarFive JH7110, GMAC0 at 0x1603_0000
const fx = @import("fornax");
const nic = @import("nic");

const out = fx.io.Writer.stdout;

// ---------------------------------------------------------------------------
// Hardware constants
// ---------------------------------------------------------------------------

const GMAC0_BASE: u64 = 0x1603_0000;
const GMAC0_SIZE: u64 = 0x2000;

// MAC registers
const MAC_CONFIG: u32 = 0x0000;
const MAC_MDIO_ADDR: u32 = 0x0200;
const MAC_MDIO_DATA: u32 = 0x0204;
const MAC_ADDR_HIGH: u32 = 0x0300;
const MAC_ADDR_LOW: u32 = 0x0304;

// DMA registers
const DMA_MODE: u32 = 0x1000;
const DMA_SYSBUS_MODE: u32 = 0x1004;
const DMA_CH0_CTRL: u32 = 0x1100;
const DMA_CH0_TX_CTRL: u32 = 0x1104;
const DMA_CH0_RX_CTRL: u32 = 0x1108;
const DMA_CH0_TXDESC_LADDR: u32 = 0x1114;
const DMA_CH0_RXDESC_LADDR: u32 = 0x111C;
const DMA_CH0_TXDESC_TAIL: u32 = 0x1120;
const DMA_CH0_RXDESC_TAIL: u32 = 0x1128;
const DMA_CH0_TX_RING_LEN: u32 = 0x112C;
const DMA_CH0_RX_RING_LEN: u32 = 0x1130;
const DMA_CH0_STATUS: u32 = 0x1160;

// MAC_CONFIG bits
const MAC_CFG_RE: u32 = 1 << 0; // receiver enable
const MAC_CFG_TE: u32 = 1 << 1; // transmitter enable
const MAC_CFG_DM: u32 = 1 << 13; // full duplex
const MAC_CFG_FES: u32 = 1 << 14; // speed: 1=100Mbps
const MAC_CFG_PS: u32 = 1 << 15; // port select: 1=MII(10/100), 0=GMII(1000)

// DMA_MODE bits
const DMA_MODE_SWR: u32 = 1 << 0; // software reset

// DMA_SYSBUS_MODE bits
const DMA_SYSBUS_FB: u32 = 1 << 0; // fixed burst
const DMA_SYSBUS_AAL: u32 = 1 << 12; // address-aligned beats

// DMA channel control bits
const DMA_CH_TX_START: u32 = 1 << 0;
const DMA_CH_RX_START: u32 = 1 << 0;
const DMA_CH_RX_BUFSZ_SHIFT: u5 = 1; // bits [14:1] = buffer size / 1

// DMA descriptor bits (TDES3 / RDES3)
const DESC3_OWN: u32 = 1 << 31; // hardware owns descriptor
const TDES3_FD: u32 = 1 << 29; // first descriptor
const TDES3_LD: u32 = 1 << 28; // last descriptor
const RDES3_FD: u32 = 1 << 29;
const RDES3_LD: u32 = 1 << 28;

// PHY registers (IEEE 802.3 clause 22)
const PHY_BMCR: u5 = 0; // basic mode control
const PHY_BMSR: u5 = 1; // basic mode status
const PHY_ID1: u5 = 2;
const PHY_ID2: u5 = 3;
const PHY_ANAR: u5 = 4; // auto-neg advertisement
const PHY_ANLPAR: u5 = 5; // auto-neg link partner ability

const BMCR_ANENABLE: u16 = 1 << 12;
const BMCR_ANRESTART: u16 = 1 << 9;
const BMCR_RESET: u16 = 1 << 15;
const BMSR_LSTATUS: u16 = 1 << 2;
const BMSR_ANEGCOMPLETE: u16 = 1 << 5;

// Ring sizes
const RING_SIZE: u32 = 64;
const BUF_SIZE: u32 = 2048;

// IPC
const SERVER_FD: i32 = 3;

// ---------------------------------------------------------------------------
// DMA descriptor (enhanced normal, 16 bytes)
// ---------------------------------------------------------------------------

const DmaDesc = extern struct {
    des0: u32, // buffer phys addr (low 32 bits)
    des1: u32, // reserved / high addr bits
    des2: u32, // buffer length (bits 13:0) + interrupt-on-complete etc.
    des3: u32, // OWN(31) FD(29) LD(28) + status/length
};

// ---------------------------------------------------------------------------
// Global state (BSS — no stack bloat)
// ---------------------------------------------------------------------------

var mmio: nic.Mmio = undefined;
var our_mac: [6]u8 = .{ 0, 0, 0, 0, 0, 0 };

// DMA regions
var tx_ring_dma: nic.DmaRegion = undefined;
var rx_ring_dma: nic.DmaRegion = undefined;
var tx_bufs_dma: nic.DmaRegion = undefined;
var rx_bufs_dma: nic.DmaRegion = undefined;

// Ring pointers (virtual)
var tx_ring: [*]DmaDesc = undefined;
var rx_ring: [*]DmaDesc = undefined;

// Software ring indices
var tx_head: u32 = 0; // next descriptor to reclaim
var tx_tail: u32 = 0; // next descriptor to fill
var rx_tail: u32 = 0; // next descriptor to check

// Exclusive mode flag (netd writes "exclusive\n")
var exclusive: bool = false;

// PHY address (scanned during init)
var phy_addr: u5 = 0;

// Link speed for logging
var link_speed: u32 = 0;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn txBufPtr(idx: u32) [*]u8 {
    return tx_bufs_dma.vaddr + idx * BUF_SIZE;
}

fn rxBufPtr(idx: u32) [*]u8 {
    return rx_bufs_dma.vaddr + idx * BUF_SIZE;
}

fn txBufPhys(idx: u32) u32 {
    return @truncate(tx_bufs_dma.phys + idx * BUF_SIZE);
}

fn rxBufPhys(idx: u32) u32 {
    return @truncate(rx_bufs_dma.phys + idx * BUF_SIZE);
}

fn descPhys(region: nic.DmaRegion, idx: u32) u32 {
    return @truncate(region.phys + idx * @sizeOf(DmaDesc));
}

// ---------------------------------------------------------------------------
// DMA ring init
// ---------------------------------------------------------------------------

fn initRxDescs() void {
    for (0..RING_SIZE) |i| {
        const idx: u32 = @intCast(i);
        rx_ring[idx] = .{
            .des0 = rxBufPhys(idx),
            .des1 = 0,
            .des2 = 0,
            .des3 = DESC3_OWN | RDES3_FD | RDES3_LD | BUF_SIZE,
        };
    }
}

fn initTxDescs() void {
    for (0..RING_SIZE) |i| {
        const idx: u32 = @intCast(i);
        tx_ring[idx] = .{
            .des0 = 0,
            .des1 = 0,
            .des2 = 0,
            .des3 = 0, // software owns (OWN=0)
        };
    }
}

// ---------------------------------------------------------------------------
// PHY init via MDIO
// ---------------------------------------------------------------------------

fn phyRead(reg: u5) u16 {
    return nic.mdioRead(mmio, MAC_MDIO_ADDR, MAC_MDIO_DATA, phy_addr, reg);
}

fn phyWrite(reg: u5, val: u16) void {
    nic.mdioWrite(mmio, MAC_MDIO_ADDR, MAC_MDIO_DATA, phy_addr, reg, val);
}

fn scanPhy() bool {
    // Scan PHY addresses 0-31; JH7110 typically uses PHY 0
    var addr: u6 = 0;
    while (addr < 32) : (addr += 1) {
        const id1 = nic.mdioRead(mmio, MAC_MDIO_ADDR, MAC_MDIO_DATA, @truncate(addr), PHY_ID1);
        const id2 = nic.mdioRead(mmio, MAC_MDIO_ADDR, MAC_MDIO_DATA, @truncate(addr), PHY_ID2);
        if (id1 != 0xFFFF and id1 != 0 and id2 != 0xFFFF) {
            phy_addr = @truncate(addr);
            out.print("dwmac: PHY at addr {d}, ID {x}:{x}\n", .{
                @as(u64, addr),
                @as(u64, id1),
                @as(u64, id2),
            });
            return true;
        }
    }
    return false;
}

fn phyInit() bool {
    // Reset PHY
    phyWrite(PHY_BMCR, BMCR_RESET);
    var tries: u32 = 0;
    while (tries < 1000) : (tries += 1) {
        if (phyRead(PHY_BMCR) & BMCR_RESET == 0) break;
        fx.sleep(1);
    }

    // Start auto-negotiation
    phyWrite(PHY_BMCR, BMCR_ANENABLE | BMCR_ANRESTART);

    // Wait for link (up to 5 seconds)
    tries = 0;
    while (tries < 5000) : (tries += 1) {
        const bmsr = phyRead(PHY_BMSR);
        if (bmsr & BMSR_LSTATUS != 0 and bmsr & BMSR_ANEGCOMPLETE != 0) {
            // Determine speed from ANLPAR
            const anlpar = phyRead(PHY_ANLPAR);
            if (anlpar & (1 << 8) != 0) {
                // 100BASE-TX full duplex
                link_speed = 100;
            } else if (anlpar & (1 << 6) != 0) {
                // 10BASE-T full duplex
                link_speed = 10;
            } else {
                // Default to 100
                link_speed = 100;
            }
            out.print("dwmac: link up, {d} Mbps full duplex\n", .{@as(u64, link_speed)});
            return true;
        }
        fx.sleep(1);
    }
    out.puts("dwmac: link timeout (no cable?)\n");
    return false;
}

// ---------------------------------------------------------------------------
// MAC configuration
// ---------------------------------------------------------------------------

fn configureMac() void {
    var cfg: u32 = MAC_CFG_RE | MAC_CFG_TE | MAC_CFG_DM;
    if (link_speed == 100) {
        cfg |= MAC_CFG_PS | MAC_CFG_FES; // MII + 100 Mbps
    } else if (link_speed == 10) {
        cfg |= MAC_CFG_PS; // MII + 10 Mbps (FES=0)
    }
    // else 1000 Mbps: PS=0, FES=0 (GMII mode)
    mmio.w32(MAC_CONFIG, cfg);
}

// ---------------------------------------------------------------------------
// Hardware init sequence
// ---------------------------------------------------------------------------

fn hwInit() bool {
    // 1. Map GMAC MMIO
    mmio = nic.mapMmio(GMAC0_BASE, GMAC0_SIZE, 0) orelse {
        out.puts("dwmac: failed to map MMIO\n");
        return false;
    };

    // 2. Read MAC address (U-Boot programmed from EEPROM)
    const addr_hi = mmio.r32(MAC_ADDR_HIGH);
    const addr_lo = mmio.r32(MAC_ADDR_LOW);
    our_mac[0] = @truncate(addr_lo);
    our_mac[1] = @truncate(addr_lo >> 8);
    our_mac[2] = @truncate(addr_lo >> 16);
    our_mac[3] = @truncate(addr_lo >> 24);
    our_mac[4] = @truncate(addr_hi);
    our_mac[5] = @truncate(addr_hi >> 8);

    out.puts("dwmac: MAC ");
    for (our_mac, 0..) |b, i| {
        if (i > 0) out.puts(":");
        out.putHex(b);
    }
    out.puts("\n");

    // 3. Allocate DMA rings and buffers
    const page_size: u32 = 4096;
    tx_ring_dma = nic.allocDma(RING_SIZE * @sizeOf(DmaDesc), page_size) orelse {
        out.puts("dwmac: failed to alloc TX ring\n");
        return false;
    };
    rx_ring_dma = nic.allocDma(RING_SIZE * @sizeOf(DmaDesc), page_size) orelse {
        out.puts("dwmac: failed to alloc RX ring\n");
        return false;
    };
    tx_bufs_dma = nic.allocDma(RING_SIZE * BUF_SIZE, page_size) orelse {
        out.puts("dwmac: failed to alloc TX buffers\n");
        return false;
    };
    rx_bufs_dma = nic.allocDma(RING_SIZE * BUF_SIZE, page_size) orelse {
        out.puts("dwmac: failed to alloc RX buffers\n");
        return false;
    };

    tx_ring = @ptrCast(@alignCast(tx_ring_dma.vaddr));
    rx_ring = @ptrCast(@alignCast(rx_ring_dma.vaddr));

    // 4. DMA soft reset
    mmio.w32(DMA_MODE, DMA_MODE_SWR);
    var tries: u32 = 0;
    while (tries < 10000) : (tries += 1) {
        if (mmio.r32(DMA_MODE) & DMA_MODE_SWR == 0) break;
    }
    if (mmio.r32(DMA_MODE) & DMA_MODE_SWR != 0) {
        out.puts("dwmac: DMA reset timeout\n");
        return false;
    }

    // 5. Configure DMA sysbus mode (fixed burst, address-aligned)
    mmio.w32(DMA_SYSBUS_MODE, DMA_SYSBUS_FB | DMA_SYSBUS_AAL);

    // 6. Write ring base addresses
    mmio.w32(DMA_CH0_TXDESC_LADDR, @truncate(tx_ring_dma.phys));
    mmio.w32(DMA_CH0_RXDESC_LADDR, @truncate(rx_ring_dma.phys));

    // 7. Write ring lengths (value = ring_size - 1)
    mmio.w32(DMA_CH0_TX_RING_LEN, RING_SIZE - 1);
    mmio.w32(DMA_CH0_RX_RING_LEN, RING_SIZE - 1);

    // 8/9. Init descriptor rings
    initRxDescs();
    initTxDescs();

    // Re-write MAC address (DMA reset may have cleared it)
    mmio.w32(MAC_ADDR_LOW, @as(u32, our_mac[0]) |
        (@as(u32, our_mac[1]) << 8) |
        (@as(u32, our_mac[2]) << 16) |
        (@as(u32, our_mac[3]) << 24));
    mmio.w32(MAC_ADDR_HIGH, @as(u32, our_mac[4]) |
        (@as(u32, our_mac[5]) << 8) |
        (1 << 31)); // AE (address enable) bit

    // 10. PHY init via MDIO
    if (!scanPhy()) {
        out.puts("dwmac: no PHY found\n");
        return false;
    }
    _ = phyInit(); // link may come up later, don't hard-fail

    // 11. Configure MAC (speed/duplex from PHY, RX/TX enable)
    configureMac();

    // 12. Configure RX buffer size in channel control
    mmio.w32(DMA_CH0_CTRL, BUF_SIZE << DMA_CH_RX_BUFSZ_SHIFT);

    // 13. Start DMA TX and RX
    mmio.w32(DMA_CH0_TX_CTRL, DMA_CH_TX_START);
    mmio.w32(DMA_CH0_RX_CTRL, DMA_CH_RX_START);

    // 14. Kick RX — write tail pointer past end of ring
    mmio.w32(DMA_CH0_RXDESC_TAIL, descPhys(rx_ring_dma, RING_SIZE));

    out.puts("dwmac: DMA started\n");
    return true;
}

// ---------------------------------------------------------------------------
// TX path
// ---------------------------------------------------------------------------

fn transmitFrame(data: []const u8) bool {
    if (data.len == 0 or data.len > BUF_SIZE) return false;

    const idx = tx_tail % RING_SIZE;
    const desc = &tx_ring[idx];

    // Check that we own this descriptor
    if (desc.des3 & DESC3_OWN != 0) return false; // ring full

    // Copy frame to TX buffer
    @memcpy(txBufPtr(idx)[0..data.len], data);

    // Set descriptor
    desc.des0 = txBufPhys(idx);
    desc.des1 = 0;
    desc.des2 = @truncate(data.len); // buffer length in bits 13:0
    desc.des3 = DESC3_OWN | TDES3_FD | TDES3_LD | @as(u32, @truncate(data.len));

    tx_tail +%= 1;

    // Kick TX — write tail pointer
    mmio.w32(DMA_CH0_TXDESC_TAIL, descPhys(tx_ring_dma, (tx_tail % RING_SIZE)));

    return true;
}

// ---------------------------------------------------------------------------
// RX path
// ---------------------------------------------------------------------------

/// Check RX ring for a completed frame. Returns frame length, or 0 if nothing.
fn receiveFrame(buf: []u8) u32 {
    const idx = rx_tail % RING_SIZE;
    const desc = &rx_ring[idx];

    // Still owned by hardware?
    if (desc.des3 & DESC3_OWN != 0) return 0;

    // Extract frame length from RDES3 bits 14:0
    const frame_len: u32 = desc.des3 & 0x7FFF;
    if (frame_len == 0 or frame_len > BUF_SIZE) {
        // Recycle descriptor
        recycleRxDesc(idx);
        rx_tail +%= 1;
        return 0;
    }

    const copy_len = @min(frame_len, @as(u32, @truncate(buf.len)));
    @memcpy(buf[0..copy_len], rxBufPtr(idx)[0..copy_len]);

    // Recycle descriptor
    recycleRxDesc(idx);
    rx_tail +%= 1;

    // Advance RX tail pointer so hardware can reuse the descriptor
    mmio.w32(DMA_CH0_RXDESC_TAIL, descPhys(rx_ring_dma, (rx_tail % RING_SIZE)));

    return copy_len;
}

fn recycleRxDesc(idx: u32) void {
    rx_ring[idx] = .{
        .des0 = rxBufPhys(idx),
        .des1 = 0,
        .des2 = 0,
        .des3 = DESC3_OWN | RDES3_FD | RDES3_LD | BUF_SIZE,
    };
}

// ---------------------------------------------------------------------------
// IPC server
// ---------------------------------------------------------------------------

// BSS buffers for IPC messages — avoids 65 KB stack allocation
var recv_msg: fx.IpcMessage = undefined;
var reply_msg: fx.IpcMessage = undefined;

// BSS buffer for received frames
var frame_buf: [BUF_SIZE]u8 = undefined;

fn handleRead() void {
    const n = receiveFrame(&frame_buf);
    if (n == 0) {
        // No frame available — tell caller to retry
        reply_msg.tag = fx.R_AGAIN;
        reply_msg.data_len = 0;
        return;
    }
    reply_msg.tag = fx.R_OK;
    reply_msg.data_len = n;
    @memcpy(reply_msg.data[0..n], frame_buf[0..n]);
}

fn isCtlString(data: []const u8, cmd: []const u8) bool {
    if (data.len < cmd.len) return false;
    if (!fx.str.eql(data[0..cmd.len], cmd)) return false;
    // Accept exact match or match followed by newline
    return data.len == cmd.len or (data.len == cmd.len + 1 and data[cmd.len] == '\n');
}

fn handleWrite() void {
    const data = recv_msg.data[0..recv_msg.data_len];

    // Check for control commands (netd writes these before frame I/O)
    if (isCtlString(data, "exclusive")) {
        exclusive = true;
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = @truncate(data.len);
        return;
    }
    if (isCtlString(data, "shared")) {
        exclusive = false;
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = @truncate(data.len);
        return;
    }
    if (isCtlString(data, "csum_offload") or isCtlString(data, "tso_offload")) {
        // Not supported — return 0 bytes written (netd treats <= 0 as unsupported)
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = 0;
        return;
    }

    // Raw frame TX
    if (transmitFrame(data)) {
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = @truncate(data.len);
    } else {
        reply_msg.tag = fx.R_ERROR;
        reply_msg.data_len = 0;
    }
}

fn handleStat() void {
    // Report as a device file
    const stat = fx.Stat{
        .size = 0,
        .file_type = 0, // file (not directory)
        .mtime = 0,
        .ctime = 0,
        .mode = 0o660,
        .uid = 0,
        .gid = 0,
        ._reserved = [_]u8{0} ** 32,
    };
    reply_msg.tag = fx.R_OK;
    reply_msg.data_len = @sizeOf(fx.Stat);
    @memcpy(reply_msg.data[0..@sizeOf(fx.Stat)], @as([*]const u8, @ptrCast(&stat))[0..@sizeOf(fx.Stat)]);
}

fn handleCtl() void {
    const data = recv_msg.data[0..recv_msg.data_len];

    if (isCtlString(data, "mac")) {
        // Return MAC address as 6 raw bytes
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = 6;
        @memcpy(reply_msg.data[0..6], &our_mac);
        return;
    }
    if (isCtlString(data, "exclusive")) {
        exclusive = true;
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = 0;
        return;
    }
    if (isCtlString(data, "shared")) {
        exclusive = false;
        reply_msg.tag = fx.R_OK;
        reply_msg.data_len = 0;
        return;
    }

    reply_msg.tag = fx.R_ERROR;
    reply_msg.data_len = 0;
}

fn serverLoop() noreturn {
    while (true) {
        const rc = fx.ipc_recv(SERVER_FD, &recv_msg);
        if (rc < 0) {
            fx.sleep(1);
            continue;
        }

        switch (recv_msg.tag) {
            fx.T_OPEN => {
                // Always succeed — single-client device
                reply_msg.tag = fx.R_OK;
                reply_msg.data_len = 0;
            },
            fx.T_READ => handleRead(),
            fx.T_WRITE => handleWrite(),
            fx.T_STAT => handleStat(),
            fx.T_CTL => handleCtl(),
            fx.T_CLOSE => {
                exclusive = false;
                reply_msg.tag = fx.R_OK;
                reply_msg.data_len = 0;
            },
            else => {
                reply_msg.tag = fx.R_ERROR;
                reply_msg.data_len = 0;
            },
        }

        _ = fx.ipc_reply(SERVER_FD, &reply_msg);
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

export fn _start() noreturn {
    out.puts("dwmac: starting DW-GMAC 5.20 driver\n");

    if (!hwInit()) {
        out.puts("dwmac: hardware init failed, entering idle loop\n");
        while (true) {
            fx.sleep(1000);
        }
    }

    out.puts("dwmac: entering IPC server loop\n");
    serverLoop();
}
