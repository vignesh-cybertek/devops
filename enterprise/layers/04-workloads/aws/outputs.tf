output "ingress_nginx_namespace" { value = helm_release.ingress_nginx.namespace }
output "monitoring_namespace"    { value = helm_release.kube_prometheus.namespace }
output "workload_sa_names" {
  value = { for k, sa in kubernetes_service_account.workload_sas : k => sa.metadata[0].name }
}
