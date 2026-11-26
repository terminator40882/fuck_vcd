# PXE-Test-Server für vCenter / Cloud Director

Packer-Projekt, das in vCenter ein **Debian-12-Template** baut. Eine daraus deployte VM kann
**leere VMs im selben Subnetz per PXE booten** und startet dort **TinyCore Linux**, das
seine Netzwerkkonfiguration per DHCP bekommt. Gedacht für den Test, ob VMs in einem
VMware Cloud Director andere VMs per PXE installieren bzw. booten können.

```mermaid
sequenceDiagram
    participant T as Leere Test-VM (BIOS)
    participant D as PXE-Server: dnsmasq (DHCP+TFTP)
    participant H as PXE-Server: nginx (HTTP)
    T->>D: DHCPDISCOVER (PXE-Client)
    D-->>T: IP aus DHCP_RANGE + Bootfile lpxelinux.0
    T->>D: TFTP: lpxelinux.0, ldlinux.c32, pxelinux.cfg/default, menu.c32
    T->>H: HTTP: vmlinuz64, corepure64.gz, tc-extra.gz
    Note over T: TinyCore bootet
    T->>D: DHCP (udhcpc von TinyCore)
    D-->>T: IP, Gateway, DNS, Domain
    T->>H: GET /checkin?mac=…&ip=…&gw=…&dns=…
    Note over T: Konsole: "PXE-TEST: ERFOLG"
```

## Eigenschaften

| Anforderung | Umsetzung |
|---|---|
| Nur Root-Zugang | Preseed legt keinen Benutzer an (`passwd/make-user false`), Build bricht ab, falls doch einer existiert. SSH-Login als root erlaubt. |
| Passwort durch Packer | `root_password` (sensitive Variable) wird als bcrypt-Hash ins Preseed gerendert, kein Klartext im Installer. |
| Eigene Netzkonfig aus Datei in `/root` | `/root/network.conf` (KEY=WERT, wird geparst, nicht ausgeführt) |
| Anwenden per Script | `/root/apply-network.sh` mit `--check`, `--dry-run`, Backup, IP-Konflikt-Check (ARP), Verifikation und **automatischem Rollback** |
| Sinnvolle Fehlermeldungen | Alle Konfigfehler auf einmal mit Datei:Zeile und Hinweis zur Behebung; definierte Exit-Codes |
| PXE inkl. aller Abhängigkeiten | dnsmasq (DHCP + TFTP), nginx (HTTP), pxelinux (BIOS) und TinyCore sind im Image, **kein Internet nötig** nach dem Build |
| TinyCore holt Netz per DHCP | TinyCore-eigener `udhcpc` vom PXE-Server; ein Zusatz-Initrd zeigt das Ergebnis auf der Konsole und meldet es per HTTP zurück |

## Voraussetzungen

- Packer ≥ 1.10, Plugin `github.com/vmware/vsphere` (wird von `packer init` installiert)
- vCenter-Benutzer mit Rechten zum Anlegen von VMs/Templates
- Build-Portgroup mit **DHCP** und **Internetzugang** (Debian-Mirror, tinycorelinux.net)
- Die Build-VM muss den Packer-Host per HTTP erreichen (Preseed-Download, Port 8000–9000).
  Bei mehreren Interfaces auf dem Packer-Host ggf. `http_ip` setzen.

## Build

```bash
cp packer/vcenter.auto.pkrvars.hcl.example packer/vcenter.auto.pkrvars.hcl
```

```bash
nano packer/vcenter.auto.pkrvars.hcl
```

```bash
make init validate build
```

Ohne `make`: `packer init packer && packer build packer`. Das Ergebnis ist das Template
`tpl-debian12-pxe-server` (Variable `vm_name`). Ein vorhandenes Template ersetzt `make build-force`.

Wichtige Variablen (alle in `packer/variables.pkr.hcl`):

| Variable | Standard | Bedeutung |
|---|---|---|
| `root_password` | – | einziger Account der VM (8–72 Zeichen) |
| `vcenter_cluster` / `vcenter_host` | – | einer von beiden muss gesetzt sein |
| `iso_url` / `iso_paths` | Debian 12.15 netinst | ISO herunterladen oder aus dem Datastore |
| `keyboard_layout` | `de` | wichtig für die Passworteingabe in der Web-Konsole |
| `vm_hardware_version` | Host-Standard | für ältere Cloud-Director-/ESXi-Versionen niedriger setzen |
| `tinycore_version` / `tinycore_arch` | `17.x` / `x86_64` | TinyCore-Release, das ins Image kommt |

Ablauf des Builds: Debian-Installation per Preseed → `10-base` (Updates, open-vm-tools, nur root)
→ `20-pxe-packages` (dnsmasq, nginx, pxelinux, Dienste **deaktiviert**) → `30-tinycore`
(Download mit md5-Prüfung, Zusatz-Initrd) → `40-tools` (Scripts + Selbsttest) → `90-cleanup`
(machine-id, SSH-Hostkeys werden beim ersten Boot neu erzeugt) → Template.

## Benutzung im Cloud Director

1. Template in einen VCD-Katalog importieren und eine VM daraus im Ziel-Org-VDC-Netz anlegen.
2. **DHCP des Org-VDC-Netzes (Edge Gateway) für dieses Segment deaktivieren**, sonst
   antworten zwei DHCP-Server. `pxe-setup.sh` sucht vorher danach und bricht ggf. ab.
