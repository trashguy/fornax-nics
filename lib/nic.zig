// Shared NIC driver helpers for Fornax OS
//
// Common primitives reused across wired Ethernet drivers:
// - MMIO register access
// - DMA region allocation (physically contiguous)
// - MDIO PHY access (clause 22)
const fx = @import("fornax");

// ---------------------------------------------------------------------------
// MMIO
// ---------------------------------------------------------------------------

pub const Mmio = struct {
    base: [*]volatile u8,

    pub fn r32(self: Mmio, off: u32) u32 {
        const ptr: *volatile u32 = @ptrCast(@alignCast(self.base + off));
        return ptr.*;
    }

    pub fn w32(self: Mmio, off: u32, val: u32) void {
        const ptr: *volatile u32 = @ptrCast(@alignCast(self.base + off));
        ptr.* = val;
    }
};

/// Map physical MMIO region into userspace. Returns null on failure.
/// `flags`: bit 0 = write-combining, bit 1 = 2MB huge pages.
pub fn mapMmio(phys: u64, size: u64, flags: u64) ?Mmio {
    const va = fx.mmap_device(phys, size, flags);
    if (va == 0) return null;
    return .{ .base = @ptrFromInt(va) };
}

// ---------------------------------------------------------------------------
// DMA region (contiguous physical pages mapped to userspace)
// ---------------------------------------------------------------------------

pub const DmaRegion = struct {
    vaddr: [*]u8,
    phys: u64,
    size: u32,
    shmem_id: u32,
};

/// Allocate a DMA-capable region of `size` bytes with `alignment` byte alignment.
/// Returns null on failure.
pub fn allocDma(size: u32, alignment: u32) ?DmaRegion {
    const id = fx.shmemCreateDma(size, alignment) orelse return null;
    const vaddr = fx.shmemMap(id) orelse {
        _ = fx.shmemDestroy(id);
        return null;
    };
    const phys = fx.shmemPhys(id, 0) orelse {
        _ = fx.shmemDestroy(id);
        return null;
    };
    return .{
        .vaddr = vaddr,
        .phys = phys,
        .size = size,
        .shmem_id = id,
    };
}

// ---------------------------------------------------------------------------
// MDIO PHY access (IEEE 802.3 clause 22)
// ---------------------------------------------------------------------------

/// MDIO address register layout (GMAC4+):
///   bit 21    = clause 45 (0 = clause 22)
///   bits 20:16 = PHY addr
///   bits 15:11 = register addr (clause 22)
///   bits 9:8   = CSR clock range (depends on SoC)
///   bits 3:2   = op (01=write, 11=read)
///   bit 0      = busy
const MDIO_BUSY: u32 = 1 << 0;
const MDIO_OP_WRITE: u32 = 1 << 2;
const MDIO_OP_READ: u32 = 3 << 2;
const MDIO_CSR_DIV_102: u32 = 4 << 8; // CSR clock 150-250 MHz → divider 102

fn mdioWaitReady(mmio: Mmio, addr_off: u32) void {
    var tries: u32 = 0;
    while (tries < 10000) : (tries += 1) {
        if (mmio.r32(addr_off) & MDIO_BUSY == 0) return;
    }
}

pub fn mdioRead(mmio: Mmio, addr_off: u32, data_off: u32, phy: u5, reg: u5) u16 {
    mdioWaitReady(mmio, addr_off);
    const val: u32 = (@as(u32, phy) << 21) |
        (@as(u32, reg) << 16) |
        MDIO_CSR_DIV_102 |
        MDIO_OP_READ |
        MDIO_BUSY;
    mmio.w32(addr_off, val);
    mdioWaitReady(mmio, addr_off);
    return @truncate(mmio.r32(data_off));
}

pub fn mdioWrite(mmio: Mmio, addr_off: u32, data_off: u32, phy: u5, reg: u5, val: u16) void {
    mdioWaitReady(mmio, addr_off);
    mmio.w32(data_off, @as(u32, val));
    const cmd: u32 = (@as(u32, phy) << 21) |
        (@as(u32, reg) << 16) |
        MDIO_CSR_DIV_102 |
        MDIO_OP_WRITE |
        MDIO_BUSY;
    mmio.w32(addr_off, cmd);
    mdioWaitReady(mmio, addr_off);
}
