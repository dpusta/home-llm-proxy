output "instance_public_ip" {
  value = oci_core_instance.proxy.public_ip
}

output "instance_id" {
  value = oci_core_instance.proxy.id
}

output "security_list_id" {
  value = oci_core_security_list.public.id
}

output "ssh_allowlist" {
  value = local.ssh_allowed_cidrs
}

output "proxy_allowlist" {
  value = local.proxy_allowed_cidrs
}

output "vcn_id" {
  value = data.oci_core_vcn.main.id
}

output "subnet_id" {
  value = data.oci_core_subnet.public.id
}
