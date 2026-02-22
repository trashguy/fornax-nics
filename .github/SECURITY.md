# Security Policy

## Scope

fornax-nics contains userspace NIC drivers for the Fornax research/hobby OS. It is not
intended for production use. That said, we take correctness seriously — especially for
drivers that handle untrusted network input.

## Reporting

If you find a security-relevant bug, open a regular GitHub issue. For this project,
public disclosure is fine — there are no production deployments to protect.

If you'd prefer to report privately, use GitHub's
[private vulnerability reporting](https://github.com/trashguy/fornax-nics/security/advisories/new).

## What counts

- Buffer overflows in frame parsing (crafted packets)
- DMA mapping errors that could allow device-to-host attacks
- Privilege escalation via the driver's PCI/MMIO access

## What doesn't

- Denial of service (a hobby OS with no uptime SLA)
- Bugs requiring physical access
