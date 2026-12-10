output "ingress_nginx_service_ip" {
  description = "External IP of the ingress-nginx LoadBalancer"
  value       = helm_release.ingress_nginx.status
}

output "monitoring_namespace" {
  description = "Namespace where Prometheus/Grafana are deployed"
  value       = helm_release.kube_prometheus.namespace
}

output "workload_ksa_names" {
  description = "Map of binding key → Kubernetes service account name"
  value       = { for k, ksa in kubernetes_service_account.workload_ksas : k => ksa.metadata[0].name }
}
