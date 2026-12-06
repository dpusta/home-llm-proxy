data "oci_core_vcn" "main" {
  vcn_id = var.vcn_ocid
}

data "oci_core_subnet" "public" {
  subnet_id = var.subnet_ocid
}

# To adopt an existing VCN security list instead of creating a new one:
#   terraform import oci_core_security_list.public <security_list_ocid>
resource "oci_core_security_list" "public" {
  compartment_id = local.effective_compartment_ocid
  vcn_id         = data.oci_core_vcn.main.id
  display_name   = "home-llm-proxy-public"

  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }

  dynamic "ingress_security_rules" {
    for_each = local.ssh_allowed_cidrs
    content {
      protocol    = "6"
      source      = ingress_security_rules.value
      description = "${ingress_security_rules.key} ssh / reverse tunnel"
      tcp_options {
        min = 22
        max = 22
      }
    }
  }

  dynamic "ingress_security_rules" {
    for_each = local.proxy_allowed_cidrs
    content {
      protocol    = "6"
      source      = ingress_security_rules.value
      description = "${ingress_security_rules.key} inference tls"
      tcp_options {
        min = var.proxy_port
        max = var.proxy_port
      }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}
