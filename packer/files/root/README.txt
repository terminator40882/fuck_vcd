PXE-TEST-SERVER (Debian 12) - Kurzanleitung
============================================

Diese VM hat nur den Benutzer root (Passwort wurde beim Packer-Build gesetzt).

1) Eigene Netzwerkkonfiguration
   nano /root/network.conf           # MODE=static, ADDRESS, PREFIX, GATEWAY, DNS ...
   /root/apply-network.sh --check    # nur prüfen
   /root/apply-network.sh --dry-run  # zeigt, was geschrieben würde
   /root/apply-network.sh            # anwenden (Rollback bei Fehler)
   Log: /var/log/apply-network.log, Backups: /var/backups/apply-network/

2) PXE-Server (DHCP + TFTP + HTTP) für TinyCore
   nano /root/pxe.conf               # DHCP_RANGE_START / DHCP_RANGE_END ...
   /root/pxe-setup.sh check          # prüft alles inkl. fremder DHCP-Server
   /root/pxe-setup.sh enable         # startet dnsmasq + nginx (auch nach Reboot)
   /root/pxe-setup.sh status         # Leases, TFTP/HTTP-Abrufe, Check-ins
   /root/pxe-setup.sh logs           # live mitlesen
   /root/pxe-setup.sh disable        # wieder abschalten

3) Test-VM
   Leere VM im selben Netz, Firmware BIOS, NIC vmxnet3 oder E1000,
   >= 512 MB RAM, Netzwerk-Boot. TinyCore bootet, holt sich die IP per DHCP
   und meldet sich hier (pxe-setup.sh status). Auf ihrer Konsole steht
   "PXE-TEST: ERFOLG" bzw. "PXE-TEST: FEHLER" mit Details.

Exit-Codes beider Scripts: 0 ok, 1 Aufruf, 2 Konfigfehler (nichts geändert),
3 Systemfehler, 4 Anwenden/Starten fehlgeschlagen.