3. In der VM (Konsole, Login `root`):

   ```bash
   nano /root/network.conf        # MODE=static, ADDRESS, PREFIX, GATEWAY, DNS
   /root/apply-network.sh         # mit --check / --dry-run vorher prüfen
   nano /root/pxe.conf            # DHCP_RANGE_START / DHCP_RANGE_END
   /root/pxe-setup.sh enable
   ```

4. Test-VM anlegen: **leer, Firmware BIOS**, NIC **vmxnet3 oder E1000**, ≥ 512 MB RAM,
   Netzwerk-Boot, keine Disk nötig. Einschalten.
5. Erfolg prüfen: Auf der Konsole der Test-VM steht `PXE-TEST: ERFOLG` mit IP/Gateway/DNS,
   auf dem Server zeigt `/root/pxe-setup.sh status` den Check-in.

> Hinweis zur VCD-Gastanpassung: Wenn sie für die Server-VM aktiv ist, schreibt sie beim
> ersten Boot evtl. ihre eigene Netzkonfig. `apply-network.sh` überschreibt diese jederzeit
> mit dem Inhalt von `/root/network.conf`.

## Die Scripts auf der VM

### `/root/apply-network.sh`

```
apply-network.sh [--check | --dry-run] [-y|--yes] [--no-rollback] [-c DATEI]
```

1. Parst und validiert `network.conf` und meldet **alle** Fehler auf einmal, z.B.
   `network.conf:14: GATEWAY: 10.0.1.1 liegt nicht im Subnetz 10.0.0.0/24 von ADDRESS=10.0.0.5`.
2. Vorabchecks: Link vorhanden? Ist die Adresse schon belegt (ARP-DAD, mit MAC des Konfliktgeräts)?
   Warnung bei SSH-Sitzung.
3. Backup nach `/var/backups/apply-network/<zeit>/`, dann `/etc/network/interfaces`,
   `resolv.conf`, `hostname`, `hosts` schreiben und das Interface per ifupdown neu starten.
4. Prüft das Ergebnis (Adresse aktiv bzw. DHCP-Lease erhalten). Bei Fehlern **Rollback** auf
   das Backup. Gateway-Ping und DNS-Auflösung werden zusätzlich getestet (nur Warnungen).

Log: `/var/log/apply-network.log`

### `/root/pxe-setup.sh`

| Befehl | Wirkung |
|---|---|
| `check` | prüft beide Konfigs, ob die IP aktiv ist, Boot-Dateien, fremde DHCP-Server, dnsmasq-Syntax |
| `enable` | erzeugt `/etc/dnsmasq.d/pxe.conf` + `/srv/tftp/pxelinux.cfg/default`, startet dnsmasq + nginx (auch nach Reboot) und testet DHCP/TFTP/HTTP-Ports und Downloads |
| `status` | Dienste, DHCP-Leases, TFTP-/HTTP-Abrufe, TinyCore-Check-ins |
| `logs` | Live-Mitlesen aller relevanten Logs |
| `disable` | stoppt und deaktiviert die Dienste |
| `render DIR` | erzeugt die Konfigdateien nur zur Ansicht |

Die Range muss im Subnetz des Servers liegen und darf weder Server-IP noch Gateway enthalten.
`DHCP_GATEWAY`/`DHCP_DNS`/`DHCP_DOMAIN` übernehmen leer die Werte aus `network.conf`, `none`
schaltet die Option ab.

### Exit-Codes (beide Scripts)

| Code | Bedeutung |
|---|---|
| 0 | OK |
| 1 | falscher Aufruf |
| 2 | Konfigurationsfehler, es wurde **nichts** geändert |
| 3 | Systemfehler (kein root, Dateien fehlen, Adresse nicht aktiv …) |
| 4 | Anwenden/Starten fehlgeschlagen (`apply-network.sh`: zurückgerollt) |

## Fehlersuche

| Symptom | Ursache / Lösung |
|---|---|
| Packer hängt bei „Waiting for IP“ | Build-Netz ohne DHCP, oder die VM erreicht den Packer-HTTP-Server nicht (Firewall, `http_ip`). VM-Konsole in vCenter ansehen. |
| Test-VM: „PXE-E51: No DHCP or proxyDHCP offers“ | `pxe-setup.sh enable` nicht ausgeführt, anderes Netz/VLAN, oder VCD-Netz isoliert die VMs voneinander. |
| Test-VM bekommt eine IP von einem anderen DHCP-Server | Edge-DHCP im VCD ist noch aktiv → abschalten (`pxe-setup.sh check` findet ihn). |
| Test-VM bootet nicht, `status` zeigt `tags: efi` | Test-VM steht auf EFI; dieses Setup kann nur **BIOS**. |
| TinyCore: „PXE-TEST: FEHLER – keine IP“ | DHCP-Range erschöpft oder dnsmasq gestoppt; `pxe-setup.sh status/logs`. |
| Check-in fehlt, aber Konsole zeigt ERFOLG | HTTP vom Client zum Server blockiert (Distributed Firewall?). |

## Entwicklung

```bash
make check    # shellcheck, packer fmt, Offline-Tests der VM-Scripts, packer validate
```

`tests/run-tests.sh` testet Parser, Validierung und die erzeugten dnsmasq-/pxelinux-Konfigs
ohne root und ohne Netzwerkänderungen (gefälschtes `/sys`/`/etc` über `VMT_*`-Variablen).
