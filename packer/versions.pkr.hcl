packer {
  required_version = ">= 1.10.0"

  required_plugins {
    vsphere = {
      source  = "github.com/vmware/vsphere"
      version = ">= 1.4.0"
    }
  }
}
