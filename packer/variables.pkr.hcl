# =============================================================================
#  vCenter-Verbindung
# =============================================================================
variable "vcenter_server" {
  type        = string
  description = "vCenter-FQDN oder -IP, z.B. vcenter.lab.local"
}

variable "vcenter_username" {
  type        = string
  description = "vCenter-Benutzer, z.B. administrator@vsphere.local"
}

variable "vcenter_password" {
  type        = string
  sensitive   = true
  description = "vCenter-Passwort (besser per PKR_VAR_vcenter_password oder *.auto.pkrvars.hcl)"
}

variable "vcenter_insecure" {
  type        = bool
  default     = false
  description = "true = TLS-Zertifikat des vCenters nicht prüfen (selbstsigniert)"
}

variable "vcenter_datacenter" {
  type        = string
  description = "Name des Datacenters in vCenter"
}

variable "vcenter_cluster" {
  type        = string
  default     = null
  description = "Cluster, in dem die VM gebaut wird (cluster ODER host angeben)"
}

variable "vcenter_host" {
  type        = string
  default     = null
  description = "ESXi-Host, auf dem die VM gebaut wird (cluster ODER host angeben)"
}

variable "vcenter_resource_pool" {
  type        = string
  default     = null
  description = "Optionaler Resource Pool"
}

variable "vcenter_datastore" {
  type        = string
  description = "Datastore für die VM-Disk"
}

variable "vcenter_folder" {
  type        = string
  default     = null
  description = "Optionaler VM-Ordner, z.B. Templates/PXE"
}

variable "vcenter_network" {
  type        = string
  description = "Portgroup für den Build (braucht DHCP + Internet + Erreichbarkeit des Packer-Hosts)"
}

# =============================================================================
#  VM / Template
# =============================================================================
variable "vm_name" {
  type        = string
  default     = "tpl-debian12-pxe-server"
  description = "Name des Templates in vCenter"
}

variable "vm_cpus" {
  type    = number
  default = 2
}

variable "vm_ram_mb" {
  type    = number
  default = 2048
}

variable "vm_disk_gb" {
  type    = number
  default = 16

  validation {
    condition     = var.vm_disk_gb >= 8
    error_message = "Die Disk (vm_disk_gb) muss mindestens 8 GB groß sein."
  }
}

variable "vm_hardware_version" {
  type        = number
  default     = 0
  description = "VM-Hardwareversion (0 = Standard des Hosts). Für ältere Cloud-Director-/ESXi-Versionen ggf. niedriger setzen, z.B. 15."
}

variable "vm_hostname" {
  type    = string
  default = "pxe-server"
}

variable "vm_domain" {
  type    = string
  default = "localdomain"
}

variable "root_password" {
  type        = string
  sensitive   = true
  description = "Root-Passwort der VM (einziger Account). Wird gehasht (bcrypt) ins Preseed geschrieben."

  validation {
    condition     = length(var.root_password) >= 8 && length(var.root_password) <= 72
    error_message = "Das root_password muss 8 bis 72 Zeichen lang sein."
  }
}

variable "keyboard_layout" {
  type        = string
  default     = "de"
  description = "Tastaturlayout der VM-Konsole (wichtig für die Passworteingabe in der Web-Konsole)"
}

variable "locale" {
  type    = string
  default = "en_US.UTF-8"
}

variable "timezone" {
  type    = string
  default = "Europe/Berlin"
}

# =============================================================================
#  Installationsmedium Debian 12
# =============================================================================
variable "iso_url" {
  type        = string
  default     = "https://cdimage.debian.org/cdimage/archive/12.15.0/amd64/iso-cd/debian-12.15.0-amd64-netinst.iso"
  description = "Download-URL der Debian-12-netinst-ISO (wird ignoriert, wenn iso_paths gesetzt ist)"
}

variable "iso_checksum" {
  type        = string
  default     = "sha256:cd4462c06aa8892e692c0c4b9c17802f38c8ab8690e85cbfb5ccaa5956e9af17"
  description = "Prüfsumme der ISO (oder file:<url zu SHA256SUMS>)"
}

variable "iso_paths" {
  type        = list(string)
  default     = []
  description = "Alternativ: ISO liegt schon im Datastore, z.B. [\"[datastore1] iso/debian-12.15.0-amd64-netinst.iso\"]"
}

variable "debian_mirror" {
  type        = string
  default     = "deb.debian.org"
  description = "Debian-Mirror (nur Hostname) für Installation und Pakete"
}

# =============================================================================
#  TinyCore Linux (PXE-Payload)
# =============================================================================
variable "tinycore_version" {
  type        = string
  default     = "17.x"
  description = "TinyCore-Release-Verzeichnis auf dem Mirror, z.B. 17.x oder 16.x"
}

variable "tinycore_arch" {
  type        = string
  default     = "x86_64"
  description = "x86_64 (CorePure64) oder x86 (Core, 32 Bit)"

  validation {
    condition     = contains(["x86_64", "x86"], var.tinycore_arch)
    error_message = "Die tinycore_arch muss x86_64 oder x86 sein."
  }
}

variable "tinycore_mirror" {
  type    = string
  default = "http://tinycorelinux.net"
}

# =============================================================================
#  Packer-Build
# =============================================================================
variable "http_ip" {
  type        = string
  default     = null
  description = "IP des Packer-Hosts, unter der die VM das Preseed abruft (nur nötig, wenn Packer sie falsch errät)"
}

variable "boot_wait" {
  type    = string
  default = "5s"
}

variable "ssh_timeout" {
  type    = string
  default = "45m"
}

variable "convert_to_template" {
  type        = bool
  default     = true
  description = "true = am Ende in ein vSphere-Template umwandeln"
}
