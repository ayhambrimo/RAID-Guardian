# Supported hardware and tools

RAID Guardian needs the vendor tool to see **behind** a RAID controller (member disks, rebuilds, cache battery). Without it, the ESXi layer still checks the logical volumes the controller presents and warns you that the tool is missing.

Run `sh raidguardian.sh --detect` to see what your host has.

## Vendor tools

| ESXi driver | Controller family | Tool | Where to get the ESXi package |
|---|---|---|---|
| `nhpsa`, `hpsa` | HPE Smart Array Gen8 / Gen9 (P2xx, P4xx, P8xx, H2xx) | `ssacli` | Included in the HPE Custom ESXi image, or the HPE "Smart Storage Administrator CLI for VMware" component from support.hpe.com |
| `smartpqi` (HPE) | HPE SR Gen10 / Gen10+ / Gen11 (P408i, E208i, P816i ...) | `ssacli` | Same as above |
| `lsi_mr3`, `megaraid_sas` (Dell) | Dell PERC H330, H730, H740, H745, H840, H755, H965 | `perccli` | "PERCCLI for VMware" on dell.com/support, under your server model, category SAS RAID |
| `lsi_mr3`, `megaraid_sas`, `mpi3mr` | Broadcom / LSI MegaRAID 9260 to 9670, and OEM versions: Lenovo ThinkSystem RAID 530/730/930/940/9350, Cisco UCS RAID, Fujitsu PRAID, Supermicro AOC-S3108/S3908, Intel RMS/RS3, Inspur, Huawei | `storcli` (`storcli2` for 96xx) | broadcom.com support downloads (StorCLI), or your server vendor's driver page |
| `smartpqi` (non HPE), `aacraid` | Microchip / Adaptec SmartRAID 31xx/32xx, Series 6/7/8, SmartHBA 21xx | `arcconf` | microchip.com (Adaptec storage) "ARCCONF Command Line Utility" for VMware |

Install a component on ESXi 7/8 with:

```sh
esxcli software component apply -d /vmfs/volumes/<datastore>/<file>.zip
```

and a VIB on ESXi 6.x with:

```sh
esxcli software vib install -v /vmfs/volumes/<datastore>/<file>.vib
```

A reboot is not normally needed for these CLI packages.

## Covered by ESXi alone (no tool needed)

- Onboard SATA/AHCI (`vmw_ahci`)
- NVMe drives (`nvme_pcie`)
- SAS HBAs in IT / pass-through mode (`lsi_msgpt2`, `lsi_msgpt3`, `lsi_msgpt35`)
- vSAN hosts with pass-through disks
- Boot devices such as BOSS cards and M.2 mirrors show as one logical device. The device state is checked, the mirror members are not.

## What each layer reports

| Check | ssacli | perccli / storcli | arcconf | esxcli |
|---|:-:|:-:|:-:|:-:|
| Logical / virtual drive state | yes | yes | yes | device state only |
| Each physical drive behind RAID | yes | yes | yes | no |
| Rebuild in progress | yes | yes | yes | no |
| Predictive failure / SMART alert | yes | yes | yes | yes (pass-through disks) |
| Cache battery / supercap | yes | yes | yes | no |
| Controller temperature | yes | yes | yes | no |
| Drive temperature | yes | yes | yes | yes (pass-through disks) |
| Multiple controllers | yes | yes | yes | yes |

## Known limits

- **Areca** (`arcmsr`) and **Dell BOSS** member disks are detected but not checked in depth.
- `storcli2` / `perccli2` (newest 96xx / PERC 12 cards) use the same table layout for the commands this script calls. If a field shows `n/a` on such a card, run with `--debug` and open an issue with the files it saves.
- SMART through `esxcli` returns nothing for volumes behind a RAID controller. That is expected.
- Vendor tools were validated against recorded command output, not against every firmware release. `--debug` captures what your host returns if anything looks wrong.
