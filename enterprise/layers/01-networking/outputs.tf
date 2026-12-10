output "vpc_id" {
  description = "Self-link of the VPC network"
  value       = google_compute_network.vpc.id
}

output "vpc_name" {
  description = "Name of the VPC network"
  value       = google_compute_network.vpc.name
}

output "subnet_ids" {
  description = "Map of subnet name → self-link"
  value       = { for k, s in google_compute_subnetwork.subnets : k => s.id }
}

output "subnet_names" {
  description = "Map of subnet name → name"
  value       = { for k, s in google_compute_subnetwork.subnets : k => s.name }
}

output "nat_ip" {
  description = "External IP allocated to the Cloud NAT gateway"
  value       = google_compute_router_nat.nat.nat_ips
}

output "private_services_range_name" {
  description = "Reserved range name for private service access (Cloud SQL, etc.)"
  value       = google_compute_global_address.private_services_range.name
}
