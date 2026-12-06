variable "tenancy_ocid" {
  type        = string
  description = "OCI tenancy OCID."
}

variable "compartment_ocid" {
  type        = string
  description = "OCI compartment OCID (defaults to tenancy_ocid if empty)."
  default     = ""
}

variable "region" {
  type        = string
  description = "OCI region identifier (e.g. eu-frankfurt-1, us-ashburn-1)."
  default     = "eu-frankfurt-1"
}

variable "vcn_ocid" {
  type        = string
  description = "Existing VCN OCID."
}

variable "subnet_ocid" {
  type        = string
  description = "Existing public subnet OCID."
}

variable "proxy_port" {
  type        = number
  description = "External TLS port exposed on the Oracle hop and tunneled to home nginx."
  default     = 18020
}

variable "server" {
  type        = string
  description = "Public IPv4 of the home inference server (allowed on SSH :22 and proxy_port)."
  default     = ""
}

variable "clients" {
  type        = map(string)
  description = "Map of client name => public IPv4 (allowed on proxy_port only; no SSH :22)."
  default     = {}
}

variable "ssh_admin_clients" {
  type        = map(string)
  description = "Optional map of admin client name => public IPv4 also allowed on SSH :22."
  default     = {}
}

variable "ssh_public_key" {
  type        = string
  description = "OpenSSH public key for the proxy VM. Set in Actions from secret OCI_INSTANCE_PUB_KEY."
  sensitive   = true
}

variable "instance_display_name" {
  type        = string
  description = "Display name of the Oracle hop VM."
  default     = "home-llm-proxy"
}

variable "instance_shape" {
  type        = string
  description = "OCI compute shape (VM.Standard.E2.1.Micro is Always Free)."
  default     = "VM.Standard.E2.1.Micro"
}

variable "instance_ocpus" {
  type    = number
  default = 1
}

variable "instance_memory_in_gbs" {
  type    = number
  default = 1
}

variable "availability_domain_index" {
  type        = number
  default     = 0
  description = "Index into region availability domains. Always-free capacity can vary by AD."
}

variable "ubuntu_version" {
  type    = string
  default = "22.04"
}

locals {
  effective_compartment_ocid = var.compartment_ocid != "" ? var.compartment_ocid : var.tenancy_ocid

  server_entries = var.server != "" ? { server = var.server } : {}

  client_entries = {
    for name, ip in var.clients : name => ip if ip != ""
  }

  admin_entries = {
    for name, ip in var.ssh_admin_clients : name => ip if ip != ""
  }

  # Only the home server (for reverse SSH + cert pull) and optional admin
  # hosts get TCP/22. Regular inference clients never need SSH access.
  ssh_allowed_cidrs = {
    for name, ip in merge(local.server_entries, local.admin_entries) : name => "${ip}/32"
  }

  # Both the home server (if clients share its LAN NAT IP) and remote clients
  # can reach the TLS inference port.
  proxy_allowed_cidrs = {
    for name, ip in merge(local.server_entries, local.client_entries) : name => "${ip}/32"
  }

  all_ips = merge(local.server_entries, local.client_entries, local.admin_entries)
}

check "allowlist_ipv4" {
  assert {
    condition = alltrue([
      for ip in values(local.all_ips) : can(regex("^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$", ip))
    ])
    error_message = "All non-empty allowlist entries (server, clients, ssh_admin_clients) must be valid dotted IPv4 addresses."
  }
}
