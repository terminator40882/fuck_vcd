# =============================================================================
#  Debian 12 PXE-Test-Server für vCenter / Cloud Director
#
#  - nur root, Passwort aus var.root_password
#  - /root/network.conf + /root/apply-network.sh   (eigene Netzkonfig)
#  - /root/pxe.conf     + /root/pxe-setup.sh       (DHCP/TFTP/HTTP für TinyCore)
# =============================================================================

local "preseed" {
  sensitive = true
  expression = templatefile("${abspath(path.root)}/http/preseed.cfg.pkrtpl", {
    root_password_hash = bcrypt(var.root_password)
    hostname           = var.vm_hostname
    domain             = var.vm_domain
    locale             = var.locale
    keyboard           = var.keyboard_layout
    timezone           = var.timezone
    mirror             = var.debian_mirror
  })
}

locals {
  build_time = formatdate("YYYY-MM-DD hh:mm ZZZ", timestamp())
  use_iso_ds = length(var.iso_paths) > 0
}

source "vsphere-iso" "debian-pxe" {
  # --- vCenter ---------------------------------------------------------------
  vcenter_server      = var.vcenter_server
  username            = var.vcenter_username
  password            = var.vcenter_password
  insecure_connection = var.vcenter_insecure
  datacenter          = var.vcenter_datacenter
  cluster             = var.vcenter_cluster
  host                = var.vcenter_host
  resource_pool       = var.vcenter_resource_pool
  datastore           = var.vcenter_datastore
  folder              = var.vcenter_folder

  # --- VM-Hardware -------------------------------------------------------------
  vm_name              = var.vm_name
  vm_version           = var.vm_hardware_version
  guest_os_type        = "debian12_64Guest"
  firmware             = "bios"
  CPUs                 = var.vm_cpus
  RAM                  = var.vm_ram_mb
  disk_controller_type = ["pvscsi"]

  storage {
    disk_size             = var.vm_disk_gb * 1024
    disk_thin_provisioned = true
  }

  network_adapters {
    network      = var.vcenter_network
    network_card = "vmxnet3"
  }

  notes = "Debian 12 PXE-Test-Server (nur root). TinyCore ${var.tinycore_version}/${var.tinycore_arch}. Gebaut mit Packer am ${local.build_time}. Anleitung: /root/README.txt"

  # --- Installationsmedium ------------------------------------------------------
  iso_url      = local.use_iso_ds ? null : var.iso_url
  iso_checksum = local.use_iso_ds ? null : var.iso_checksum
  iso_paths    = local.use_iso_ds ? var.iso_paths : null
  remove_cdrom = true

  # --- Unattended-Installation (Preseed per HTTP von Packer) ------------------
  http_content = {
    "/preseed.cfg" = local.preseed
  }
  http_ip   = var.http_ip
  boot_wait = var.boot_wait
  boot_command = [
    "<esc><wait>",
    "auto url=http://{{ .HTTPIP }}:{{ .HTTPPort }}/preseed.cfg ",
    "interface=auto ",
    "locale=${var.locale} keymap=${var.keyboard_layout} ",
    "hostname=${var.vm_hostname} domain=${var.vm_domain} ",
    "<enter>"
  ]

  # --- Zugriff für die Provisioner --------------------------------------------
  ip_wait_timeout  = "45m"
  communicator     = "ssh"
  ssh_username     = "root"
  ssh_password     = var.root_password
  ssh_timeout      = var.ssh_timeout
  shutdown_command = "shutdown -P now"
  shutdown_timeout = "10m"

  convert_to_template = var.convert_to_template
}

build {
  name    = "debian12-pxe-server"
  sources = ["source.vsphere-iso.debian-pxe"]

  # Alle Dateien für das Image hochladen (Ziel muss existieren)
  provisioner "shell" {
    inline = ["mkdir -p /tmp/packer-files"]
  }

  provisioner "file" {
    source      = "${abspath(path.root)}/files/"
    destination = "/tmp/packer-files"
  }

  provisioner "shell" {
    execute_command = "chmod +x {{ .Path }}; {{ .Vars }} bash {{ .Path }}"
    environment_vars = [
      "TC_VERSION=${var.tinycore_version}",
      "TC_ARCH=${var.tinycore_arch}",
      "TC_MIRROR=${var.tinycore_mirror}",
    ]
    scripts = [
      "${abspath(path.root)}/scripts/10-base.sh",
      "${abspath(path.root)}/scripts/20-pxe-packages.sh",
      "${abspath(path.root)}/scripts/30-tinycore.sh",
      "${abspath(path.root)}/scripts/40-tools.sh",
      "${abspath(path.root)}/scripts/90-cleanup.sh",
    ]
  }

  post-processor "manifest" {
    output     = "manifest.json"
    strip_path = true
    custom_data = {
      tinycore_version = var.tinycore_version
      tinycore_arch    = var.tinycore_arch
      build_time       = local.build_time
    }
  }
}
