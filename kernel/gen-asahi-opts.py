#!/usr/bin/env python3
"""Generate scripts/config overrides for Apple Silicon support.

Takes every Kconfig symbol that the Asahi patches introduce, plus every Apple
platform symbol already upstream, and emits the value the Fedora Asahi Remix
16k kernel uses wherever it differs from the committed Proxmox arm64 config.

usage: gen-asahi-opts.py <kernel tree> <pre-asahi rev> <fedora config> <pve config>
"""
import re, subprocess, sys

tree, base, fedora_cfg, pve_cfg = sys.argv[1:5]

def load(path):
    d = {}
    for l in open(path):
        m = re.match(r'CONFIG_(\w+)=(.*)', l.strip())
        if m:
            d[m.group(1)] = m.group(2)
    return d

def kconfig_syms(rev):
    files = subprocess.run(['git', '-C', tree, 'grep', '-hE', r'^\s*(menu)?config\s+\w+', rev, '--', '*Kconfig*'],
                           capture_output=True, text=True).stdout
    return set(re.findall(r'config\s+(\w+)', files))

fed, pve = load(fedora_cfg), load(pve_cfg)
new = kconfig_syms('HEAD') - kconfig_syms(base)

apple = re.compile(r'APPLE|ASAHI|MACSMC|BCM4377|BRCMFMAC|TPS6598|DOCKCHANNEL|MAGICMOUSE')
# needed on Apple hardware without being Apple specific
extra = {
    'ARM64_16K_PAGES',        # DART IOMMU only does 16K pages; GPU/DCP need it too
    'USB_XHCI_PCI_ASMEDIA',   # firmware loading for the ASM3142 behind the Mac mini USB-A ports
    'SPMI', 'TIGON3', 'AQTION',  # PMIC bus; BCM57762 1GbE and AQC113 10GbE of the Mac mini
    'SND_SOC_TAS2764', 'SND_SOC_TAS2770', 'SND_SOC_CS42L83', 'SND_SOC_CS42L84', 'SND_SIMPLE_CARD_UTILS',
    'TYPEC_TPS6598X', 'USB_DWC3', 'USB_DWC3_APPLE', 'PHY_APPLE_ATC',
}
skip = re.compile(r'KUNIT|_TEST$|SELFTEST|^RUSTC_|_VERSION')

out = []
for s in sorted(new | {k for k in set(fed) | set(pve) if apple.search(k)} | extra):
    if skip.search(s):
        continue
    f, p = fed.get(s), pve.get(s)
    if f == p:
        continue
    if f == 'y':   out.append(f'-e CONFIG_{s}')
    elif f == 'm': out.append(f'-m CONFIG_{s}')
    elif f is None:
        if s in new or p is None:   # not in Fedora either / keep Proxmox choice for upstream symbols
            continue
        continue
    elif f.startswith('"'): out.append(f'--set-str CONFIG_{s} {f}')
    else: out.append(f'--set-val CONFIG_{s} {f}')
print('\n'.join(out))
